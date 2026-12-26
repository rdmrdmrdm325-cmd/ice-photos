//
//  ReviewGridView.swift
//  ICE PHOTOS
//
//  Tela principal de revisão ("The Core"):
//  • compacto (iPhone): grid 2 colunas + barra inferior fixa de ações (safe area)
//    e bottom sheet de metadados (detents) preservando o contexto;
//  • regular (iPad/Pro Max): NavigationSplitView — sugestões à esquerda,
//    prévia detalhada à direita; hover revela prévia ampliada nos cards;
//  • gestos: swipe nos cards (grid), pinch p/ colunas (grid), dois dedos
//    p/ trocar de categoria, long-press p/ menu de contexto;
//  • Modo Foco: foto em tela cheia, UI cinemática que some ao tocar.
//

import SwiftUI
import UIKit

public struct ReviewGridView: View {
    @ObservedObject public var viewModel: CurationEngineViewModel
    @ObservedObject public var photoServiceBridge: ThumbnailBridge

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var columnCount: Int = 2
    @State private var density: DisplayDensity = .fast
    @State private var selectedSuggestionID: String?
    @State private var focusedSuggestion: SuggestionModel?
    @State private var metadataSuggestion: SuggestionModel?
    @State private var showUndoToast: Bool = false

    public init(viewModel: CurationEngineViewModel, photoServiceBridge: ThumbnailBridge? = nil) {
        self.viewModel = viewModel
        self.photoServiceBridge = photoServiceBridge ?? ThumbnailBridge.shared
    }

    private var isRegularWidth: Bool { horizontalSizeClass == .regular }
    private var current: SuggestionModel? {
        viewModel.reviewQueue.first { $0.id == selectedSuggestionID } ?? viewModel.reviewQueue.first
    }

    public var body: some View {
        Group {
            if isRegularWidth {
                splitLayout
            } else {
                compactLayout
            }
        }
        .twoFingerCategorySwipe { direction in
            advanceCategory(direction == .left ? 1 : -1)
        }
        .sheet(item: sheetBinding) { suggestion in
            MetadataSheetView(
                suggestion: suggestion,
                onSave: { _ in
                    // Edição manual é persistida como tag do usuário via
                    // PhotoTagRecord em análises futuras; aqui apenas fechamos.
                },
                onCreateMosaic: suggestion.kind == .burstMosaic
                    ? { Task { _ = try? await viewModel.createMosaic(from: suggestion) } }
                    : nil
            )
        }
        .fullScreenCover(item: focusBinding) { suggestion in
            FocusModeView(
                suggestion: suggestion,
                thumbnailLoader: photoServiceBridge.loader,
                onAccept: { decide(.accept, suggestion) },
                onReject: { decide(.reject, suggestion) },
                onClose: { focusedSuggestion = nil }
            )
        }
        .onAppear {
            if columnCount == 2 && isRegularWidth { columnCount = 3 }
        }
        .onChange(of: isRegularWidth) { _, regular in
            if regular && columnCount < 3 { columnCount = 3 }
            if !regular { columnCount = 2 }
        }
    }

    // MARK: - Layout compacto (iPhone)

    @ViewBuilder
    private var compactLayout: some View {
        NavigationStack {
            VStack(spacing: 0) {
                categoryHeader
                cleaningProgressBar
                grid
            }
            .navigationTitle("Revisar")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                bottomActionBar
            }
        }
    }

    // MARK: - Layout regular (Split View)

    @ViewBuilder
    private var splitLayout: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                categoryHeader
                cleaningProgressBar
                grid
            }
            .navigationTitle("Revisar")
            .navigationBarTitleDisplayMode(.inline)
        } detail: {
            if let current {
                detailPane(for: current)
            } else {
                ContentUnavailableView("Nada para revisar",
                                       systemImage: "checkmark.circle",
                                       description: Text("Você está em dia com esta categoria."))
            }
        }
    }

    /// Painel direito: prévia grande + metadados resumidos + ações.
    @ViewBuilder
    private func detailPane(for suggestion: SuggestionModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                FocusImagePair(suggestion: suggestion, loader: photoServiceBridge.loader)
                Text(suggestion.title).font(.title3.bold())
                Text(suggestion.reason).foregroundStyle(.secondary)
                if let snapshot = suggestion.primarySnapshot {
                    LabeledContent("Data", value: snapshot.creationDate?.formatted(date: .abbreviated, time: .shortened) ?? "—")
                    LabeledContent("GPS", value: snapshot.coordinateDescription)
                    LabeledContent("Tamanho", value: snapshot.fileSizeDescription)
                    LabeledContent("Tags", value: snapshot.tags.map(\.label).joined(separator: ", "))
                }
                HStack {
                    Button(action: { decide(.reject, suggestion) }) {
                        Label("Manter ambas", systemImage: "xmark")
                    }.buttonStyle(.bordered)
                    Spacer()
                    Button(action: { metadataSuggestion = suggestion }) {
                        Label("Metadados", systemImage: "info.circle")
                    }.buttonStyle(.bordered)
                    Button(action: { decide(.accept, suggestion) }) {
                        Label(suggestion.kind == .tripHighlight ? "Criar álbum" : "Aceitar", systemImage: "checkmark")
                    }.buttonStyle(.borderedProminent)
                }
                if showUndoToast {
                    Button("Desfazer última decisão") { viewModel.undoLastDecision(); showUndoToast = false }
                        .font(.footnote)
                }
            }
            .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
    }

    // MARK: - Componentes compartilhados

    @ViewBuilder
    private var categoryHeader: some View {
        Picker("Categoria", selection: $viewModel.selectedCategory) {
            ForEach(CurationCategory.allCases) { category in
                Label(category.rawValue, systemImage: category.systemImage).tag(category)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .accessibilityLabel("Categoria de curadoria")
        .accessibilityHint("Deslize com dois dedos para trocar de categoria")
    }

    @ViewBuilder
    private var cleaningProgressBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: viewModel.cleaningFraction) {
                Text("Limpeza de \(Int(viewModel.cleaningFraction * 100))% da biblioteca")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } currentValueLabel: {
                Text("\(viewModel.pendingCount) pendentes")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .tint(.green)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var grid: some View {
        if viewModel.reviewQueue.isEmpty {
            ContentUnavailableView(
                "Tudo revisado",
                systemImage: "checkmark.circle",
                description: Text(viewModel.state == .ready
                    ? "Nenhuma sugestão pendente nesta categoria."
                    : "Analise a biblioteca para gerar sugestões."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ConfigurableGridView(
                suggestions: viewModel.reviewQueue,
                columnCount: $columnCount,
                density: $density,
                selectedSuggestionID: $selectedSuggestionID,
                focusedSuggestion: $focusedSuggestion,
                thumbnailLoader: photoServiceBridge.loader,
                onAccept: { decide(.accept, $0) },
                onReject: { decide(.reject, $0) },
                onRequestMetadata: { metadataSuggestion = $0 },
                onRequestMosaic: { suggestion in
                    Task { _ = try? await viewModel.createMosaic(from: suggestion) }
                }
            )
        }
    }

    /// Barra inferior fixa (compacto): ações primárias sempre alcançáveis.
    @ViewBuilder
    private var bottomActionBar: some View {
        VStack(spacing: 8) {
            if showUndoToast {
                Button("Desfazer última ação") {
                    viewModel.undoLastDecision()
                    showUndoToast = false
                }
                .font(.footnote.bold())
            }
            HStack(spacing: 12) {
                Button {
                    if let current { decide(.reject, current) }
                } label: {
                    Label("Rejeitar", systemImage: "xmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(current == nil)
                .accessibilityLabel("Rejeitar sugestão selecionada")

                Button {
                    if let current { metadataSuggestion = current }
                } label: {
                    Label("Detalhes", systemImage: "info.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(current == nil)

                Button {
                    if let current { decide(.accept, current) }
                } label: {
                    Label(current?.kind == .tripHighlight ? "Criar álbum" : "Aceitar",
                          systemImage: "checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(current == nil)
                .accessibilityLabel("Aceitar sugestão selecionada")
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .background(.ultraThinMaterial)
    }

    // MARK: - Ações

    private enum Decision { case accept, reject }

    private func decide(_ decision: Decision, _ suggestion: SuggestionModel) {
        Task { @MainActor in
            switch decision {
            case .accept: await viewModel.accept(suggestion)
            case .reject: viewModel.reject(suggestion)
            }
            // Avança a seleção para a próxima pendente.
            selectedSuggestionID = viewModel.reviewQueue.first?.id
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                showUndoToast = true
            }
        }
    }

    private func advanceCategory(_ delta: Int) {
        let categories = CurationCategory.allCases
        guard let idx = categories.firstIndex(of: viewModel.selectedCategory) else { return }
        let next = (idx + delta + categories.count) % categories.count
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            viewModel.selectedCategory = categories[next]
            selectedSuggestionID = viewModel.reviewQueue.first?.id
        }
    }

    // MARK: - Bindings para sheet / cover

    private var sheetBinding: Binding<SuggestionModel?> {
        Binding(get: { metadataSuggestion }, set: { metadataSuggestion = $0 })
    }

    private var focusBinding: Binding<SuggestionModel?> {
        Binding(get: { focusedSuggestion }, set: { focusedSuggestion = $0 })
    }
}

// MARK: - Ponte de thumbnails (PhotoKit → loader da grid)

/// Wrapper ObservableObject simples para expor o loader e permitir
/// limpeza de cache quando a análise termina.
@MainActor
public final class ThumbnailBridge: ObservableObject {
    public static let shared = ThumbnailBridge()

    public var loader: ThumbnailLoader {
        { assetID, size in
            await PhotoLibraryService.shared.thumbnail(for: assetID, targetPixelSize: size)
        }
    }

    public func flushCache() async {
        await PhotoLibraryService.shared.flushThumbnailCache()
    }
}

// MARK: - Par de imagens do painel de detalhe (Split View)

private struct FocusImagePair: View {
    let suggestion: SuggestionModel
    let loader: ThumbnailLoader

    @Environment(\.displayScale) private var displayScale
    @State private var keep: UIImage?
    @State private var other: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            labeled(image: keep, title: "Manter", color: .green)
            labeled(image: other,
                    title: suggestion.isDestructive ? "Excluir" : "Grupo",
                    color: suggestion.isDestructive ? .red : .orange)
        }
        .task(id: suggestion.id) {
            let size = CGSize(width: 880 * displayScale, height: 880 * displayScale)
            if let keepID = suggestion.keepAssetID { keep = await loader(keepID, size) }
            let otherID = suggestion.suggestedDeletionAssetIDs.first ?? suggestion.relatedAssetIDs.first
            if let otherID { other = await loader(otherID, size) }
        }
    }

    @ViewBuilder
    private func labeled(image: UIImage?, title: String, color: Color) -> some View {
        VStack(spacing: 6) {
            ZStack {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Color(.tertiarySystemFill)
                }
            }
            .frame(height: 260)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            Text(title)
                .font(.caption.weight(.bold))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(color, in: Capsule())
                .foregroundStyle(.white)
        }
    }
}

// MARK: - Modo Foco (cinemático)

private struct FocusModeView: View {
    let suggestion: SuggestionModel
    let thumbnailLoader: ThumbnailLoader
    let onAccept: () -> Void
    let onReject: () -> Void
    let onClose: () -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?
    @State private var controlsVisible = true
    @State private var dragOffset: CGFloat = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .offset(x: dragOffset)
                        .rotationEffect(.degrees(Double(dragOffset) / 60))
                } else {
                    ProgressView().tint(.white)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation { controlsVisible.toggle() } }
            .gesture(
                DragGesture(minimumDistance: 30)
                    .onChanged { dragOffset = $0.translation.width }
                    .onEnded { value in
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            if value.translation.width > 130 { onAccept(); onClose() }
                            else if value.translation.width < -130 { onReject(); onClose() }
                            dragOffset = 0
                        }
                    }
            )

            if controlsVisible {
                VStack {
                    HStack {
                        Button(action: onClose) {
                            Image(systemName: "chevron.down")
                                .font(.title3.bold())
                                .padding(10)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        Spacer()
                        Text("\(suggestion.confidencePercent)% \(suggestion.title)")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding()

                    Spacer()

                    HStack(spacing: 16) {
                        Button(action: { onReject(); onClose() }) {
                            Label("Rejeitar", systemImage: "xmark").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered).tint(.red)
                        Button(action: { onAccept(); onClose() }) {
                            Label("Aceitar", systemImage: "checkmark").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).tint(.green)
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
                }
                .transition(.opacity)
            }
        }
        .task(id: suggestion.id) {
            let id = suggestion.keepAssetID ?? suggestion.relatedAssetIDs.first ?? ""
            image = await thumbnailLoader(id, CGSize(width: 1600 * displayScale, height: 1600 * displayScale))
        }
        .accessibilityLabel(suggestion.primarySnapshot?.voiceOverDescription ?? suggestion.title)
    }
}

// MARK: - Gesto de dois dedos (troca de categoria)

/// SwiftUI não expõe a contagem de toques; instalamos recognizers UIKit
/// (2 toques) na view hospedeira via representable e os removemos no dismantle.
private struct TwoFingerSwipeInstaller: UIViewRepresentable {
    let onSwipe: (UISwipeGestureRecognizer.Direction) -> Void

    final class Coordinator: NSObject {
        let onSwipe: (UISwipeGestureRecognizer.Direction) -> Void
        lazy var leftRecognizer: UISwipeGestureRecognizer = {
            let g = UISwipeGestureRecognizer(target: self, action: #selector(handle(_:)))
            g.direction = .left
            g.numberOfTouchesRequired = 2
            return g
        }()
        lazy var rightRecognizer: UISwipeGestureRecognizer = {
            let g = UISwipeGestureRecognizer(target: self, action: #selector(handle(_:)))
            g.direction = .right
            g.numberOfTouchesRequired = 2
            return g
        }()
        var installedView: UIView?

        init(onSwipe: @escaping (UISwipeGestureRecognizer.Direction) -> Void) {
            self.onSwipe = onSwipe
        }

        @objc func handle(_ gesture: UISwipeGestureRecognizer) {
            onSwipe(gesture.direction)
        }

        func install(on superview: UIView?) {
            guard let superview, installedView !== superview else { return }
            uninstall()
            superview.addGestureRecognizer(leftRecognizer)
            superview.addGestureRecognizer(rightRecognizer)
            installedView = superview
        }

        func uninstall() {
            installedView?.removeGestureRecognizer(leftRecognizer)
            installedView?.removeGestureRecognizer(rightRecognizer)
            installedView = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onSwipe: onSwipe) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.install(on: uiView.superview)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.uninstall()
    }
}

private extension View {
    func twoFingerCategorySwipe(onSwipe: @escaping (UISwipeGestureRecognizer.Direction) -> Void) -> some View {
        background(TwoFingerSwipeInstaller(onSwipe: onSwipe))
    }
}
