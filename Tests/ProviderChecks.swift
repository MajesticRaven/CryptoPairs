import Foundation
import os

private final class ProviderFixture: URLProtocol, @unchecked Sendable {
    static let currentBar = Int(Date().timeIntervalSince1970) / 300 * 300
    static let directMarketRecovered = OSAllocatedUnfairLock(initialState: false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let params = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        let pair = params.first { $0.name == "pair" }?.value
        var status = 200
        var headers: [String: String] = [:]
        let body: String
        switch (url.lastPathComponent, pair) {
        case ("AssetPairs", _):
            body = #"{"error":[],"result":{"BAD":null,"INVALID":{"base":"","quote":"USD","altname":"X","status":"online"},"NEAR/ETH":{"base":"NEAR","quote":"ETH","altname":"NEARETH","status":"online"},"ETH/NEAR":{"base":"ETH","quote":"NEAR","altname":"ETHNEAR","status":"online"},"NEAR/USD":{"base":"NEAR","quote":"USD","altname":"NEARUSD","status":"online"},"ETH/USD":{"base":"ETH","quote":"USD","altname":"ETHUSD","status":"online"}}}"#
        case ("Ticker", "NEARETH"):
            body = Self.directMarketRecovered.withLock { $0 }
                ? #"{"error":[],"result":{"NEAR/ETH":{"c":["0.003"]}}}"#
                : #"{"error":["EQuery:Unknown asset pair"]}"#
        case ("Ticker", "ETHNEAR"):
            body = #"{"error":["EQuery:Unknown asset pair"]}"#
        case ("Ticker", "ETHUSD,NEARUSD"):
            body = #"{"error":[],"result":{"ETH/USD":{"c":["2500"]},"NEAR/USD":{"c":["5"]}}}"#
        case ("Ticker", "ETHUSD"):
            body = #"{"error":[],"result":{"ETH/USD":{"c":["2500"]}}}"#
        case ("Ticker", "ONLYOPEN"):
            body = #"{"error":[],"result":{"BTC/USD":{"c":["123"]}}}"#
        case ("Ticker", "TICKERDOWN"):
            status = 500
            body = ""
        case ("OHLC", "ONLYOPEN"):
            body = historyResponse(marketID: "BTC/USD", opens: [Self.currentBar])
        case ("OHLC", "PARTIAL"):
            body = historyResponse(marketID: "BTC/USD", opens: [Self.currentBar - 300, Self.currentBar])
        case ("OHLC", "MALFORMED"):
            let now = Self.currentBar
            body = #"{"error":[],"result":{"BTC/USD":[null,[\#(now - 600),"1","1","1","bad"],[\#(now - 300),"1","1","1","12.5"],[]],"last":0}}"#
        case ("OHLC", "ETHUSD"), ("OHLC", "NEARUSD"), ("OHLC", "NEARETH"):
            let marketID = ["ETHUSD": "ETH/USD", "NEARUSD": "NEAR/USD", "NEARETH": "NEAR/ETH"][pair!]!
            body = historyResponse(marketID: marketID, opens: [Self.currentBar - 300, Self.currentBar])
        case ("OHLC", _):
            let since = Int(params.first { $0.name == "since" }!.value!)!
            let delta = pair == "DELTA"
            precondition(delta == (since > Self.currentBar - 3_600), "Incorrect OHLC window")
            let opens = stride(from: Self.currentBar - 87_000, through: Self.currentBar, by: 300)
            let candles = opens.filter { $0 >= since }.map { opened in
                let value = opened == Self.currentBar ? 999 : (opened % 3_600) / 300 + 1
                return "[\(opened),\"1\",\"1\",\"1\",\"\(value)\",\"1\",\"2\",1]"
            }
            precondition(delta ? candles.count == 5 : candles.count >= 288)
            body = #"{"error":[],"result":{"BTC/USD":[\#(candles.joined(separator: ","))],"last":0}}"#
        case ("Ticker", "THROTTLE"):
            body = #"{"error":["EAPI:Rate limit exceeded"],"result":"unavailable"}"#
        case ("Ticker", "UNAVAILABLE"), ("VWCE.DE", nil):
            status = 503
            headers["Retry-After"] = "7200"
            body = ""
        case ("Ticker", "XBTUSD,ETHUSD,NEARUSD"):
            body = #"{"error":["WMarket:Warning"],"result":{"BTC/USD":{"c":["123.45","1"]},"ETH/USD":null,"NEAR/USD":{"c":{}}}}"#
        default:
            preconditionFailure("Unexpected provider request \(url)")
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func historyResponse(marketID: String, opens: [Int]) -> String {
        let candles = opens.map { "[\($0),\"1\",\"1\",\"1\",\"2\",\"1\",\"2\",1]" }
        return #"{"error":[],"result":{"\#(marketID)":[\#(candles.joined(separator: ","))],"last":0}}"#
    }
}

@main
private struct ProviderChecks {
    static func main() async throws {
        precondition(URLProtocol.registerClass(ProviderFixture.self))
        defer { URLProtocol.unregisterClass(ProviderFixture.self) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        func api() throws -> KrakenAPI {
            // Each scenario starts with a fresh persisted backoff and request budget.
            KrakenAPI(store: try SharedStore(directory: directory.appendingPathComponent(UUID().uuidString)))
        }
        func btc(_ alias: String) -> Market {
            Market(id: "BTC/USD", base: "BTC", quote: "USD", requestName: alias)
        }

        let empty = try await api().fetchPrices(markets: [])
        precondition(empty.isEmpty)
        let tickers = try await api().fetchPrices(markets: [
            btc("XBTUSD"), Market(id: "ETH/USD", base: "ETH", quote: "USD", requestName: "ETHUSD"),
            Market(id: "NEAR/USD", base: "NEAR", quote: "USD", requestName: "NEARUSD")
        ])
        precondition(tickers == ["BTC/USD": Decimal(string: "123.45")!])
        let full = try await api().fetchHistory(market: btc("FULL"))
        let current = Date(timeIntervalSince1970: TimeInterval(ProviderFixture.currentBar))
        var previous = Array(full.points.dropLast(2))
        let corrected = previous.removeLast()
        previous.append(HistoryPoint(date: corrected.date, value: 999))
        let cache = MarketHistory(points: previous, fetchedAt: corrected.date)
        let delta = try await api().fetchHistory(market: btc("DELTA"), previous: cache)
        precondition(delta.points == full.points && delta.points.last?.date == current)
        precondition(delta.points.allSatisfy { $0.value != 999 }, "Unclosed or superseded candle")
        let short = MarketHistory(points: Array(previous.suffix(1)), fetchedAt: corrected.date)
        let recovered = try await api().fetchHistory(market: btc("INCOMPLETE"), previous: short)
        precondition(recovered.points == full.points)
        let partial = try await api().fetchHistory(market: btc("PARTIAL"), previous: short)
        precondition(partial.points.first == short.points.first && partial.points.last?.date == current)
        let valid = try await api().fetchHistory(market: btc("MALFORMED"))
        precondition(valid.points == [HistoryPoint(date: current, value: Decimal(25) / 2)])

        try await checkHistoryIndependence(api: api(), market: btc("TICKERDOWN"))
        try await checkHistoryIndependence(api: api(), market: btc("THROTTLE"))
        try await checkIncompleteOHLC(api: api(), market: btc("ONLYOPEN"))
        try await checkAlternateRoute(api: api())
        try await checkWidgetCatalogRecovery(api: api())

        for alias in ["THROTTLE", "UNAVAILABLE"] {
            let provider = try api()
            do {
                _ = try await provider.fetchPrices(markets: [btc(alias)])
                preconditionFailure("Expected a provider cooldown")
            } catch PriceError.rateLimited(let date) {
                let snapshot = try provider.store.readSnapshot()
                precondition(snapshot.retryAt.timeIntervalSinceNow > 0)
                if alias == "UNAVAILABLE" { precondition(date.timeIntervalSinceNow > 7_100) }
            }
        }
        do {
            _ = try await YahooAPI.shared.fetchPrice()
            preconditionFailure("Expected Yahoo cooldown")
        } catch PriceError.yahooRateLimited(let date) {
            precondition((date?.timeIntervalSinceNow ?? 0) > 7_100)
        }
        print("Passed ticker and OHLC recovery, catalog and fallback routing, and provider backoff.")
    }

    private static func checkHistoryIndependence(api: KrakenAPI, market: Market) async throws {
        let store = api.store
        let pair = TrackedPair(base: market.base, quote: market.quote)
        try store.saveSettings(AppSettings(pairs: [pair]))
        try store.saveCatalog(MarketCatalog(fetchedAt: Date(), markets: [market]))
        let quote = Quote(value: 101, receivedAt: Date(), isCalculated: false)
        try store.saveQuotes([pair.id.uuidString: quote], for: [pair], errors: [:], message: nil, attemptedAt: Date())
        try await PriceRefresh(store: store).refresh(updateCatalog: true, historyPair: pair)
        let snapshot = try store.readSnapshot()
        precondition(snapshot.cache.quotes[pair.id.uuidString]?.value == 101)
        precondition(snapshot.cache.errors[pair.id.uuidString] != nil)
        if market.requestName == "THROTTLE" {
            precondition(snapshot.history.markets.isEmpty && snapshot.retryAt > Date())
        } else {
            precondition(snapshot.history.markets[market.id]?.points.isEmpty == false)
        }
    }

    private static func checkIncompleteOHLC(api: KrakenAPI, market: Market) async throws {
        let pair = TrackedPair(base: market.base, quote: market.quote)
        let store = api.store
        try store.saveSettings(AppSettings(pairs: [pair]))
        try store.saveCatalog(MarketCatalog(fetchedAt: Date(), markets: [market]))
        let points = [
            HistoryPoint(date: Date().addingTimeInterval(-1500), value: 100),
            HistoryPoint(date: Date().addingTimeInterval(-1200), value: 110)
        ]
        try store.saveHistory(MarketHistory(points: points, fetchedAt: Date().addingTimeInterval(-600)), for: market.id)
        let saved = try store.readHistory().markets[market.id]!
        try await PriceRefresh(store: store).refresh(updateCatalog: true, historyPair: pair)
        let history = try store.readHistory().markets[market.id]!
        precondition(history.points == saved.points && history.fetchedAt == saved.fetchedAt)
        precondition(history.error != nil && (history.retryAt ?? .distantPast) > Date())
        precondition(history.shouldRefresh(at: Date().addingTimeInterval(121)))
    }

    private static func checkAlternateRoute(api: KrakenAPI) async throws {
        let pair = TrackedPair(base: "NEAR", quote: "ETH")
        let key = pair.id.uuidString
        let store = api.store
        try store.saveSettings(AppSettings(pairs: [pair]))
        try store.saveCatalog(await api.fetchCatalog())
        let quote = Quote(value: Decimal(string: "0.001")!, receivedAt: Date(), isCalculated: false)
        try store.saveQuotes([key: quote], for: [pair], errors: [:], message: nil, attemptedAt: Date())
        let refresher = PriceRefresh(store: store)
        try await refresher.refresh(updateCatalog: true, historyPair: pair)
        let snapshot = try store.readSnapshot()
        let catalog = snapshot.catalog!
        precondition(catalog.markets.count == 4 && !catalog.assets.contains(""))
        precondition(catalog.unavailableTickerIDs == ["NEAR/ETH", "ETH/NEAR"])
        precondition(catalog.route(for: pair)?.marketIDs == ["NEAR/USD", "ETH/USD"])
        precondition(snapshot.cache.quotes[key]?.value == Decimal(string: "0.002"))
        precondition(snapshot.cache.quotes[key]?.isCalculated == true && snapshot.cache.errors[key] == nil)
        precondition(catalog.route(for: pair)?.history(from: snapshot.history.markets).count == 1)

        ProviderFixture.directMarketRecovered.withLock { $0 = true }
        defer { ProviderFixture.directMarketRecovered.withLock { $0 = false } }
        try await refresher.refresh(updateCatalog: true, historyPair: pair)
        let waiting = try store.readSnapshot()
        precondition(waiting.cache.quotes[key]?.isCalculated == true)
        precondition(waiting.catalog?.unavailableTickerIDs == ["NEAR/ETH", "ETH/NEAR"])
        try store.saveCatalog(catalog.withAvailability(unavailable: catalog.unavailableTickerIDs, retryAt: .distantPast))
        try await refresher.refresh(updateCatalog: true, historyPair: pair)
        let repaired = try store.readSnapshot()
        precondition(repaired.catalog?.unavailableTickerIDs == ["ETH/NEAR"])
        precondition(repaired.catalog?.route(for: pair)?.marketIDs == ["NEAR/ETH"])
        precondition(repaired.cache.quotes[key]?.value == Decimal(string: "0.003"))
        precondition(repaired.cache.quotes[key]?.isCalculated == false)
    }

    private static func checkWidgetCatalogRecovery(api: KrakenAPI) async throws {
        let pair = TrackedPair(base: "ETH", quote: "USD")
        let store = api.store
        try store.saveSettings(AppSettings(pairs: [pair]))
        try Data("{".utf8).write(to: store.directory.appendingPathComponent("catalog.json"))
        try await PriceRefresh(store: store).refresh(updateCatalog: false, reuseInFlight: true)
        let snapshot = try store.readSnapshot()
        precondition(snapshot.catalog?.route(for: pair)?.marketIDs == ["ETH/USD"])
        precondition(snapshot.cache.quotes[pair.id.uuidString]?.value == 2500)

        let expired = Date().addingTimeInterval(-172_800)
        let market = Market(id: "ETH/USD", base: "ETH", quote: "USD", requestName: "ETHUSD")
        try store.saveCatalog(MarketCatalog(fetchedAt: expired, markets: [market]))
        let oldDate = try store.readCatalog()?.fetchedAt
        try await PriceRefresh(store: store).refresh(updateCatalog: false, reuseInFlight: true)
        let cached = try store.readSnapshot()
        precondition(cached.catalog?.fetchedAt == oldDate && cached.cache.quotes[pair.id.uuidString]?.previousValue == 2500)
    }
}
