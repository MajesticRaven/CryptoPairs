import Foundation

@main
struct AuditChecks {
    static let now = Date(timeIntervalSince1970: 1_700_000_000)
    static let btc = AppSettings.defaultPairs[0]
    static let eth = AppSettings.defaultPairs[1]
    static let market = Market(id: "BTCUSD", base: "BTC", quote: "USD", requestName: "BTCUSD")

    static func main() async throws {
        precondition(URLProtocol.registerClass(AuditProvider.self))
        defer { URLProtocol.unregisterClass(AuditProvider.self) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        func store() throws -> SharedStore {
            try SharedStore(directory: directory.appendingPathComponent(UUID().uuidString))
        }
        checkPresentation()
        try checkHistory(store())
        try await checkStorage(store())
        try await checkBudgets(store(), store())
        try await checkCatalog(store())
        try await checkOmissions(store())
        try await checkCandles(store())
        try await checkYahoo(store())
        try await checkApp(store())
        for size in [51, 101] { try await checkProgress(store(), count: size) }
        AuditProvider.finished()
        print("Passed audit regressions.")
    }

    static func checkPresentation() {
        let quote = Quote(value: 2000, receivedAt: now, isCalculated: false)
        for (text, numerator) in [("1,23", 12300), ("1,234", 12340), ("1,2345", 12345)] {
            let input = PriceFormat.typedQuantity(text)!
            precondition(input == Decimal(numerator) / 10000)
            precondition(quote.convertedValue(amount: input, reversed: false) == Decimal(numerator) / 5)
            precondition(quote.convertedValue(amount: input, reversed: true) == Decimal(numerator) / 20_000_000)
        }
        precondition(PriceFormat.groupedAlternative("1,234") == 1234)
        precondition(PriceFormat.groupedAlternative("1,2345") == nil)
        precondition(PriceFormat.typedQuantity("1 234,5") == Decimal(12345) / 10)
        for text in ["1.,2", "1e", "1E+1.5", "1e128", "1E-129", "-1", "nan", "1 00", "1.0x",
                     "1e1e1", String(repeating: "9", count: 29)] {
            precondition(PriceFormat.typedQuantity(text) == nil, text)
        }
        precondition(PriceFormat.typedQuantity("1e127") != nil && PriceFormat.typedQuantity("1e-128") != nil)
        let midnight = Calendar.current.startOfDay(for: now)
        for language in AppLanguage.allCases {
            let tiny = Decimal(12) / 100_000_000
            let rendered = PriceFormat.value(tiny, language: language)
            precondition(PriceFormat.typedQuantity(rendered) == tiny && PriceFormat.quantity(rendered, language: language) == tiny)
            let small = [101, 148].map { PriceFormat.value(Decimal($0) / 100_000_000, language: language) }
            precondition(Set(small).count == 2)
            for step in [0.00000001, 0.00000000001, 0.125] {
                let ticks = (0...4).map { PriceFormat.axisValue(0.000001 + Double($0) * step, step: step, language: language) }
                precondition(Set(ticks).count == 5)
            }
            for hour in [0, 6, 12, 18] {
                let date = Calendar.current.date(bySettingHour: hour, minute: 5, second: 7, of: midnight)!
                let expected = String(format: "%02d:05", hour)
                precondition(PriceFormat.clock(date, seconds: false) == expected)
                precondition(PriceFormat.time(date, language: language).hasSuffix(expected + ":07"))
                precondition(PriceFormat.timestamp(date, now: midnight, language: language) == expected + ":07")
                let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: midnight)!
                precondition(PriceFormat.timestamp(date, now: tomorrow, language: language) == PriceFormat.time(date, language: language))
            }
        }
        print("Passed 01 02 05 25 typing, grouping, notation, ticks and midnight.")

        let points = (0...288).map { HistoryPoint(date: now - Double(288 - $0) * 300, value: $0 == 0 ? 100 : 120) }
        let full = PriceHistory(points: points, quote: nil, now: now)
        let gap = PriceHistory(points: [points.first!, points.last!], quote: nil, now: now)
        let missing = PriceHistory(points: [], quote: nil, now: now)
        precondition(gap.isComplete && gap.changePercent == 20 && gap.hasGaps)
        precondition(full.isContinuous && full.aged(to: now + 600).changePercent == 0)
        precondition(full.aged(to: now + 601).changePercent == nil)
        precondition(full.aged(to: now + 86_401).points.isEmpty)
        precondition(ChartCoverage.visible([full, full]) == .full && ChartCoverage.visible([]) == .none)
        precondition(ChartCoverage.visible([full, gap]) == .partial && ChartCoverage.visible([full, missing]) == .partial)
        precondition(ChartCoverage.visible([missing]) == .none)
        let route = MarketCatalog(fetchedAt: now, markets: [market]).route(for: btc)!
        let empty = PriceHistory(route: route, cache: HistoryCache(), quote: nil, now: now)
        let cached = HistoryCache(markets: [market.id: MarketHistory(points: points, fetchedAt: now)])
        precondition(empty.isQueued && empty.points.isEmpty)
        precondition(!PriceHistory(route: route, cache: cached, quote: nil, now: now + 299).isQueued)
        precondition(PriceHistory(route: route, cache: cached, quote: nil, now: now + 300).isQueued)
        print("Passed 09 10 30 sparse endpoints, expiry, queue and mixed coverage.")

        for (symbol, words) in [("ADA", ["ada", "Cardano", "кардано"]), ("BTC", ["btc", "Bitcoin", "Биткоин"])] {
            for word in words { precondition(CurrencySearch.matches(symbol, query: word)) }
        }
        precondition(!CurrencySearch.matches("BTC", query: "Cardano"))
        let link = PairLink.url(for: btc.id)
        precondition(PairLink.pairID(in: link) == btc.id)
        precondition(PairLink.pairID(in: PairLink.list) == nil)
        for bad in ["https://pairs/\(btc.id)", "cryptopairs://other/\(btc.id)", "cryptopairs://pairs/abc",
                    "\(link)?id=1", "\(link)#extra", "\(link)/", "\(link)/\(eth.id)"] {
            precondition(PairLink.pairID(in: URL(string: bad)!) == nil)
        }
        print("Passed 27 32 bilingual search and strict pair links.")
    }
}
