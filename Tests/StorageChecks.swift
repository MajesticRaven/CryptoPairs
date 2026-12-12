import Foundation

// Kraken rejects a whole batch containing an unknown market. The last market in this
// fixture is in a separate healthy batch, and stays available even during catalog repair.
private final class BatchFixture: URLProtocol, @unchecked Sendable {
    static let markets = (0..<51).map { index in
        let symbol = String(format: "A%02d", index)
        return Market(id: symbol + "USD", base: symbol, quote: "USD", requestName: symbol + "USD")
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let body: Data
        switch url.lastPathComponent {
        case "AssetPairs":
            let pairs = Self.markets.map { market in
                (market.id, ["base": market.base, "quote": "USD", "altname": market.id, "status": "online"])
            }
            body = try! JSONSerialization.data(withJSONObject: ["error": [], "result": Dictionary(uniqueKeysWithValues: pairs)])
        case "Ticker":
            let requested = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pair" }?.value
            let ids = requested?.components(separatedBy: ",")
            if ids?.contains("A00USD") == true {
                body = Data(#"{"error":["EQuery:Unknown asset pair"]}"#.utf8)
            } else {
                let healthy = (ids ?? Self.markets.map(\.id)).filter { $0 != "A00USD" }
                let ticks = Dictionary(uniqueKeysWithValues: healthy.map { ($0, ["c": ["12.25"]]) })
                body = try! JSONSerialization.data(withJSONObject: ["error": [], "result": ticks])
            }
        case "OHLC":
            let now = Int(Date().timeIntervalSince1970) / 300 * 300
            body = Data(#"{"error":[],"result":{"A01USD":[[\#(now - 300),"12","13","11","12","12","1",1],[\#(now),"12","13","11","12","12","1",1]],"last":0}}"#.utf8)
        default:
            preconditionFailure("Unexpected endpoint: \(url)")
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main
private struct StorageChecks {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        try checkFileReplacement(store)
        try checkLateWrites(store)
        try checkTimestampPrecision(store)
        try checkMigration(store)
        try checkWidgetPages(store)
        try await checkRefreshLease(store)
        try await checkBudgets(store)
        try await checkPartialRefresh(store)
        print("Passed cache replacement, duplicate ID migration, independent widget pages, retry limits and partial refresh.")
    }

    private static func checkTimestampPrecision(_ store: SharedStore) throws {
        let reader = try SharedStore(directory: store.directory)
        let pair = TrackedPair(base: "BTC", quote: "USD")
        let key = pair.id.uuidString
        try store.saveSettings(AppSettings(pairs: [pair]))
        let market = Market(id: "BTCUSD", base: "BTC", quote: "USD", requestName: "BTCUSD")
        try store.saveCatalog(MarketCatalog(fetchedAt: Date(), markets: [market]))
        for i in 1...8 {
            // Some Date values change by a fraction of a microsecond in millisecondsSince1970.
            let date = Date(timeIntervalSinceReferenceDate: 820_000_000 + Double(i) * 1.000001)
            let quote = Quote(value: Decimal(i), receivedAt: date, isCalculated: false)
            try store.saveHistory(MarketHistory(points: [HistoryPoint(date: date, value: 1)], fetchedAt: date), for: market.id)
            let saved = try store.saveQuotes([key: quote], for: [pair], errors: [:], message: nil, attemptedAt: date)
            let other = try reader.readSnapshot()
            let local = try store.readSnapshot()
            precondition(saved == other.cache && local.cache == other.cache && local.history.markets == other.history.markets)
            try store.saveQuotes([key: quote], for: [pair], errors: [:], message: nil, attemptedAt: date)
            let duplicate = try reader.readCache()
            precondition(duplicate == saved, "A repeated timestamp reset the price direction after serialization")
        }
    }

    private static func checkRefreshLease(_ store: SharedStore) async throws {
        let widget = try SharedStore(directory: store.directory)
        let before = try store.readCache()
        guard let descriptor = try store.beginRefresh() else { preconditionFailure("Missing refresh lock") }
        do {
            defer { store.endRefresh(descriptor) }
            do {
                try await PriceRefresh(store: widget, leaseTimeout: .milliseconds(50))
                    .refresh(updateCatalog: false, reuseInFlight: true)
                preconditionFailure("Waited indefinitely or ignored the active lease")
            } catch PriceError.refreshBusy {}
            let waiting = Task {
                try await PriceRefresh(store: widget).refresh(updateCatalog: true)
            }
            try await Task.sleep(for: .milliseconds(20))
            waiting.cancel()
            do {
                try await waiting.value
                preconditionFailure("A canceled wait must not start a refresh")
            } catch is CancellationError {}
            let locked = try widget.beginRefresh()
            precondition(locked == nil)
        }
        guard let recovered = try widget.beginRefresh() else { preconditionFailure("A waiter leaked the lease") }
        widget.endRefresh(recovered)
        let after = try widget.readCache()
        precondition(before == after)
    }

    private static func checkLateWrites(_ store: SharedStore) throws {
        let pair = TrackedPair(base: "BTC", quote: "USD")
        let key = pair.id.uuidString
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let latest = Quote(value: 123, receivedAt: now, isCalculated: false)
        let warning = LocalizedMessage("error.krakenTimeout")
        try store.saveSettings(AppSettings(pairs: [pair]))
        try store.saveQuotes([key: latest], for: [pair], errors: [:], message: nil, attemptedAt: now)
        let other = try SharedStore(directory: store.directory)
        try other.saveQuotes([:], for: [pair], errors: [key: warning], message: warning, attemptedAt: now.addingTimeInterval(-1))
        let successful = try store.readCache()
        precondition(successful.errors.isEmpty && successful.message == nil)
        let failedAt = now.addingTimeInterval(30)
        try other.saveQuotes([:], for: [pair], errors: [key: warning], message: warning, attemptedAt: failedAt)
        try store.saveQuotes([key: latest], for: [pair], errors: [:], message: nil, attemptedAt: now)
        let failed = try other.readCache()
        precondition(failed.errors[key] == warning && failed.message == warning && failed.lastAttempt == failedAt)
        let recovered = Quote(value: 124, receivedAt: now.addingTimeInterval(40), isCalculated: false)
        try store.saveQuotes([key: recovered], for: [pair], errors: [:], message: nil, attemptedAt: recovered.receivedAt)
        let current = try other.readCache()
        precondition(current.errors.isEmpty && current.message == nil && current.quotes[key]?.movement == .up)
    }

    private static func checkFileReplacement(_ store: SharedStore) throws {
        let writer = try SharedStore(directory: store.directory)
        let first = Market(id: "BTCUSD", base: "BTC", quote: "USD", requestName: "BTCUSD")
        let second = Market(id: "ETHUSD", base: "ETH", quote: "USD", requestName: "ETHUSD")
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        try writer.saveCatalog(MarketCatalog(fetchedAt: date, markets: [first]))
        let original = try store.readCatalog()
        precondition(original?.markets.first?.base == "BTC")
        // Both serialized catalogs have identical length and fetchedAt.
        try writer.saveCatalog(MarketCatalog(fetchedAt: date, markets: [second]))
        let replacement = try store.readSnapshot()
        precondition(replacement.catalog?.markets.first?.base == "ETH")
        let file = store.directory.appendingPathComponent("catalog.json")
        try Data("{".utf8).write(to: file)
        let corrupted = try store.readCatalog()
        precondition(corrupted == nil)
        try writer.saveCatalog(MarketCatalog(fetchedAt: date, markets: [first]))
        let recovered = try store.readCatalog()
        precondition(recovered?.markets.first?.base == "BTC")
        try FileManager.default.removeItem(at: file)
        let removed = try store.readCatalog()
        precondition(removed == nil)
    }

    private static func checkMigration(_ store: SharedStore) throws {
        let reused = TrackedPair(id: TrackedPair.vanguard.id, base: "ETH", quote: "USD")
        let ambiguous = TrackedPair(id: reused.id, base: "BTC", quote: "USD")
        let legacy = AppSettings(pairs: [reused, ambiguous], yahooETFAdded: nil)
        try JSONEncoder().encode(legacy).write(to: store.directory.appendingPathComponent("settings.json"))
        let migrated = try store.readSettings()
        precondition(migrated.pairs.map(\.base) == ["ETH", "BTC", "VWCE"])
        precondition(Set(migrated.pairs.map(\.id)).count == 3 && migrated.pairs.first == reused)
        let reopened = try store.readSettings()
        precondition(reopened == migrated, "Repaired identifiers must be stable across launches.")
    }

    private static func checkWidgetPages(_ store: SharedStore) throws {
        let pairs = BatchFixture.markets.prefix(15).map { TrackedPair(base: $0.base, quote: $0.quote) }
        try store.saveSettings(AppSettings(pairs: pairs))
        try store.movePage(delta: 1, pageCount: 4)
        try store.movePage(delta: 1, rowsPerPage: 4, scope: .medium)
        let medium = try store.readSnapshot(pageScope: .medium).page
        let fallback = try store.readSnapshot(pageScope: .large).page
        precondition(medium == 2 && fallback == 1)
        try store.movePage(delta: .min, rowsPerPage: 6, scope: .large)
        let large = try store.readSnapshot(pageScope: .large).page
        let stillMedium = try store.readSnapshot(pageScope: .medium).page
        precondition(large == 0 && stillMedium == 2)
    }

    private static func checkBudgets(_ store: SharedStore) async throws {
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try store.reserveYahooRequest()
        }
        do {
            _ = try await cancelled.value
            preconditionFailure("Already cancelled work consumed the ETF reservation.")
        } catch is CancellationError {}
        let yahooReady = try store.reserveYahooRequest()
        precondition(yahooReady)

        precondition(RequestBudget.retryDate("1e308") == nil)
        precondition(RequestBudget.retryDate("3.5") == nil)
        precondition(RequestBudget.retryDate(String(repeating: "9", count: 700)) == .distantFuture)
        let hour = RequestBudget.retryDate("3600")!
        precondition(abs(hour.timeIntervalSinceNow - 3600) < 2)
        let budgetFile = store.directory.appendingPathComponent("request-budget.json")
        let retry = try store.recordRateLimit(retryAt: Date().addingTimeInterval(600))
        try store.recordRequestSuccess()
        let active = try store.readSnapshot()
        precondition(abs(active.retryAt.timeIntervalSince(retry)) < 0.001, "A late success erased the shared cooldown")
        try Data(#"{"nextRequestAt":1e250,"retryAt":1e250,"backoffSeconds":15}"#.utf8).write(to: budgetFile)
        let snapshot = try store.readSnapshot()
        precondition(snapshot.retryAt == .distantFuture)
        do {
            try await store.reserveRequest()
            preconditionFailure("The server's cooldown must be respected.")
        } catch PriceError.rateLimited(let date) {
            precondition(date == .distantFuture)
        }
        try Data(#"{"nextRequestAt":1e250,"retryAt":0,"backoffSeconds":15}"#.utf8).write(to: budgetFile)
        let start = Date()
        try await store.reserveRequest()
        precondition(Date().timeIntervalSince(start) >= 1.8)
    }

    private static func checkPartialRefresh(_ store: SharedStore) async throws {
        precondition(URLProtocol.registerClass(BatchFixture.self))
        defer { URLProtocol.unregisterClass(BatchFixture.self) }
        let pairs = BatchFixture.markets.map { TrackedPair(base: $0.base, quote: "USD") }
        try store.saveSettings(AppSettings(pairs: pairs))
        try store.saveCatalog(MarketCatalog(fetchedAt: Date(), markets: BatchFixture.markets))
        let refresh = PriceRefresh(store: store)
        try await refresh.refresh(updateCatalog: true, historyPair: pairs[1])
        let repaired = try store.readSnapshot()
        precondition(repaired.cache.quotes[pairs.last!.id.uuidString]?.value == Decimal(string: "12.25")!)
        precondition(repaired.cache.quotes.count == 50 && repaired.cache.errors.count == 1)
        precondition(repaired.history.markets["A01USD"]?.error == nil && repaired.history.markets["A01USD"] != nil)
        precondition(repaired.catalog?.unavailableTickerIDs == ["A00USD"])
        precondition((repaired.catalog?.retryAt ?? .distantPast) > Date())
        try await refresh.refresh(updateCatalog: true, historyPair: pairs[1])
        let second = try store.readSnapshot()
        precondition(second.catalog?.fetchedAt == repaired.catalog?.fetchedAt)
        precondition(second.cache.quotes[pairs.last!.id.uuidString]?.previousValue == Decimal(string: "12.25")!)
    }
}
