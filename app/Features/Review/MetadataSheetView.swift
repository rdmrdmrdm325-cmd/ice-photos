//
//  MetadataSheetView.swift
//  ICE PHOTOS
//
//  Bottom sheet adaptativo de metadados:
//  • compacto (iPhone): detents .medium/.large mantendo o grid visível atrás;
//  • regular (iPad): formulário lateral mais largo, sem mudar o conteúdo;
//  • edição manual de data, título (via tag do usuário) e tags semânticas;
//  • descrição VoiceOver gerada a partir de OCR + tags (acessibilidade).
//

import SwiftUI
import UIKit

public struct MetadataSheetView: View {

    public let suggestion: SuggestionModel
    public let assetID: String
    public var onSave: (PhotoMetadataSnapshot) -> Void
    public var onCreateMosaic: (() -> Void)?

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale

    @State private var draft: PhotoMetadataSnapshot
    @State private var newTagText: String = ""
    @State private var titleText: String = ""
    @State private var showDateEditor: Bool = false
    @State private var thumbnail: UIImage?

    public init(suggestion: SuggestionModel,
                assetID: String? = nil,
                onSave: @escaping (PhotoMetadataSnapshot) -> Void,
                onCreateMosaic: (() -> Void)? = nil) {
        self.suggestion = suggestion
        self.assetID = assetID ?? suggestion.keepAssetID ?? suggestion.relatedAssetIDs.first ?? ""
        self.onSave = onSave
        self.onCreateMosaic = onCreateMosaic
        let initial = suggestion.metadataByAssetID[assetID ?? suggestion.keepAssetID ?? ""] ?? suggestion.primarySnapshot
            ?? PhotoMetadataSnapshot(assetLocalIdentifier: assetID ?? "")
        _draft = State(initialValue: initial)
        _titleText = State(initialValue: suggestion.title)
    }

    public var body: some View {
        NavigationStack {
            Form {
                previewSection
                overviewSection
                captureSection
                ocrSection
                qrSection
                tagsSection
                accessibilitySection
            }
            .navigationTitle("Metadados")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fechar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Salvar") {
                        onSave(draftWithUserEdits)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .task(id: assetID) {
                thumbnail = await PhotoLibraryService.shared.thumbnail(
                    for: assetID,
                    targetPixelSize: CGSize(width: 640 * displayScale, height: 360 * displayScale))
            }
        }
        // Detents adaptativos: compacto abre em .medium (contexto visual
        // preservado); regular pode ir a .large com formulário amplo.
        .presentationDetents(horizontalSizeClass == .regular ? [.medium, .large] : [.medium, .large, .fraction(0.42)])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Seções

    @ViewBuilder
    private var previewSection: some View {
        Section {
            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 220)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityLabel(draft.voiceOverDescription)
            }
            TextField("Título da sugestão", text: $titleText)
                .accessibilityLabel("Título editável")
            Text(suggestion.reason)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if suggestion.kind == .burstMosaic, let onCreateMosaic {
                Button(action: onCreateMosaic) {
                    Label("Criar mosaico das 3 melhores", systemImage: "square.grid.2x2")
                }
            }
        } header: {
            Text("Visão geral")
        } footer: {
            Text("Confiança \(suggestion.confidencePercent)% • " +
                 (suggestion.isDestructive
                    ? "Economiza \(ByteCountFormatter.string(fromByteCount: suggestion.estimatedSavingsBytes, countStyle: .file)) ao aceitar."
                    : "Sugestão não destrutiva."))
        }
    }

    @ViewBuilder
    private var overviewSection: some View {
        Section("Arquivo") {
            row(icon: "photo", title: "Dimensões", value: draft.dimensionsDescription)
            row(icon: "externaldrive", title: "Tamanho", value: draft.fileSizeDescription)
            row(icon: "camera", title: "Tipo", value: draft.isBurstMember ? "Sequência (burst)" : "Foto")
            row(icon: "eye", title: "Nitidez estimada", value: String(format: "%.2f", draft.blurScore))
        }
    }

    @ViewBuilder
    private var captureSection: some View {
        Section("Captura") {
            if showDateEditor {
                DatePicker("Data da captura", selection: dateBinding, displayedComponents: [.date, .hourAndMinute])
            } else {
                row(icon: "calendar", title: "Data",
                    value: draft.creationDate?.formatted(date: .abbreviated, time: .shortened) ?? "Estimada por contexto")
                Button("Editar data") { showDateEditor = true }
            }
            row(icon: "location", title: "GPS", value: draft.coordinateDescription)
            if let lat = draft.latitude, let lon = draft.longitude {
                Link(destination: URL(string: "http://maps.apple.com/?q=\(lat),\(lon)")!) {
                    Label("Abrir no Mapas", systemImage: "map")
                }
            }
        }
    }

    @ViewBuilder
    private var ocrSection: some View {
        let text = draft.ocrText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            Section {
                Text(text)
                    .font(.callout)
                    .textSelection(.enabled)
            } header: {
                Text("Texto detectado (OCR)")
            } footer: {
                Text("Usado para casar recibos/documentos iguais e para a descrição do VoiceOver.")
            }
        }
    }

    @ViewBuilder
    private var qrSection: some View {
        if !draft.qrPayloads.isEmpty {
            Section {
                ForEach(Array(draft.qrPayloads.enumerated()), id: \.offset) { _, payload in
                    Text(payload)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .accessibilityLabel("Conteúdo do código QR: \(payload)")
                }
            } header: {
                Text("QR / códigos lidos na foto")
            } footer: {
                Text("Decodificados na hora, no aparelho (Vision). Nada foi aberto nem enviado.")
            }
        }
    }

    @ViewBuilder
    private var tagsSection: some View {
        Section {
            if draft.tags.isEmpty {
                Text("Nenhuma tag detectada").foregroundStyle(.secondary)
            } else {
                FlowTags(tags: draft.tags)
            }
            HStack {
                TextField("Nova tag", text: $newTagText)
                    .accessibilityLabel("Nova tag")
                    .submitLabel(.done)
                    .onSubmit(addTag)
                Button("Adicionar", action: addTag)
                    .disabled(newTagText.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        } header: {
            Text("Tags semânticas")
        } footer: {
            Text("Tags são geradas localmente (Vision/Core ML) e podem ser editadas.")
        }
    }

    @ViewBuilder
    private var accessibilitySection: some View {
        Section {
            Text(draft.voiceOverDescription)
                .font(.callout)
        } header: {
            Text("Descrição para VoiceOver")
        } footer: {
            Text("Gerada automaticamente a partir de OCR, tags e data.")
        }
    }

    // MARK: - Helpers

    private func row(icon: String, title: String, value: String) -> some View {
        LabeledContent {
            Text(value).foregroundStyle(.secondary).lineLimit(1)
        } label: {
            Label(title, systemImage: icon)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value)")
    }

    private var dateBinding: Binding<Date> {
        Binding(
            get: { draft.creationDate ?? Date() },
            set: { draft.creationDate = $0 }
        )
    }

    private var draftWithUserEdits: PhotoMetadataSnapshot {
        var copy = draft
        if !titleText.isEmpty, titleText != suggestion.title {
            if !copy.tags.contains(where: { $0.label == titleText && $0.source == .user }) {
                copy.tags.append(SemanticTag(label: titleText, confidence: 1.0, source: .user))
            }
        }
        return copy
    }

    private func addTag() {
        let label = newTagText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return }
        draft.tags.append(SemanticTag(label: label, confidence: 1.0, source: .user))
        newTagText = ""
    }
}

// MARK: - Chips de tags com fluxo simples (sem dependências externas)

private struct FlowTags: View {
    let tags: [SemanticTag]

    var body: some View {
        // Layout em linhas usando LazyVGrid adaptativo simples.
        let columns = [GridItem(.adaptive(minimum: 96), spacing: 8, alignment: .leading)]
        LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
            ForEach(tags) { tag in
                Text(tag.label)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .accessibilityLabel("Tag \(tag.label), confiança \(Int(tag.confidence * 100))%")
            }
        }
        .padding(.vertical, 4)
    }
}
