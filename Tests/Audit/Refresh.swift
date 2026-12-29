import Darwin
import Foundation
import os

extension AuditChecks {
    @MainActor
    static func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while !predicate() {
            precondition(ContinuousClock.now < deadline, "Expected state did not arrive")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    static func checkYahoo(_ store: SharedStore) async throws {
        let friday = ISO8601DateFormatter().date(from: "2026-03-20T14:00:00Z")!
        let quote = Quote(value: 140, receivedAt: friday, isCalculated: false, marketAt: friday)
        for day in [0, 3, 4, 5, 120] {
            precondition(quote.hasOldMarketPrice(at: friday + Double(day * 86_400)) == (day > 4))
        }
        let pair = TrackedPair.vanguard
        let key = pair.id.uuidString
        try store.saveSettings(AppSettings(pairs: [pair], refreshInterval: 0))
        try store.saveQuotes([key: quote], for: [pair], errors: [:], message: nil, attemptedAt: friday)
        let refresh = PriceRefresh(store: store)
        AuditProvider.expect([.init("VWCE.DE", body: nil)])
        let running = Task { try await refresh.refresh(updateCatalog: false) }
        try await waitFor { AuditProvider.remaining == 0 }
        running.cancel()
        do {
            try await running.value
            preconditionFailure("An interrupted request cannot succeed")
        } catch is CancellationError { }
        let interrupted = try store.readSnapshot()
        precondition(interrupted.cache.errors[key] == LocalizedMessage("error.yahooCanceled"))
        precondition(interrupted.cache.quotes[key] == quote)
        precondition((1790...1800).contains(interrupted.yahooNextRequestAt.timeIntervalSinceNow))
        try await refresh.refresh(updateCatalog: false)
        try Data(#"{"nextRequestAt":0,"retryAt":0,"backoffSeconds":1800}"#.utf8)
            .write(to: store.directory.appendingPathComponent("yahoo-budget.json"))
        AuditProvider.expect([.yahoo(trade: Int(friday.timeIntervalSince1970) + 60)])
        try await refresh.refresh(updateCatalog: false)
        let recovered = try store.readSnapshot()
        let current = recovered.cache.quotes[key]!
        precondition(recovered.cache.errors.isEmpty && current.marketAt == friday + 60 && current.previousValue == 140)
        precondition(current.hasOldMarketPrice(at: friday + 120 * 86_400))
        print("Passed 11 12 weekend grace, stale price, cached interruption, reservation and recovery.")
    }

    @MainActor
    static func checkApp(_ store: SharedStore) async throws {
        let pairs = [btc, eth]
        let settings = AppSettings(pairs: pairs, refreshInterval: 0)
        try store.saveSettings(settings)
        let markets = [market, Market(id: "ETHUSD", base: "ETH", quote: "USD", requestName: "ETHUSD")]
        try store.saveCatalog(MarketCatalog(fetchedAt: Date(), markets: markets))
        let app = PriceStore(directory: store.directory)
        defer { app.setActive(false) }
        let tickers = markets.map(\.id)
        AuditProvider.expect([.ticker(tickers), .candles("BTCUSD")])
        app.setActive(true)
        try await waitFor { app.isReady && !app.isRefreshing }
        precondition(app.settings == settings && app.cache.quotes.count == 2 && app.effectiveInterval == 0)
        let initial = app.cache
        AuditProvider.expect([.candles("ETHUSD")])
        await app.refreshChart(for: eth)
        precondition(app.cache == initial && app.history.markets.count == 2)
        AuditProvider.expect([.ticker(tickers, value: "30")])
        await app.refreshNow()
        precondition(app.cache.quotes.values.allSatisfy { $0.value == 30 && $0.previousValue == 25 })
        app.setActive(false)
        await app.refreshNow()
        AuditProvider.finished()
        AuditProvider.expect([.ticker(tickers, value: "35")])
        app.setActive(true)
        try await waitFor { !app.isOpening && !app.isRefreshing }
        precondition(app.cache.quotes[btc.id.uuidString]?.value == 35)
        let schedule = PricePresentation.dates(now: now, latest: now, marketAt: nil)
        let midnight = Calendar.current.dateInterval(of: .day, for: now)!.end
        precondition(schedule.contains(now + 601) && schedule.contains(midnight))
        let key = btc.id.uuidString
        let unchanged = app.cache
        for time in schedule {
            _ = PriceHistory(route: app.catalog!.route(for: btc), cache: app.history, quote: app.cache.quotes[key], now: time)
        }
        precondition(app.cache == unchanged && !app.isRefreshing)
        AuditProvider.finished()
        print("Passed 13 14 polling off, foreground, background, all prices, chart-only and network-free aging.")

        let duplicate = TrackedPair(base: "BTC", quote: "USD")
        precondition(app.validationMessage(for: TrackedPair(base: "", quote: "USD")) == LocalizedMessage("error.chooseCurrencies"))
        precondition(app.validationMessage(for: btc) == nil)
        let rejected = await app.savePair(duplicate)
        precondition(rejected == LocalizedMessage("error.duplicatePair") && app.settings.pairs == pairs)
        for invalid in [1, 86_401] {
            let error = await app.setRefreshInterval(invalid)
            precondition(error != nil && app.settings.refreshInterval == 0)
        }
        let fd = open(store.directory.appendingPathComponent("storage.lock").path, O_RDWR)
        precondition(fd >= 0 && flock(fd, LOCK_EX) == 0)
        let failure = await app.setRefreshInterval(45)
        close(fd)
        precondition(failure != nil && app.isReady && app.settings == settings && app.storageError != nil)
        precondition(failure == PriceError.storageBusy.message && app.storageError == failure)
        let saved = await app.setRefreshInterval(45)
        precondition(app.storageError == nil, "A successful interval retry must clear the busy warning")
        precondition(app.isReady && app.settings.refreshInterval == 45 && app.settings.pairs == pairs)
        let reopened = try SharedStore(directory: store.directory).readSettings()
        precondition(saved == nil && reopened.refreshInterval == 45 && reopened.pairs == pairs)
        print("Passed 28 29 neutral and duplicate validation, invalid interval, busy save, retry and reopen.")
    }

    static func checkProgress(_ store: SharedStore, count: Int) async throws {
        let names = (0..<count).map { String(format: "M%03d", $0) }
        let markets = names.map { Market(id: $0, base: $0, quote: "USD", requestName: $0) }
        let direct = names.map { TrackedPair(base: $0, quote: "USD") }
        let crosses = names[1...50].map { TrackedPair(base: names[0], quote: $0) }
        let catalog = MarketCatalog(fetchedAt: Date(), markets: markets)
        let packed = PriceRefresh.orderedMarkets(markets, catalog: catalog, pairs: [crosses.last!])
        precondition(packed.prefix(2).map(\.id) == [names[0], names[50]])
        try store.saveSettings(AppSettings(pairs: direct + crosses))
        try store.saveCatalog(catalog)
        let id = direct[0].id.uuidString
        let old = Quote(value: 20, receivedAt: now, isCalculated: false)
        try store.saveQuotes([id: old], for: [direct[0]], errors: [:], message: nil, attemptedAt: now)
        let total = (count + 49) / 50
        var replies = [AuditProvider.Reply.ticker(Array(names.prefix(50)))]
        if count == 101 { replies.append(.ticker(Array(names[50..<100]))) }
        replies += [.init("Ticker", [names.last!], body: "", status: 500), .candles(names[0])]
        AuditProvider.expect(replies)
        let progress = OSAllocatedUnfairLock(initialState: [Int]())
        let refresh = PriceRefresh(store: store, onBatch: { done, batches in
            precondition(batches == total && AuditProvider.remaining == total + 1 - done)
            progress.withLock { $0.append(done) }
            if done == 1 && count == 101 { try? await Task.sleep(for: .milliseconds(5100)) }
        })
        try await refresh.refresh(updateCatalog: false)
        precondition(progress.withLock { $0 } == Array(1...total))
        let final = try store.readSnapshot()
        precondition(final.cache.quotes[id]?.previousValue == 20 && final.cache.quotes[id]?.value == 25)
        precondition(final.cache.errors[direct.last!.id.uuidString] != nil)
        precondition(final.cache.quotes[crosses[0].id.uuidString]?.hasDelayedLeg == false)
        if count == 101 {
            let split = final.cache.quotes[crosses.last!.id.uuidString]!
            precondition(split.hasDelayedLeg && split.receivedAt == final.cache.quotes[id]?.receivedAt)
            precondition(split.value == 1 && split.receiptSkew! > 5)
        }
        print("Passed 15 16 markets=\(count) progress=1/\(total) before tail, partial failure, comparison and leg timing.")
    }
}
