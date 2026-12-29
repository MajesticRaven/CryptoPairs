import Darwin
import Foundation

extension AuditChecks {
    static func checkStorage(_ store: SharedStore) async throws {
        let settings = AppSettings(pairs: [btc, .vanguard], refreshInterval: 45)
        try store.saveSettings(settings)
        let reader = try SharedStore(directory: store.directory, lockTimeout: .milliseconds(50))
        let id = btc.id.uuidString
        let warning = PriceError.invalidResponse.message
        func success(_ second: Double, value: Decimal) throws -> QuoteCache {
            let quote = Quote(value: value, receivedAt: now + second, isCalculated: false)
            return try store.saveQuotes([id: quote], for: [btc], errors: [:], message: nil, attemptedAt: now + second)
        }
        let first = try success(0, value: 100)
        let failed = try reader.saveQuotes([:], for: [btc], errors: [id: warning], message: warning, attemptedAt: now + 20)
        let late = try success(10, value: 110)
        let duplicate = try success(20, value: 120)
        precondition(failed == late && failed == duplicate && failed.errors[id] == warning)
        precondition(late.quotes[id]?.receivedAt == now && late.lastAttempt == now + 20)
        let fund = TrackedPair.vanguard.id.uuidString
        let etf = Quote(value: 155, receivedAt: now + 5, isCalculated: false, marketAt: now - 60)
        let mixed = try reader.saveQuotes([fund: etf], for: [.vanguard], errors: [:], message: nil,
                                          attemptedAt: now + 4, updateMessage: false)
        precondition(mixed.lastAttempt == now + 20 && mixed.quotes[fund] == etf && mixed.errors[id] == warning)
        precondition(mixed.attemptDates == [id: now + 20, fund: now + 4])
        let recovered = try success(30, value: 130)
        let stale = try reader.saveQuotes([:], for: [btc], errors: [id: warning], message: warning, attemptedAt: now + 25)
        precondition(stale == recovered && stale.errors[id] == nil && stale.quotes[id]?.previousValue == 100)
        try reader.recordWidgetWait(since: first, now: now + 31)
        let progressed = try store.readSnapshot(now: now + 32)
        precondition(progressed.widgetBusyUntil == nil)
        let lease = try store.beginRefresh()!
        do {
            try await PriceRefresh(store: reader, leaseTimeout: .milliseconds(10)).refresh(updateCatalog: false, reuseInFlight: true)
            preconditionFailure("An occupied lease must prevent duplicate requests")
        } catch PriceError.refreshBusy {
            try reader.recordWidgetWait(since: stale, now: now + 32)
        }
        store.endRefresh(lease)
        let busy = try store.readSnapshot(now: now + 33)
        let expired = try reader.readSnapshot(now: now + 92)
        precondition(busy.widgetBusyUntil == now + 92 && expired.widgetBusyUntil == nil)
        _ = try success(40, value: 140)
        let advanced = try reader.readSnapshot(now: now + 41)
        precondition(advanced.widgetBusyUntil == nil)

        // Yahoo finishes before the widget times out waiting for Kraken in the same refresh.
        let attempt = now + 50
        let yahoo = Quote(value: 156, receivedAt: now + 51, isCalculated: false, marketAt: now)
        let partial = try store.saveQuotes([fund: yahoo], for: [.vanguard], errors: [:], message: nil,
                                           attemptedAt: attempt, updateMessage: false)
        try reader.recordWidgetWait(since: partial, now: now + 60)
        let rejected = try success(39, value: 139)
        let afterStale = try reader.readSnapshot(now: now + 61)
        precondition(rejected == partial && afterStale.widgetBusyUntil == now + 120)
        let replay = try store.saveQuotes([fund: yahoo], for: [.vanguard], errors: [:], message: nil,
                                          attemptedAt: attempt, updateMessage: false)
        let afterReplay = try reader.readSnapshot(now: now + 62)
        precondition(replay == partial && afterReplay.widgetBusyUntil == now + 120)
        let kraken = Quote(value: 150, receivedAt: now + 63, isCalculated: false)
        try store.saveQuotes([id: kraken], for: [btc], errors: [:], message: nil, attemptedAt: attempt)
        let complete = try reader.readSnapshot(now: now + 64)
        precondition(partial.lastAttempt == attempt && complete.cache.lastAttempt == attempt)
        precondition(complete.cache.quotes[id]?.value == 150 && complete.cache.quotes[fund]?.value == 156)
        precondition(complete.widgetBusyUntil == nil, "The second provider completed the same refresh")

        try store.saveSettings(AppSettings(pairs: [eth]))
        let cleared = try reader.readCache()
        precondition(cleared.lastAttempt == nil && cleared.errors.isEmpty && cleared.quotes.isEmpty)
        print("Passed 19 24 26 busy lease, expiry, progress, per-source ordering, 0/20/10 and disjoint edits.")

        try store.saveSettings(settings)
        let file = store.directory.appendingPathComponent("settings.json")
        let backup = store.directory.appendingPathComponent("settings-backup.json")
        let valid = try Data(contentsOf: file)
        let damaged = Data("invalid settings".utf8)
        try damaged.write(to: file)
        do {
            _ = try reader.readSnapshot()
            preconditionFailure("Invalid settings cannot become defaults")
        } catch PriceError.invalidSettings { }
        let available = try reader.canRestoreSettings()
        let preserved = try Data(contentsOf: file)
        precondition(available && preserved == damaged)
        try damaged.write(to: backup)
        do {
            try reader.restoreSettings()
            preconditionFailure("Invalid backup must not replace the primary")
        } catch is DecodingError { }
        let untouched = try Data(contentsOf: file)
        precondition(untouched == damaged)
        try valid.write(to: backup)
        try reader.restoreSettings()
        let reopened = try SharedStore(directory: store.directory).readSettings()
        precondition(reopened == settings)
        let copies = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("settings-corrupt-") }
        let quarantined = try copies.map { try Data(contentsOf: $0) }
        precondition(quarantined == [damaged])
        try damaged.write(to: file)
        let offered = try reader.canRestoreSettings()
        precondition(offered)
        let replacement = AppSettings(pairs: [eth], refreshInterval: 60)
        try JSONEncoder().encode(replacement).write(to: file)
        try reader.restoreSettings()
        let unchanged = try store.readSettings()
        precondition(unchanged == replacement)
        print("Passed 18 invalid settings, declined and failed restore, quarantine, reopen and concurrent repair.")

        let fd = open(store.directory.appendingPathComponent("storage.lock").path, O_RDWR)
        precondition(fd >= 0 && flock(fd, LOCK_EX) == 0)
        defer { close(fd) }
        let started = ContinuousClock.now
        do {
            try reader.saveSettings(settings)
            preconditionFailure("Contended writes must fail closed")
        } catch PriceError.storageBusy { }
        precondition(started.duration(to: .now) >= .milliseconds(50) && started.duration(to: .now) < .seconds(1))
        let waiting = Task.detached { try store.readSnapshot() }
        try await Task.sleep(for: .milliseconds(20))
        waiting.cancel()
        do {
            _ = try await waiting.value
            preconditionFailure("Canceled lock waiter unexpectedly succeeded")
        } catch is CancellationError { }
        precondition(flock(fd, LOCK_UN) == 0)
        let prior = try reader.readSettings()
        precondition(prior == replacement)
        try reader.saveSettings(settings)
        let after = try store.readSettings()
        precondition(after == settings)
        print("Passed 17 bounded lock, cancellation, no bypass and retry.")
    }
}
