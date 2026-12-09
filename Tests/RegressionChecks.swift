import Darwin
import Foundation

// Run on macOS with the command in README.md. All HTTP responses are local fixtures.
private final class QuoteFixture: URLProtocol, @unchecked Sendable {
    static let tradeTime = 1_700_000_000
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let body: String
        switch url.lastPathComponent {
        case "AssetPairs":
            body = #"{"error":[],"result":{"ETHUSD":{"base":"ETH","quote":"USD","altname":"ETHUSD","status":"online"}}}"#
        case "Ticker":
            body = #"{"error":["WMarket:Warning"],"result":{"ETHUSD":{"c":["2500.25"]},"BTCUSD":{"c":["65000oops"]}}}"#
        case "VWCE.DE":
            body = #"{"chart":{"error":null,"result":[{"meta":{"symbol":"VWCE.DE","currency":"EUR","regularMarketPrice":158.72,"regularMarketTime":\#(Self.tradeTime)}}]}}"#
        default:
            preconditionFailure("Unexpected request to \(url)")
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main
private struct RegressionChecks {
    static func main() async throws {
        precondition(URLProtocol.registerClass(QuoteFixture.self))
        defer { URLProtocol.unregisterClass(QuoteFixture.self) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        let pair = TrackedPair(base: "ETH", quote: "USD")

        try store.saveSettings(AppSettings(pairs: []))
        try await PriceRefresh(store: store).refresh(updateCatalog: true, loadMissingCatalog: true)
        let catalog = try store.readCatalog()
        precondition(catalog?.route(for: pair)?.marketIDs == ["ETHUSD"], "Editor could not create its initial catalog")

        let bitcoin = Market(id: "BTCUSD", base: "BTC", quote: "USD", requestName: "BTCUSD")
        let values = try await KrakenAPI(store: store).fetchPrices(markets: catalog!.markets + [bitcoin])
        precondition(values == ["ETHUSD": Decimal(string: "2500.25")!], "Expected only the valid ticker")

        let now = Date()
        let settings = AppSettings(pairs: [pair, .vanguard])
        checkSchedule(settings, now: now)
        try store.saveSettings(settings)
        let quote = Quote(value: 2500, receivedAt: now, isCalculated: false)
        try store.saveQuotes([pair.id.uuidString: quote], for: [pair], errors: [:], message: nil, attemptedAt: now)
        try Data("{".utf8).write(to: directory.appendingPathComponent("history.json"))
        let snapshot = try store.readSnapshot()
        precondition(snapshot.settings == settings && snapshot.cache.quotes[pair.id.uuidString]?.value == 2500)
        precondition(snapshot.history.markets.isEmpty, "History must be rebuilt after a decoding error")
        try await checkMixedProviders(store, cryptoPair: pair)

        try store.saveSettings(AppSettings(pairs: []))
        try store.saveQuotes([:], for: [pair], errors: [pair.id.uuidString: LocalizedMessage("old error")],
                             message: LocalizedMessage("old error"),
                             attemptedAt: now.addingTimeInterval(30))
        let cache = try store.readCache()
        precondition(cache.quotes.isEmpty && cache.errors.isEmpty && cache.message == nil)
        let closes = [HistoryPoint(date: now.addingTimeInterval(-86_400), value: 2500),
                      HistoryPoint(date: now, value: 2500)]
        let history = PriceHistory(points: closes, quote: nil, now: now)
        precondition(history.movement == .unchanged && history.changeText() == "0%")
        let amount = Decimal(string: "12345.67")!
        for input in [PriceFormat.value(amount), "12 345,67", "12\u{202f}345.67"] {
            precondition(PriceFormat.quantity(input) == amount, "Cannot paste formatted amount")
        }
        for input in ["1 2", "12 34,56", "12,345 678", ".", "1,2.3", "12345678901234567890123456789"] {
            precondition(PriceFormat.quantity(input) == nil)
        }
        precondition(PriceFormat.quantity(".5") == Decimal(1) / 2 && PriceFormat.quantity("0,") == 0)
        try await checkConcurrentPairEdits(store)
        try checkFailedSettingsCommit(store)
        print("Passed quote validation, concurrent and failed pair edits, provider isolation, cache recovery and flat history.")
    }

    private static func checkFailedSettingsCommit(_ store: SharedStore) throws {
        let eth = TrackedPair(base: "ETH", quote: "USD")
        let btc = TrackedPair(id: eth.id, base: "BTC", quote: "USD")
        let settings = AppSettings(pairs: [eth])
        let edited = AppSettings(pairs: [btc])
        let now = Date()
        try store.saveSettings(settings)
        let point = HistoryPoint(date: now, value: 2500)
        try store.saveHistory(MarketHistory(points: [point], fetchedAt: now), for: "ETHUSD")
        let quote = Quote(value: 2500, receivedAt: now, isCalculated: false)
        // Simulate a cache created by the previous app version, before quote ownership was written.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let cacheFile = store.directory.appendingPathComponent("quotes.json")
        try encoder.encode(QuoteCache(quotes: [eth.id.uuidString: quote])).write(to: cacheFile, options: .atomic)

        let settingsFile = store.directory.appendingPathComponent("settings.json").path
        precondition(chflags(settingsFile, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(settingsFile, 0) }
        do {
            try store.saveSettings(edited)
            preconditionFailure("Immutable settings file accepted a replacement")
        } catch is CocoaError {}
        let unchanged = try store.readSnapshot()
        precondition(unchanged.settings == settings && unchanged.cache.quotes[eth.id.uuidString]?.value == 2500)
        precondition(unchanged.history.markets["ETHUSD"]?.points.count == 1)
        precondition(chflags(settingsFile, 0) == 0)

        let historyFile = store.directory.appendingPathComponent("history.json").path
        precondition(chflags(historyFile, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(historyFile, 0) }
        try store.saveSettings(edited)
        let committed = try store.readSnapshot()
        precondition(committed.settings == edited && committed.cache.quotes[btc.id.uuidString] == nil)
        try store.saveSettings(settings)
        let returned = try store.readSnapshot()
        precondition(returned.cache.quotes[eth.id.uuidString] == nil, "Editing a symbol twice revived its retired quote")
    }

    private static func checkConcurrentPairEdits(_ store: SharedStore) async throws {
        let id = UUID()
        let eth = TrackedPair(id: id, base: "ETH", quote: "USD")
        let btc = TrackedPair(id: id, base: "BTC", quote: "USD")
        try store.saveSettings(AppSettings(pairs: [eth]))
        let widget = try SharedStore(directory: store.directory)
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            tasks.addTask {
                for i in 0..<80 {
                    try store.saveSettings(AppSettings(pairs: [i.isMultiple(of: 2) ? btc : eth]))
                }
            }
            tasks.addTask {
                for i in 0..<80 {
                    let pair = i.isMultiple(of: 2) ? eth : btc
                    let quote = Quote(value: pair == eth ? 2500 : 65000, receivedAt: Date(), isCalculated: false)
                    try widget.saveQuotes([id.uuidString: quote], for: [pair], errors: [:], message: nil,
                                          attemptedAt: quote.receivedAt)
                }
            }
            tasks.addTask {
                for _ in 0..<100 {
                    let snapshot = try widget.readSnapshot()
                    if let value = snapshot.cache.quotes[id.uuidString]?.value {
                        precondition(value == (snapshot.settings.pairs == [eth] ? 2500 : 65000),
                                     "The widget showed a quote belonging to the pair before editing")
                    }
                }
            }
            try await tasks.waitForAll()
        }
    }

    private static func checkMixedProviders(_ store: SharedStore, cryptoPair: TrackedPair) async throws {
        let etfID = TrackedPair.vanguard.id.uuidString
        let cryptoID = cryptoPair.id.uuidString
        // Kraken is cooling down while Yahoo is available.
        _ = try store.recordRateLimit(retryAt: Date().addingTimeInterval(3600))
        try await PriceRefresh(store: store).refresh(updateCatalog: false)
        let app = try store.readSnapshot()
        guard let etf = app.cache.quotes[etfID] else { preconditionFailure("Missing Yahoo price during Kraken pause") }
        precondition(etf.value == Decimal(string: "158.72")!)
        precondition(etf.marketAt == Date(timeIntervalSince1970: TimeInterval(QuoteFixture.tradeTime)))
        precondition(app.cache.errors[cryptoID] != nil && app.cache.quotes[cryptoID]?.value == 2500)

        let widget = try SharedStore(directory: store.directory)
        try await PriceRefresh(store: widget).refresh(updateCatalog: false, includeKraken: false)
        let next = try widget.readSnapshot()
        precondition(next.yahooNextRequestAt == app.yahooNextRequestAt)
        precondition(next.cache.quotes[etfID] == etf && next.cache.lastAttempt == app.cache.lastAttempt)

        // A later HTTP response carrying an older trade must not rewind the price in the widget.
        let later = etf.receivedAt.addingTimeInterval(10)
        let stale = Quote(value: 157, receivedAt: later, isCalculated: false,
                          marketAt: etf.marketAt!.addingTimeInterval(-60))
        try widget.saveQuotes([etfID: stale], for: [.vanguard], errors: [:], message: nil,
                              attemptedAt: later, updateMessage: false)
        let cached = try store.readCache()
        precondition(cached.quotes[etfID] == etf && cached.errors[etfID] != nil && cached.errors[cryptoID] != nil)
    }

    private static func checkSchedule(_ settings: AppSettings, now: Date) {
        let lastKraken = now.addingTimeInterval(-10)
        let yahooAt = now.addingTimeInterval(3)
        let krakenAt = lastKraken.addingTimeInterval(60)
        let next = settings.nextRefreshDate(interval: 60, krakenRetryAt: .distantPast, yahooNextRequestAt: yahooAt,
                                            now: now, lastKrakenRefresh: lastKraken)
        precondition(next == yahooAt)
        let afterYahoo = settings.nextRefreshDate(interval: 60, krakenRetryAt: .distantPast,
                                                  yahooNextRequestAt: yahooAt.addingTimeInterval(1800),
                                                  now: yahooAt, lastKrakenRefresh: lastKraken)
        precondition(afterYahoo == krakenAt, "An ETF refresh must preserve the Kraken deadline")
    }
}
