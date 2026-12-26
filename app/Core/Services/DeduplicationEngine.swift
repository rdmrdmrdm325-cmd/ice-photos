//
//  DeduplicationEngine.swift
//  ICE PHOTOS
//
//  Motor puro (sem UI, sem PhotoKit): recebe análises e produz sugestões.
//  Ser puro facilita testes unitários e reuso em Background Processing.
//
//  Estratégia contra O(n²) em 10.000 fotos:
//  • Banding/LSH: o pHash de 64 bits é dividido em 4 bandas de 16 bits.
//    Apenas fotos que compartilham uma banda são comparadas — duplicatas
//    reais compartilham pelo menos uma banda com probabilidade altíssima.
//  • Documentos: índice invertido por tokens OCR raros.
//  • Bursts: agrupados por `burstIdentifier` (metadado do próprio iOS).
//

import Foundation
import CoreLocation

public struct PhotoAnalysis: Sendable {
    public var metadata: PhotoMetadataSnapshot
    public let perceptualHash: UInt64?
    public let differenceHash: UInt64?
    public let ocrTokens: Set<String>

    public init(metadata: PhotoMetadataSnapshot,
                perceptualHash: UInt64?,
                differenceHash: UInt64?,
                ocrTokens: Set<String>) {
        self.metadata = metadata
        self.perceptualHash = perceptualHash
        self.differenceHash = differenceHash
        self.ocrTokens = ocrTokens
    }
}

public enum DeduplicationEngine {

    // MARK: - Limiares (calibrados para pHash 64 bits)

    /// ≤ 5 bits: duplicata praticamente idêntica.  ≤ 10: mesma cena.
    static let exactHashThreshold = 5
    static let nearHashThreshold = 10
    /// Documentos escaneados variam mais (luz/perspectiva): aceita até 18
    /// se o OCR bater forte.
    static let documentHashThreshold = 18
    static let documentOCRThreshold = 0.85
    /// Abaixo disso, a foto entra como candidata a "borrada".
    static let blurThreshold = 0.08

    // MARK: - Pipeline principal

    public static func buildSuggestions(from analyses: [PhotoAnalysis],
                                        maxReviewQueue: Int = 50) -> [SuggestionModel] {
        let byID = Dictionary(uniqueKeysWithValues: analyses.map { ($0.metadata.assetLocalIdentifier, $0) })

        var suggestions: [SuggestionModel] = []
        suggestions += burstSuggestions(in: analyses, byID: byID)
        suggestions += similaritySuggestions(in: analyses, byID: byID)
        suggestions += blurrySuggestions(in: analyses)
        suggestions += tripSuggestions(in: analyses)

        // Deduplica por conjunto de assets excluídos: o mesmo asset nunca
        // aparece como "excluir" em duas sugestões pendentes.
        var claimedForDeletion = Set<String>()
        var deduped: [SuggestionModel] = []
        for suggestion in suggestions.sorted(by: { $0.impactScore > $1.impactScore }) {
            let freshDeletions = suggestion.suggestedDeletionAssetIDs.filter { !claimedForDeletion.contains($0) }
            guard suggestion.isDestructive == false || !freshDeletions.isEmpty || suggestion.kind == .tripHighlight else { continue }
            var copy = suggestion
            copy.suggestedDeletionAssetIDs = freshDeletions
            claimedForDeletion.formUnion(freshDeletions)
            deduped.append(copy)
        }

        // Entrega ordenada por impacto; a fila de revisão usa o Top N,
        // mas TODAS ficam persistidas para varredura posterior.
        return deduped.sorted { $0.impactScore > $1.impactScore }
    }

    /// Apenas a fila prioritária exibida na tela de revisão.
    public static func reviewQueue(from suggestions: [SuggestionModel], limit: Int = 50) -> [SuggestionModel] {
        Array(suggestions.prefix(limit))
    }

    // MARK: - Bursts ("Mosaico" = melhores 3 num único asset)

    private static func burstSuggestions(in analyses: [PhotoAnalysis],
                                         byID: [String: PhotoAnalysis]) -> [SuggestionModel] {
        let bursts = Dictionary(grouping: analyses.filter { $0.metadata.isBurstMember }) { $0.metadata.burstIdentifier ?? "" }
            .filter { !$0.key.isEmpty && $0.value.count >= 2 }

        return bursts.flatMap { _, members -> [SuggestionModel] in
            // Melhor = mais nítida; desempate pela maior resolução.
            let ranked = members.sorted {
                if $0.metadata.blurScore != $1.metadata.blurScore { return $0.metadata.blurScore > $1.metadata.blurScore }
                return ($0.metadata.pixelWidth * $0.metadata.pixelHeight) > ($1.metadata.pixelWidth * $1.metadata.pixelHeight)
            }
            guard let best = ranked.first else { return [] }
            let others = Array(ranked.dropFirst())
            let metadata = Dictionary(uniqueKeysWithValues: ranked.map { ($0.metadata.assetLocalIdentifier, $0.metadata) })

            var results: [SuggestionModel] = []

            // 1) "Manter a melhor" — destrutiva, economia = soma das demais.
            results.append(SuggestionModel(
                kind: .burstBestShot,
                category: .bursts,
                title: "Sequência: manter a melhor foto",
                reason: "Burst com \(ranked.count) fotos. A mais nítida tem nitidez \(String(format: "%.2f", best.metadata.blurScore)).",
                confidence: 0.9,
                keepAssetID: best.metadata.assetLocalIdentifier,
                suggestedDeletionAssetIDs: others.map(\.metadata.assetLocalIdentifier),
                relatedAssetIDs: ranked.map(\.metadata.assetLocalIdentifier),
                estimatedSavingsBytes: others.reduce(0) { $0 + $1.metadata.fileSizeBytes },
                metadataByAssetID: metadata
            ))

            // 2) "Mosaico" — não destrutiva por si só: cria 1 asset com as
            //    melhores 3 e sugere remover o restante do burst.
            if ranked.count >= 3 {
                let top3 = Array(ranked.prefix(3))
                let rest = Array(ranked.dropFirst(3))
                _ = top3 // o ViewModel usa `relatedAssetIDs` ordenado p/ montar o mosaico
                results.append(SuggestionModel(
                    kind: .burstMosaic,
                    category: .bursts,
                    title: "Sequência: criar mosaico das 3 melhores",
                    reason: "Combine as 3 mais nítidas num único asset e libere espaço mantendo o momento.",
                    confidence: 0.85,
                    keepAssetID: best.metadata.assetLocalIdentifier,
                    suggestedDeletionAssetIDs: rest.map(\.metadata.assetLocalIdentifier),
                    relatedAssetIDs: ranked.map(\.metadata.assetLocalIdentifier),
                    estimatedSavingsBytes: rest.reduce(0) { $0 + $1.metadata.fileSizeBytes },
                    metadataByAssetID: metadata
                ))
            }
            return results
        }
    }

    // MARK: - Duplicatas por similaridade (hash + OCR)

    private static func similaritySuggestions(in analyses: [PhotoAnalysis],
                                              byID: [String: PhotoAnalysis]) -> [SuggestionModel] {
        // Índice de bandas do pHash.
        var bandIndex: [UInt16: [String]] = [:]
        for analysis in analyses {
            guard let hash = analysis.perceptualHash else { continue }
            for band in bands(of: hash) {
                bandIndex[band, default: []].append(analysis.metadata.assetLocalIdentifier)
            }
        }

        // Índice invertido de tokens OCR (apenas fotos com texto).
        var tokenIndex: [String: [String]] = [:]
        for analysis in analyses where !analysis.ocrTokens.isEmpty {
            for token in analysis.ocrTokens {
                tokenIndex[token, default: []].append(analysis.metadata.assetLocalIdentifier)
            }
        }

        var compared = Set<String>()        // pares já avaliados "a|b"
        var clusters: [[PhotoAnalysis]] = [] // clusters de duplicatas

        func considerPair(_ aID: String, _ bID: String) {
            guard aID != bID else { return }
            let key = [aID, bID].sorted().joined(separator: "|")
            guard !compared.contains(key) else { return }
            compared.insert(key)
            guard let a = byID[aID], let b = byID[bID],
                  let ha = a.perceptualHash, let hb = b.perceptualHash else { return }

            let distance = MLInferenceService.hammingDistance(ha, hb)
            let ocrSimilarity = MLInferenceService.tokenSimilarity(a.ocrTokens, b.ocrTokens)
            let isDocumentPair = ocrSimilarity >= documentOCRThreshold && !a.ocrTokens.isEmpty

            let isDuplicate = distance <= exactHashThreshold
                || distance <= nearHashThreshold
                || (isDocumentPair && distance <= documentHashThreshold)

            guard isDuplicate else { return }
            // Anexa ao cluster existente se compartilhar membro; senão, novo.
            if let idx = clusters.firstIndex(where: { $0.contains { [aID, bID].contains($0.metadata.assetLocalIdentifier) } }) {
                var clusterIDs = Set(clusters[idx].map(\.metadata.assetLocalIdentifier))
                for candidate in [a, b] where !clusterIDs.contains(candidate.metadata.assetLocalIdentifier) {
                    clusters[idx].append(candidate)
                    clusterIDs.insert(candidate.metadata.assetLocalIdentifier)
                }
            } else {
                clusters.append([a, b])
            }
        }

        for ids in bandIndex.values where ids.count <= 200 {   // bandas gigantes = céu/fundo uniforme
            for i in ids.indices {
                for j in (i + 1)..<ids.count { considerPair(ids[i], ids[j]) }
            }
        }
        // Documentos digitalizados com perspectiva forte podem não compartilhar
        // banda: compara também quem compartilha tokens OCR raros.
        for ids in tokenIndex.values where ids.count >= 2 && ids.count <= 50 {
            for i in ids.indices {
                for j in (i + 1)..<ids.count { considerPair(ids[i], ids[j]) }
            }
        }

        return clusters.compactMap { cluster -> SuggestionModel? in
            // Manter: maior resolução; desempate = mais nítida, depois maior arquivo.
            let ranked = cluster.sorted {
                if $0.metadata.pixelWidth != $1.metadata.pixelWidth { return $0.metadata.pixelWidth > $1.metadata.pixelWidth }
                if $0.metadata.blurScore != $1.metadata.blurScore { return $0.metadata.blurScore > $1.metadata.blurScore }
                return $0.metadata.fileSizeBytes > $1.metadata.fileSizeBytes
            }
            guard let keep = ranked.first else { return nil }
            let extras = Array(ranked.dropFirst())

            // Confiança: hash domina; OCR sobe documentos à prioridade máxima.
            let second = extras.first
            let minDistance = second.flatMap { s -> Int? in
                guard let h1 = keep.perceptualHash, let h2 = s.perceptualHash else { return nil }
                return MLInferenceService.hammingDistance(h1, h2)
            } ?? 64
            let ocrSim = second.map { MLInferenceService.tokenSimilarity(keep.ocrTokens, $0.ocrTokens) } ?? 0
            let hashScore = 1.0 - (Double(minDistance) / 64.0)
            let isDocument = ocrSim >= documentOCRThreshold && !keep.ocrTokens.isEmpty
            let confidence = isDocument
                ? min(0.99, 0.75 + 0.24 * ocrSim)                    // "Duplicata Exata" máxima
                : min(0.98, 0.45 + 0.53 * hashScore)

            let isExact = minDistance <= exactHashThreshold
            let isVideo = keep.metadata.mediaKind == .video
            let durationClose = second.map { abs($0.metadata.durationSeconds - keep.metadata.durationSeconds) <= max(1.0, keep.metadata.durationSeconds * 0.03) } ?? false
            let kind: SuggestionKind = isVideo ? .videoDuplicate : (isDocument ? .documentDuplicate : (isExact ? .exactDuplicate : .nearDuplicate))
            let category: CurationCategory = isVideo ? .videos : (isDocument ? .documents : .duplicates)
            let finalConfidence = (isVideo && durationClose) ? min(0.97, confidence + 0.03) : confidence

            return SuggestionModel(
                kind: kind,
                category: category,
                title: isVideo ? "Vídeos duplicados" : (isDocument ? "Mesmo documento (OCR confere)" : (isExact ? "Duplicata exata" : "Fotos muito parecidas")),
                reason: isVideo
                    ? "Frames muito parecidos e duração \(durationClose ? "praticamente igual" : "próxima") (\(Int(keep.metadata.durationSeconds))s)."
                    : (isDocument
                        ? "Textos praticamente idênticos detectados (\(Int(ocrSim * 100))% de coincidência)."
                        : "Similaridade visual de \(Int(hashScore * 100))% entre as fotos."),
                confidence: finalConfidence,
                keepAssetID: keep.metadata.assetLocalIdentifier,
                suggestedDeletionAssetIDs: extras.map(\.metadata.assetLocalIdentifier),
                relatedAssetIDs: ranked.map(\.metadata.assetLocalIdentifier),
                estimatedSavingsBytes: extras.reduce(0) { $0 + $1.metadata.fileSizeBytes },
                metadataByAssetID: Dictionary(uniqueKeysWithValues: ranked.map { ($0.metadata.assetLocalIdentifier, $0.metadata) })
            )
        }
    }

    private static func bands(of hash: UInt64) -> [UInt16] {
        (0..<4).map { band in
            let shift = UInt64(band * 16)
            // Inclui o índice da banda para não cruzar bandas distintas.
            return UInt16(truncatingIfNeeded: (hash >> shift) & 0xFFFF) ^ UInt16(band * 4099)
        }
    }

    // MARK: - Borradas (sem par melhor)

    private static func blurrySuggestions(in analyses: [PhotoAnalysis]) -> [SuggestionModel] {
        analyses
            .filter { $0.metadata.mediaKind == .photo && $0.metadata.blurScore < blurThreshold && !$0.metadata.isBurstMember }
            .map { analysis in
                SuggestionModel(
                    kind: .blurryPhoto,
                    category: .blurry,
                    title: "Provavelmente borrada",
                    reason: "Nitidez estimada muito baixa (\(String(format: "%.2f", analysis.metadata.blurScore))).",
                    confidence: 0.7,
                    keepAssetID: nil,
                    suggestedDeletionAssetIDs: [analysis.metadata.assetLocalIdentifier],
                    relatedAssetIDs: [analysis.metadata.assetLocalIdentifier],
                    estimatedSavingsBytes: analysis.metadata.fileSizeBytes,
                    metadataByAssetID: [analysis.metadata.assetLocalIdentifier: analysis.metadata]
                )
            }
    }

    // MARK: - Geofencing: viagens (> 5 km entre fotos consecutivas)

    public static func detectTrips(in analyses: [PhotoAnalysis]) -> [SmartCollection] {
        let located = analyses
            .filter { $0.metadata.latitude != nil && $0.metadata.longitude != nil }
            .sorted { ($0.metadata.creationDate ?? .distantPast) < ($1.metadata.creationDate ?? .distantPast) }

        guard !located.isEmpty else { return [] }
        var trips: [SmartCollection] = []
        var current: [PhotoAnalysis] = [located[0]]

        func flush() {
            guard current.count >= 3 else { current = []; return }
            let lats = current.compactMap(\.metadata.latitude)
            let lons = current.compactMap(\.metadata.longitude)
            let firstDate = current.first?.metadata.creationDate
            let name: String
            if let firstDate {
                name = "Viagem — \(firstDate.formatted(.dateTime.month().day()))"
            } else {
                name = "Viagem \(trips.count + 1)"
            }
            trips.append(SmartCollection(
                title: name,
                kind: "trip",
                systemImage: "map",
                assetIDs: current.map(\.metadata.assetLocalIdentifier),
                startDate: firstDate,
                endDate: current.last?.metadata.creationDate,
                centerLatitude: lats.reduce(0, +) / Double(max(lats.count, 1)),
                centerLongitude: lons.reduce(0, +) / Double(max(lons.count, 1))
            ))
            current = []
        }

        for i in 1..<located.count {
            let prev = located[i - 1].metadata
            let next = located[i].metadata
            let distance = Coordinate.distanceMeters(
                lat1: prev.latitude ?? 0, lon1: prev.longitude ?? 0,
                lat2: next.latitude ?? 0, lon2: next.longitude ?? 0)
            if distance > 5_000 {           // > 5 km ⇒ nova viagem
                flush()
            }
            current.append(located[i])
        }
        flush()
        return trips
    }

    // MARK: - Álbuns inteligentes (regras automáticas)

    /// Gera álbuns por regra — vídeos duplicados/longos/4K, documentos,
    /// borradas e viagens. `minimumItems` evita álbuns de 1 item.
    public static func detectSmartAlbums(in analyses: [PhotoAnalysis], minimumItems: Int = 2) -> [SmartCollection] {
        func make(_ title: String, kind: String, icon: String, items: [PhotoAnalysis]) -> SmartCollection? {
            guard items.count >= minimumItems else { return nil }
            let sorted = items.sorted { ($0.metadata.creationDate ?? .distantPast) < ($1.metadata.creationDate ?? .distantPast) }
            return SmartCollection(title: title, kind: kind, systemImage: icon,
                                   assetIDs: sorted.map(\.metadata.assetLocalIdentifier),
                                   startDate: sorted.first?.metadata.creationDate,
                                   endDate: sorted.last?.metadata.creationDate)
        }

        let videos = analyses.filter { $0.metadata.mediaKind == .video }
        let photos = analyses.filter { $0.metadata.mediaKind == .photo }

        var albums: [SmartCollection] = []
        if let long = make("Vídeos longos", kind: "longVideos", icon: "clock",
                           items: videos.filter { $0.metadata.durationSeconds >= 60 }) { albums.append(long) }
        if let clips = make("Clipes curtos", kind: "shortVideos", icon: "bolt",
                            items: videos.filter { $0.metadata.durationSeconds > 0 && $0.metadata.durationSeconds <= 10 }) { albums.append(clips) }
        if let uhd = make("Vídeos 4K", kind: "uhdVideos", icon: "4k.tv",
                          items: videos.filter { $0.metadata.pixelWidth >= 3840 || $0.metadata.pixelHeight >= 2160 }) { albums.append(uhd) }
        if let docs = make("Documentos e recibos", kind: "documents", icon: "doc.text.magnifyingglass",
                           items: photos.filter { !$0.metadata.ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                               || $0.metadata.tags.contains { ["recibo", "documento", "documento de viagem"].contains($0.label) } }) { albums.append(docs) }
        if let blurry = make("Fotos borradas", kind: "blurry", icon: "cloud.fog",
                             items: photos.filter { $0.metadata.blurScore < blurThreshold && !$0.metadata.isBurstMember }) { albums.append(blurry) }
        if let vertical = make("Vídeos verticais", kind: "verticalVideos", icon: "iphone",
                               items: videos.filter { $0.metadata.isVertical }) { albums.append(vertical) }
        if let pano = make("Panoramas", kind: "panoramas", icon: "rectangle-wide",
                           items: analyses.filter { $0.metadata.isPanorama }) { albums.append(pano) }
        if let people = make("Pessoas", kind: "people", icon: "person.2",
                             items: analyses.filter { $0.metadata.faceCount > 0 }) { albums.append(people) }
        if let shots = make("Capturas de tela", kind: "screenshots", icon: "camera.viewfinder",
                            items: photos.filter { $0.metadata.isLikelyScreenshot }) { albums.append(shots) }

        // Temporais: recentes (7 dias a partir do item mais novo) e antigas (+2 anos).
        let dates = analyses.compactMap(\.metadata.creationDate)
        if let newest = dates.max() {
            if let recent = make("Recentes", kind: "recent", icon: "clock.arrow.circlepath",
                                 items: analyses.filter { ($0.metadata.creationDate ?? .distantPast) >= newest.addingTimeInterval(-7 * 24 * 3600) }) { albums.append(recent) }
            if let old = make("Antigas", kind: "old", icon: "archivebox",
                              items: analyses.filter { ($0.metadata.creationDate ?? .distantFuture) <= newest.addingTimeInterval(-2 * 365 * 24 * 3600) }) { albums.append(old) }
        }

        albums += detectTrips(in: analyses).filter { $0.assetIDs.count >= minimumItems }
        return albums
    }

    private static func tripSuggestions(in analyses: [PhotoAnalysis]) -> [SuggestionModel] {
        detectTrips(in: analyses).map { trip in
            SuggestionModel(
                kind: .tripHighlight,
                category: .trips,
                title: trip.title,
                reason: "\(trip.assetIDs.count) fotos agrupadas por deslocamento geográfico.",
                confidence: 0.8,
                keepAssetID: nil,
                suggestedDeletionAssetIDs: [],
                relatedAssetIDs: trip.assetIDs,
                estimatedSavingsBytes: 0,
                metadataByAssetID: Dictionary(uniqueKeysWithValues: analyses.filter { trip.assetIDs.contains($0.metadata.assetLocalIdentifier) }.map { ($0.metadata.assetLocalIdentifier, $0.metadata) })
            )
        }
    }

    // MARK: - Interpolação temporal

    /// Fotos sem data herdam o timestamp do vizinho datado mais próximo
    /// (útil para exports/prints que perderam o EXIF).
    public static func interpolateMissingDates(_ analyses: [PhotoAnalysis]) -> [PhotoAnalysis] {
        var result = analyses
        // Ordenação pela ordem original de varredura aproxima a ordem de captura.
        let datedIndices = result.indices.filter { result[$0].metadata.creationDate != nil }
        guard !datedIndices.isEmpty else { return result }
        for i in result.indices where result[i].metadata.creationDate == nil {
            let nearest = datedIndices.min(by: { abs($0 - i) < abs($1 - i) })!
            result[i].metadata.creationDate = result[nearest].metadata.creationDate
        }
        return result
    }

    // MARK: - Entity Resolution (OCR + GPS próximo)

    /// Se o OCR citar um estabelecimento e houver GPS, vincula a foto à
    /// entidade "Jantar no [Nome]" como tag — base das coleções por evento.
    public static func applyEntityResolution(_ analyses: [PhotoAnalysis]) -> [PhotoAnalysis] {
        let keywords = ["RESTAURANTE", "BAR", "CAFÉ", "CAFE", "PIZZARIA", "SUSHI", "BISTRO", "PADARIA", "CHURRASCARIA"]
        return analyses.map { analysis in
            var copy = analysis
            guard copy.metadata.latitude != nil else { return copy }
            let lines = analysis.metadata.ocrText.components(separatedBy: "\n")
            for line in lines where keywords.contains(where: { line.uppercased().contains($0) }) {
                let name = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, name.count <= 60 else { continue }
                let tag = SemanticTag(label: "Jantar em \(name)", confidence: 0.75, source: .entityResolution)
                if !copy.metadata.tags.contains(tag) { copy.metadata.tags.append(tag) }
                break
            }
            return copy
        }
    }
}

// MARK: - Distância geográfica (Haversine, sem alocar CLLocation em loop)

public enum Coordinate {
    public static func distanceMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let radius = 6_371_000.0
        let dLat = (lat2 - lat1) * .pi / 180
        let dLon = (lon2 - lon1) * .pi / 180
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180) * cos(lat2 * .pi / 180) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * radius * asin(sqrt(a))
    }
}
