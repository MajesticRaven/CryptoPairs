import Foundation

@main
private struct MarketHistoryChecks {
    static func main() throws {
        let markets = [
            Market(id: "ab", base: "A", quote: "B", requestName: "ab"),
            Market(id: "ab2", base: "A", quote: "B", requestName: "ab2"),
            Market(id: "ba", base: "B", quote: "A", requestName: "ba"),
            Market(id: "aUSD", base: "A", quote: "USD", requestName: "aUSD"),
            Market(id: "USDc", base: "USD", quote: "C", requestName: "USDc")
        ]
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let original = MarketCatalog(fetchedAt: now, markets: markets)
        let bytes = try JSONEncoder().encode(original)
        let json = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
        precondition(Set(json.keys) == ["fetchedAt", "markets"])
        let catalog = try JSONDecoder().decode(MarketCatalog.self, from: bytes)
        precondition(catalog.unavailableTickerIDs.isEmpty)
        let cooldown = MarketCatalog(fetchedAt: now, markets: markets, retryAt: now, unavailableTickerIDs: ["ab"])
        let stored = try JSONDecoder().decode(MarketCatalog.self, from: JSONEncoder().encode(cooldown))
        precondition(stored.unavailableTickerIDs == ["ab"] && stored.retryAt == now)
        let alternate = TrackedPair(base: "A", quote: "B")
        precondition(stored.route(for: alternate)?.marketIDs == ["ab2"])
        precondition(stored.route(for: alternate, includingUnavailable: true)?.marketIDs == ["ab"])
        let inverse = stored.withAvailability(unavailable: ["ab", "ab2"], retryAt: now)
        precondition(inverse.route(for: alternate)?.marketIDs == ["ba"])
        precondition(inverse.route(for: alternate)?.isCalculated == true)
        func route(_ base: String, _ quote: String) -> PriceRoute {
            catalog.route(for: TrackedPair(base: base, quote: quote))!
        }
        precondition(route("A", "B").marketIDs == ["ab"] && route("B", "A").marketIDs == ["ba"])
        precondition(catalog.route(for: .vanguard) == nil)
        let cross = route("A", "C")
        let latest: [String: Decimal] = ["aUSD": 10, "USDc": 2]
        precondition(cross.value(prices: latest) == 20)
        precondition(route("C", "USD").value(prices: latest) == Decimal(1) / 2)

        func point(_ secondsAgo: Int, _ value: Decimal) -> HistoryPoint {
            HistoryPoint(date: now.addingTimeInterval(-Double(secondsAgo)), value: value)
        }
        let repeated = [point(0, 5), point(600, 8), point(0, 10), point(0, 0), point(300, 7)]
        let left = MarketHistory(points: repeated, fetchedAt: now)
        let right = MarketHistory(points: [point(900, 3), point(600, 4), point(0, 2)], fetchedAt: now)
        let series = ["aUSD": left, "USDc": right]
        precondition(route("A", "USD").history(from: series) == [point(600, 8), point(300, 7), point(0, 10)])
        precondition(cross.history(from: series) == [point(600, 32), point(0, 20)])
        precondition(cross.history(from: ["aUSD": left]).isEmpty)
        let cached = HistoryCache(markets: series)
        let first = PriceHistory(route: cross, cache: cached, quote: nil, now: now)
        precondition(first.points == cross.history(from: series))
        var changed = cached
        changed.markets["aUSD"] = MarketHistory(points: [point(0, 20)], fetchedAt: now)
        precondition(changed.points(for: cross) == [point(0, 40)] && cached.points(for: cross) == first.points)
        let encoded = try JSONEncoder().encode(changed)
        let persisted = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        precondition(Set(persisted.keys) == ["markets"])
        let restored = try JSONDecoder().decode(HistoryCache.self, from: encoded)
        precondition(restored.points(for: cross) == [point(0, 40)])
        let future = now.addingTimeInterval(30)
        let live = Quote(value: 21, receivedAt: future, isCalculated: true, marketIDs: cross.marketIDs)
        let chart = PriceHistory(route: cross, cache: cached, quote: live, now: future)
        precondition(chart.points.last?.value == 21 && cached.points(for: cross).last?.value == 20)
        let mismatched = Quote(value: 100, receivedAt: future, isCalculated: true, marketIDs: ["ba"])
        let alternateChart = PriceHistory(route: cross, cache: cached, quote: mismatched, now: future)
        precondition(alternateChart.points == first.points)
        precondition(catalog.assets == ["A", "B", "C", "USD"])
        for (count, minimum) in [(0, 5), (1, 5), (50, 5), (51, 6), (100, 6), (101, 8), (151, 10)] {
            precondition(MarketCatalog.minimumInterval(marketCount: count) == minimum)
        }

        let history = PriceHistory(points: [point(86_550, 90), point(86_250, 110), point(900, 120),
                                           point(0, 100), point(-1, 55)], quote: nil, now: now)
        precondition(history.points.first == point(86_400, 100))
        precondition(history.changePercent == 0 && history.points.last == point(0, 100))
        let staleChart = history.aged(to: now.addingTimeInterval(601))
        precondition(staleChart.changePercent == nil && staleChart.points.last == point(0, 100))
        let expiredChart = history.aged(to: now.addingTimeInterval(86_401))
        precondition(expiredChart.points.isEmpty)
        let partialChart = PriceHistory(points: [point(86_390, 90), point(86_090, 110), point(0, 100)],
                                        quote: nil, now: now)
        let laterChart = PriceHistory(points: partialChart.points, quote: nil, now: now.addingTimeInterval(60))
        precondition(!partialChart.isComplete && laterChart.isComplete)
        let laterStaleChart = PriceHistory(points: partialChart.points, quote: nil, now: now.addingTimeInterval(601))
        precondition(laterStaleChart.changePercent == nil)
        precondition(history.point(near: point(900, 0).date) == point(900, 120))
        precondition(history.point(near: point(600, 0).date) == point(900, 120))
        precondition(history.point(near: point(599, 0).date) == nil)
        precondition(history.point(near: point(299, 0).date) == point(0, 100))
        let invalidQuote = Quote(value: 0, receivedAt: now, isCalculated: false)
        let invalid = PriceHistory(points: [point(100, 1), point(20, -9)], quote: invalidQuote, now: now)
        precondition(invalid.points == [point(100, 1)] && invalid.changePercent == nil)
        print("Passed catalog compatibility, route precedence, inverse and cross histories, duplicate candles and chart gaps.")
    }
}
