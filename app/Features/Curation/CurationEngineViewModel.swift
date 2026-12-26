//
//  CurationEngineViewModel.swift
//  ICE PHOTOS
//
//  Cérebro da tela de revisão. Responsabilidades:
//  • pipeline cancelável em lotes (autorização → metadados → ML → clusters);
//  • progresso + ETA para o anel de onboarding;
//  • aplicar decisões (aceitar = mover para Apagados do Fotos; rejeitar = ignorar);
//  • persistir sugestões/tags em SwiftData para não reprocessar;
//  • desfazer a última decisão (as fotos ficam em "Apagados" por 30 dias).
//

import BackgroundTasks
import Foundation
import Photos
import SwiftData
import UIKit

public struct AnalysisProgress: Equatable {
    public var processed: Int
    public var total: Int
    public var stageTitle: String
    public var fractionComplete: Double { total == 0 ? 0 : Double(processed) / Double(total) }

    public var etaSeconds: TimeInterval? {
        guard processed > 0, total > processed else { return nil }
        // ETA simples baseado na vazão média desde o início da etapa.
        return nil // preenchido pelo ViewModel com base no relógio da etapa
    }
}

@MainActor
public final class CurationEngineViewModel: ObservableObject {

    public enum State: Equatable {
        case idle
        case requestingPermission
        case analyzing
        case ready
        case cancelled
        case failed(String)
    }

    // MARK: Estado de UI

    @Published public private(set) var state: State = .idle
    @Published public private(set) var progress = AnalysisProgress(processed: 0, total: 0, stageTitle: "")
    @Published public private(set) var etaText: String?
    @Published public private(set) var suggestions: [SuggestionModel] = []
    @Published public private(set) var smartCollections: [SmartCollection] = []
    @Published public var selectedCategory: CurationCategory = .duplicates
    @Published public private(set) var cleanedBytes: Int64 = 0

    /// Receber fotos do iCloud automaticamente: ao ligar, o app observa a
    /// biblioteca e analisa incrementalmente tudo que o iCloud sincronizar.
    /// Persistido em UserDefaults (sobrevive entre sessões).
    @Published public var iCloudAutoSyncEnabled: Bool =
        UserDefaults.standard.object(forKey: "icephotos.icloudAutoSync") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(iCloudAutoSyncEnabled, forKey: "icephotos.icloudAutoSync")
            if iCloudAutoSyncEnabled { libraryWatcher.start() } else { libraryWatcher.stop() }
        }
    }

    /// Quantas fotos já foram analisadas (base do sync incremental).
    @Published public private(set) var processedPhotoCount: Int = 0
    @Published public private(set) var lastErrorMessage: String?

    /// Fila de revisão: Top 50 por impacto da categoria selecionada.
    public var reviewQueue: [SuggestionModel] {
        Array(suggestions
            .filter { $0.decision == .pending && $0.category == selectedCategory }
            .sorted { $0.impactScore > $1.impactScore }
            .prefix(50))
    }

    public var pendingCount: Int { suggestions.filter { $0.decision == .pending }.count }

    /// Quanto já foi decidido (0...1) — barra "Limpeza de X% da biblioteca".
    public var cleaningFraction: Double {
        guard !suggestions.isEmpty else { return 0 }
        let decided = suggestions.filter { $0.decision != .pending }.count
        return Double(decided) / Double(suggestions.count)
    }

    // MARK: Dependências

    private let photoService: PhotoLibraryService
    private let mlService: MLInferenceService
    private let libraryWatcher = PhotoLibraryWatcher()
    private var pendingSyncTask: Task<Void, Never>?
    private var processedAssetIDs = Set<String>()
    private var modelContext: ModelContext?
    private var analysisTask: Task<Void, Never>?
    private var stageBeginDate: Date = .now

    /// Última decisão aplicada, para o botão "Desfazer".
    private var lastDecision: (suggestion: SuggestionModel, previousIndex: Int)?

    public init(photoService: PhotoLibraryService = .shared,
                mlService: MLInferenceService = MLInferenceService.shared) {
        self.photoService = photoService
        self.mlService = mlService
        libraryWatcher.onChange = { [weak self] in self?.scheduleIncrementalSyncIfNeeded() }
        if iCloudAutoSyncEnabled { libraryWatcher.start() }
    }

    deinit {
        libraryWatcher.stop()
        pendingSyncTask?.cancel()
        analysisTask?.cancel()
    }

    public func configure(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    public func clearLastError() {
        lastErrorMessage = nil
    }

    /// Atualiza progresso + ETA (relógio por etapa).
    private func updateProgress(processed: Int, total: Int, stage: String, resetClock: Bool = false) {
        if resetClock { stageBeginDate = Date() }
        progress = AnalysisProgress(processed: processed, total: total, stageTitle: stage)
        if processed > 0, total > processed {
            let elapsed = Date().timeIntervalSince(stageBeginDate)
            let rate = Double(processed) / max(elapsed, 0.001)
            let eta = Double(total - processed) / rate
            etaText = "≈ \(Int(eta.rounded()))s restantes"
        } else {
            etaText = nil
        }
    }

    // MARK: - Análise completa (cancelável)

    public func analyzeLibrary(maxPhotos: Int? = nil) {
        analysisTask?.cancel()
        analysisTask = Task { [weak self] in
            await self?.runAnalysis(maxPhotos: maxPhotos)
        }
    }

    public func cancelAnalysis() {
        analysisTask?.cancel()
    }

    // MARK: - Sync automático do iCloud

    /// Chamado (com debounce) quando a biblioteca muda — ex.: o iCloud
    /// terminou de sincronizar fotos novas. Analisa só o que é novo.
    public func scheduleIncrementalSyncIfNeeded() {
        guard iCloudAutoSyncEnabled else { return }
        pendingSyncTask?.cancel()
        pendingSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))   // sync chega em rajada: espera assentar
            guard let self, !Task.isCancelled,
                  self.state != .analyzing, self.state != .requestingPermission else { return }
            await self.syncNewLibraryAssets()
        }
    }

    private func syncNewLibraryAssets() async {
        do {
            let summaries = try await photoService.fetchSummaries(batchSize: 250) { _, _ in }
            let newOnes = summaries.filter { !processedAssetIDs.contains($0.assetLocalIdentifier) }
            guard !newOnes.isEmpty else { return }
            analysisTask = Task { [weak self] in
                await self?.runAnalysis(maxPhotos: nil, summariesOverride: newOnes, mergeResults: true)
            }
            await analysisTask?.value
        } catch {
            // Silencioso de propósito: a próxima mudança na biblioteca tenta de novo.
            return
        }
    }

    /// Analisa UM asset. Vídeos: 3 frames (10/50/90%) fundidos por voto
    /// majoritário — robusto a capas iguais e a cenas que mudam no meio.
    private func analyzeAsset(_ summary: PhotoMetadataSnapshot) async -> PhotoAnalysis? {
        let assetID = summary.assetLocalIdentifier

        if summary.mediaKind == .video {
            var images = await photoService.videoFrameImages(for: assetID)
            if images.isEmpty, let poster = await photoService.analysisImage(for: assetID) {
                images = [poster]
            }
            var results: [MLAnalysisResult] = []
            for image in images {
                guard let cgImage = image.cgImage else { continue }
                results.append(await mlService.analyze(image: cgImage,
                                                       orientation: image.cgImagePropertyOrientation,
                                                       assetLocalIdentifier: assetID))
            }
            guard !results.isEmpty else { return nil }

            var merged = results[results.count / 2]
            merged.perceptualHash = Self.majorityHash(results.map(\.perceptualHash))
            merged.differenceHash = Self.majorityHash(results.map(\.differenceHash))
            merged.blurScore = results.map(\.blurScore).max() ?? 0
            merged.faceCount = results.map(\.faceCount).max() ?? 0
            merged.ocrText = Array(Set(results.map(\.ocrText).filter { !$0.isEmpty })).joined(separator: "\n")
            merged.ocrTokens = results.reduce(Set<String>()) { $0.union($1.ocrTokens) }
            var seenPayloads = Set<String>()
            merged.barcodes = results.flatMap(\.barcodes).filter { seenPayloads.insert($0.payload).inserted }
            var tagByID: [String: SemanticTag] = [:]
            for result in results {
                for tag in result.tags where tagByID[tag.id]?.confidence ?? -1 < tag.confidence {
                    tagByID[tag.id] = tag
                }
            }
            merged.tags = tagByID.values.sorted { $0.confidence > $1.confidence }

            var metadata = summary
            metadata.ocrText = merged.ocrText
            metadata.qrPayloads = merged.barcodes.map(\.payload)
            metadata.faceCount = merged.faceCount
            metadata.blurScore = merged.blurScore
            metadata.tags = merged.tags
            return PhotoAnalysis(metadata: metadata,
                                 perceptualHash: merged.perceptualHash,
                                 differenceHash: merged.differenceHash,
                                 ocrTokens: merged.ocrTokens)
        }

        guard let uiImage = await photoService.analysisImage(for: assetID),
              let cgImage = uiImage.cgImage else { return nil }
        let ml = await mlService.analyze(image: cgImage,
                                         orientation: uiImage.cgImagePropertyOrientation,
                                         assetLocalIdentifier: assetID)
        var metadata = summary
        metadata.ocrText = ml.ocrText
        metadata.qrPayloads = ml.barcodes.map(\.payload)
        metadata.faceCount = ml.faceCount
        metadata.blurScore = ml.blurScore
        metadata.tags = ml.tags
        return PhotoAnalysis(metadata: metadata,
                             perceptualHash: ml.perceptualHash,
                             differenceHash: ml.differenceHash,
                             ocrTokens: ml.ocrTokens)
    }

    /// Hash majoritário entre frames: cada bit vence pela maioria (>50%).
    private static func majorityHash(_ values: [UInt64?]) -> UInt64? {
        let present = values.compactMap { $0 }
        guard !present.isEmpty else { return nil }
        var result: UInt64 = 0
        for bit in 0..<64 {
            let shift = UInt64(63 - bit)
            let ones = present.filter { (($0 >> shift) & 1) == 1 }.count
            if ones * 2 > present.count { result |= (1 << shift) }
        }
        return result
    }

    private func runAnalysis(maxPhotos: Int?,
                             summariesOverride: [PhotoMetadataSnapshot]? = nil,
                             mergeResults: Bool = false) async {
        do {
            // 1) Permissão
            state = .requestingPermission
            updateProgress(processed: 0, total: 1, stage: "Solicitando acesso às fotos", resetClock: true)
            let status = await photoService.requestAuthorization()
            guard status == .authorized || status == .limited else {
                state = .failed("Acesso às fotos não autorizado. Toque para tentar em Ajustes → Fotos.")
                return
            }

            // 2) Metadados leves (paginado)
            state = .analyzing
            updateProgress(processed: 0, total: 1, stage: "Lendo a biblioteca", resetClock: true)
            var summaries: [PhotoMetadataSnapshot]
            if let summariesOverride {
                // Sync incremental do iCloud: só os assets novos.
                summaries = summariesOverride
                updateProgress(processed: 0, total: summaries.count, stage: "Lendo fotos novas do iCloud")
            } else {
                // fetchAssets enxerga a biblioteca inteira — local + iCloud.
                summaries = try await photoService.fetchSummaries { [weak self] processed, total in
                    Task { @MainActor in self?.updateProgress(processed: processed, total: total, stage: "Lendo metadados") }
                }
                if let maxPhotos { summaries = Array(summaries.prefix(maxPhotos)) }
            }
            guard !Task.isCancelled else { state = .cancelled; return }

            // 3) ML em lotes de 100 — imagem reduzida, autoreleasepool por lote
            updateProgress(processed: 0, total: summaries.count, stage: "Analisando fotos (OCR + hashes)", resetClock: true)
            if mergeResults {
                // Assets novos (provavelmente só no iCloud): dispara já o
                // download das versões reduzidas p/ não travar o lote depois.
                await photoService.prefetchLocalCache(for: summaries.map(\.assetLocalIdentifier))
            }
            var analyses: [PhotoAnalysis] = []
            analyses.reserveCapacity(summaries.count)

            for (offset, summary) in summaries.enumerated() {
                if Task.isCancelled { state = .cancelled; return }
                let assetID = summary.assetLocalIdentifier
                if let analysis = await analyzeAsset(summary) {
                    analyses.append(analysis)
                    persist(tags: analysis.metadata.tags, for: assetID)
                    if offset % 100 == 0 { try? modelContext?.save() }
                }
                if offset % 25 == 0 {
                    updateProgress(processed: offset + 1, total: summaries.count, stage: "Analisando fotos (OCR + hashes)")
                }
            }

            processedAssetIDs.formUnion(summaries.map(\.assetLocalIdentifier))
            processedPhotoCount = processedAssetIDs.count

            // 4) Enriquecimento de contexto
            updateProgress(processed: summaries.count, total: summaries.count, stage: "Organizando contexto", resetClock: true)
            var enriched = DeduplicationEngine.interpolateMissingDates(analyses)
            enriched = DeduplicationEngine.applyEntityResolution(enriched)

            // 5) Clusters → sugestões + coleções
            let built = DeduplicationEngine.buildSuggestions(from: enriched)
            if mergeResults {
                // Incremental: mescla sem descartar o que já foi revisado.
                var byID = Dictionary(uniqueKeysWithValues: suggestions.map { ($0.id, $0) })
                for suggestion in built { byID[suggestion.id] = suggestion }
                suggestions = byID.values.sorted { $0.impactScore > $1.impactScore }
                let knownTripIDs = Set(smartCollections.map(\.id))
                smartCollections += DeduplicationEngine.detectSmartAlbums(in: enriched)
                    .filter { !knownTripIDs.contains($0.id) }
                persist(suggestions: built, replaceAll: false)
            } else {
                suggestions = built
                smartCollections = DeduplicationEngine.detectSmartAlbums(in: enriched)
                persist(suggestions: built)
            }

            etaText = nil
            state = .ready
            // Mudanças que ocorreram DURANTE esta análise (sync do iCloud) entram agora.
            if iCloudAutoSyncEnabled { scheduleIncrementalSyncIfNeeded() }
        } catch is CancellationError {
            state = .cancelled
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    // MARK: - Relatório exportável (compartilhar/AirDrop)

    /// JSON com o panorama da curadoria: sugestões, decisões e álbuns.
    public func exportReportJSON() -> Data? {
        let payload: [String: Any] = [
            "app": "ICE PHOTOS",
            "geradoEm": ISO8601DateFormatter().string(from: Date()),
            "fotosAnalisadas": processedPhotoCount,
            "espacoLiberadoBytes": cleanedBytes,
            "sugestoes": suggestions.map { suggestion in
                [
                    "titulo": suggestion.title,
                    "tipo": suggestion.kind.rawValue,
                    "categoria": suggestion.category.rawValue,
                    "confianca": suggestion.confidence,
                    "economiaBytes": suggestion.estimatedSavingsBytes,
                    "manter": suggestion.keepAssetID ?? "",
                    "relacionados": suggestion.relatedAssetIDs,
                    "decisao": suggestion.decision.rawValue
                ] as [String: Any]
            },
            "albunsInteligentes": smartCollections.map { album in
                ["titulo": album.title, "regra": album.kind, "itens": album.assetIDs.count]
            }
        ]
        return try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
    }

    // MARK: - Decisões (swipe / botões)

    /// Aceitar: aplica a sugestão. Destrutivas movem fotos para "Apagados"
    /// (o sistema confirma; recuperáveis por 30 dias no app Fotos).
    public func accept(_ suggestion: SuggestionModel) async {
        guard let index = suggestions.firstIndex(where: { $0.id == suggestion.id }) else { return }
        lastDecision = (suggestions[index], index)
        suggestions[index].decision = .accepted
        persist(decision: .accepted, for: suggestion)

        do {
            switch suggestion.kind {
            case .burstMosaic:
                _ = try await createMosaic(from: suggestion)
                // Mosaico criado: apaga apenas o excedente além das 3 melhores.
                if !suggestion.suggestedDeletionAssetIDs.isEmpty {
                    try await photoService.deleteAssets(localIdentifiers: suggestion.suggestedDeletionAssetIDs)
                }
            case .tripHighlight:
                _ = try await photoService.createAlbum(title: suggestion.title,
                                                       localIdentifiers: suggestion.relatedAssetIDs)
            default:
                if !suggestion.suggestedDeletionAssetIDs.isEmpty {
                    try await photoService.deleteAssets(localIdentifiers: suggestion.suggestedDeletionAssetIDs)
                }
            }
            cleanedBytes += suggestion.estimatedSavingsBytes
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    /// Rejeitar: "manter ambas / ignorar" — a sugestão sai da fila.
    public func reject(_ suggestion: SuggestionModel) {
        guard let index = suggestions.firstIndex(where: { $0.id == suggestion.id }) else { return }
        lastDecision = (suggestions[index], index)
        suggestions[index].decision = .rejected
        persist(decision: .rejected, for: suggestion)
    }

    /// Desfazer restaura a decisão na UI. (Arquivos já movidos para
    /// "Apagados" continuam recuperáveis no app Fotos — comportamento do iOS.)
    public func undoLastDecision() {
        guard let last = lastDecision,
              let index = suggestions.firstIndex(where: { $0.id == last.suggestion.id }) else { return }
        suggestions[index].decision = .pending
        persist(decision: .pending, for: last.suggestion)
        lastDecision = nil
    }

    /// Cria o asset-mosaico a partir das 3 melhores fotos do cluster.
    public func createMosaic(from suggestion: SuggestionModel) async throws -> String? {
        // relatedAssetIDs vem ordenado por nitidez (melhor primeiro) no engine.
        let topIDs = Array(suggestion.relatedAssetIDs.prefix(3))
        var images: [UIImage] = []
        for id in topIDs {
            if let image = await photoService.fullImage(for: id, maxPixel: 1024) {
                images.append(image)
            }
        }
        return try await photoService.createMosaic(from: images)
    }

    // MARK: - Persistência (SwiftData)

    private func persist(tags: [SemanticTag], for assetID: String) {
        guard let modelContext, !tags.isEmpty else { return }
        for tag in tags.prefix(8) {
            modelContext.insert(PhotoTagRecord(assetID: assetID, tag: tag))
        }
        // Sem save() aqui: o chamador salva em lote (a cada 100 fotos)
        // para não gravar em disco a cada imagem de uma biblioteca de 10k.
    }

    private func persist(suggestions: [SuggestionModel], replaceAll: Bool = true) {
        guard let modelContext else { return }
        if replaceAll {
            // Substitui registros anteriores pelos novos IDs determinísticos.
            let existing = (try? modelContext.fetch(FetchDescriptor<SuggestionRecord>())) ?? []
            for record in existing { modelContext.delete(record) }
            for suggestion in suggestions {
                modelContext.insert(SuggestionRecord(suggestion))
            }
        } else {
            // Incremental (iCloud): atualiza os IDs que já existem, insere os novos.
            for suggestion in suggestions {
                let id = suggestion.id
                let descriptor = FetchDescriptor<SuggestionRecord>(predicate: #Predicate { $0.suggestionID == id })
                if let record = try? modelContext.fetch(descriptor).first {
                    record.update(from: suggestion)
                } else {
                    modelContext.insert(SuggestionRecord(suggestion))
                }
            }
        }
        try? modelContext.save()
    }

    private func persist(decision: ReviewDecision, for suggestion: SuggestionModel) {
        guard let modelContext else { return }
        let id = suggestion.id
        let descriptor = FetchDescriptor<SuggestionRecord>(predicate: #Predicate { $0.suggestionID == id })
        if let record = try? modelContext.fetch(descriptor).first {
            record.apply(decision: decision, context: modelContext)
        }
    }

    // MARK: - Background Processing

    public static let backgroundTaskIdentifier = "com.icephotos.metadata-refresh"

    /// Registra o handler. Chamar no `didFinishLaunching` (AppDelegate),
    /// antes de qualquer outro trabalho — exigência do BGTaskScheduler.
    public nonisolated static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            scheduleNextBackgroundRefresh() // rearma para a próxima janela

            // Trabalho leve e cancelável pela expiração do sistema.
            let work = Task { @MainActor in
                let viewModel = CurationEngineViewModel()
                viewModel.analyzeLibrary(maxPhotos: 400) // incremento incremental
                // Pequena espera cooperativa: o sistema pode conceder só segundos.
                try? await Task.sleep(for: .seconds(20))
                viewModel.cancelAnalysis()
            }
            refreshTask.expirationHandler = { work.cancel() }
            Task {
                await work.value
                refreshTask.setTaskCompleted(success: !work.isCancelled)
            }
        }
    }

    public nonisolated static func scheduleNextBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: backgroundTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
