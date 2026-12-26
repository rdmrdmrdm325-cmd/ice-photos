//
//  MLInferenceService.swift
//  ICE PHOTOS
//
//  Orquestra Vision (OCR + classificação) e Core ML (CLIP zero-shot opcional)
//  100% on-device. Nenhuma imagem sai do aparelho.
//
//  Decisões de performance:
//  • Sempre trabalhamos sobre uma cópia reduzida (≤ 512 px). Nunca rodamos
//    OCR/hash sobre a foto de 12 MP — isso mantém o pico de memória < 400 MB.
//  • O ator serializa a inferência: o Neural Engine processa uma foto por vez,
//    evitando contenção e picos de RAM em lotes de 10.000 fotos.
//

import CoreImage
import CoreML
import Foundation
import UIKit
import Vision

// MARK: - Resultado bruto da análise de UM asset

/// Um código detectado dentro da foto (QR, AZTEC, PDF417, EAN, Code128…).
public struct BarcodeDetection: Sendable, Hashable {
    public let symbology: String
    public let payload: String
    public let confidence: Double
}

public struct MLAnalysisResult: Sendable {
    public let assetLocalIdentifier: String
    public let perceptualHash: UInt64?     // pHash 64 bits (DCT 8×8)
    public let differenceHash: UInt64?     // dHash 64 bits (fallback/checagem rápida)
    public var ocrText: String
    public var barcodes: [BarcodeDetection]
    public var faceCount: Int
    public var ocrTokens: Set<String>       // normalizados, para comparações
    public var tags: [SemanticTag]
    public var blurScore: Double           // maior = mais nítida

    public init(assetLocalIdentifier: String,
                perceptualHash: UInt64? = nil,
                differenceHash: UInt64? = nil,
                ocrText: String = "",
                barcodes: [BarcodeDetection] = [],
                faceCount: Int = 0,
                ocrTokens: Set<String> = [],
                tags: [SemanticTag] = [],
                blurScore: Double = 0) {
        self.assetLocalIdentifier = assetLocalIdentifier
        self.perceptualHash = perceptualHash
        self.differenceHash = differenceHash
        self.ocrText = ocrText
        self.barcodes = barcodes
        self.faceCount = faceCount
        self.ocrTokens = ocrTokens
        self.tags = tags
        self.blurScore = blurScore
    }
}

// MARK: - Protocolo de classificação zero-shot (CLIP quantizado)

/// Abstração para plugar um modelo CLIP-quantizado (.mlmodelc) sem acoplar
/// o restante do app às entradas/saídas específicas do modelo.
/// Se o modelo não existir no bundle, o serviço usa o Vision como fallback
/// e registra tags com `source = .visionClassification`.
public protocol ZeroShotClassifier: Sendable {
    func classify(image: CGImage, candidates: [String]) throws -> [SemanticTag]
}

/// Implementação padrão: procura `CLIPQuantized.mlmodelc` no bundle.
/// O modelo deve aceitar uma imagem 224×224 e TEXT features pré-computadas
/// embutidas em `candidateEmbeddings.json` (label → [Float]) no bundle.
/// (Manter os embeddings de texto no app evita re-tokenizar a cada foto.)
public struct CoreMLCLIPClassifier: ZeroShotClassifier {
    public init() {}

    public func classify(image: CGImage, candidates: [String]) throws -> [SemanticTag] {
        guard let modelURL = Bundle.main.url(forResource: "CLIPQuantized", withExtension: "mlmodelc") else {
            throw ClipUnavailable.missingModel
        }
        let model = try MLModel(contentsOf: modelURL)
        // Normaliza para a entrada de imagem esperada pelo modelo exportado.
        // Ajuste o nome da feature se o seu export usar outro identificador.
        let inputName = model.modelDescription.inputDescriptionsByName.keys.first ?? "image"
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            inputName: MLFeatureValue(cgImage: image, constraint: model.modelDescription.inputDescriptionsByName[inputName]?.imageConstraint)
        ])
        let output = try model.prediction(from: provider)

        // Saída esperada: vetor de embeddings de imagem (MLMultiArray).
        // Se o seu modelo retornar logits por classe, adapte este bloco.
        guard let array = output.featureValue(for: "image_embedding")?.multiArrayValue else {
            throw ClipUnavailable.unexpectedOutput
        }
        let imageVector: [Float] = (0..<array.count).map { array[$0].floatValue }
        let imageNorm = sqrt(imageVector.reduce(0) { $0 + $1 * $1 })
        guard imageNorm > 0 else { return [] }

        guard let embeddingURL = Bundle.main.url(forResource: "candidateEmbeddings", withExtension: "json"),
              let data = try? Data(contentsOf: embeddingURL),
              let table = try? JSONDecoder().decode([String: [Float]].self, from: data) else {
            throw ClipUnavailable.missingEmbeddings
        }

        var scored: [(label: String, score: Double)] = []
        for label in candidates {
            guard let candidate = table[label], candidate.count == imageVector.count else { continue }
            let norm = sqrt(candidate.reduce(0) { $0 + $1 * $1 })
            guard norm > 0 else { continue }
            let cosine = zip(imageVector, candidate).reduce(0) { $0 + $1 * $2 } / (imageNorm * norm)
            scored.append((label, Double(cosine)))
        }
        // Converte cosseno [-1,1] em "confiança" grosseira apenas para ordenação/UI.
        return scored
            .sorted { $0.score > $1.score }
            .prefix(5)
            .filter { $0.score > 0.15 }
            .map { SemanticTag(label: $0.label, confidence: ($0.score + 1) / 2, source: .zeroShotCLIP) }
    }
}

public enum ClipUnavailable: Error {
    case missingModel
    case missingEmbeddings
    case unexpectedOutput
}

// MARK: - Serviço de inferência

public actor MLInferenceService {
    public static let shared = MLInferenceService()

    /// Candidatos livres para zero-shot (PT-BR: é o vocabulário exibido na UI).
    public static let zeroShotCandidates: [String] = [
        "recibo", "documento", "paisagem", "praia", "comida", "selfie",
        "animal de estimação", "arquitetura", "celebração", "viagem",
        "captura de tela", "foto borrada", "pôr do sol", "carro", "planta"
    ]

    private let clipClassifier: ZeroShotClassifier?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    public init(clipClassifier: ZeroShotClassifier? = CoreMLCLIPClassifier()) {
        self.clipClassifier = clipClassifier
    }

    // MARK: API principal

    /// Analisa uma imagem já reduzida. Ordem: hashes → nitidez → OCR → tags.
    /// Cada etapa é independente: falha em uma não derruba as demais.
    public func analyze(image: CGImage,
                        orientation: CGImagePropertyOrientation = .up,
                        assetLocalIdentifier: String) -> MLAnalysisResult {
        var result = MLAnalysisResult(assetLocalIdentifier: assetLocalIdentifier)
        result.perceptualHash = perceptualHash(of: image)
        result.differenceHash = differenceHash(of: image)
        result.blurScore = blurScore(of: image)
        result.ocrText = recognizeText(in: image, orientation: orientation)
        result.ocrTokens = Self.tokenize(result.ocrText)
        result.tags = classify(image: image, orientation: orientation, ocrText: result.ocrText)

        // Rostos/pessoas (Vision face rectangles) — alimenta álbuns por pessoa.
        result.faceCount = detectFaceCount(in: image, orientation: orientation)
        if result.faceCount > 0 && !result.tags.contains(where: { $0.label == "pessoas" }) {
            result.tags.append(SemanticTag(label: "pessoas", confidence: 0.9, source: .visionClassification))
        }

        // QR / códigos de barras DENTRO da foto (Vision, on-device).
        result.barcodes = detectBarcodes(in: image, orientation: orientation)
        if !result.barcodes.isEmpty {
            let bestConfidence = result.barcodes.map(\.confidence).max() ?? 0.5
            let isQR = result.barcodes.contains { $0.symbology.lowercased().contains("qr") }
            result.tags.append(SemanticTag(label: isQR ? "Código QR" : "Código de barras",
                                           confidence: bestConfidence,
                                           source: .barcode))
            // O conteúdo do código entra nos tokens: duas fotos do MESMO QR
            // (ex.: mesmo comprovante) passam a casar como documento duplicado.
            for code in result.barcodes {
                result.ocrTokens.formUnion(Self.tokenize(code.payload))
            }
        }
        return result
    }

    // MARK: pHash (DCT 8×8 sobre grayscale 32×32)

    public func perceptualHash(of image: CGImage) -> UInt64? {
        guard let gray = grayscalePixels(of: image, size: 32) else { return nil }
        // DCT-II apenas nas 8×8 frequências mais baixas (suficiente e rápido).
        var coeffs = [Double](repeating: 0, count: 64)
        for u in 0..<8 {
            for v in 0..<8 {
                var sum = 0.0
                for y in 0..<32 {
                    for x in 0..<32 {
                        let f = gray[y * 32 + x]
                        sum += f * cos((2 * Double(x) + 1) * Double(u) * .pi / 64)
                            * cos((2 * Double(y) + 1) * Double(v) * .pi / 64)
                    }
                }
                coeffs[v * 8 + u] = sum
            }
        }
        // Mediana dos 63 coeficientes AC (ignora o DC na comparação).
        let ac = Array(coeffs.dropFirst()).sorted()
        let median = (ac[31] + ac[32]) / 2
        var hash: UInt64 = 0
        for i in 0..<64 where coeffs[i] > median {
            hash |= (1 << (63 - i))
        }
        return hash
    }

    /// dHash: compara pixels adjacentes num 9×8 reduzido. Rápido e bom p/ bursts.
    public func differenceHash(of image: CGImage) -> UInt64? {
        guard let pixels = grayscalePixels(of: image, width: 9, height: 8) else { return nil }
        var hash: UInt64 = 0
        for row in 0..<8 {
            for col in 0..<8 {
                let left = pixels[row * 9 + col]
                let right = pixels[row * 9 + col + 1]
                if left > right { hash |= (1 << (63 - (row * 8 + col))) }
            }
        }
        return hash
    }

    public static func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int {
        var value = a ^ b
        var count = 0
        while value > 0 {
            count += Int(value & 1)
            value >>= 1
        }
        return count
    }

    // MARK: Nitidez (variância do Laplaciano sobre grayscale 256 px, normalizada)

    public func blurScore(of image: CGImage) -> Double {
        guard let pixels = grayscalePixels(of: image, size: 256) else { return 0 }
        let n = 256
        var sum = 0.0
        var sumSq = 0.0
        var count = 0
        for y in 1..<(n - 1) {
            for x in 1..<(n - 1) {
                let lap = 4 * Double(pixels[y * n + x])
                    - Double(pixels[(y - 1) * n + x] + pixels[(y + 1) * n + x]
                             + pixels[y * n + x - 1] + pixels[y * n + x + 1])
                sum += lap
                sumSq += lap * lap
                count += 1
            }
        }
        guard count > 0 else { return 0 }
        let mean = sum / Double(count)
        let variance = sumSq / Double(count) - mean * mean
        // Escala empírica: < ~15 costuma ser borrada em fotos_de_iphone reduzidas.
        return min(variance / 400.0, 1.0)
    }

    // MARK: OCR (Vision)

    public func recognizeText(in image: CGImage, orientation: CGImagePropertyOrientation) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["pt-BR", "en-US"]
        request.usesLanguageCorrection = true
        request.minimumTextHeight = 0.02

        var recognized: [String] = []
        let handler = VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:])
        do {
            try handler.perform([request])
            recognized = (request.results ?? []).compactMap { observation in
                observation.topCandidates(1).first?.string
            }
        } catch {
            // OCR é best-effort: fotos sem texto são a maioria.
            return ""
        }
        return recognized.joined(separator: "\n")
    }

    // MARK: Rostos (Vision)

    public func detectFaceCount(in image: CGImage, orientation: CGImagePropertyOrientation) -> Int {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:])
        do { try handler.perform([request]) } catch { return 0 }
        return request.results?.count ?? 0
    }

    // MARK: QR / códigos de barras (Vision)

    /// Detecta e decodifica QR e outros códigos na imagem — 100% on-device.
    /// Sem códigos na foto, retorna lista vazia (custo baixo: mesmo handler do OCR).
    public func detectBarcodes(in image: CGImage, orientation: CGImagePropertyOrientation) -> [BarcodeDetection] {
        let request = VNDetectBarcodesRequest()   // todos os formatos suportados, incl. QR
        let handler = VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        return (request.results ?? []).compactMap { observation in
            guard let payload = observation.payloadStringValue, !payload.isEmpty else { return nil }
            return BarcodeDetection(symbology: observation.symbology.rawValue,
                                    payload: payload,
                                    confidence: Double(observation.confidence))
        }
    }

    /// Normaliza texto para comparação: minúsculas, sem acentos, tokens ≥ 3 letras.
    public static func tokenize(_ text: String) -> Set<String> {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pt_BR"))
        let scalars = CharacterSet.alphanumerics
        return Set(folded.split(whereSeparator: { !$0.unicodeScalars.allSatisfy { scalars.contains($0) } })
            .map(String.init).filter { $0.count >= 3 })
    }

    /// Similaridade Jaccard entre conjuntos de tokens OCR.
    public static func tokenSimilarity(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let intersection = a.intersection(b).count
        let union = a.union(b).count
        return union == 0 ? 0 : Double(intersection) / Double(union)
    }

    // MARK: Classificação (CLIP zero-shot → fallback Vision)

    private func classify(image: CGImage, orientation: CGImagePropertyOrientation, ocrText: String) -> [SemanticTag] {
        if let clipClassifier {
            if let tags = try? clipClassifier.classify(image: image, candidates: Self.zeroShotCandidates), !tags.isEmpty {
                return tags + keywordTags(from: ocrText)
            }
        }
        return visionTags(image: image, orientation: orientation) + keywordTags(from: ocrText)
    }

    private func visionTags(image: CGImage, orientation: CGImagePropertyOrientation) -> [SemanticTag] {
        let request = VNClassifyImageRequest()
        var results: [VNClassificationObservation] = []
        let handler = VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:])
        try? handler.perform([request])
        results = request.results ?? []
        return results
            .filter { $0.confidence > 0.05 }
            .prefix(5)
            .map { SemanticTag(label: Self.portugueseLabel(for: $0.identifier), confidence: Double($0.confidence), source: .visionClassification) }
    }

    /// Heurísticas textuais baratas que complementam qualquer classificador.
    private func keywordTags(from ocrText: String) -> [SemanticTag] {
        let upper = ocrText.uppercased()
        var tags: [SemanticTag] = []
        if upper.contains("TOTAL") || upper.contains("R$") || upper.contains("CNPJ") || upper.contains("NOTA FISCAL") {
            tags.append(SemanticTag(label: "recibo", confidence: 0.9, source: .ocrKeyword))
        }
        if upper.contains("PASSAGEM") || upper.contains("EMBARQUE") || upper.contains("BOARDING") {
            tags.append(SemanticTag(label: "documento de viagem", confidence: 0.85, source: .ocrKeyword))
        }
        return tags
    }

    /// Mapa mínimo EN→PT para os identificadores do VNClassifyImageRequest.
    private static func portugueseLabel(for identifier: String) -> String {
        let first = identifier.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? identifier
        let map: [String: String] = [
            "receipt": "recibo", "document": "documento", "food": "comida",
            "beach": "praia", "landscape": "paisagem", "dog": "cachorro",
            "cat": "gato", "car": "carro", "building": "arquitetura",
            "sunset": "pôr do sol", "flower": "flor", "people": "pessoas"
        ]
        return map[first.lowercased()] ?? first
    }

    // MARK: Utilitários de imagem

    private func grayscalePixels(of image: CGImage, size: Int) -> [UInt8]? {
        grayscalePixels(of: image, width: size, height: size)
    }

    private func grayscalePixels(of image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let context = CGContext(data: &pixels,
                                      width: width, height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: width,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }
}

// MARK: - Orientação

public extension UIImage {
    var cgImagePropertyOrientation: CGImagePropertyOrientation {
        switch imageOrientation {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}
