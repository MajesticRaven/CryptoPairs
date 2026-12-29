import AppIntents
import WidgetKit

struct RefreshPricesIntent: AppIntent {
    static let title: LocalizedStringResource = LocalizedStringResource("intent.refresh", table: "Translations")
    static let openAppWhenRun = false

    @Parameter(title: LocalizedStringResource("intent.rows", table: "Translations"))
    var rowsPerPage: Int?

    @Parameter(title: LocalizedStringResource("intent.large", table: "Translations"))
    var largeWidget: Bool?

    init() {}

    init(rowsPerPage: Int, largeWidget: Bool) {
        self.rowsPerPage = rowsPerPage
        self.largeWidget = largeWidget
    }

    func perform() async throws -> some IntentResult {
        defer { WidgetCenter.shared.reloadTimelines(ofKind: AppIdentity.widgetKind) }
        let store = try SharedStore()
        let scope: WidgetPageScope? = largeWidget.map { $0 ? .large : .medium }
        let snapshot = try store.readSnapshot(includeCatalog: false, pageScope: scope, visibleIndices: { _, _ in [] })
        let pairs = snapshot.settings.pairs
        let capacity = min(6, max(1, rowsPerPage ?? 4))
        let page = min(max(0, snapshot.page), max(0, pairs.count - 1) / capacity)
        let visible = pairs.dropFirst(page * capacity).prefix(capacity)
        do {
            let refresh = PriceRefresh(store: store, leaseTimeout: .seconds(8), visiblePairs: Array(visible))
            try await refresh.refresh(updateCatalog: false, reuseInFlight: true)
        } catch PriceError.refreshBusy {
            // Compare under storage.lock. A completed batch can already be visible.
            try store.recordWidgetWait(since: snapshot.cache)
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
