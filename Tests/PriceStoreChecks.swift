import Darwin
import Foundation

private final class QuoteFixture: URLProtocol, @unchecked Sendable {
    private final class Counts: @unchecked Sendable {
        let lock = NSLock()
        var tickers = 0
        var histories: [String] = []
    }

    private static let counts = Counts()
    static var tickerCount: Int { counts.lock.withLock { counts.tickers } }
    static var histories: [String] { counts.lock.withLock { counts.histories } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "api.kraken.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let body: String
        switch url.lastPathComponent {
        case "Ticker":
            Self.counts.lock.withLock { Self.counts.tickers += 1 }
            body = #"{"error":[],"result":{"ETHUSD":{"c":["2500"]},"NEARUSD":{"c":["5"]}}}"#
        case "OHLC":
            let pair = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "pair" }!.value!
            Self.counts.lock.withLock { Self.counts.histories.append(pair) }
            let now = Int(Date().timeIntervalSince1970) / 300 * 300
            body = #"{"error":[],"result":{"\#(pair)":[[\#(now - 300),"5","5","5","5"],[\#(now),"5","5","5","5"]]}}"#
        default:
            preconditionFailure("Unexpected network request: \(url)")
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class YahooRecoveryFixture: URLProtocol, @unchecked Sendable {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var requests = 0
    }

    private static let state = State()
    static var requests: Int { state.lock.withLock { state.requests } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "query1.finance.yahoo.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let requestNumber = Self.state.lock.withLock {
            Self.state.requests += 1
            return Self.state.requests
        }
        // The first request stays in flight until the test backgrounds the app.
        if requestNumber == 1 { return }
        let timestamp = Int(Date().timeIntervalSince1970) - 60
        let payload = #"{"chart":{"error":null,"result":[{"meta":{"symbol":"VWCE.DE","currency":"EUR","regularMarketPrice":172.86,"regularMarketTime":\#(timestamp)}}]}}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main
private struct PriceStoreChecks {
    @MainActor
    static func main() async throws {
        precondition(URLProtocol.registerClass(QuoteFixture.self))
        defer { URLProtocol.unregisterClass(QuoteFixture.self) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try SharedStore(directory: directory)
        let pair = TrackedPair(base: "ETH", quote: "USD")
        try files.saveSettings(AppSettings(pairs: [pair], refreshInterval: 0))
        let now = Date()
        let market = Market(id: "ETHUSD", base: "ETH", quote: "USD", requestName: "ETHUSD")
        try files.saveCatalog(MarketCatalog(fetchedAt: now, markets: [market]))
        try files.saveHistory(MarketHistory(points: [HistoryPoint(date: now, value: 2500)], fetchedAt: now),
                              for: market.id)

        // Hold the storage lock as though the widget were committing a snapshot.
        // The main actor must be able to deactivate the app before the read completes.
        let fd = open(directory.appendingPathComponent("storage.lock").path, O_RDWR)
        precondition(fd >= 0 && flock(fd, LOCK_EX) == 0)
        let watchdog = Task.detached {
            defer { close(fd) }
            do {
                try await Task.sleep(for: .seconds(5))
                return true
            } catch {
                return false
            }
        }
        let store = PriceStore(directory: directory)
        store.setActive(true)
        precondition(!store.isReady)
        store.setActive(false)
        watchdog.cancel()
        let timedOut = await watchdog.value
        precondition(!timedOut, "Reading the shared store blocked the main actor")
        try await Task.sleep(for: .milliseconds(50))
        precondition(!store.isReady && QuoteFixture.tickerCount == 0, "Inactive load published stale state")

        store.setActive(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !store.isReady || store.isRefreshing {
            precondition(ContinuousClock.now < deadline, "Could not open test store: \(String(describing: store.storageError))")
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(store.cache.quotes[pair.id.uuidString]?.value == 2500 && QuoteFixture.tickerCount == 1)
        let unchanged = await store.savePair(pair)
        precondition(unchanged == nil && !store.isRefreshing, "Saving an unchanged pair restarted refresh")
        await store.refreshHistory(for: pair, ifNeeded: true)
        precondition(QuoteFixture.tickerCount == 1, "Opening a fresh chart triggered another ticker request")
        await store.refreshHistory(for: pair)
        precondition(QuoteFixture.tickerCount == 2, "Explicit refresh failed to request a quote")

        // An accepted write must complete even when its caller is canceled or the scene leaves the screen.
        let saveLock = open(directory.appendingPathComponent("storage.lock").path, O_RDWR)
        precondition(saveLock >= 0 && flock(saveLock, LOCK_EX) == 0)
        let unlock = Task.detached {
            defer { close(saveLock) }
            do {
                try await Task.sleep(for: .seconds(5))
                return true
            } catch { return false }
        }
        let saving = Task { await store.savePair(.vanguard) }
        let saveDeadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !store.isSavingSettings {
            precondition(ContinuousClock.now < saveDeadline, "Save did not yield to the main actor")
            await Task.yield()
        }
        store.setActive(false)
        saving.cancel()
        let interval = Task { await store.setRefreshInterval(60) }
        unlock.cancel()
        let blocked = await unlock.value
        precondition(!blocked, "Settings write blocked the main actor")
        let saveError = await saving.value
        let intervalError = await interval.value
        let saved = try files.readSettings()
        precondition(saveError == nil && intervalError == nil)
        precondition(saved.pairs == [pair, .vanguard] && saved.refreshInterval == 60)

        let inverse = TrackedPair(base: "USD", quote: "ETH")
        let inverseError = await store.savePair(inverse)
        precondition(inverseError == nil)
        // Both gestures reference the visible [ETH/USD, VWCE, USD/ETH].
        store.deletePairs(at: IndexSet(integer: 0))
        store.movePairs(from: IndexSet(integer: 2), to: 1)
        while store.isSavingSettings { await Task.yield() }
        let reordered = try files.readSnapshot()
        precondition(reordered.settings.pairs == [inverse, .vanguard])
        precondition(reordered.cache.quotes[pair.id.uuidString] == nil)
        precondition(QuoteFixture.tickerCount == 2, "A background commit started a request")

        _ = try files.reserveYahooRequest()
        let foregroundSave = Task { await store.setRefreshInterval(0) }
        await Task.yield()
        store.setActive(true)
        let foregroundError = await foregroundSave.value
        let foregroundDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while store.cache.quotes[inverse.id.uuidString] == nil || store.isRefreshing {
            precondition(ContinuousClock.now < foregroundDeadline, "Foreground reload did not finish")
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(foregroundError == nil && store.settings.refreshInterval == 0)
        precondition(store.settings.pairs == [inverse, .vanguard])
        store.setActive(false)

        // An I/O failure must reach the editor without acknowledging the new setting.
        let settingsFile = directory.appendingPathComponent("settings.json")
        try FileManager.default.removeItem(at: settingsFile)
        try FileManager.default.createDirectory(at: settingsFile, withIntermediateDirectories: false)
        let error = await store.setRefreshInterval(15)
        precondition(error != nil && !store.isReady && store.settings.refreshInterval == 0)
        try await checkCommittedSettingsReadFailure()
        try await checkYahooRecovery()
        try await checkProgressAndPolling()
        print("Passed activation, writes, cancellation, chart reuse, early prices, polling, I/O failure and Yahoo recovery.")
    }

    @MainActor
    private static func checkProgressAndPolling() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = try SharedStore(directory: dir)
        let pairs = ["ETH", "NEAR"].map { TrackedPair(base: $0, quote: "USD") }
        let markets = pairs.map { Market(id: $0.base + "USD", base: $0.base, quote: "USD", requestName: $0.base + "USD") }
        try files.saveSettings(AppSettings(pairs: pairs, refreshInterval: 0))
        try files.saveCatalog(MarketCatalog(fetchedAt: Date(), markets: markets))
        let before = QuoteFixture.tickerCount
        var store: PriceStore? = PriceStore(directory: dir)
        weak let released = store
        store?.setActive(true)
        try await waitFor { store?.cache.quotes.count == 2 }
        precondition(store?.isRefreshing == true && store?.history.markets.isEmpty == true,
                     "Ticker results must be visible while waiting for the first OHLC request")
        try await waitFor { store?.isRefreshing == false }
        let initialCache = store?.cache
        precondition(store?.marketCount == 2 && QuoteFixture.histories == ["ETHUSD"])
        await store?.refreshHistory(for: pairs[1], ifNeeded: true)
        precondition(QuoteFixture.histories == ["ETHUSD", "NEARUSD"] && store?.history.markets.count == 2)
        precondition(store?.cache == initialCache && QuoteFixture.tickerCount == before + 1,
                     "Loading candles must not request prices or reset the movement baseline")
        let error = await store?.setRefreshInterval(5)
        precondition(error == nil)
        if store?.isLowPowerMode == false {
            try await waitFor { QuoteFixture.tickerCount == before + 2 && store?.isRefreshing == false }
            precondition(QuoteFixture.histories.count == 2)
        }
        try await Task.sleep(for: .milliseconds(50))
        store = nil
        try await waitFor { released == nil }
    }

    @MainActor
    private static func checkCommittedSettingsReadFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try SharedStore(directory: directory)
        try files.saveSettings(AppSettings(pairs: [], refreshInterval: 0))
        _ = try files.reserveYahooRequest()
        let historyFile = directory.appendingPathComponent("history.json")
        try Data(#"{"markets":{}}"#.utf8).write(to: historyFile)
        let store = PriceStore(directory: directory)
        defer { store.setActive(false) }
        store.setActive(true)
        try await waitFor { store.isReady }
        precondition(chmod(historyFile.path, 0) == 0)
        defer { _ = chmod(historyFile.path, S_IRUSR | S_IWUSR) }

        let error = await store.savePair(.vanguard)
        let committed = try files.readSettings()
        precondition(error == nil && committed.pairs == [.vanguard] && store.settings == committed)
        precondition(!store.isReady && store.storageError != nil && store.cache.quotes.isEmpty)
        precondition(chmod(historyFile.path, S_IRUSR | S_IWUSR) == 0)
        store.retryStorage()
        try await waitFor { store.isReady }
        precondition(store.settings == committed)
    }

    @MainActor
    private static func checkYahooRecovery() async throws {
        precondition(URLProtocol.registerClass(YahooRecoveryFixture.self))
        defer { URLProtocol.unregisterClass(YahooRecoveryFixture.self) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try SharedStore(directory: directory)
        let pair = TrackedPair.vanguard
        try files.saveSettings(AppSettings(pairs: [pair], refreshInterval: 0))
        let store = PriceStore(directory: directory)
        defer { store.setActive(false) }
        store.setActive(true)
        try await waitFor { YahooRecoveryFixture.requests == 1 }
        store.setActive(false)
        store.setActive(true)
        try await waitFor { store.cache.errors[pair.id.uuidString] != nil && !store.isRefreshing }
        precondition(store.yahooNextRequestAt.timeIntervalSinceNow > 0 && store.yahooNextRequestAt.timeIntervalSinceNow <= 5,
                     "Foreground reload must see the shorter cancellation deadline")
        await store.refreshNow()
        precondition(YahooRecoveryFixture.requests == 1)
        try await Task.sleep(for: .seconds(max(0, store.yahooNextRequestAt.timeIntervalSinceNow) + 0.05))
        await store.refreshNow()
        guard let quote = store.cache.quotes[pair.id.uuidString], quote.marketAt != nil else {
            preconditionFailure("First VWCE quote was not recovered after cancellation")
        }
        precondition(YahooRecoveryFixture.requests == 2 && store.cache.errors[pair.id.uuidString] == nil)
        precondition(store.yahooNextRequestAt.timeIntervalSinceNow > 1700)

        store.deletePairs(at: IndexSet(integer: 0))
        try await waitFor { store.settings.pairs.isEmpty && !store.isSavingSettings }
        let replacement = TrackedPair(base: pair.base, quote: pair.quote, source: pair.source)
        let saveError = await store.savePair(replacement)
        await store.refreshNow()
        precondition(saveError == nil && store.cache.quotes[replacement.id.uuidString] == quote)
        precondition(YahooRecoveryFixture.requests == 2, "Re-adding VWCE must reuse the price during cooldown")
    }

    @MainActor
    private static func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Timed out waiting for PriceStore")
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
