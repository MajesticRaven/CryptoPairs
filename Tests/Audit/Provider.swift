import Foundation
import os

// One script at a time. Any unexpected request (including a retry) fails locally.
final class AuditProvider: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        let endpoint: String
        let pairs: Set<String>
        let body: String?
        let status: Int

        init(_ endpoint: String, _ pairs: Set<String> = [], body: String?, status: Int = 200) {
            self.endpoint = endpoint
            self.pairs = pairs
            self.body = body
            self.status = status
        }

        static func ticker(_ requests: [String], missing: Set<String> = [], value: String = "25") -> Reply {
            let rows = requests.filter { !missing.contains($0) }.map { #""\#($0)":{"c":["\#(value)"]}"# }
            return Reply("Ticker", Set(requests), body: #"{"error":[],"result":{\#(rows.joined(separator: ","))}}"#)
        }

        static func candles(_ market: String, age: Int = 0) -> Reply {
            let bar = Int(Date().timeIntervalSince1970) / 300 * 300 - age
            return Reply("OHLC", [market], body: #"{"error":[],"result":{"\#(market)":[[\#(bar-300),"1","2","1","42"],[\#(bar),"1","2","1","99"]]}}"#)
        }

        static func yahoo(trade: Int = 1_700_000_000) -> Reply {
            Reply("VWCE.DE", body: #"{"chart":{"error":null,"result":[{"meta":{"symbol":"VWCE.DE","currency":"EUR","regularMarketPrice":155,"regularMarketTime":\#(trade)}}]}}"#)
        }
    }

    private static let script = OSAllocatedUnfairLock(initialState: [Reply]())
    static var remaining: Int { script.withLock { $0.count } }
    static func finished() { precondition(remaining == 0, "Some expected requests never ran") }
    static func expect(_ replies: [Reply]) {
        finished()
        script.withLock { $0 = replies }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems ?? []
        let pairs = items.first { $0.name == "pair" }?.value?.components(separatedBy: ",") ?? []
        let reply = Self.script.withLock { pending in
            precondition(!pending.isEmpty, "Unexpected \(url.lastPathComponent) \(pairs)")
            return pending.removeFirst()
        }
        precondition(url.lastPathComponent == reply.endpoint && pairs.count == reply.pairs.count && Set(pairs) == reply.pairs,
                     "Expected \(reply.endpoint) \(reply.pairs), got \(url.lastPathComponent) \(pairs)")
        guard let body = reply.body else { return } // Hold open for cancellation.
        let headers = reply.status == 429 ? ["Retry-After": "7200"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension AuditChecks {
    static func checkBudgets(_ kraken: SharedStore, _ yahoo: SharedStore) async throws {
        for (store, isKraken) in [(kraken, true), (yahoo, false)] {
            let reader = try SharedStore(directory: store.directory)
            let fund = TrackedPair.vanguard
            let blocked = isKraken ? btc : fund
            let healthy = isKraken ? fund : btc
            let blockedID = blocked.id.uuidString
            let healthyID = healthy.id.uuidString
            let pairs = [btc, fund]
            try store.saveSettings(AppSettings(pairs: pairs))
            let old = Quote(value: 10, receivedAt: now, isCalculated: false, marketAt: isKraken ? nil : now)
            try store.saveQuotes([blockedID: old], for: [blocked], errors: [:], message: nil, attemptedAt: now)
            let budget = store.directory.appendingPathComponent(isKraken ? "request-budget.json" : "yahoo-budget.json")
            let broken = Data("{".utf8)
            try broken.write(to: budget)
            let refresh = PriceRefresh(store: store)
            if isKraken {
                AuditProvider.expect([.yahoo()])
                try await refresh.refresh(updateCatalog: true, includeKraken: true, loadMissingCatalog: false)
            } else {
                try store.saveCatalog(MarketCatalog(fetchedAt: Date(), markets: [market]))
                AuditProvider.expect([.ticker([market.id]), .candles(market.id)])
                try await refresh.refresh(updateCatalog: true)
            }
            AuditProvider.finished()
            try await refresh.refreshHistory(for: btc)
            for instance in [reader, store] {
                let snapshot = try instance.readSnapshot()
                precondition(snapshot.krakenBlocked == isKraken && snapshot.yahooBlocked != isKraken)
                precondition(snapshot.cache.quotes[blockedID] == old && snapshot.cache.errors[blockedID] != nil)
                precondition(snapshot.cache.quotes[healthyID]?.value == (isKraken ? 155 : 25))
                precondition(snapshot.cache.errors[healthyID] == nil)
                do {
                    if isKraken { try await instance.reserveRequest() }
                    else { _ = try instance.reserveYahooRequest() }
                    preconditionFailure("Damaged budget unexpectedly allowed a request")
                } catch PriceError.krakenBudget where isKraken { }
                  catch PriceError.yahooBudget where !isKraken { }
            }
            let bytes = try Data(contentsOf: budget)
            precondition(bytes == broken)
            let valid = Data(#"{"nextRequestAt":0,"retryAt":0,"backoffSeconds":1800}"#.utf8)
            try valid.write(to: budget)
            if isKraken {
                try store.saveCatalog(MarketCatalog(fetchedAt: Date(), markets: [market]))
                AuditProvider.expect([.ticker([market.id]), .candles(market.id)])
            } else {
                AuditProvider.expect([.yahoo(trade: 1_700_000_001)])
            }
            try await refresh.refresh(updateCatalog: true, includeKraken: isKraken)
            AuditProvider.finished()
            let repaired = try reader.readSnapshot()
            precondition(!repaired.krakenBlocked && !repaired.yahooBlocked && repaired.cache.errors.isEmpty)
            precondition(repaired.cache.quotes[blockedID]?.previousValue == 10)
        }
        print("Passed 03 independent budgets, blocked provider, preserved bytes and repair.")
    }

    static func checkCatalog(_ store: SharedStore) async throws {
        let btcRow = #""BTCUSD":{"base":"BTC","quote":"USD","altname":"BTCUSD","status":"online"}"#
        let ethRow = #""ETHUSD":{"base":"ETH","quote":"USD","altname":"ETHUSD","status":"online"}"#
        func catalog(_ rows: String) -> AuditProvider.Reply {
            .init("AssetPairs", body: #"{"error":[],"result":{\#(rows)}}"#)
        }
        let refresh = PriceRefresh(store: store)
        try store.saveSettings(AppSettings(pairs: [btc, eth]))
        try store.saveCatalog(MarketCatalog(fetchedAt: .distantPast, markets: [market]))
        let tickers = ["BTCUSD", "ETHUSD"]
        AuditProvider.expect([catalog("\"BTCUSD\":null," + ethRow), .ticker(tickers), .candles("BTCUSD")])
        try await refresh.refresh(updateCatalog: false, reuseInFlight: true)
        let partial = try store.readSnapshot()
        let saved = partial.catalog!
        precondition(saved.incomplete && saved.retryAt! > Date() && saved.route(for: btc)?.marketIDs == [market.id])
        precondition(partial.cache.quotes.count == 2 && partial.cache.message == LocalizedMessage("error.catalogPartial"))
        AuditProvider.expect([.ticker(tickers), .candles("ETHUSD")])
        try await refresh.refresh(updateCatalog: true)
        try store.saveCatalog(saved.withAvailability(unavailable: [], retryAt: .distantPast))
        AuditProvider.expect([catalog(btcRow + "," + ethRow), .ticker(tickers)])
        try await refresh.refresh(updateCatalog: true)
        let recovered = try store.readSnapshot()
        precondition(recovered.catalog?.incomplete == false && recovered.catalog?.retryAt == nil && recovered.cache.message == nil)
        AuditProvider.expect([catalog(ethRow)])
        let delisted = try await KrakenAPI(store: store).fetchCatalog(preserving: recovered.catalog)
        precondition(delisted.route(for: btc) == nil && !delisted.incomplete)
        print("Passed 06 20 partial catalog, widget repair, cooldown, complete recovery and delisting.")
    }

    static func checkOmissions(_ store: SharedStore) async throws {
        let markets = [market, Market(id: "ETHUSD", base: "ETH", quote: "USD", requestName: "ETHUSD"),
                       Market(id: "USDBTC", base: "USD", quote: "BTC", requestName: "USDBTC")]
        try store.saveSettings(AppSettings(pairs: [btc, eth]))
        try store.saveCatalog(MarketCatalog(fetchedAt: Date(), markets: markets))
        for id in ["ETHUSD", "BTCUSD"] {
            try store.saveHistory(MarketHistory(points: [], fetchedAt: Date()), for: id)
        }
        let refresh = PriceRefresh(store: store)
        let requested = ["BTCUSD", "ETHUSD"]
        let omission = AuditProvider.Reply.ticker(requested, missing: ["BTCUSD"])
        for response in [AuditProvider.Reply("Ticker", Set(requested), body: "", status: 500), omission] {
            AuditProvider.expect([response])
            try await refresh.refresh(updateCatalog: false)
            let saved = try store.readSnapshot()
            precondition(saved.catalog?.unavailableTickerIDs.isEmpty == true)
            if response.status == 500 { precondition(saved.catalog?.missingTickerIDs.isEmpty == true) }
            else {
                precondition(saved.catalog?.missingTickerIDs == ["BTCUSD"])
                precondition(saved.cache.errors[btc.id.uuidString] != nil && saved.cache.quotes[eth.id.uuidString]?.value == 25)
            }
        }
        AuditProvider.expect([.init("Ticker", Set(requested), body: "", status: 429)])
        try await refresh.refresh(updateCatalog: false)
        try await refresh.refresh(updateCatalog: false)
        let limited = try store.readSnapshot()
        precondition(limited.retryAt.timeIntervalSinceNow > 7100 && limited.catalog?.unavailableTickerIDs.isEmpty == true)
        // Simulate expiration without waiting two hours.
        try Data(#"{"nextRequestAt":0,"retryAt":0,"backoffSeconds":15}"#.utf8)
            .write(to: store.directory.appendingPathComponent("request-budget.json"))
        AuditProvider.expect([omission, .ticker(["USDBTC"]), .candles("USDBTC")])
        try await refresh.refresh(updateCatalog: false)
        let fallback = try store.readSnapshot()
        precondition(fallback.catalog?.unavailableTickerIDs == ["BTCUSD"] && fallback.catalog!.retryAt! > Date())
        precondition(fallback.cache.quotes[btc.id.uuidString]?.value == Decimal(1) / 25 && fallback.cache.errors.isEmpty)
        AuditProvider.expect([.ticker(["USDBTC", "ETHUSD"])])
        try await refresh.refresh(updateCatalog: false)
        try store.saveCatalog(fallback.catalog!.withAvailability(unavailable: ["BTCUSD"], retryAt: .distantPast))
        AuditProvider.expect([.ticker(requested)])
        try await refresh.refresh(updateCatalog: false)
        let recovered = try store.readSnapshot()
        precondition(recovered.catalog?.missingTickerIDs.isEmpty == true && recovered.catalog?.unavailableTickerIDs.isEmpty == true)
        precondition(recovered.cache.quotes[btc.id.uuidString]?.value == 25)
        print("Passed 07 ticker omissions, transport, 429, inverse fallback and preferred probe.")
    }

    static func checkCandles(_ store: SharedStore) async throws {
        try store.saveSettings(AppSettings(pairs: [btc]))
        try store.saveCatalog(MarketCatalog(fetchedAt: Date(), markets: [market]))
        let date = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 1200)
        let old = MarketHistory(points: [HistoryPoint(date: date, value: 10)], fetchedAt: date)
        try store.saveHistory(old, for: market.id)
        let refresh = PriceRefresh(store: store)
        AuditProvider.expect([.candles(market.id, age: 90_000)])
        try await refresh.refreshHistory(for: btc)
        try await refresh.refreshHistory(for: btc)
        var failed = try store.readHistory().markets[market.id]!
        precondition(failed.fetchedAt == old.fetchedAt && failed.points == old.points)
        precondition(failed.error == LocalizedMessage("error.krakenNoCloses") && failed.retryAt! > Date())
        failed.retryAt = .distantPast
        try store.saveHistory(failed, for: market.id)
        AuditProvider.expect([.candles(market.id)])
        try await refresh.refreshHistory(for: btc)
        let restored = try store.readHistory().markets[market.id]!
        precondition(restored.fetchedAt > date && restored.points.last?.value == 42 && restored.error == nil && restored.retryAt == nil)
        print("Passed 08 out-of-window candles, preserved timestamp, retry and recovery.")
    }
}
