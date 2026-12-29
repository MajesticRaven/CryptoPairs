import SwiftUI
import WidgetKit

@main
@MainActor
struct CryptoPairsApp: App {
    @State private var pendingURL: URL?
    @StateObject private var prices = PriceStore()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(AppLanguage.preferenceKey, store: AppLanguage.preferences)
    private var language = AppLanguage.defaultLanguage

    var body: some Scene {
        WindowGroup {
            ContentView(language: $language, pendingURL: $pendingURL)
                .onOpenURL { pendingURL = $0 }
                .environmentObject(prices)
                .environment(\.locale, language.locale)
                .environment(\.translations, Translations(language: language))
                .onChange(of: language) { _, _ in
                    WidgetCenter.shared.reloadTimelines(ofKind: AppIdentity.widgetKind)
                }
                .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: RunLoop.main)) { _ in
                    prices.updatePowerMode()
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    prices.setActive(phase == .active)
                }
        }
    }
}
