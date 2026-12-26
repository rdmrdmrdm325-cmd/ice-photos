//
//  ContentView.swift
//  ICE PHOTOS
//
//  Onboarding rápido (anel de progresso cancelável) + abas de revisão/coleções.
//

import SwiftData
import SwiftUI
import UIKit

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @StateObject private var viewModel = CurationEngineViewModel()
    @State private var selectedTab = 0

    var body: some View {
        Group {
            if viewModel.state == .ready || !viewModel.suggestions.isEmpty {
                TabView(selection: $selectedTab) {
                    ReviewGridView(viewModel: viewModel)
                        .tabItem { Label("Revisar", systemImage: "rectangle.on.rectangle") }
                        .tag(0)

                    CollectionsView(viewModel: viewModel)
                        .tabItem { Label("Coleções", systemImage: "square.grid.2x2") }
                        .tag(1)
                }
            } else {
                OnboardingView(viewModel: viewModel)
            }
        }
        .onAppear { viewModel.configure(modelContext: modelContext) }
        .alert(item: errorBinding) { message in
            Alert(title: Text("Atenção"), message: Text(message), dismissButton: .default(Text("OK")))
        }
    }

    private var errorBinding: Binding<String?> {
        Binding(get: { viewModel.lastErrorMessage }, set: { if $0 == nil { viewModel.clearLastError() } })
    }
}

// MARK: - Onboarding

private struct OnboardingView: View {
    @ObservedObject var viewModel: CurationEngineViewModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "snowflake")
                .font(.system(size: 64))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            Text("ICE PHOTOS")
                .font(.largeTitle.bold())
            Text("Duplicatas, borradas e documentos organizados — 100% no seu iPhone, sem enviar nada para a nuvem.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 32)

            progressRing

            VStack(spacing: 10) {
                primaryButton
                Toggle("Baixar fotos do iCloud automaticamente", isOn: $viewModel.iCloudAutoSyncEnabled)
                    .frame(maxWidth: 320)
                    .font(.footnote)
                if viewModel.state == .analyzing || viewModel.state == .requestingPermission {
                    Button(role: .destructive) { viewModel.cancelAnalysis() } label: {
                        Label("Cancelar análise", systemImage: "xmark.circle")
                    }
                }
                if case .failed(let message) = viewModel.state {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            }

            Spacer()
        }
        .frame(maxWidth: horizontalSizeClass == .regular ? 560 : .infinity)
        .padding()
    }

    @ViewBuilder
    private var progressRing: some View {
        let fraction = viewModel.progress.fractionComplete
        ZStack {
            Circle().stroke(Color(.systemGray5), lineWidth: 10)
            Circle()
                .trim(from: 0, to: max(fraction, 0.001))
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeInOut(duration: 0.35), value: fraction)
            VStack(spacing: 2) {
                if fraction > 0 {
                    Text("\(Int(fraction * 100))%")
                        .font(.title3.bold().monospacedDigit())
                    Text(viewModel.progress.stageTitle)
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    if let eta = viewModel.etaText {
                        Text(eta).font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Pronto")
                        .font(.headline)
                }
            }
            .padding(18)
        }
        .frame(width: 168, height: 168)
        .accessibilityLabel("Progresso da análise: \(Int(fraction * 100))%")
    }

    @ViewBuilder
    private var primaryButton: some View {
        let isBusy = viewModel.state == .analyzing || viewModel.state == .requestingPermission
        Button {
            viewModel.analyzeLibrary()
        } label: {
            Label(isBusy ? "Analisando…" : "Analisar biblioteca",
                  systemImage: isBusy ? "hourglass" : "sparkles")
                .frame(maxWidth: 280)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(isBusy)
    }
}

// MARK: - Coleções inteligentes

private struct CollectionsView: View {
    @ObservedObject var viewModel: CurationEngineViewModel
    @State private var shareItem: ShareItem?
    @State private var exportError: String?

    var body: some View {
        NavigationStack {
            Group {
                if viewModel.smartCollections.isEmpty {
                    ContentUnavailableView(
                        "Nenhuma coleção ainda",
                        systemImage: "map",
                        description: Text("Viagens e eventos são detectados automaticamente após a análise."))
                } else {
                    List {
                        Section {
                            Toggle("Baixar fotos do iCloud automaticamente", isOn: $viewModel.iCloudAutoSyncEnabled)
                            Link(destination: URL(string: "https://www.icloud.com/photos")!) {
                                Label("Abrir iCloud Fotos (icloud.com)", systemImage: "icloud.and.arrow.down")
                            }
                            Text("\(viewModel.processedPhotoCount) fotos analisadas. Fotos novas que o iCloud sincronizar são analisadas sozinhas, sem você precisar reanalisar tudo.")
                                .font(.caption).foregroundStyle(.secondary)
                        } header: {
                            Text("iCloud")
                        } footer: {
                            Text("Itens que existem só na nuvem são baixados sob demanda já reduzidos para análise (miniaturas), nunca os originais de 12 MP.")
                        }
                        Section {
                            Button {
                                guard let data = viewModel.exportReportJSON(),
                                      let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
                                let url = dir.appendingPathComponent("ice-photos-relatorio.json")
                                do { try data.write(to: url, options: .atomic); shareItem = ShareItem(url: url) }
                                catch { exportError = error.localizedDescription }
                            } label: {
                                Label("Exportar relatório completo (JSON)", systemImage: "square.and.arrow.up")
                            }
                        }
                        ForEach(viewModel.smartCollections, id: \.id) { collection in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(collection.title).font(.headline)
                                Text("\(collection.assetIDs.count) fotos")
                                    .foregroundStyle(.secondary)
                                if let start = collection.startDate {
                                    Text(start.formatted(date: .abbreviated, time: .omitted))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                HStack {
                                    Button("Criar álbum") {
                                        Task {
                                            do {
                                                _ = try await PhotoLibraryService.shared.createAlbum(
                                                    title: collection.title,
                                                    localIdentifiers: collection.assetIDs)
                                            } catch { exportError = error.localizedDescription }
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    Button("Exportar manifesto") { exportManifest(for: collection) }
                                        .buttonStyle(.bordered)
                                }
                                .padding(.top, 4)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .navigationTitle("Coleções Inteligentes")
            .sheet(item: $shareItem) { item in
                ShareSheet(url: item.url)
                    .presentationDetents([.medium])
            }
            .alert("Erro", isPresented: Binding(get: { exportError != nil },
                                                set: { if !$0 { exportError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(exportError ?? "") }
        }
    }

    /// Exporta um manifesto JSON local (compartilhável via AirDrop/e-mail).
    /// Para um .zip com os arquivos, plugar uma biblioteca de zip aqui —
    /// a geração do manifesto é a parte que depende dos nossos dados.
    private func exportManifest(for collection: SmartCollection) {
        let payload: [String: Any] = [
            "colecao": collection.title,
            "totalFotos": collection.assetIDs.count,
            "inicio": collection.startDate?.ISO8601Format() ?? "",
            "fim": collection.endDate?.ISO8601Format() ?? "",
            "centro": [collection.centerLatitude ?? 0, collection.centerLongitude ?? 0],
            "assets": collection.assetIDs
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]),
              let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("\(collection.title).json").replaceExtensionIfNeeded() else { return }
        do {
            try data.write(to: url, options: .atomic)
            shareItem = ShareItem(url: url)
        } catch {
            exportError = error.localizedDescription
        }
    }
}

// MARK: - ShareSheet (UIActivityViewController)

private struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Helpers pequenos

private extension URL {
    func replaceExtensionIfNeeded() -> URL {
        // Títulos podem conter "—" e espaços; o nome de arquivo aceita UTF-8 no iOS.
        pathExtension.isEmpty ? deletingPathExtension().appendingPathExtension("json") : self
    }
}

// Wrapper Identifiable para `.sheet(item:)` com uma URL de arquivo.
private struct ShareItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}
