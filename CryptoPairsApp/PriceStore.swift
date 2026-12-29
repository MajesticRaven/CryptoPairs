import Foundation
import SwiftUI
import WidgetKit

@MainActor
final class PriceStore: ObservableObject {
    @Published private(set) var settings = AppSettings() {
        didSet { if settings.pairs != oldValue.pairs { updateMarketCount() } }
    }
    @Published private(set) var catalog: MarketCatalog? {
        didSet { updateMarketCount() }
    }
    private(set) var marketCount = 0
    @Published private(set) var history = HistoryCache()
    @Published private(set) var cache = QuoteCache(
        quotes: [:], errors: [:], message: nil, lastAttempt: nil
    )
    @Published private(set) var isReady = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var isSavingSettings = false
    @Published private(set) var storageError: LocalizedMessage?
    @Published private(set) var catalogLoadError: LocalizedMessage?
    @Published private(set) var yahooNextRequestAt = Date.distantPast
    @Published private(set) var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    @Published private(set) var isActive = false
    @Published private(set) var canRestoreSettings = false
    @Published private(set) var batchProgress: LocalizedMessage?
    @Published private(set) var yahooBlocked = false
    @Published private(set) var krakenBlocked = false
    @Published private(set) var isOpening = false
    private var visibleIDs: Set<UUID> = []

    func setVisible(_ pair: TrackedPair, _ visible: Bool) {
        if visible { visibleIDs.insert(pair.id) }
        else { visibleIDs.remove(pair.id) }
    }

    func restoreSettings() {
        guard canRestoreSettings else { return }
        loadStorage(updateWidget: true, restore: true)
    }

    private let directory: URL?
    private var persistence: SharedStore?
    private var storageTask: Task<Void, Never>?
    private var settingsWrite: Task<LocalizedMessage?, Never>?
    private var latestWriteID: UUID?
    private var refreshAfterSave = false
    private var refreshTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    private var refreshID: UUID?
    private var refreshIncludesKraken = true
    private var lastKrakenRefresh = Date.distantPast
    private var needsWidgetReload = false
    private var reloadAfterRefresh = false
    private var retryAt = Date.distantPast
    private var automaticBackoff: TimeInterval = 0
    private var automaticRetryAt = Date.distantPast

    init(directory: URL? = nil) {
        self.directory = directory
    }

    deinit {
        pollingTask?.cancel()
        refreshTask?.cancel()
        storageTask?.cancel()
    }

    private func updateMarketCount() {
        marketCount = catalog?.uniqueMarketIDs(for: settings.pairs).count ?? 0
    }

    var minimumInterval: Int {
        MarketCatalog.minimumInterval(marketCount: marketCount)
    }

    var effectiveInterval: Int {
        guard settings.refreshInterval > 0, !settings.pairs.isEmpty else { return 0 }
        guard settings.pairs.contains(where: { !$0.isYahooMarket }) else { return 1800 }
        return max(min(settings.refreshInterval, 86_400), minimumInterval, isLowPowerMode ? 60 : 0)
    }

    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        guard active else {
            storageTask?.cancel()
            isOpening = false
            storageTask = nil
            pollingTask?.cancel()
            pollingTask = nil
            refreshTask?.cancel()
            isRefreshing = false
            reloadAfterRefresh = false
            // A worker already committing its last response may still hold the file lock.
            // Reload once its write is complete so the widget sees that response.
            if refreshTask == nil { reloadWidgetIfNeeded() }
            return
        }

        isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        loadStorage(updateWidget: false)
    }

    func retryStorage() {
        loadStorage(updateWidget: true)
    }

    func requestRefresh(updateWidget: Bool = true) {
        startRefresh(.prices, updateWidget: updateWidget)
    }

    private enum Refresh {
        case prices
        case selected(TrackedPair)
        case history(TrackedPair)
        case yahoo
        case catalog

        var includesKrakenPrices: Bool {
            switch self {
            case .prices, .selected, .catalog: true
            case .yahoo, .history: false
            }
        }
    }

    private func startRefresh(_ request: Refresh, updateWidget: Bool = true) {
        guard isActive, isReady, storageTask == nil, let persistence else { return }
        if isSavingSettings {
            refreshAfterSave = true
            return
        }
        if case .prices = request, settings.pairs.allSatisfy(\.isYahooMarket),
           settings.pairs.isEmpty || (!yahooBlocked && yahooNextRequestAt > Date()) { return }
        if let refreshTask, !refreshTask.isCancelled, refreshIncludesKraken || !request.includesKrakenPrices {
            reloadAfterRefresh = reloadAfterRefresh || updateWidget
            return
        }

        pollingTask?.cancel()
        pollingTask = nil
        let previousTask = refreshTask
        let id = UUID()
        refreshID = id
        refreshIncludesKraken = request.includesKrakenPrices
        reloadAfterRefresh = updateWidget || reloadAfterRefresh
        batchProgress = nil
        isRefreshing = true
        let visible = settings.pairs.filter { visibleIDs.contains($0.id) }
        refreshTask = Task { [weak self] in
            defer { self?.finishRefresh(id) }
            await withTaskCancellationHandler {
                await previousTask?.value
            } onCancel: {
                previousTask?.cancel()
            }
            do {
                try Task.checkCancellation()
                guard self?.isActive == true, self?.refreshID == id else { return }
                self?.needsWidgetReload = true
                let worker = PriceRefresh(store: persistence, onKrakenQuotes: { @MainActor [weak self] saved in
                    // A slow history or ETF request must not delay the first usable prices.
                    guard !Task.isCancelled, self?.isActive == true, self?.refreshID == id else { return }
                    self?.cache = saved
                    self?.batchProgress = nil
                }, onBatch: { @MainActor [weak self] completed, total in
                    guard !Task.isCancelled, self?.isActive == true, self?.refreshID == id else { return }
                    self?.batchProgress = LocalizedMessage("refresh.progress", .text(String(completed)), .text(String(total)))
                }, visiblePairs: visible)
                switch request {
                case .prices:
                    try await worker.refresh(updateCatalog: true)
                case .selected(let pair):
                    try await worker.refresh(updateCatalog: true, historyPair: pair)
                case .history(let pair):
                    try await worker.refreshHistory(for: pair)
                case .yahoo:
                    try await worker.refresh(updateCatalog: false, includeKraken: false)
                case .catalog:
                    do {
                        try await worker.refresh(updateCatalog: true, loadMissingCatalog: true)
                    } catch let error as PriceError {
                        try Task.checkCancellation()
                        guard self?.refreshID == id else { return }
                        self?.catalogLoadError = error.message
                    }
                }
                try Task.checkCancellation()
                let read = Task.detached(priority: .utility) { try persistence.readSnapshot() }
                let snapshot = try await withTaskCancellationHandler {
                    try await read.value
                } onCancel: { read.cancel() }
                try Task.checkCancellation()
                guard let self, self.isActive, self.refreshID == id else { return }
                self.apply(snapshot, refreshedKraken: request.includesKrakenPrices)
                if self.reloadAfterRefresh { self.reloadWidgetIfNeeded() }
            } catch is CancellationError {
                return
            } catch PriceError.refreshBusy {
                guard !Task.isCancelled, let self, self.isActive, self.refreshID == id else { return }
                // This is transient. Keep the list available and leave the shared cache untouched.
                self.cache.message = PriceError.refreshBusy.message
                self.automaticRetryAt = max(self.automaticRetryAt, Date().addingTimeInterval(15))
            } catch {
                guard !Task.isCancelled, let self, self.isActive, self.refreshID == id else { return }
                self.storageError = LocalizedMessage(storageError: error)
                if case PriceError.storageBusy = error {
                    self.automaticRetryAt = Date().addingTimeInterval(15)
                } else {
                    self.isReady = false
                }
            }
        }
    }

    private func finishRefresh(_ id: UUID) {
        guard refreshID == id else { return }
        isRefreshing = false
        refreshTask = nil
        batchProgress = nil
        reloadAfterRefresh = false
        if !isActive { reloadWidgetIfNeeded() }
        startPolling()
    }

    private func apply(_ snapshot: SharedSnapshot, refreshedKraken: Bool) {
        storageError = nil
        canRestoreSettings = false
        if yahooBlocked != snapshot.yahooBlocked { yahooBlocked = snapshot.yahooBlocked }
        if krakenBlocked != snapshot.krakenBlocked { krakenBlocked = snapshot.krakenBlocked }
        if catalog?.missingTickerIDs != snapshot.catalog?.missingTickerIDs ||
            catalog?.incomplete != snapshot.catalog?.incomplete ||
            catalog?.fetchedAt != snapshot.catalog?.fetchedAt ||
            catalog?.retryAt != snapshot.catalog?.retryAt ||
            catalog?.unavailableTickerIDs != snapshot.catalog?.unavailableTickerIDs ||
            catalog?.markets != snapshot.catalog?.markets {
            catalog = snapshot.catalog
        }
        if cache != snapshot.cache { cache = snapshot.cache }
        if history.markets != snapshot.history.markets { history = snapshot.history }
        retryAt = snapshot.retryAt
        if yahooNextRequestAt != snapshot.yahooNextRequestAt { yahooNextRequestAt = snapshot.yahooNextRequestAt }
        guard refreshedKraken else { return }

        lastKrakenRefresh = Date()
        let hasFreshQuote = cache.lastAttempt.map { attemptedAt in
            settings.pairs.contains { pair in
                !pair.isYahooMarket && (cache.quotes[pair.id.uuidString]?.receivedAt ?? .distantPast) >= attemptedAt
            }
        } ?? false
        if hasFreshQuote || !settings.pairs.contains(where: { !$0.isYahooMarket }) {
            automaticBackoff = 0
            automaticRetryAt = .distantPast
        } else if retryAt <= Date() {
            // Without a catalog the next poll can only retry AssetPairs.
            automaticBackoff = catalog == nil ? 120 : min(120, max(15, automaticBackoff * 2))
            automaticRetryAt = Date().addingTimeInterval(automaticBackoff)
        }
    }

    func refreshNow(updateWidget: Bool = true) async {
        await waitForStorage()
        guard !Task.isCancelled else { return }
        requestRefresh(updateWidget: updateWidget)
        await refreshTask?.value
    }

    func refreshChart(for pair: TrackedPair) async {
        await waitForStorage(andRefresh: true)
        guard !Task.isCancelled, isReady, isActive, settings.pairs.contains(pair) else { return }
        startRefresh(.history(pair))
        await refreshTask?.value
    }

    func refreshHistory(for pair: TrackedPair, ifNeeded: Bool = false) async {
        await waitForStorage(andRefresh: true)
        guard !Task.isCancelled, isReady, isActive, settings.pairs.contains(pair) else { return }
        if ifNeeded {
            let now = Date()
            guard retryAt <= now, let route = catalog?.route(for: pair) else { return }
            let needsHistory = route.marketIDs.contains { history.markets[$0]?.shouldRefresh(at: now) ?? true }
            if cache.quotes[pair.id.uuidString] != nil {
                guard needsHistory else { return }
                startRefresh(.history(pair))
            } else {
                startRefresh(.selected(pair))
            }
        } else {
            startRefresh(.selected(pair))
        }
        await refreshTask?.value
    }

    func loadMissingCatalog() async {
        await waitForStorage(andRefresh: true)
        guard !Task.isCancelled, isActive, isReady, catalog == nil else { return }
        catalogLoadError = nil
        startRefresh(.catalog)
        await refreshTask?.value
        if !Task.isCancelled, isActive, catalog == nil, catalogLoadError == nil {
            catalogLoadError = cache.message ?? LocalizedMessage("error.catalogLoad")
        }
    }

    func validationMessage(for pair: TrackedPair) -> LocalizedMessage? {
        if pair.base.isEmpty || pair.quote.isEmpty {
            return LocalizedMessage("error.chooseCurrencies")
        }
        if pair.base == pair.quote {
            return LocalizedMessage("error.sameCurrencies")
        }
        if settings.pairs.contains(where: {
            $0.id != pair.id && $0.base == pair.base && $0.quote == pair.quote && $0.source == pair.source
        }) {
            return LocalizedMessage("error.duplicatePair")
        }
        if pair.isYahooMarket {
            return pair.base == "VWCE" && pair.quote == "EUR" ? nil : LocalizedMessage("error.etfCurrency")
        }
        guard let catalog else {
            return LocalizedMessage("error.loadCatalogFirst")
        }
        if catalog.route(for: pair) == nil {
            return LocalizedMessage("error.noKrakenRoute")
        }
        return nil
    }

    func savePair(_ pair: TrackedPair) async -> LocalizedMessage? {
        let wasPresent = settings.pairs.contains { $0.id == pair.id }
        return await enqueueSettingsChange { updated in
            if let message = self.validationMessage(for: pair) { return message }
            if let index = updated.pairs.firstIndex(where: { $0.id == pair.id }) {
                updated.pairs[index] = pair
            } else if wasPresent {
                return LocalizedMessage("error.quoteRemoved")
            } else {
                updated.pairs.append(pair)
            }
            return nil
        }.value
    }

    func deletePairs(at offsets: IndexSet) {
        let ids = Set(offsets.compactMap { settings.pairs.indices.contains($0) ? settings.pairs[$0].id : nil })
        enqueueSettingsChange { updated in
            updated.pairs.removeAll { ids.contains($0.id) }
            return nil
        }
    }

    func movePairs(from source: IndexSet, to destination: Int) {
        let pairs = settings.pairs
        let ids = Set(source.compactMap { pairs.indices.contains($0) ? pairs[$0].id : nil })
        // Indexes belong to the list the user saw. Resolve the insertion point by ID
        // after earlier gestures commit, even if they removed its immediate neighbor.
        let following = pairs.dropFirst(min(max(0, destination), pairs.count)).map(\.id).filter { !ids.contains($0) }
        enqueueSettingsChange { updated in
            let moved = updated.pairs.filter { ids.contains($0.id) }
            updated.pairs.removeAll { ids.contains($0.id) }
            let available = Set(updated.pairs.map(\.id))
            let anchor = following.first { available.contains($0) }
            let index = updated.pairs.firstIndex { $0.id == anchor } ?? updated.pairs.endIndex
            updated.pairs.insert(contentsOf: moved, at: index)
            return nil
        }
    }

    func setRefreshInterval(_ interval: Int) async -> LocalizedMessage? {
        await enqueueSettingsChange { updated in
            guard interval <= 86_400 else { return LocalizedMessage("error.intervalMaximum") }
            if interval != 0 && interval < self.minimumInterval {
                return LocalizedMessage("error.intervalMinimum", .text(String(self.minimumInterval)))
            }
            updated.refreshInterval = interval
            return nil
        }.value
    }

    private func waitForStorage(andRefresh: Bool = false) async {
        while isActive && !Task.isCancelled {
            if let storageTask { await storageTask.value }
            else if let settingsWrite { _ = await settingsWrite.value }
            else if andRefresh, let refreshTask { await refreshTask.value }
            else { return }
        }
    }

    private func loadStorage(updateWidget: Bool, restore: Bool = false) {
        guard isActive, storageTask == nil else { return }
        storageError = nil
        isOpening = true
        let existing = persistence
        let directory = self.directory
        let pendingWrite = settingsWrite
        let canceledRefresh = refreshTask?.isCancelled == true ? refreshTask : nil
        storageTask = Task { [weak self] in
            do {
                _ = await pendingWrite?.value
                await canceledRefresh?.value
                try Task.checkCancellation()
                let read = Task.detached(priority: .userInitiated) {
                    let store = try existing ?? SharedStore(directory: directory)
                    if restore { try store.restoreSettings() }
                    return (store, try store.readSnapshot())
                }
                let (store, snapshot) = try await withTaskCancellationHandler {
                    try await read.value
                } onCancel: { read.cancel() }
                try Task.checkCancellation()
                guard let self else { return }
                self.persistence = store
                self.settings = snapshot.settings
                self.apply(snapshot, refreshedKraken: false)
                self.isReady = true
                self.isOpening = false
                self.storageTask = nil
                self.requestRefresh(updateWidget: updateWidget)
                self.startPolling()
            } catch {
                guard !Task.isCancelled, let self else { return }
                var recoverable = false
                if case PriceError.invalidSettings = error {
                    recoverable = await Task.detached {
                        (try? SharedStore(directory: directory).canRestoreSettings()) ?? false
                    }.value
                }
                guard !Task.isCancelled else { return }
                self.storageTask = nil
                self.isOpening = false
                self.canRestoreSettings = recoverable
                if case PriceError.storageBusy = error {
                    self.automaticRetryAt = Date().addingTimeInterval(15)
                    self.startPolling()
                } else {
                    self.persistence = nil
                    self.isReady = false
                }
                self.storageError = LocalizedMessage(storageError: error)
            }
        }
    }

    @discardableResult
    private func enqueueSettingsChange(_ change: @escaping @MainActor (inout AppSettings) -> LocalizedMessage?) -> Task<LocalizedMessage?, Never> {
        let opening = storageTask
        let previous = settingsWrite
        let id = UUID()
        latestWriteID = id
        isSavingSettings = true
        pollingTask?.cancel()
        // Capture predecessors now so a later foreground reload can safely wait for this commit.
        let task = Task<LocalizedMessage?, Never> {
            _ = await previous?.value
            await opening?.value
            defer {
                if latestWriteID == id {
                    settingsWrite = nil
                    isSavingSettings = false
                    if refreshAfterSave {
                        refreshAfterSave = false
                        requestRefresh()
                    }
                    startPolling()
                }
            }
            guard isReady, let persistence else {
                return storageError ?? LocalizedMessage("error.storageRetry")
            }
            var next = settings
            if let error = change(&next) { return error }
            guard next != settings else { return nil }
            let committed = next
            let pairsChanged = Set(committed.pairs) != Set(settings.pairs)
            if pairsChanged, let refreshTask {
                refreshTask.cancel()
                await refreshTask.value
            }
            do {
                let snapshot = try await Task.detached(priority: .userInitiated) {
                    try persistence.saveSettings(committed)
                    return pairsChanged ? Result { try persistence.readSnapshot(includeCatalog: false) } : nil
                }.value
                settings = committed
                if storageError == PriceError.storageBusy.message { storageError = nil }
                if let snapshot {
                    switch snapshot {
                    case .success(let snapshot):
                        cache = snapshot.cache
                        history = snapshot.history
                        yahooNextRequestAt = snapshot.yahooNextRequestAt
                        refreshAfterSave = true
                    case .failure(let error):
                        // The settings write committed. Clear the old in-memory rows until a reread succeeds.
                        cache = QuoteCache()
                        history = HistoryCache()
                        storageError = LocalizedMessage(storageError: error)
                        isReady = false
                    }
                }
                WidgetCenter.shared.reloadTimelines(ofKind: AppIdentity.widgetKind)
                return nil
            } catch {
                storageError = LocalizedMessage(storageError: error)
                if case PriceError.storageBusy = error { return storageError }
                isReady = false
                pollingTask?.cancel()
                return LocalizedMessage(storageError: error)
            }
        }
        settingsWrite = task
        return task
    }

    private func reloadWidgetIfNeeded() {
        guard needsWidgetReload else { return }
        needsWidgetReload = false
        WidgetCenter.shared.reloadTimelines(ofKind: AppIdentity.widgetKind)
    }

    func updatePowerMode() {
        let enabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard enabled != isLowPowerMode else { return }
        isLowPowerMode = enabled
        startPolling()
    }

    // Schedule one wake-up. A manual refresh, edit or power-mode change replaces its deadline.
    private func startPolling() {
        pollingTask?.cancel()
        pollingTask = nil
        guard isActive, isReady, !isSavingSettings, storageTask == nil, refreshTask == nil,
              let nextDate = settings.nextRefreshDate(
                interval: effectiveInterval, krakenRetryAt: max(retryAt, automaticRetryAt),
                yahooNextRequestAt: yahooNextRequestAt, lastKrakenRefresh: lastKrakenRefresh
              ) else { return }
        let delay = min(86_400, max(1, nextDate.timeIntervalSinceNow))
        pollingTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(250))
                try Task.checkCancellation()
            } catch { return }
            self?.pollIfDue()
        }
    }

    private func pollIfDue() {
        pollingTask = nil
        guard isActive, isReady, !isSavingSettings, refreshTask == nil else { return }
        let now = Date()
        let krakenAt = settings.nextKrakenRefreshDate(
            interval: effectiveInterval, retryAt: max(retryAt, automaticRetryAt), since: lastKrakenRefresh
        )
        if let krakenAt, krakenAt <= now {
            startRefresh(.prices, updateWidget: false)
        } else if settings.pairs.contains(where: \.isYahooMarket), yahooNextRequestAt <= now {
            startRefresh(.yahoo, updateWidget: false)
        } else {
            startPolling()
        }
    }
}
