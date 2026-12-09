import Foundation
import SwiftUI
import WidgetKit

@MainActor
final class PriceStore: ObservableObject {
    @Published private(set) var settings = AppSettings()
    @Published private(set) var catalog: MarketCatalog?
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

    var minimumInterval: Int {
        catalog?.minimumInterval(for: settings.pairs) ?? 5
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

    func requestRefresh(updateWidget: Bool = true, historyPair: TrackedPair? = nil,
                        includeKraken: Bool = true, loadMissingCatalog: Bool = false) {
        guard isActive, isReady, storageTask == nil, let persistence else { return }
        if isSavingSettings {
            refreshAfterSave = true
            return
        }
        let canRefreshKraken = includeKraken && settings.pairs.contains { !$0.isYahooMarket }
        let canRefreshYahoo = yahooNextRequestAt <= Date() && settings.pairs.contains(where: \.isYahooMarket)
        guard loadMissingCatalog || canRefreshKraken || canRefreshYahoo else { return }
        if let refreshTask, !refreshTask.isCancelled, refreshIncludesKraken || !includeKraken {
            reloadAfterRefresh = reloadAfterRefresh || updateWidget
            return
        }

        let previousTask = refreshTask
        let id = UUID()
        refreshID = id
        refreshIncludesKraken = includeKraken
        reloadAfterRefresh = updateWidget
        isRefreshing = true
        refreshTask = Task { [weak self] in
            await withTaskCancellationHandler {
                await previousTask?.value
            } onCancel: {
                previousTask?.cancel()
            }
            guard let self else { return }
            defer {
                if self.refreshID == id {
                    self.isRefreshing = false
                    self.refreshTask = nil
                    self.reloadAfterRefresh = false
                }
                if !self.isActive { self.reloadWidgetIfNeeded() }
            }

            do {
                try Task.checkCancellation()
                guard self.isActive, self.refreshID == id else { return }
                self.needsWidgetReload = true
                do {
                    try await PriceRefresh(store: persistence).refresh(
                        updateCatalog: true, historyPair: historyPair, includeKraken: includeKraken,
                        loadMissingCatalog: loadMissingCatalog
                    )
                } catch let error as PriceError where loadMissingCatalog {
                    try Task.checkCancellation()
                    guard self.refreshID == id else { return }
                    self.catalogLoadError = error.message
                }
                try Task.checkCancellation()
                guard self.isActive, self.refreshID == id else { return }
                let snapshot = try await Task.detached(priority: .utility) {
                    try persistence.readSnapshot()
                }.value
                try Task.checkCancellation()
                guard self.isActive, self.refreshID == id else { return }
                if self.catalog?.fetchedAt != snapshot.catalog?.fetchedAt ||
                    self.catalog?.retryAt != snapshot.catalog?.retryAt ||
                    self.catalog?.unavailableTickerIDs != snapshot.catalog?.unavailableTickerIDs {
                    self.catalog = snapshot.catalog
                }
                self.cache = snapshot.cache
                self.history = snapshot.history
                self.retryAt = snapshot.retryAt
                self.yahooNextRequestAt = snapshot.yahooNextRequestAt
                if includeKraken {
                    self.lastKrakenRefresh = Date()
                    let hasFreshQuote = snapshot.cache.lastAttempt.map { attemptedAt in
                        snapshot.settings.pairs.contains { pair in
                            !pair.isYahooMarket && (snapshot.cache.quotes[pair.id.uuidString]?.receivedAt ?? .distantPast) >= attemptedAt
                        }
                    } ?? false
                    if hasFreshQuote || !self.settings.pairs.contains(where: { !$0.isYahooMarket }) {
                        self.automaticBackoff = 0
                        self.automaticRetryAt = .distantPast
                    } else if snapshot.retryAt <= Date() {
                        self.automaticBackoff = self.automaticBackoff == 0 ? 15 : min(120, self.automaticBackoff * 2)
                        self.automaticRetryAt = Date().addingTimeInterval(self.automaticBackoff)
                    }
                }
                if self.reloadAfterRefresh { self.reloadWidgetIfNeeded() }
            } catch is CancellationError {
                return
            } catch {
                guard self.isActive, self.refreshID == id else { return }
                self.storageError = LocalizedMessage(storageError: error)
                self.isReady = false
                self.pollingTask?.cancel()
            }
        }
    }

    func refreshNow(updateWidget: Bool = true) async {
        await waitForStorage()
        guard !Task.isCancelled else { return }
        requestRefresh(updateWidget: updateWidget)
        await refreshTask?.value
    }

    func refreshHistory(for pair: TrackedPair, ifNeeded: Bool = false) async {
        await waitForStorage(andRefresh: true)
        guard !Task.isCancelled, isReady, isActive, settings.pairs.contains(pair) else { return }
        if ifNeeded, let route = catalog?.route(for: pair) {
            let now = Date()
            let needsHistory = route.marketIDs.contains { history.markets[$0]?.shouldRefresh(at: now) ?? true }
            let hasPrice = cache.quotes[pair.id.uuidString] != nil
            if retryAt > now || (hasPrice && !needsHistory) { return }
        }
        requestRefresh(historyPair: pair)
        await refreshTask?.value
    }

    func loadMissingCatalog() async {
        await waitForStorage(andRefresh: true)
        guard !Task.isCancelled, isActive, isReady, catalog == nil else { return }
        catalogLoadError = nil
        requestRefresh(loadMissingCatalog: true)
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

    private func loadStorage(updateWidget: Bool) {
        guard isActive, storageTask == nil else { return }
        storageError = nil
        let existing = persistence
        let directory = self.directory
        let pendingWrite = settingsWrite
        let canceledRefresh = refreshTask?.isCancelled == true ? refreshTask : nil
        storageTask = Task {
            do {
                _ = await pendingWrite?.value
                await canceledRefresh?.value
                try Task.checkCancellation()
                let (store, snapshot) = try await Task.detached(priority: .userInitiated) {
                    let store = try existing ?? SharedStore(directory: directory)
                    return (store, try store.readSnapshot())
                }.value
                try Task.checkCancellation()
                self.persistence = store
                self.catalog = snapshot.catalog
                self.settings = snapshot.settings
                self.cache = snapshot.cache
                self.history = snapshot.history
                self.retryAt = snapshot.retryAt
                self.yahooNextRequestAt = snapshot.yahooNextRequestAt
                self.isReady = true
                self.storageTask = nil
                self.requestRefresh(updateWidget: updateWidget)
                self.startPolling()
            } catch {
                guard !Task.isCancelled else { return }
                self.storageTask = nil
                self.persistence = nil
                self.isReady = false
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

    private func startPolling() {
        pollingTask?.cancel()
        pollingTask = nil
        guard isActive, isReady, storageTask == nil, effectiveInterval > 0 else { return }

        pollingTask = Task { [weak self] in
            guard let self else { return }
            do {
                while self.isActive && self.isReady && self.effectiveInterval > 0 {
                    await self.refreshTask?.value
                    try Task.checkCancellation()
                    guard self.isActive, self.isReady, self.effectiveInterval > 0 else { return }
                    guard let nextDate = self.settings.nextRefreshDate(
                        interval: self.effectiveInterval,
                        krakenRetryAt: max(self.retryAt, self.automaticRetryAt),
                        yahooNextRequestAt: self.yahooNextRequestAt,
                        lastKrakenRefresh: self.lastKrakenRefresh
                    ) else { return }
                    let delay = min(86_400, max(1, nextDate.timeIntervalSinceNow))
                    try await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(250))
                    try Task.checkCancellation()
                    guard self.isActive else { return }
                    if self.refreshTask != nil { continue }
                    // A manual refresh may have moved either deadline while the poller slept.
                    let now = Date()
                    let krakenAt = self.settings.nextKrakenRefreshDate(
                        interval: self.effectiveInterval, retryAt: max(self.retryAt, self.automaticRetryAt),
                        since: self.lastKrakenRefresh
                    )
                    let krakenDue = krakenAt.map { $0 <= now } ?? false
                    let yahooDue = self.settings.pairs.contains(where: \.isYahooMarket) && self.yahooNextRequestAt <= now
                    if krakenDue || yahooDue { self.requestRefresh(updateWidget: false, includeKraken: krakenDue) }
                    try Task.checkCancellation()
                }
            } catch {
                return
            }
        }
    }
}
