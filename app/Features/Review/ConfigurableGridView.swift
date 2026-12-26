//
//  ConfigurableGridView.swift
//  ICE PHOTOS
//
//  Grid adaptativo de revisão:
//  • colunas dinâmicas (2 no compacto; 2–4 no regular) via Stepper/Picker/pinch;
//  • LazyVGrid com GridItem calculado — rolagem permanece leve (< 16 ms/frame)
//    porque só renderizamos células visíveis e thumbs já dimensionados;
//  • swipe direita = aceitar, esquerda = rejeitar;
//  • long-press = menu de contexto; hover (iPad/trackpad) = prévia;
//  • densidade Rápido/Detalhado controla a exibição de metadados.
//

import SwiftUI
import UIKit

// MARK: - Loader de thumbnails (injeção de dependência p/ testabilidade)

public typealias ThumbnailLoader = @MainActor (String, CGSize) async -> UIImage?

public enum GridLayoutMode {
    case list         // iPhone compacto: cards grandes, 2 colunas
    case adaptive     // regular: 2–4 colunas controláveis
}

// MARK: - View

public struct ConfigurableGridView: View {

    public let suggestions: [SuggestionModel]
    @Binding public var columnCount: Int
    @Binding public var density: DisplayDensity
    @Binding public var selectedSuggestionID: String?
    @Binding public var focusedSuggestion: SuggestionModel?

    public var thumbnailLoader: ThumbnailLoader
    public var onAccept: (SuggestionModel) -> Void
    public var onReject: (SuggestionModel) -> Void
    public var onRequestMetadata: (SuggestionModel) -> Void
    public var onRequestMosaic: ((SuggestionModel) -> Void)?

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.displayScale) private var displayScale

    @State private var pinchColumnFloat: Double?
    @State private var hoveredSuggestionID: String?

    public init(suggestions: [SuggestionModel],
                columnCount: Binding<Int>,
                density: Binding<DisplayDensity>,
                selectedSuggestionID: Binding<String?>,
                focusedSuggestion: Binding<SuggestionModel?>,
                thumbnailLoader: @escaping ThumbnailLoader,
                onAccept: @escaping (SuggestionModel) -> Void,
                onReject: @escaping (SuggestionModel) -> Void,
                onRequestMetadata: @escaping (SuggestionModel) -> Void,
                onRequestMosaic: ((SuggestionModel) -> Void)? = nil) {
        self.suggestions = suggestions
        self._columnCount = columnCount
        self._density = density
        self._selectedSuggestionID = selectedSuggestionID
        self._focusedSuggestion = focusedSuggestion
        self.thumbnailLoader = thumbnailLoader
        self.onAccept = onAccept
        self.onReject = onReject
        self.onRequestMetadata = onRequestMetadata
        self.onRequestMosaic = onRequestMosaic
    }

    private var isRegularWidth: Bool { horizontalSizeClass == .regular }
    private var maxColumns: Int { isRegularWidth ? 4 : 3 }
    private var resolvedColumns: Int {
        let base = pinchColumnFloat.map { Int(round($0)) } ?? columnCount
        return min(max(base, 1), maxColumns)
    }

    public var body: some View {
        VStack(spacing: 0) {
            controlsBar
            ScrollView {
                LazyVGrid(columns: gridItems, spacing: resolvedColumns >= 3 ? 10 : 14) {
                    ForEach(suggestions) { suggestion in
                        SuggestionCard(
                            suggestion: suggestion,
                            density: density,
                            isSelected: selectedSuggestionID == suggestion.id,
                            thumbnailLoader: thumbnailLoader,
                            onAccept: { onAccept(suggestion) },
                            onReject: { onReject(suggestion) },
                            onTap: {
                                selectedSuggestionID = suggestion.id
                                focusedSuggestion = suggestion
                            },
                            onLongPressMetadata: { onRequestMetadata(suggestion) },
                            onRequestMosaic: onRequestMosaic.map { closure in { closure(suggestion) } }
                        )
                        .onHover { hovering in
                            hoveredSuggestionID = hovering ? suggestion.id : nil
                        }
                        .scaleEffect(hoveredSuggestionID == suggestion.id && isRegularWidth ? 1.03 : 1)
                        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: hoveredSuggestionID)
                    }
                }
                .padding(12)
                .animation(.spring(response: 0.35, dampingFraction: 0.85), value: resolvedColumns)
            }
            .simultaneousGesture(pinchToResizeGesture)
        }
    }

    // MARK: Colunas dinâmicas

    private var gridItems: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 10), count: resolvedColumns)
    }

    /// Pinch (polegar + indicador) ajusta o número de colunas com snap 1...max.
    private var pinchToResizeGesture: some Gesture {
        MagnifyGesture(minimumScaleDelta: 0.02)
            .onChanged { value in
                let start = Double(columnCount)
                let proposed = start / max(value.magnification, 0.2)   // afastar = mais colunas
                pinchColumnFloat = min(max(proposed, 1), Double(maxColumns))
            }
            .onEnded { _ in
                if let pinchColumnFloat {
                    columnCount = min(max(Int(round(pinchColumnFloat)), 1), maxColumns)
                }
                pinchColumnFloat = nil
            }
    }

    // MARK: Barra de controles (Stepper + densidade)

    @ViewBuilder
    private var controlsBar: some View {
        HStack(spacing: 12) {
            Picker("Colunas", selection: $columnCount) {
                ForEach(2...maxColumns, id: \.self) { count in
                    Text("\(count)").tag(count)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: isRegularWidth ? 180 : 130)
            .accessibilityLabel("Número de colunas")

            Stepper("", value: $columnCount, in: 2...maxColumns)
                .labelsHidden()
                .accessibilityLabel("Ajustar colunas")

            Spacer()

            Picker("Densidade", selection: $density) {
                ForEach(DisplayDensity.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 170)
            .accessibilityLabel("Densidade de informações")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }
}

// MARK: - Card de sugestão

private struct SuggestionCard: View {
    let suggestion: SuggestionModel
    let density: DisplayDensity
    let isSelected: Bool
    let thumbnailLoader: ThumbnailLoader
    let onAccept: () -> Void
    let onReject: () -> Void
    let onTap: () -> Void
    let onLongPressMetadata: () -> Void
    var onRequestMosaic: (() -> Void)?

    @Environment(\.displayScale) private var displayScale
    @State private var dragOffset: CGFloat = 0
    @State private var keepImage: UIImage?
    @State private var deleteImage: UIImage?

    private var cardWidthHint: CGFloat { 170 * displayScale }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            thumbnailsRow
            badgesRow

            if density == .detailed {
                metadataBlock
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .offset(x: dragOffset)
        .rotationEffect(.degrees(Double(dragOffset) / 42))
        .background(alignment: .leading) { swipeFeedback(accept: true) }
        .background(alignment: .trailing) { swipeFeedback(accept: false) }
        .gesture(swipeGesture)
        .onTapGesture { onTap() }
        .contextMenu {
            Button { onTap() } label: { Label("Ver em tela cheia", systemImage: "eye") }
            Button { onLongPressMetadata() } label: { Label("Ver metadados", systemImage: "info.circle") }
            if suggestion.kind == .burstMosaic, let onRequestMosaic {
                Button(action: onRequestMosaic) { Label("Criar mosaico", systemImage: "square.grid.2x2") }
            }
            Divider()
            Button(action: onAccept) { Label("Aceitar sugestão", systemImage: "checkmark.circle") }
            Button(role: .destructive, action: onReject) { Label("Manter ambas / ignorar", systemImage: "xmark.circle") }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityDescription)
        .accessibilityActions {
            AccessibilityAction(named: "Aceitar sugestão") { onAccept() }
            AccessibilityAction(named: "Rejeitar sugestão") { onReject() }
            AccessibilityAction(named: "Ver metadados") { onLongPressMetadata() }
        }
        .task(id: suggestion.id) { await loadThumbnails() }
    }

    // MARK: Miniaturas (manter × excluir)

    @ViewBuilder
    private var thumbnailsRow: some View {
        HStack(spacing: 6) {
            thumb(image: keepImage,
                  badge: "Manter",
                  badgeColor: .green,
                  targetID: suggestion.keepAssetID)
            thumb(image: deleteImage,
                  badge: suggestion.isDestructive ? "Excluir" : "Grupo",
                  badgeColor: suggestion.isDestructive ? .red : .orange,
                  targetID: suggestion.suggestedDeletionAssetIDs.first ?? suggestion.relatedAssetIDs.first)
        }
    }

    @ViewBuilder
    private func thumb(image: UIImage?, badge: String, badgeColor: Color, targetID: String?) -> some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Color(.tertiarySystemFill)
                        .overlay(ProgressView())
                }
            }
            .frame(height: 92)
            .clipped()

            Text(badge)
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(badgeColor, in: Capsule())
                .foregroundStyle(.white)
                .padding(6)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityLabel(targetID.flatMap { suggestion.metadataByAssetID[$0]?.voiceOverDescription } ?? "Foto")
    }

    // MARK: Badges de status/confiança

    @ViewBuilder
    private var badgesRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Label(suggestion.title, systemImage: iconName)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Text("\(suggestion.confidencePercent)%")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(confidenceColor.opacity(0.18), in: Capsule())
                    .foregroundStyle(confidenceColor)
            }
            if suggestion.estimatedSavingsBytes > 0 {
                Text("Economiza \(ByteCountFormatter.string(fromByteCount: suggestion.estimatedSavingsBytes, countStyle: .file))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var iconName: String {
        switch suggestion.kind {
        case .exactDuplicate, .nearDuplicate: return "doc.on.doc"
        case .documentDuplicate: return "doc.text.magnifyingglass"
        case .burstBestShot: return "camera"
        case .burstMosaic: return "square.grid.2x2"
        case .videoDuplicate: return "film.stack"
        case .blurryPhoto: return "cloud.fog"
        case .tripHighlight: return "map"
        }
    }

    private var confidenceColor: Color {
        suggestion.confidence >= 0.9 ? .green : (suggestion.confidence >= 0.75 ? .orange : .red)
    }

    // MARK: Metadados (modo Detalhado)

    @ViewBuilder
    private var metadataBlock: some View {
        if let snapshot = suggestion.primarySnapshot {
            VStack(alignment: .leading, spacing: 3) {
                if let date = snapshot.creationDate {
                    metadataRow(icon: "calendar", text: date.formatted(date: .abbreviated, time: .shortened))
                }
                metadataRow(icon: "location", text: snapshot.coordinateDescription)
                metadataRow(icon: "externaldrive", text: "\(snapshot.fileSizeDescription) • \(snapshot.dimensionsDescription)")
                if !snapshot.tags.isEmpty {
                    metadataRow(icon: "tag", text: snapshot.tags.map(\.label).joined(separator: ", "))
                }
                let ocrHead = snapshot.ocrText.split(separator: "\n").first.map(String.init)
                if let ocrHead, !ocrHead.isEmpty {
                    metadataRow(icon: "text.viewfinder", text: ocrHead)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    private func metadataRow(icon: String, text: String) -> some View {
        Label(text, systemImage: icon)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    // MARK: Swipe (direita aceita, esquerda rejeita)

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .onChanged { value in
                // Pequena histerese vertical: se o gesto é predominantemente
                // vertical, é scroll — não sequestramos o gesto.
                guard abs(value.translation.width) > abs(value.translation.height) * 1.4 else { return }
                dragOffset = value.translation.width
            }
            .onEnded { value in
                let horizontal = value.translation.width
                let isHorizontalIntent = abs(horizontal) > abs(value.translation.height) * 1.4
                withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                    if isHorizontalIntent && horizontal > 110 {
                        onAccept()
                    } else if isHorizontalIntent && horizontal < -110 {
                        onReject()
                    }
                    dragOffset = 0
                }
            }
    }

    @ViewBuilder
    private func swipeFeedback(accept: Bool) -> some View {
        let active = accept ? dragOffset > 40 : dragOffset < -40
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(accept ? Color.green.opacity(0.85) : Color.red.opacity(0.85))
            Image(systemName: accept ? "checkmark" : "xmark")
                .font(.title2.bold())
                .foregroundStyle(.white)
                .opacity(active ? 1 : 0)
        }
        .frame(width: 56)
        .opacity(dragOffset == 0 ? 0 : 1)
        .padding(.vertical, 8)
    }

    // MARK: Acessibilidade

    private var accessibilityDescription: String {
        var text = "\(suggestion.title). Confiança \(suggestion.confidencePercent)%."
        if let snapshot = suggestion.primarySnapshot {
            text += " " + snapshot.voiceOverDescription
        }
        if suggestion.estimatedSavingsBytes > 0 {
            text += " Economia estimada de \(ByteCountFormatter.string(fromByteCount: suggestion.estimatedSavingsBytes, countStyle: .file))."
        }
        return text
    }

    // MARK: Carregamento otimizado (pixels físicos do card)

    @MainActor
    private func loadThumbnails() async {
        let size = CGSize(width: cardWidthHint, height: 92 * displayScale)
        if let keepID = suggestion.keepAssetID {
            keepImage = await thumbnailLoader(keepID, size)
        }
        let deleteID = suggestion.suggestedDeletionAssetIDs.first ?? suggestion.relatedAssetIDs.first
        if let deleteID {
            deleteImage = await thumbnailLoader(deleteID, size)
        }
    }
}
