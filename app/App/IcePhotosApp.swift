//
//  IcePhotosApp.swift
//  ICE PHOTOS
//
//  Ponto de entrada. Configura:
//  • SwiftData (SuggestionRecord + PhotoTagRecord) — cache local de decisões/tags;
//  • BGAppRefreshTask para continuar o processamento em background;
//  • zero telemetria: nenhum serviço de rede é inicializado.
//

import BackgroundTasks
import SwiftData
import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // O registro do handler DEVE acontecer antes do fim do launch.
        CurationEngineViewModel.registerBackgroundTask()
        CurationEngineViewModel.scheduleNextBackgroundRefresh()
        return true
    }
}

@main
struct IcePhotosApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    let modelContainer: ModelContainer

    init() {
        do {
            modelContainer = try ModelContainer(
                for: SuggestionRecord.self, PhotoTagRecord.self
            )
        } catch {
            fatalError("Falha ao inicializar SwiftData: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .modelContainer(modelContainer)
    }
}
