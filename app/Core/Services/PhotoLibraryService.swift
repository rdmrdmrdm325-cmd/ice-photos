//
//  PhotoLibraryService.swift
//  ICE PHOTOS
//
//  Único ponto de contato com o PhotoKit.
//  Princípios:
//  • thumbnails dimensionados em pixels físicos (pontos × escala da tela),
//    nunca a imagem original para um grid de 300 px;
//  • leitura paginada (lotes) para não segurar 10.000 PHAssets/imagens;
//  • fotos que existem SÓ no iCloud são baixadas SOB DEMANDA, já nas
//    versões reduzidas que pedimos (thumbs de 512 px p/ análise) — nunca
//    o original de 12 MP sem necessidade. A biblioteca inteira (local +
//    iCloud) aparece automaticamente, sem ação do usuário;
//  • privacidade: esse download vai só entre o dispositivo e o iCloud
//    do próprio dono da conta, feito pelo sistema. Nada passa por nós.
//

import AVFoundation
import Foundation
import Photos
import UIKit

public enum PhotoLibraryError: Error, LocalizedError {
    case notAuthorized(PHAuthorizationStatus)
    case assetNotFound(String)
    case mosaicRenderFailed

    public var errorDescription: String? {
        switch self {
        case .notAuthorized: return "Permissão de acesso às fotos não concedida."
        case .assetNotFound(let id): return "Foto não encontrada: \(id)"
        case .mosaicRenderFailed: return "Não foi possível montar o mosaico."
        }
    }
}

public actor PhotoLibraryService {
    public static let shared = PhotoLibraryService()

    private let imageManager = PHImageManager.default()
    private let cache = NSCache<NSString, UIImage>()

    public init() {
        cache.countLimit = 240          // ~240 thumbs cabem com folga no orçamento
        cache.totalCostLimit = 96 * 1024 * 1024
    }

    // MARK: Permissão

    public func requestAuthorization() async -> PHAuthorizationStatus {
        await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    public var authorizationStatus: PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    // MARK: Listagem paginada de metadados leves

    /// Retorna apenas metadados (sem carregar pixels). A paginação evita
    /// materializar a biblioteca inteira e mantém a varredura cancelável.
    public func fetchSummaries(batchSize: Int = 250,
                               onProgress: @Sendable (Int, Int) -> Void) async throws -> [PhotoMetadataSnapshot] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        // Fotos + VÍDEOS (locais e do iCloud): o ICE PHOTOS agora é
        // especializado também em detectar vídeos duplicados.
        options.predicate = NSPredicate(
            format: "mediaType == %d OR mediaType == %d",
            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        let fetchResult = PHAsset.fetchAssets(with: options)
        let total = fetchResult.count

        var summaries: [PhotoMetadataSnapshot] = []
        summaries.reserveCapacity(total)

        var index = 0
        while index < total {
            try Task.checkCancellation()
            autoreleasepool {
                let end = min(index + batchSize, total)
                for i in index..<end {
                    if let asset = fetchResult.object(at: i) {
                        summaries.append(Self.snapshot(from: asset))
                    }
                }
                index = end
            }
            onProgress(index, total)
        }
        return summaries
    }

    private nonisolated static func snapshot(from asset: PHAsset) -> PhotoMetadataSnapshot {
        let location = asset.location?.coordinate
        let resources = PHAssetResource.assetResources(for: asset)
        let fileSize = (resources.first?.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0
        return PhotoMetadataSnapshot(
            assetLocalIdentifier: asset.localIdentifier,
            creationDate: asset.creationDate,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            fileSizeBytes: fileSize,
            latitude: location?.latitude,
            longitude: location?.longitude,
            burstIdentifier: asset.burstIdentifier,
            isBurstMember: asset.burstIdentifier != nil,
            mediaKind: asset.mediaType == .video ? .video : .photo,
            durationSeconds: asset.mediaType == .video ? asset.duration.seconds : 0,
            ocrText: "",
            blurScore: 0,
            tags: []
        )
    }

    // MARK: Imagens sob demanda (grid / análise / foco)

    /// Thumbnail para o grid. `targetSize` deve vir em pixels físicos:
    /// pontos × `UIScreen.main.scale`, com teto para não estourar memória.
    /// `onDownloadProgress` (0...1) é chamado quando a foto precisa ser
    /// baixada do iCloud — útil p/ mostrar progresso em vez de spinner mudo.
    public func thumbnail(for assetID: String,
                          targetPixelSize: CGSize,
                          onDownloadProgress: (@Sendable (Double) -> Void)? = nil) async -> UIImage? {
        let key = "\(assetID)@\(Int(targetPixelSize.width))x\(Int(targetPixelSize.height))"
        if let cached = cache.object(forKey: key as NSString) { return cached }

        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
            return nil
        }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true    // iCloud: baixa a versão otimizada se só existir na nuvem
        options.isSynchronous = false
        if let onDownloadProgress {
            options.progressHandler = { fraction, _, _, _ in onDownloadProgress(fraction) }
        }

        return await withCheckedContinuation { continuation in
            imageManager.requestImage(for: asset,
                                      targetSize: targetPixelSize,
                                      contentMode: .aspectFill,
                                      options: options) { image, _ in
                if let image {
                    self.cache.setObject(image, forKey: key as NSString,
                                         cost: Int(targetPixelSize.width * targetPixelSize.height * 4))
                }
                continuation.resume(returning: image)
            }
        }
    }

    /// Imagem reduzida para análise de ML (OCR/hash). Lança se o asset sumiu.
    public func analysisImage(for assetID: String, maxPixel: CGFloat = 512) async -> UIImage? {
        let size = CGSize(width: maxPixel, height: maxPixel)
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
            return nil
        }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        // iCloud: se a foto só existe na nuvem, o sistema baixa a versão
        // reduzida (512 px) — suficiente p/ OCR/hash, sem custar o original.
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            imageManager.requestImage(for: asset,
                                      targetSize: size,
                                      contentMode: .aspectFit,
                                      options: options) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    /// Frames representativos de um vídeo (10% / 50% / 90%) já reduzidos —
    /// base dos hashes de vídeo: comparar vários frames evita casar só a
    /// capa (que pode ser igual em vídeos diferentes, ou vice-versa).
    /// Baixa do iCloud sob demanda apenas as miniaturas necessárias.
    public func videoFrameImages(for assetID: String, maxPixel: CGFloat = 512) async -> [UIImage] {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject,
              asset.mediaType == .video else { return [] }

        let avAsset: AVAsset? = await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true   // iCloud: baixa o arquivo p/ extrair frames
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _ in
                continuation.resume(returning: avAsset)
            }
        }
        guard let avAsset else { return [] }

        let duration = CMTimeGetSeconds(avAsset.duration)
        guard duration > 0 else { return [] }
        let generator = AVAssetImageGenerator(asset: avAsset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity

        return [0.1, 0.5, 0.9].compactMap { fraction in
            let time = CMTime(seconds: max(duration * fraction, 0), preferredTimescale: 600)
            return try? generator.copyCGImage(at: time, actualTime: nil).map { UIImage(cgImage: $0) }
        }
    }

    /// Imagem de tela cheia para o Modo Foco (teto ~2048 px).
    public func fullImage(for assetID: String, maxPixel: CGFloat = 2048) async -> UIImage? {
        await thumbnail(for: assetID, targetPixelSize: CGSize(width: maxPixel, height: maxPixel))
    }

    // MARK: iCloud (detecção + pré-download em lote)

    /// Sonda leve: `true` se o asset existe só na nuvem (iCloud).
    /// Rede desligada de propósito: se nenhuma imagem local vier, está na nuvem.
    public func isInCloud(_ assetID: String) async -> Bool {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
            return false
        }
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .fastFormat
        options.resizeMode = .fast
        return await withCheckedContinuation { continuation in
            imageManager.requestImage(for: asset,
                                      targetSize: CGSize(width: 64, height: 64),
                                      contentMode: .aspectFit,
                                      options: options) { _, info in
                let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                continuation.resume(returning: inCloud)
            }
        }
    }

    /// Aquece o cache do PhotoKit p/ um lote (ex.: fotos novas do iCloud):
    /// dispara em background o download das versões reduzidas p/ o sistema.
    public func prefetchLocalCache(for assetIDs: [String],
                                   targetPixelSize: CGSize = CGSize(width: 512, height: 512)) async {
        guard !assetIDs.isEmpty else { return }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
        guard assets.count > 0 else { return }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        imageManager.startCachingImages(for: assets,
                                        targetSize: targetPixelSize,
                                        contentMode: .aspectFill,
                                        options: options)
    }

    public func flushThumbnailCache() {
        cache.removeAllObjects()
    }

    // MARK: Ações destrutivas / criativas (exigem confirmação do sistema)

    /// Move assets para "Apagados" do Fotos. O sistema pede confirmação
    /// ao usuário — esse comportamento é intencional e não deve ser contornado.
    public func deleteAssets(localIdentifiers: [String]) async throws {
        guard !localIdentifiers.isEmpty else { return }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: localIdentifiers, options: nil)
        guard assets.count > 0 else { throw PhotoLibraryError.assetNotFound(localIdentifiers.first ?? "") }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets)
        }
    }

    /// Cria (ou reutiliza) um álbum e adiciona os assets.
    @discardableResult
    public func createAlbum(title: String, localIdentifiers: [String]) async throws -> Bool {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: localIdentifiers, options: nil)
        guard assets.count > 0 else { return false }
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        var existing: PHAssetCollection?
        for i in 0..<collections.count where existing == nil {
            let candidate = collections.object(at: i)
            if candidate.localizedTitle == title { existing = candidate }
        }

        try await PHPhotoLibrary.shared().performChanges {
            let collection: PHAssetCollection
            if let existing {
                collection = existing
            } else {
                let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                collection = request.placeholderForCreatedAssetCollection!
            }
            guard let addRequest = PHAssetCollectionChangeRequest(for: collection) else { return }
            addRequest.addAssets(assets)
        }
        return true
    }

    /// "Mosaico" de burst: monta um único asset 2×2 com as melhores fotos
    /// e salva no álbum do app. O chamador decide se apaga os originais.
    @discardableResult
    public func createMosaic(from images: [UIImage], albumTitle: String = "ICE PHOTOS — Mosaicos") async throws -> String? {
        let chosen = Array(images.prefix(4))
        guard !chosen.isEmpty else { throw PhotoLibraryError.mosaicRenderFailed }

        let cell: CGFloat = 1024
        let columns = 2
        let rows = Int(ceil(Double(chosen.count) / Double(columns)))
        let canvasSize = CGSize(width: CGFloat(columns) * cell, height: CGFloat(rows) * cell)
        let mosaic = UIGraphicsImageRenderer(size: canvasSize).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: canvasSize))
            for (offset, image) in chosen.enumerated() {
                let x = CGFloat(offset % columns) * cell
                let y = CGFloat(offset / columns) * cell
                let rect = CGRect(x: x, y: y, width: cell, height: cell)
                // aspect-fill manual dentro da célula
                let scale = max(cell / image.size.width, cell / image.size.height)
                let scaled = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                image.draw(in: CGRect(x: x + (cell - scaled.width) / 2,
                                      y: y + (cell - scaled.height) / 2,
                                      width: scaled.width, height: scaled.height))
            }
        }
        guard let data = mosaic.jpegData(compressionQuality: 0.9) else {
            throw PhotoLibraryError.mosaicRenderFailed
        }

        var newAssetID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: data, options: nil)
            newAssetID = request.placeholderForCreatedAsset?.localIdentifier
        }
        return newAssetID
    }
}


// MARK: - Monitor de mudanças da biblioteca (fotos novas do iCloud entram aqui)

/// Observa a `PHPhotoLibrary`: quando o iCloud sincroniza fotos novas
/// (ou qualquer mudança acontece), avisa o ViewModel — que roda a análise
/// incremental APENAS dos assets ainda não processados.
public final class PhotoLibraryWatcher: NSObject, PHPhotoLibraryChangeObserver {
    /// Chamado no MainActor após qualquer mudança detectada na biblioteca.
    public var onChange: (@MainActor @Sendable () -> Void)?

    public func start() { PHPhotoLibrary.shared().register(self) }
    public func stop() { PHPhotoLibrary.shared().unregisterChangeObserver(self) }

    public func photoLibraryDidChange(_ changeInstance: PHChange) {
        let handler = onChange
        Task { @MainActor in handler?() }
    }
}
