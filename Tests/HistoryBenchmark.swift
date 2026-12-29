import Foundation

// Compile this file with -O against either version of Shared. Keep setup,
// correctness checks and byte accounting outside the measured intervals.
@main
private struct HistoryBenchmark {
    static func main() throws {
        for count in [5, 32, 128] { try measure(count) }
    }

    private static func historyFiles(_ directory: URL) throws -> [String: Data] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        var files: [String: Data] = [:]
        for name in names where name.hasPrefix("history") {
            files[name] = try Data(contentsOf: directory.appendingPathComponent(name))
        }
        return files
    }

    private static func measure(_ count: Int) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let pairs = (0..<count).map { i in
            TrackedPair(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", i))!,
                        base: "M\(i)", quote: "USD")
        }
        let markets = pairs.map { Market(id: $0.symbol, base: $0.base, quote: $0.quote, requestName: $0.base + "USD") }
        try store.saveSettings(AppSettings(pairs: pairs))
        try store.saveCatalog(MarketCatalog(fetchedAt: now, markets: markets))
        func history(_ index: Int, _ sample: Int) -> MarketHistory {
            let points = (0...288).map { i in
                HistoryPoint(date: now + Double((i - 288) * 300), value: Decimal(100_000 + index + i + sample) / 100)
            }
            return MarketHistory(points: points, fetchedAt: now + Double(sample))
        }
        // Seed the same legacy cache in both cases and warm the writer, including
        // any migration from the old format, before sampling steady-state saves.
        let series = Dictionary(uniqueKeysWithValues: markets.enumerated().map { ($1.id, history($0, 0)) })
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(HistoryCache(markets: series)).write(to: directory.appendingPathComponent("history.json"))
        let id = markets[0].id
        try store.saveHistory(history(0, 1), for: id)
        let warmed = try store.readSnapshot()
        guard warmed.history.markets.count == count, warmed.history.markets[id] == history(0, 1) else {
            fatalError("Warm-up did not preserve the history")
        }
        let reader = try SharedStore(directory: directory)
        var reads: [UInt64] = [], writes: [UInt64] = []
        var files = try historyFiles(directory)
        var changed: [Int] = []
        for sample in 2...8 {
            let cold = try SharedStore(directory: directory)
            let startRead = DispatchTime.now().uptimeNanoseconds
            let snapshot = try cold.readSnapshot()
            reads.append(DispatchTime.now().uptimeNanoseconds - startRead)
            guard snapshot.history.markets.count == count,
                  snapshot.history.markets[id] == history(0, sample - 1),
                  snapshot.history.markets.values.allSatisfy({ $0.points.count == 289 }) else {
                fatalError("Cold read failed at sample \(sample)")
            }
            let update = history(0, sample)
            let startWrite = DispatchTime.now().uptimeNanoseconds
            try store.saveHistory(update, for: id)
            writes.append(DispatchTime.now().uptimeNanoseconds - startWrite)
            let saved = try reader.readHistory()
            guard saved.markets[id] == update, saved.markets.count == count else {
                fatalError("Second reader missed update \(sample)")
            }
            let after = try historyFiles(directory)
            let modified = after.filter { files[$0.key] != $0.value }
            guard !modified.isEmpty else { fatalError("No changed data") }
            changed.append(modified.values.reduce(0) { $0 + $1.count })
            files = after
        }
        let bytes = files.values.reduce(0) { $0 + $1.count }
        let read = Double(reads.sorted()[3]) / 1e6
        let write = Double(writes.sorted()[3]) / 1e6
        print(String(format: "markets=%d points=289 samples=7 cold_read_ms=%.3f warm_save_ms=%.3f history_bytes=%d changed_file_bytes=%d",
                     count, read, write, bytes, changed.sorted()[3]))
    }
}
