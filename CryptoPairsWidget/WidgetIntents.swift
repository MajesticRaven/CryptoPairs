import AppIntents
import WidgetKit

struct RefreshPricesIntent: AppIntent {
    static let title: LocalizedStringResource = LocalizedStringResource("intent.refresh", table: "Translations")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult {
        defer { WidgetCenter.shared.reloadTimelines(ofKind: AppIdentity.widgetKind) }
        let store = try SharedStore()
        do {
            try await PriceRefresh(store: store, leaseTimeout: .seconds(8)).refresh(updateCatalog: false, reuseInFlight: true)
        } catch PriceError.refreshBusy {
            // The app may already have saved the prices while waiting for history.
            // Reload those rows without starting a second network cycle.
        }
        return .result()
    }
}

struct ChangeWidgetPageIntent: AppIntent {
    static let title: LocalizedStringResource = LocalizedStringResource("intent.page", table: "Translations")
    static let openAppWhenRun = false

    @Parameter(title: LocalizedStringResource("intent.direction", table: "Translations"))
    var delta: Int

    @Parameter(title: LocalizedStringResource("intent.rows", table: "Translations"))
    var rowsPerPage: Int

    @Parameter(title: LocalizedStringResource("intent.large", table: "Translations"))
    var largeWidget: Bool?

    init() {
        delta = 1
        rowsPerPage = 6
    }

    init(delta: Int, rowsPerPage: Int, largeWidget: Bool) {
        self.delta = delta
        self.rowsPerPage = rowsPerPage
        self.largeWidget = largeWidget
    }

    func perform() async throws -> some IntentResult {
        let store = try SharedStore()
        let scope: WidgetPageScope? = largeWidget.map { $0 ? .large : .medium }
        try store.movePage(delta: delta, rowsPerPage: rowsPerPage, scope: scope)
        WidgetCenter.shared.reloadTimelines(ofKind: AppIdentity.widgetKind)
        return .result()
    }
}
