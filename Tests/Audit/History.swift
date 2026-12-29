import Darwin
import Foundation

extension AuditChecks {
    static func checkHistory(_ store: SharedStore) throws {
        for count in [5, 32, 128] {
            let ids = Set((0..<count).map { String(format: "m%03d", $0) })
            let visible: Set<String> = [ids.max()!]
            var cache = HistoryCache()
            var visits: [String: [Int]] = [:]
            let interval = max(10, MarketCatalog.minimumInterval(marketCount: count))
            for cycle in 0..<(4 * count + 90) {
                let elapsed = interval * cycle
                let time = now + Double(elapsed)
                let queue = HistoryQueue.next(ids: ids, visible: visible, cache: cache, now: time)
                if cycle == 0 { precondition(queue.first == ids.max()) }
                if cycle == 1 { precondition(queue.first == ids.min()) }
                guard let id = queue.first else { continue }
                if let last = visits[id]?.last { precondition(elapsed - last >= 300) }
                visits[id, default: []].append(elapsed)
                var series = MarketHistory(points: [], fetchedAt: time)
                if HistoryQueue.next(ids: ids, visible: [], cache: cache, now: time).first != id {
                    series.priorityTurnAt = time
                }
                cache.markets[id] = series
                if visits.count == count && visits.values.allSatisfy({ $0.count >= 2 }) { break }
            }
            precondition(visits.count == count && visits.values.allSatisfy { $0.count >= 2 })
            let first = visits.values.map { $0[0] }.max()!
            let second = visits.values.map { $0[1] }.max()!
            let gap = visits.values.map { $0[1] - $0[0] }.max()!
            precondition(first <= (2 * count - 2) * interval && gap <= max(300, count * 2 * interval))
            print("Queue model markets=\(count) interval_s=\(interval) first_all_s=\(first) second_all_s=\(second) max_first_repeat_s=\(gap)")
        }
        let delayed = MarketHistory(points: [], fetchedAt: now - 301, retryAt: now + 60)
        let retry = HistoryCache(markets: ["a": delayed])
        precondition(HistoryQueue.next(ids: ["a", "b"], visible: ["a"], cache: retry, now: now) == ["b"])
        precondition(HistoryQueue.next(ids: ["a"], visible: ["a"], cache: retry, now: now + 60) == ["a"])
        print("Passed 22 visible priority, spacing, cooldown and repeat coverage.")

        func series(_ value: Int) -> MarketHistory {
            MarketHistory(points: [HistoryPoint(date: now, value: Decimal(value))], fetchedAt: now + Double(value))
        }
        let pairs = (0..<34).map { TrackedPair(base: "M\($0)", quote: "USD") }
        let markets = pairs.map { Market(id: $0.base + "/USD", base: $0.base, quote: "USD", requestName: $0.base + "USD") }
        let ids = markets.map(\.id)
        try store.saveSettings(AppSettings(pairs: pairs))
        try store.saveCatalog(MarketCatalog(fetchedAt: now, markets: markets))
        let reader = try SharedStore(directory: store.directory)
        let index = store.directory.appendingPathComponent("history.json")
        struct OldCache: Codable { var markets: [String: MarketHistory] }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let legacy = try encoder.encode(OldCache(markets: [ids[0]: series(1)]))
        try legacy.write(to: index)
        let before = try reader.readHistory()
        precondition(before.markets == [ids[0]: series(1)])
        precondition(chflags(index.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(index.path, 0) }
        do {
            try store.saveHistory(series(2), for: ids[1])
            preconditionFailure("An immutable index cannot publish a migration")
        } catch { }
        let failed = try reader.readHistory()
        let names = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        precondition(failed.markets == before.markets && !names.contains { $0.hasPrefix("history-") })
        precondition(chflags(index.path, 0) == 0)
        for i in 1..<ids.count { try store.saveHistory(series(i + 1), for: ids[i]) }
        let data = try Data(contentsOf: index)
        let oldView = try JSONDecoder().decode(OldCache.self, from: data)
        precondition(oldView.markets.isEmpty)
        let files = try JSONDecoder().decode(HistoryCache.self, from: data).files!
        precondition(Set(files.values).count == ids.count)
        let first = store.directory.appendingPathComponent("history-\(files[ids[0]]!.uuidString).json")
        let page = try reader.readSnapshot(visibleIndices: { _, _ in [0, 3] })
        precondition(page.history.markets == [ids[0]: series(1), ids[3]: series(4)])

        let snapshot = try reader.readHistory()
        let routes = (1..<ids.count).map {
            PriceRoute(numerator: PriceLeg(marketID: ids[$0], inverted: false),
                       denominator: PriceLeg(marketID: ids[0], inverted: false))
        }
        for (i, route) in routes.enumerated() {
            precondition(snapshot.points(for: route).first?.value == Decimal(i + 2))
        }
        precondition(snapshot.cachedRoutes == Array(routes.suffix(32)))
        try store.saveHistory(series(100), for: ids[2])
        try store.saveHistory(series(3), for: ids[2])
        let updated = try reader.readHistory()
        precondition(updated.cachedRoutes == Array(routes.suffix(31)))
        precondition(updated.points(for: routes[1]).first?.value == 100)
        precondition(snapshot.points(for: routes[1]).first?.value == 3)
        let inverse = PriceRoute(numerator: PriceLeg(marketID: ids[2], inverted: true), denominator: nil)
        precondition(updated.points(for: inverse).first?.value == Decimal(1) / 100)
        try store.saveHistory(series(2), for: ids[0])
        let changed = try reader.readHistory()
        precondition(changed.cachedRoutes == [inverse] && changed.points(for: routes[1]).first?.value == 50)
        print("Passed 33 FIFO eviction, 31/32 retained after one numerator changed, denominator and route invalidation.")

        try Data("{".utf8).write(to: first, options: .atomic)
        let damaged = try reader.readHistory()
        precondition(damaged.markets.count == ids.count - 1 && damaged.markets[ids[0]] == nil)
        try store.saveHistory(series(4), for: ids[0])
        let repaired = try reader.readHistory()
        precondition(repaired.markets[ids[0]] == series(4))
        try store.saveSettings(AppSettings(pairs: Array(pairs.dropFirst())))
        let trimmed = try reader.readHistory()
        precondition(trimmed.markets.count == ids.count - 1 && !FileManager.default.fileExists(atPath: first.path))
        // A downgraded writer publishes an old-format cache. Never graft stale sidecars onto it.
        try encoder.encode(OldCache(markets: [ids[1]: series(42)])).write(to: index, options: .atomic)
        try store.saveHistory(series(43), for: ids[2])
        let migrated = try reader.readHistory()
        precondition(migrated.markets == [ids[1]: series(42), ids[2]: series(43)])
        print("Passed 23 legacy migration, failed commit, second reader, page selection, corruption, trimming and downgrade.")
    }
}
