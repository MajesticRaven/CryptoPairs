import Foundation
import Darwin

struct RequestBudget: Codable {
    var nextRequestAt = Date.distantPast
    var retryAt = Date.distantPast
    var backoffSeconds: TimeInterval = 15

    static func retryDate(_ value: String?) -> Date? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }) {
            // A valid HTTP delay can have more digits than a Double can represent.
            let now = Date()
            let delay = TimeInterval(value) ?? .infinity
            return delay >= Date.distantFuture.timeIntervalSince(now) ? .distantFuture : now.addingTimeInterval(delay)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return formatter.date(from: value)
    }
}

private struct YahooRequestBudget: Codable {
    static let minimumInterval: TimeInterval = 30 * 60
    static let cancellationDelay: TimeInterval = 5
    var nextRequestAt = Date.distantPast
    var lastRequestAt: Date?
    var retryAt = Date.distantPast
    var backoffSeconds = minimumInterval
    var cancellationRetryAt: Date?
    var usedCancellationRetry: Bool?

    var availableAt: Date {
        if let cancellationRetryAt { return max(retryAt, cancellationRetryAt) }
        // Older versions saved only the end of a one-minute reservation.
        let lastAttempt = lastRequestAt ?? nextRequestAt.addingTimeInterval(-60)
        return min(.distantFuture, max(retryAt, nextRequestAt, lastAttempt.addingTimeInterval(Self.minimumInterval)))
    }
}

struct SharedSnapshot: Sendable {
    let settings: AppSettings
    let catalog: MarketCatalog?
    let cache: QuoteCache
    let history: HistoryCache
    let page: Int
    let retryAt: Date
    let yahooNextRequestAt: Date
    let krakenBlocked: Bool
    let yahooBlocked: Bool
    let widgetBusyUntil: Date?
}

enum WidgetPageScope: String, Sendable {
    case medium, large

    var file: String { "page-\(rawValue).json" }
}

// All access to an instance is serialized by its store's storage.lock. Comparing the
// exact on-disk bytes also detects replacements made by the other process.
private final class DecodedFile<Value: Decodable & Sendable>: @unchecked Sendable {
    var data: Data?
    var value: Value?
}

private final class HistoryFiles: @unchecked Sendable {
    // All reads and updates happen inside storage.lock.
    var decoded: [UUID: DecodedFile<MarketHistory>] = [:]
    var snapshot = HistoryCache()
}

private struct WidgetWait: Codable {
    let expires: Date
    let lastAttempt: Date?
    // Both providers share a cycle start but commit their row outcomes separately.
    let outcomeDates: [String: Date]?
}

struct SharedStore: Sendable {
    private let historyFiles = HistoryFiles()
    private let lockTimeout: Duration
    private let decodedCatalog = DecodedFile<MarketCatalog>()
    private let decodedHistory = DecodedFile<HistoryCache>()
    private let decodedQuotes = DecodedFile<QuoteCache>()
    let directory: URL

    init(directory: URL? = nil, lockTimeout: Duration = .seconds(1)) throws {
        self.lockTimeout = lockTimeout
        if let directory {
            self.directory = directory
        } else {
            guard let groupID = AppIdentity.groupID,
                  let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
                throw PriceError.storageUnavailable
            }
            self.directory = group.appendingPathComponent("CryptoPairs", isDirectory: true)
        }
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        let attributes: [FileAttributeKey: Any]? = nil
        #endif
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true, attributes: attributes)
    }

    func readSettings() throws -> AppSettings {
        try withLock { try readSettingsFile() }
    }

    func readSnapshot(includeCatalog: Bool = true, pageScope: WidgetPageScope? = nil,
                      visibleIndices: ((Int, Int) -> Set<Int>)? = nil, now: Date = Date()) throws -> SharedSnapshot {
        try withLock {
            let settings = try readSettingsFile()
            let page = try currentPage(scope: pageScope)
            let catalog = includeCatalog ? try readDerived(MarketCatalog.self, file: "catalog.json", cache: decodedCatalog) : nil
            let visible = visibleIndices?(settings.pairs.count, page).compactMap {
                settings.pairs.indices.contains($0) ? settings.pairs[$0] : nil
            }
            let ids = visible.map { Set(catalog?.uniqueMarketIDs(for: $0) ?? []) }
            let kraken = try? krakenBudget()
            let yahoo = try? yahooBudget()
            var cache = try readQuoteCache(for: settings.pairs)
            for pair in settings.pairs {
                if pair.isYahooMarket && yahoo == nil { cache.errors[pair.id.uuidString] = PriceError.yahooBudget.message }
                if !pair.isYahooMarket && kraken == nil { cache.errors[pair.id.uuidString] = PriceError.krakenBudget.message }
            }
            let wait = try? readDerived(WidgetWait.self, file: "widget-wait.json")
            let busy = wait.flatMap { wait in
                wait.expires > now && wait.lastAttempt == cache.lastAttempt && wait.outcomeDates == cache.outcomeDates
                    ? wait.expires : nil
            }
            return SharedSnapshot(
                settings: settings,
                catalog: catalog,
                cache: cache,
                history: try historySnapshot(only: ids),
                page: page,
                retryAt: min(kraken?.retryAt ?? .distantFuture, .distantFuture),
                yahooNextRequestAt: yahoo?.availableAt ?? .distantFuture,
                krakenBlocked: kraken == nil,
                yahooBlocked: yahoo == nil,
                widgetBusyUntil: busy
            )
        }
    }

    func recordWidgetWait(since before: QuoteCache, now: Date = Date()) throws {
        try withLock {
            let after = try readQuoteCache(for: readSettingsFile().pairs)
            guard before.lastAttempt == after.lastAttempt, before.quotes == after.quotes,
                  before.outcomeDates == after.outcomeDates, before.pairs == after.pairs else { return }
            let wait = WidgetWait(expires: now.addingTimeInterval(60), lastAttempt: after.lastAttempt,
                                  outcomeDates: after.outcomeDates)
            try write(wait, file: "widget-wait.json")
        }
    }

    func checkKrakenBudget() throws {
        try withLock { _ = try krakenBudget() }
    }

    private func krakenBudget() throws -> RequestBudget {
        do {
            let value = try read(RequestBudget.self, file: "request-budget.json") ?? RequestBudget()
            guard value.backoffSeconds >= 15 else { throw PriceError.krakenBudget }
            return value
        } catch { throw PriceError.krakenBudget }
    }

    private func yahooBudget() throws -> YahooRequestBudget {
        do {
            let value = try read(YahooRequestBudget.self, file: "yahoo-budget.json") ?? YahooRequestBudget()
            guard value.backoffSeconds > 0 else { throw PriceError.yahooBudget }
            return value
        } catch { throw PriceError.yahooBudget }
    }

    func saveSettings(_ settings: AppSettings) throws {
        try withLock {
            let previous = try settingsOnDisk()
            let previousPairs = Set(previous.pairs)
            if previousPairs == Set(settings.pairs) {
                if previous != settings { try commitSettings(settings) }
                return
            }
            if let stored = try readDerived(QuoteCache.self, file: "quotes.json", cache: decodedQuotes) {
                // Attach legacy quotes to the pairs they were loaded for before changing IDs or symbols.
                // This write only removes data already invalid against the committed settings.
                let current = quoteCache(stored, for: previous.pairs)
                if current != stored { try writeQuotes(current) }
            }
            try commitSettings(settings)
            // History belongs to markets. Trimming it is optional once the new list is committed.
            try? trimHistory(for: settings.pairs)
        }
    }

    private func trimHistory(for pairs: [TrackedPair]) throws {
        guard let catalog = try readDerived(MarketCatalog.self, file: "catalog.json", cache: decodedCatalog) else { return }
        let marketIDs = Set(catalog.uniqueMarketIDs(for: pairs))
        var history = try historyIndex()
        if let files = history.files {
            history.files = files.filter { marketIDs.contains($0.key) }
            guard history.files?.count != files.count else { return }
            try writeHistory(history)
            for (id, file) in files where !marketIDs.contains(id) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(historyPath(file)))
                historyFiles.decoded[file] = nil
            }
            return
        }
        let retained = history.markets.filter { marketIDs.contains($0.key) }
        guard retained.count != history.markets.count else { return }
        history.markets = retained
        try writeHistory(history)
    }

    func readCatalog() throws -> MarketCatalog? {
        try withLock { try readDerived(MarketCatalog.self, file: "catalog.json", cache: decodedCatalog) }
    }

    func saveCatalog(_ catalog: MarketCatalog) throws {
        try withLock { _ = try write(catalog, file: "catalog.json") }
    }

    func readCache() throws -> QuoteCache {
        try withLock { try readQuoteCache(for: readSettingsFile().pairs) }
    }

    private func readQuoteCache(for pairs: [TrackedPair]) throws -> QuoteCache {
        quoteCache(try readDerived(QuoteCache.self, file: "quotes.json", cache: decodedQuotes) ?? QuoteCache(), for: pairs)
    }

    private func quoteCache(_ stored: QuoteCache, for pairs: [TrackedPair]) -> QuoteCache {
        var cache = stored
        let previous = Set(stored.pairs ?? pairs)
        let current = Set(pairs)
        let validIDs = Set(previous.intersection(current).map { $0.id.uuidString })
        cache.quotes = stored.quotes.filter { validIDs.contains($0.key) && $0.value.value > 0 }
        if let saved = cache.vanguardQuote, saved.value <= 0 || saved.marketAt == nil {
            cache.vanguardQuote = nil
        }
        if cache.vanguardQuote == nil {
            cache.vanguardQuote = previous.filter(\.isVanguard).compactMap { stored.quotes[$0.id.uuidString] }
                .filter { $0.marketAt != nil && $0.value > 0 }
                .max { $0.receivedAt < $1.receivedAt }
        }
        cache.outcomeDates = stored.outcomeDates?.filter { validIDs.contains($0.key) }
        cache.attemptDates = stored.attemptDates?.filter { validIDs.contains($0.key) }
        if let attempts = cache.attemptDates { cache.lastAttempt = attempts.values.max() }
        if validIDs.isEmpty { cache.lastAttempt = nil }
        cache.errors = stored.errors.filter { validIDs.contains($0.key) }
        if previous.filter({ !$0.isYahooMarket }) != current.filter({ !$0.isYahooMarket }) {
            cache.message = nil
        }
        if let quote = cache.vanguardQuote {
            for pair in pairs where pair.isVanguard && cache.quotes[pair.id.uuidString] == nil {
                cache.quotes[pair.id.uuidString] = quote
            }
        }
        cache.pairs = pairs
        return cache
    }

    private func historyIndex() throws -> HistoryCache {
        try readDerived(HistoryCache.self, file: "history.json", cache: decodedHistory) ?? HistoryCache()
    }

    private func historyPath(_ file: UUID) -> String { "history-\(file.uuidString).json" }

    private func marketHistory(_ file: UUID) throws -> MarketHistory? {
        let cached = historyFiles.decoded[file] ?? DecodedFile<MarketHistory>()
        historyFiles.decoded[file] = cached
        return try readDerived(MarketHistory.self, file: historyPath(file), cache: cached)
    }

    private func historySnapshot(only ids: Set<String>?) throws -> HistoryCache {
        let index = try historyIndex()
        guard let files = index.files else { return index }
        var markets: [String: MarketHistory] = [:]
        for (id, file) in files where ids?.contains(id) ?? true {
            markets[id] = try marketHistory(file)
        }
        if ids != nil { return HistoryCache(markets: markets) }
        if historyFiles.snapshot.markets != markets { historyFiles.snapshot.markets = markets }
        let retained = Set(files.values)
        historyFiles.decoded = historyFiles.decoded.filter { retained.contains($0.key) }
        return historyFiles.snapshot
    }

    func readHistory() throws -> HistoryCache {
        try withLock { try historySnapshot(only: nil) }
    }

    func saveHistory(_ history: MarketHistory, for marketID: String) throws {
        try withLock {
            let settings = try settingsOnDisk()
            let catalog = try readDerived(MarketCatalog.self, file: "catalog.json", cache: decodedCatalog)
            let ids = Set(catalog?.uniqueMarketIDs(for: settings.pairs) ?? [])
            guard ids.contains(marketID) else { return }
            var index = try historyIndex()
            if let file = index.files?[marketID] {
                if let previous = try marketHistory(file), previous.fetchedAt > history.fetchedAt { return }
                try write(history, file: historyPath(file))
                return
            }
            if let previous = index.markets[marketID], previous.fetchedAt > history.fetchedAt { return }
            if index.files == nil && ids.count <= 8 {
                index.markets[marketID] = try decode(MarketHistory.self, from: encode(history))
                try writeHistory(index)
                return
            }

            // Publish the index last. Older readers see an empty, rebuildable cache.
            // If they replace it, no old file can be picked up by a future index.
            var files = index.files ?? [:]
            var pending = index.markets.filter { ids.contains($0.key) }
            pending[marketID] = history
            var created: [URL] = []
            do {
                for (id, series) in pending {
                    let file = UUID()
                    try write(series, file: historyPath(file))
                    created.append(directory.appendingPathComponent(historyPath(file)))
                    files[id] = file
                }
                var updated = HistoryCache()
                updated.files = files
                try writeHistory(updated)
            } catch {
                for url in created { try? FileManager.default.removeItem(at: url) }
                throw error
            }
        }
    }

    @discardableResult
    func saveQuotes(_ quotes: [String: Quote], for expectedPairs: [TrackedPair], errors: [String: LocalizedMessage],
                    message: LocalizedMessage?, attemptedAt: Date, updateMessage: Bool = true,
                    completingCancellation: Bool = false) throws -> QuoteCache {
        try withLock(completingCancellation: completingCancellation) {
            let settings = try settingsOnDisk()
            var cache = try readQuoteCache(for: settings.pairs)
            let expected = Set(expectedPairs)
            let matching = settings.pairs.filter { expected.contains($0) }
            // A late or duplicate response must leave the row's warning intact as well as its price.
            let pairIDs = Set(matching.map { $0.id.uuidString }.filter { id in
                let date = quotes[id]?.receivedAt ?? attemptedAt
                let previous = max(cache.outcomeDates?[id] ?? .distantPast, cache.quotes[id]?.receivedAt ?? .distantPast)
                return date.timeIntervalSince1970 * 1000 > previous.timeIntervalSince1970 * 1000
            })
            let vanguardIDs = Set(matching.filter(\.isVanguard).map { $0.id.uuidString })
            guard !pairIDs.isEmpty else { return cache }
            var outcomes = cache.outcomeDates ?? [:]
            var attempts = cache.attemptDates ?? [:]
            for id in pairIDs {
                outcomes[id] = quotes[id]?.receivedAt ?? attemptedAt
                attempts[id] = attemptedAt
            }
            cache.outcomeDates = outcomes
            cache.attemptDates = attempts
            var quoteErrors = errors
            for (id, quote) in quotes where pairIDs.contains(id) {
                let previous = cache.quotes[id]
                if let oldMarketAt = previous?.marketAt, let marketAt = quote.marketAt, marketAt < oldMarketAt {
                    quoteErrors[id] = LocalizedMessage("error.olderQuote")
                    continue
                }
                let updated = Quote(
                    value: quote.value,
                    receivedAt: quote.receivedAt,
                    isCalculated: quote.isCalculated,
                    previousValue: previous?.matches(isCalculated: quote.isCalculated, marketIDs: quote.marketIDs) == true
                        ? previous?.value : nil,
                    marketAt: quote.marketAt,
                    marketIDs: quote.marketIDs,
                    receiptSkew: quote.receiptSkew
                )
                cache.quotes[id] = updated
                if vanguardIDs.contains(id), updated.marketAt != nil { cache.vanguardQuote = updated }
            }
            cache.errors = cache.errors.filter { !pairIDs.contains($0.key) }
            for (id, error) in quoteErrors where pairIDs.contains(id) { cache.errors[id] = error }
            if updateMessage, expectedPairs.count == pairIDs.count { cache.message = message }
            cache.lastAttempt = max(cache.lastAttempt ?? .distantPast, attemptedAt)
            return try writeQuotes(cache)
        }
    }

    func readPage() throws -> Int {
        try withLock { try readDerived(Int.self, file: "page.json") ?? 0 }
    }

    func reserveYahooRequest() throws -> Bool {
        try withLock {
            try Task.checkCancellation()
            var budget = try yahooBudget()
            let now = Date()
            guard budget.availableAt <= now else { return false }
            if budget.cancellationRetryAt == nil { budget.usedCancellationRetry = nil }
            budget.lastRequestAt = now
            budget.nextRequestAt = now.addingTimeInterval(YahooRequestBudget.minimumInterval)
            budget.cancellationRetryAt = nil
            try write(budget, file: "yahoo-budget.json")
            return true
        }
    }

    func recordYahooCancellation() throws -> Bool {
        try withLock(completingCancellation: true) {
            let settings = try settingsOnDisk()
            guard try readQuoteCache(for: settings.pairs).vanguardQuote == nil else { return false }
            var budget = try yahooBudget()
            if budget.usedCancellationRetry != true {
                budget.usedCancellationRetry = true
                budget.cancellationRetryAt = Date().addingTimeInterval(YahooRequestBudget.cancellationDelay)
                try write(budget, file: "yahoo-budget.json")
            }
            return true
        }
    }

    func recordYahooFailure(retryAt requestedDate: Date? = nil) throws -> Date {
        try withLock {
            var budget = try yahooBudget()
            let backoff = max(YahooRequestBudget.minimumInterval, budget.backoffSeconds)
            let retryAt = max(min(requestedDate ?? .distantPast, .distantFuture), Date().addingTimeInterval(backoff))
            budget.retryAt = min(.distantFuture, max(budget.retryAt, retryAt))
            budget.backoffSeconds = min(3600, backoff * 2)
            budget.usedCancellationRetry = nil
            budget.cancellationRetryAt = nil
            try write(budget, file: "yahoo-budget.json")
            return budget.retryAt
        }
    }

    func recordYahooSuccess() throws {
        try withLock {
            var budget = try yahooBudget()
            budget.retryAt = .distantPast
            budget.backoffSeconds = YahooRequestBudget.minimumInterval
            budget.usedCancellationRetry = nil
            budget.cancellationRetryAt = nil
            try write(budget, file: "yahoo-budget.json")
        }
    }

    func movePage(delta: Int, pageCount: Int) throws {
        try withLock { try advancePage(delta: delta, count: max(1, pageCount), scope: nil) }
    }

    func movePage(delta: Int, rowsPerPage: Int, scope: WidgetPageScope?) throws {
        try withLock {
            let rows = min(max(rowsPerPage, 1), 6)
            let pairCount = try readSettingsFile().pairs.count
            let count = pairCount == 0 ? 1 : 1 + (pairCount - 1) / rows
            try advancePage(delta: delta.signum(), count: count, scope: scope)
        }
    }

    private func currentPage(scope: WidgetPageScope?) throws -> Int {
        if let scope, let page = try readDerived(Int.self, file: scope.file) { return page }
        return try readDerived(Int.self, file: "page.json") ?? 0
    }

    private func advancePage(delta: Int, count: Int, scope: WidgetPageScope?) throws {
        let page = min(max(0, try currentPage(scope: scope)), count - 1)
        let step = delta % count
        // Reduce before addition so even a migrated extreme index cannot overflow.
        let next: Int
        if step >= 0 {
            next = page >= count - step ? page - (count - step) : page + step
        } else {
            next = page >= -step ? page + step : count + (page + step)
        }
        try write(next, file: scope?.file ?? "page.json")
    }

    func reserveRequest() async throws {
        while true {
            try Task.checkCancellation()
            let delay: TimeInterval = try withLock {
                var budget = try krakenBudget()
                let now = Date()
                if budget.retryAt > now { throw PriceError.rateLimited(min(budget.retryAt, .distantFuture)) }
                // Only the server's retryAt can impose a long wait. A clock adjustment
                // must not turn a two-second local reservation into a permanent delay.
                if budget.nextRequestAt > now.addingTimeInterval(2) {
                    budget.nextRequestAt = now.addingTimeInterval(2)
                    try write(budget, file: "request-budget.json")
                }
                let wait = budget.nextRequestAt.timeIntervalSince(now)
                if wait > 0 { return wait }
                budget.nextRequestAt = now.addingTimeInterval(2)
                try write(budget, file: "request-budget.json")
                return 0
            }
            if delay == 0 { return }
            try await Task.sleep(for: .seconds(delay))
        }
    }

    func recordRateLimit(retryAt requestedDate: Date?) throws -> Date {
        try withLock {
            var budget = try krakenBudget()
            let retryAt = max(min(requestedDate ?? .distantPast, .distantFuture), Date().addingTimeInterval(budget.backoffSeconds))
            budget.retryAt = min(.distantFuture, max(budget.retryAt, retryAt))
            budget.backoffSeconds = min(120, budget.backoffSeconds * 2)
            try write(budget, file: "request-budget.json")
            return budget.retryAt
        }
    }

    func recordRequestSuccess() throws {
        try withLock {
            var budget = try krakenBudget()
            guard budget.retryAt <= Date(), budget.retryAt != .distantPast || budget.backoffSeconds != 15 else { return }
            budget.retryAt = .distantPast
            budget.backoffSeconds = 15
            try write(budget, file: "request-budget.json")
        }
    }

    func beginRefresh() throws -> Int32? {
        let descriptor = try openLock(file: "refresh.lock")
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return descriptor }
        let code = errno
        close(descriptor)
        if code == EWOULDBLOCK { return nil }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    func endRefresh(_ descriptor: Int32) {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    // A widget that waited for the lease can reuse a finished full refresh.
    // An interrupted refresh or a Yahoo-only tick still needs a regular update.
    func completedFullRefresh(_ descriptor: Int32) -> Bool {
        var value: UInt8 = 0
        return pread(descriptor, &value, 1, 0) == 1 && value == 1
    }

    func setCompletedFullRefresh(_ completed: Bool, descriptor: Int32) throws {
        var value: UInt8 = completed ? 1 : 0
        guard pwrite(descriptor, &value, 1, 0) == 1 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private func settingsOnDisk() throws -> AppSettings {
        do { return try read(AppSettings.self, file: "settings.json") ?? AppSettings() }
        catch is DecodingError { throw PriceError.invalidSettings }
    }

    private func commitSettings(_ settings: AppSettings) throws {
        let data = try encode(settings)
        guard try decode(AppSettings.self, from: data) == settings else { throw PriceError.invalidSettings }
        try writeData(data, file: "settings.json")
        // A backup failure must not report a committed edit as failed.
        try? writeData(data, file: "settings-backup.json")
    }

    func canRestoreSettings() throws -> Bool {
        try withLock {
            do { _ = try settingsOnDisk(); return false }
            catch PriceError.invalidSettings {
                return try read(AppSettings.self, file: "settings-backup.json") != nil
            }
        }
    }

    func restoreSettings() throws {
        try withLock {
            guard let raw = try fileData("settings.json") else { throw PriceError.invalidSettings }
            do {
                _ = try decode(AppSettings.self, from: raw)
                return // Another writer already repaired the list.
            } catch is DecodingError {
                guard let backup = try read(AppSettings.self, file: "settings-backup.json") else {
                    throw PriceError.invalidSettings
                }
                try writeData(raw, file: "settings-corrupt-\(UUID().uuidString).json")
                try commitSettings(backup)
            }
        }
    }

    private func readSettingsFile() throws -> AppSettings {
        var settings = try settingsOnDisk()
        var changed = false
        if settings.yahooETFAdded != true {
            if !settings.pairs.contains(where: \.isYahooMarket) {
                var fund = TrackedPair.vanguard
                if settings.pairs.contains(where: { $0.id == fund.id }) { fund.id = UUID() }
                settings.pairs.insert(fund, at: min(3, settings.pairs.count))
            }
            settings.yahooETFAdded = true
            changed = true
        }
        var seen: Set<UUID> = []
        var ambiguous: Set<String> = []
        for index in settings.pairs.indices {
            let id = settings.pairs[index].id
            if !seen.insert(id).inserted {
                ambiguous.insert(id.uuidString)
                let replacement = UUID()
                settings.pairs[index].id = replacement
                seen.insert(replacement)
                changed = true
            }
        }
        if !ambiguous.isEmpty, var cache = try readDerived(QuoteCache.self, file: "quotes.json", cache: decodedQuotes) {
            // A cached value shared by two different rows cannot be attributed to either safely.
            cache.quotes = cache.quotes.filter { !ambiguous.contains($0.key) }
            cache.errors = cache.errors.filter { !ambiguous.contains($0.key) }
            cache.outcomeDates = cache.outcomeDates?.filter { !ambiguous.contains($0.key) }
            cache.attemptDates = cache.attemptDates?.filter { !ambiguous.contains($0.key) }
            try writeQuotes(cache)
        }
        if changed {
            try commitSettings(settings)
        } else if (try? fileData("settings-backup.json")) == nil, let data = try fileData("settings.json") {
            try? writeData(data, file: "settings-backup.json")
        }
        return settings
    }

    private func withLock<T>(completingCancellation: Bool = false, _ body: () throws -> T) throws -> T {
        let descriptor = try openLock(file: "storage.lock")
        defer { close(descriptor) }
        let deadline = ContinuousClock.now.advanced(by: lockTimeout)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK || code == EINTR else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            if !completingCancellation { try Task.checkCancellation() }
            guard ContinuousClock.now < deadline else { throw PriceError.storageBusy }
            usleep(10_000)
        }
        if !completingCancellation { try Task.checkCancellation() }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    private func openLock(file: String) throws -> Int32 {
        let descriptor = open(directory.appendingPathComponent(file).path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return descriptor
    }

    // These files can be reconstructed; settings and provider rate limits must retain their errors.
    private func readDerived<T: Decodable & Sendable>(_ type: T.Type, file: String, cache: DecodedFile<T>? = nil) throws -> T? {
        let data = try fileData(file)
        if let cache, cache.data == data { return cache.value }
        let value: T?
        do {
            value = try data.map { try decode(type, from: $0) }
        } catch is DecodingError {
            value = nil
        }
        cache?.data = data
        cache?.value = value
        return value
    }

    private func fileData(_ file: String) throws -> Data? {
        do {
            return try Data(contentsOf: directory.appendingPathComponent(file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(type, from: data)
    }

    private func read<T: Decodable>(_ type: T.Type, file: String) throws -> T? {
        try fileData(file).map { try decode(type, from: $0) }
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return try encoder.encode(value)
    }

    private func writeHistory(_ history: HistoryCache) throws {
        let data = try write(history, file: "history.json")
        decodedHistory.data = data
        decodedHistory.value = history
    }

    @discardableResult
    private func writeQuotes(_ quotes: QuoteCache) throws -> QuoteCache {
        // The widget decodes milliseconds since 1970. Use the same timestamps in the app,
        // including the rounding from converting Date's reference epoch.
        let data = try write(quotes, file: "quotes.json")
        let committed = try decode(QuoteCache.self, from: data)
        decodedQuotes.data = data
        decodedQuotes.value = committed
        return committed
    }

    @discardableResult
    private func write<T: Encodable>(_ value: T, file: String) throws -> Data {
        let data = try encode(value)
        try writeData(data, file: file)
        return data
    }

    private func writeData(_ data: Data, file: String) throws {
        #if os(iOS)
        try data.write(to: directory.appendingPathComponent(file), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: directory.appendingPathComponent(file), options: .atomic)
        #endif
    }
}
