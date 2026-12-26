//
//  CurationModels.swift
//  ICE PHOTOS
//
//  Modelos de domínio + persistência SwiftData.
//  Regra de privacidade: nada aqui sai do dispositivo. Sem telemetria, sem rede.
//

import Foundation
import SwiftData

// MARK: - Categorias e tipos de sugestão

/// Categorias navegáveis pelas abas e pelo gesto de dois dedos.
public enum CurationCategory: String, CaseIterable, Codable, Identifiable {
    case duplicates = "Duplicatas"
    case videos = "Vídeos"
    case bursts = "Sequências"
    case documents = "Documentos"
    case blurry = "Borradas"
    case trips = "Viagens"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .duplicates: return "doc.on.doc"
        case .videos: return "film.stack"
        case .bursts: return "square.stack.3d.up"
        case .documents: return "doc.text.magnifyingglass"
        case .blurry: return "cloud.fog"
        case .trips: return "map"
        }
    }
}

public enum SuggestionKind: String, Codable, CaseIterable {
    case exactDuplicate       // pHash idêntico (ou quase) + metadados iguais
    case nearDuplicate        // pHash próximo, mesma cena
    case documentDuplicate    // pHash próximo + OCR fortemente similar
    case burstBestShot        // manter a mais nítida do burst, remover as demais
    case burstMosaic          // criar mosaico com as 3 melhores do burst
    case blurryPhoto          // nitidez muito baixa, sem par melhor
    case videoDuplicate       // vídeos com frames/duração muito parecidos
    case tripHighlight        // agrupamento geográfico (não destrutivo)
}

public enum ReviewDecision: String, Codable {
    case pending
    case accepted
    case rejected
}

public enum TagSource: String, Codable {
    case visionClassification
    case ocrKeyword
    case zeroShotCLIP
    case entityResolution
    case barcode
    case user
}

public enum DisplayDensity: String, CaseIterable, Identifiable {
    case fast = "Rápido"
    case detailed = "Detalhado"
    public var id: String { rawValue }
}

// MARK: - Snapshots imutáveis vindos do PhotoKit / ML

/// Foto ou vídeo — usado p/ especializar clusters, álbuns e análise por frames.
public enum MediaKind: String, Codable, CaseIterable {
    case photo
    case video
}

public struct SemanticTag: Identifiable, Hashable, Codable {
    public var id: String { "\(label)|\(source.rawValue)" }
    public let label: String
    public var confidence: Double          // 0...1
    public let source: TagSource

    public init(label: String, confidence: Double, source: TagSource) {
        self.label = label
        self.confidence = confidence
        self.source = source
    }
}

/// Tudo que sabemos de um asset sem segurar a foto inteira em memória.
public struct PhotoMetadataSnapshot: Hashable, Codable {
    public let assetLocalIdentifier: String
    public var creationDate: Date?
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var fileSizeBytes: Int64
    public var latitude: Double?
    public var longitude: Double?
    public var burstIdentifier: String?
    public var isBurstMember: Bool
    public var mediaKind: MediaKind
    public var durationSeconds: Double   // vídeos (0 em fotos)
    public var ocrText: String
    /// Conteúdos decodificados de QR/barcodes encontrados DENTRO da foto.
    public var qrPayloads: [String]
    public var faceCount: Int            // rostos detectados (Vision)
    public var blurScore: Double            // variância do Laplaciano normalizada
    public var tags: [SemanticTag]

    public init(assetLocalIdentifier: String,
                creationDate: Date? = nil,
                pixelWidth: Int = 0,
                pixelHeight: Int = 0,
                fileSizeBytes: Int64 = 0,
                latitude: Double? = nil,
                longitude: Double? = nil,
                burstIdentifier: String? = nil,
                isBurstMember: Bool = false,
                mediaKind: MediaKind = .photo,
                durationSeconds: Double = 0,
                ocrText: String = "",
                qrPayloads: [String] = [],
                faceCount: Int = 0,
                blurScore: Double = 0,
                tags: [SemanticTag] = []) {
        self.assetLocalIdentifier = assetLocalIdentifier
        self.creationDate = creationDate
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.fileSizeBytes = fileSizeBytes
        self.latitude = latitude
        self.longitude = longitude
        self.burstIdentifier = burstIdentifier
        self.isBurstMember = isBurstMember
        self.mediaKind = mediaKind
        self.durationSeconds = durationSeconds
        self.ocrText = ocrText
        self.qrPayloads = qrPayloads
        self.faceCount = faceCount
        self.blurScore = blurScore
        self.tags = tags
    }

    public var aspectRatio: Double {
        pixelHeight > 0 ? Double(pixelWidth) / Double(pixelHeight) : 0
    }

    public var isVertical: Bool { pixelHeight > pixelWidth }

    public var is4K: Bool { pixelWidth >= 3840 || pixelHeight >= 2160 }

    public var isPanorama: Bool { aspectRatio >= 2.0 }

    /// Heurística de captura de tela: dimensões típicas de iPhones recentes.
    public var isLikelyScreenshot: Bool {
        guard mediaKind == .photo else { return false }
        let known: Set<String> = ["1290x2796", "1179x2556", "1170x2532", "1284x2778",
                                  "1125x2436", "828x1792", "750x1334", "1290x2796"]
        return known.contains("\(pixelWidth)x\(pixelHeight)")
    }

    public var dimensionsDescription: String {
        pixelWidth > 0 ? "\(pixelWidth) × \(pixelHeight)" : "—"
    }

    public var fileSizeDescription: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }

    public var coordinateDescription: String {
        guard let latitude, let longitude else { return "Sem GPS" }
        return String(format: "%.5f, %.5f", latitude, longitude)
    }

    /// Descrição automática para VoiceOver (critério de acessibilidade do produto).
    public var voiceOverDescription: String {
        var parts: [String] = []
        if !tags.isEmpty {
            parts.append("Foto: " + tags.map(\.label).joined(separator: ", "))
        }
        let trimmedOCR = ocrText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedOCR.isEmpty {
            let firstLine = trimmedOCR.split(separator: "\n").first.map(String.init) ?? trimmedOCR
            parts.append("Texto na foto: \(firstLine)")
        }
        if let creationDate {
            parts.append("Data: \(creationDate.formatted(date: .long, time: .omitted))")
        }
        if faceCount > 0 { parts.append(faceCount == 1 ? "Uma pessoa" : "\(faceCount) pessoas") }
        if !qrPayloads.isEmpty {
            let first = qrPayloads[0]
            parts.append("Código QR lido: " + (first.count > 80 ? String(first.prefix(80)) + "…" : first))
        }
        if blurScore < 0.08 { parts.append("Foto provavelmente borrada") }
        return parts.isEmpty ? "Foto sem descrição automática" : parts.joined(separator: ". ")
    }
}

// MARK: - Sugestão gerada pelo motor de curadoria

public struct SuggestionModel: Identifiable, Hashable {
    /// ID determinístico: reanálises da mesma biblioteca não duplicam registros.
    public var id: String
    public let kind: SuggestionKind
    public let category: CurationCategory
    public var title: String
    public var reason: String
    /// 0...1 — combinação de similaridade de hash, OCR e metadados.
    public var confidence: Double
    /// "Manter" — o asset preservado.
    public let keepAssetID: String?
    /// Assets sugeridos para remoção (vazio em sugestões não destrutivas, ex.: viagens).
    public var suggestedDeletionAssetIDs: [String]
    /// Todos os assets do cluster (inclui keep).
    public var relatedAssetIDs: [String]
    public var estimatedSavingsBytes: Int64
    public var metadataByAssetID: [String: PhotoMetadataSnapshot]
    public var decision: ReviewDecision = .pending
    public var createdAt: Date = .now

    public init(kind: SuggestionKind,
                category: CurationCategory,
                title: String,
                reason: String,
                confidence: Double,
                keepAssetID: String?,
                suggestedDeletionAssetIDs: [String],
                relatedAssetIDs: [String],
                estimatedSavingsBytes: Int64,
                metadataByAssetID: [String: PhotoMetadataSnapshot]) {
        self.kind = kind
        self.category = category
        self.title = title
        self.reason = reason
        self.confidence = min(max(confidence, 0), 1)
        self.keepAssetID = keepAssetID
        self.suggestedDeletionAssetIDs = suggestedDeletionAssetIDs
        self.relatedAssetIDs = relatedAssetIDs
        self.estimatedSavingsBytes = estimatedSavingsBytes
        self.metadataByAssetID = metadataByAssetID
        let sortedIDs = relatedAssetIDs.sorted().joined(separator: "+")
        self.id = "\(kind.rawValue)|\(sortedIDs)"
    }

    public var confidencePercent: Int { Int((confidence * 100).rounded()) }

    public var isDestructive: Bool { !suggestedDeletionAssetIDs.isEmpty }

    public var primarySnapshot: PhotoMetadataSnapshot? {
        if let keepAssetID, let snap = metadataByAssetID[keepAssetID] { return snap }
        return relatedAssetIDs.compactMap { metadataByAssetID[$0] }.first
    }

    /// Ordenação por impacto: maior economia × confiança primeiro ("Top 50 de maior impacto").
    public var impactScore: Double {
        Double(estimatedSavingsBytes) * confidence
    }
}

// MARK: - Coleções inteligentes (Viagens / eventos)

public struct SmartCollection: Identifiable, Hashable {
    public var id: String { title }
    public let title: String
    /// Regra que gerou o álbum ("trip", "longVideos", "documents"…).
    public let kind: String
    public let systemImage: String
    public let assetIDs: [String]
    public let startDate: Date?
    public let endDate: Date?
    public let centerLatitude: Double?
    public let centerLongitude: Double?

    public init(title: String,
                kind: String = "custom",
                systemImage: String = "square.stack.3d.up",
                assetIDs: [String],
                startDate: Date? = nil,
                endDate: Date? = nil,
                centerLatitude: Double? = nil,
                centerLongitude: Double? = nil) {
        self.title = title
        self.kind = kind
        self.systemImage = systemImage
        self.assetIDs = assetIDs
        self.startDate = startDate
        self.endDate = endDate
        self.centerLatitude = centerLatitude
        self.centerLongitude = centerLongitude
    }
}

// MARK: - Persistência SwiftData
//
// Arrays de strings são persistidos como JSON (Data) para manter o schema
// simples e estável entre versões. Nada é reprocessado se já existir registro.

@Model
public final class SuggestionRecord {
    @Attribute(.unique) public var suggestionID: String
    public var kindRaw: String
    public var categoryRaw: String
    public var title: String
    public var reason: String
    public var confidence: Double
    public var keepAssetID: String?
    public var suggestedDeletionIDsData: Data
    public var relatedIDsData: Data
    public var estimatedSavingsBytes: Int64
    public var decisionRaw: String
    public var createdAt: Date

    public init(_ suggestion: SuggestionModel) {
        self.suggestionID = suggestion.id
        self.kindRaw = suggestion.kind.rawValue
        self.categoryRaw = suggestion.category.rawValue
        self.title = suggestion.title
        self.reason = suggestion.reason
        self.confidence = suggestion.confidence
        self.keepAssetID = suggestion.keepAssetID
        self.estimatedSavingsBytes = suggestion.estimatedSavingsBytes
        self.decisionRaw = suggestion.decision.rawValue
        self.createdAt = suggestion.createdAt
        self.suggestedDeletionIDsData = (try? JSONEncoder().encode(suggestion.suggestedDeletionAssetIDs)) ?? Data()
        self.relatedIDsData = (try? JSONEncoder().encode(suggestion.relatedAssetIDs)) ?? Data()
    }

    /// Atualiza os campos a partir de uma sugestão recalculada (sync incremental).
    public func update(from suggestion: SuggestionModel) {
        self.kindRaw = suggestion.kind.rawValue
        self.categoryRaw = suggestion.category.rawValue
        self.title = suggestion.title
        self.reason = suggestion.reason
        self.confidence = suggestion.confidence
        self.estimatedSavingsBytes = suggestion.estimatedSavingsBytes
        self.decisionRaw = suggestion.decision.rawValue
        self.suggestedDeletionIDsData = (try? JSONEncoder().encode(suggestion.suggestedDeletionAssetIDs)) ?? Data()
        self.relatedIDsData = (try? JSONEncoder().encode(suggestion.relatedAssetIDs)) ?? Data()
    }

    public func apply(decision: ReviewDecision, context: ModelContext) {
        self.decisionRaw = decision.rawValue
        try? context.save()
    }

    public var suggestedDeletionAssetIDs: [String] {
        (try? JSONDecoder().decode([String].self, from: suggestedDeletionIDsData)) ?? []
    }

    public var relatedAssetIDs: [String] {
        (try? JSONDecoder().decode([String].self, from: relatedIDsData)) ?? []
    }
}

@Model
public final class PhotoTagRecord {
    @Attribute(.unique) public var uniqueKey: String
    public var assetID: String
    public var label: String
    public var confidence: Double
    public var sourceRaw: String
    public var createdAt: Date

    public init(assetID: String, tag: SemanticTag) {
        self.uniqueKey = "\(assetID)|\(tag.label)|\(tag.source.rawValue)"
        self.assetID = assetID
        self.label = tag.label
        self.confidence = tag.confidence
        self.sourceRaw = tag.source.rawValue
        self.createdAt = .now
    }
}
