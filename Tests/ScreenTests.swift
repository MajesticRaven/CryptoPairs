import SwiftUI
import UIKit
import XCTest

// Hostless iOS tests use the same screen sources without launching the real
// application or opening its App Group. Attachments are available in xcresult.
final class ScreenTests: XCTestCase {
    @MainActor
    private func render<V: View>(_ screen: V, title: String, prices: PriceStore,
                                 language: AppLanguage, size: DynamicTypeSize) async throws -> Data {
        let translations = Translations(language: language, bundle: Bundle(for: ScreenTests.self))
        XCTAssertEqual(translations("settings.title"), language == .english ? "Settings" : "Настройки")
        let view = screen.environmentObject(prices)
            .environment(\.translations, translations)
            .environment(\.locale, language.locale)
            .dynamicTypeSize(size)
        let controller = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 812))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        let image = UIGraphicsImageRenderer(bounds: controller.view.bounds).image { context in
            controller.view.layer.render(in: context.cgContext)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "\(language.rawValue)-\(size)-\(title)"
        attachment.lifetime = .keepAlways
        add(attachment)
        return try XCTUnwrap(image.pngData())
    }

    @MainActor
    func testEditorAndSettingsInBothLanguagesAndTextSizes() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try SharedStore(directory: folder)
        let pair = TrackedPair(base: "CHILLHOUSE", quote: "EUR")
        let settings = AppSettings(pairs: [pair], refreshInterval: 45)
        try files.saveSettings(settings)
        let market = Market(id: "CHILLHOUSEEUR", base: pair.base, quote: pair.quote, requestName: "CHILLHOUSEEUR")
        try files.saveCatalog(MarketCatalog(fetchedAt: Date(), markets: [market]))
        let quote = Quote(value: 123456789, receivedAt: Date(), isCalculated: false)
        try files.saveQuotes([pair.id.uuidString: quote], for: [pair], errors: [:], message: nil, attemptedAt: Date())
        // Block requests while exposing the real warning and cached price.
        try Data("{".utf8).write(to: folder.appendingPathComponent("request-budget.json"))
        let prices = PriceStore(directory: folder)
        prices.setActive(true)
        defer { prices.setActive(false) }
        await prices.refreshNow()
        XCTAssertTrue(prices.krakenBlocked)
        XCTAssertEqual(prices.cache.quotes[pair.id.uuidString]?.value, 123456789)
        XCTAssertEqual(prices.settings, settings)
        for size in [DynamicTypeSize.large, .accessibility3] {
            var settingsImages = Set<Data>()
            for language in AppLanguage.allCases {
                let add = try await render(PairEditorView(pair: nil), title: "add", prices: prices, language: language, size: size)
                let edit = try await render(PairEditorView(pair: pair), title: "edit", prices: prices, language: language, size: size)
                XCTAssertNotEqual(add, edit, "New and existing drafts rendered identically")
                let settingsImage = try await render(SettingsView(language: .constant(language)), title: "settings",
                                                     prices: prices, language: language, size: size)
                settingsImages.insert(settingsImage)
                let detail = try await render(PairDetailView(editing: .constant(false), pair: pair), title: "detail",
                                              prices: prices, language: language, size: size)
                XCTAssertNotEqual(detail, settingsImage)
            }
            XCTAssertEqual(settingsImages.count, 2, "Localized settings screens should differ")
        }
        XCTAssertEqual(try SharedStore(directory: folder).readSettings(), settings)
    }

    @MainActor
    func testSettingsErrorAndConfirmedRecovery() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try SharedStore(directory: folder)
        let settings = AppSettings(pairs: [], refreshInterval: 45)
        try files.saveSettings(settings)
        try Data("{".utf8).write(to: folder.appendingPathComponent("settings.json"))
        let prices = PriceStore(directory: folder)
        prices.setActive(true)
        defer { prices.setActive(false) }
        await prices.refreshNow()
        XCTAssertTrue(prices.canRestoreSettings)
        XCTAssertFalse(prices.isReady)
        let screen = ContentView(language: .constant(.russian), pendingURL: .constant(nil))
        let error = try await render(screen, title: "invalid", prices: prices, language: .russian, size: .large)
        prices.restoreSettings()
        await prices.refreshNow()
        XCTAssertTrue(prices.isReady)
        XCTAssertFalse(prices.canRestoreSettings)
        let restored = try await render(screen, title: "restored", prices: prices, language: .russian, size: .large)
        XCTAssertNotEqual(error, restored)
        XCTAssertEqual(try SharedStore(directory: folder).readSettings(), settings)
    }
}
