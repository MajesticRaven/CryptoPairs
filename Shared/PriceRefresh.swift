import Foundation

extension MarketHistory {
    func shouldRefresh(at now: Date) -> Bool {
        now.timeIntervalSince(fetchedAt) >= 300 && (retryAt ?? .distantPast) <= now
    }
}

struct PriceRefresh {
    let store: SharedStore
    var leaseTimeout: Duration = .seconds(30)
    var onKrakenQuotes: (@Sendable (QuoteCache) async -> Void)?

    func refresh(updateCatalog: Bool, historyPair: TrackedPair? = nil, reuseInFlight: Bool = false,
                 includeKraken: Bool = true, loadMissingCatalog: Bool = false) async throws {
        let canReuse = reuseInFlight && !updateCatalog && historyPair == nil && !loadMissingCatalog
        let (descriptor, waited) = try await acquireLease()
        defer { store.endRefresh(descriptor) }
        if waited && canReuse && store.completedFullRefresh(descriptor) { return }
        try store.setCompletedFullRefresh(false, descriptor: descriptor)
        let settings = try store.readSettings()
        let krakenPairs = settings.pairs.filter { !$0.isYahooMarket }
        let attemptedAt = Date()
        async let yahoo: Void = refreshYahoo(pairs: settings.pairs.filter(\.isYahooMarket), attemptedAt: attemptedAt)
        if includeKraken {
            try await refreshKraken(pairs: krakenPairs, updateCatalog: updateCatalog,
                                    historyPair: historyPair, attemptedAt: attemptedAt)
        }
        try await yahoo
        if loadMissingCatalog, krakenPairs.isEmpty, try store.readCatalog() == nil {
            let catalog = try await KrakenAPI(store: store).fetchCatalog()
            try Task.checkCancellation()
            try store.saveCatalog(catalog)
        }
        try store.setCompletedFullRefresh(includeKraken, descriptor: descriptor)
    }

    // Opening a chart for an already priced pair needs only its missing candles.
    // Check settings and freshness again after any app/widget refresh ahead of us.
    func refreshHistory(for pair: TrackedPair) async throws {
        let (descriptor, _) = try await acquireLease()
        defer { store.endRefresh(descriptor) }
        try store.setCompletedFullRefresh(false, descriptor: descriptor)
        guard try store.readSettings().pairs.contains(pair), let catalog = try store.readCatalog() else { return }
        try await loadHistory(catalog: catalog, pairs: [pair], historyPair: pair, api: KrakenAPI(store: store))
    }

    private func acquireLease() async throws -> (descriptor: Int32, waited: Bool) {
        // The other process may be suspended while it holds the network lease.
        // Never steal its lock or leave the refresh control spinning indefinitely.
        let deadline = ContinuousClock.now.advanced(by: leaseTimeout)
        var waited = false
        while true {
            try Task.checkCancellation()
            if let descriptor = try store.beginRefresh() { return (descriptor, waited) }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw PriceError.refreshBusy }
            waited = true
            try await Task.sleep(for: min(remaining, .milliseconds(250)))
        }
    }

    private func refreshKraken(pairs: [TrackedPair], updateCatalog: Bool, historyPair: TrackedPair?, attemptedAt: Date) async throws {
        guard !pairs.isEmpty else { return }
        var catalog = try store.readCatalog()
        let api = KrakenAPI(store: store)
        var catalogWarning: LocalizedMessage?
        var fetchedCatalog = false
        let catalogExpired = catalog.map { Date().timeIntervalSince($0.fetchedAt) >= 86_400 } ?? true
        let catalogRetryAt = catalog?.retryAt ?? .distantPast
        if updateCatalog && catalogExpired && catalogRetryAt > attemptedAt {
            catalogWarning = LocalizedMessage("error.catalogRetry", .date(catalogRetryAt))
        }
        if (catalog == nil || (updateCatalog && catalogExpired)) && catalogRetryAt <= attemptedAt {
            do {
                let freshCatalog = try await fetchCatalog(api: api, preserving: catalog)
                try Task.checkCancellation()
                try store.saveCatalog(freshCatalog)
                catalog = freshCatalog
                fetchedCatalog = true
            } catch let error as PriceError {
                guard let savedCatalog = catalog else {
                    try Task.checkCancellation()
                    try saveKrakenFailure(error, pairs: pairs, attemptedAt: attemptedAt)
                    return
                }
                if case .rateLimited = error {
                    try Task.checkCancellation()
                    try saveKrakenFailure(error, pairs: pairs, attemptedAt: attemptedAt)
                    return
                }
                catalog = try postponeCatalogRefresh(savedCatalog)
                catalogWarning = LocalizedMessage("error.catalogSaved", .message(error.message))
            }
        }
        guard var catalog else {
            try Task.checkCancellation()
            try saveKrakenFailure(PriceError.catalogUnavailable, pairs: pairs, attemptedAt: attemptedAt)
            return
        }
        let canProbe = (catalog.retryAt ?? .distantPast) <= attemptedAt
        var requested = Set(catalog.uniqueMarketIDs(for: pairs, includingUnavailable: canProbe))
        var loaded = try await loadPrices(catalog: catalog, marketIDs: requested, api: api)
        if case .unknownMarket? = loaded.failure, updateCatalog, canProbe, !fetchedCatalog {
            do {
                let fresh = try await fetchCatalog(api: api, preserving: catalog)
                try Task.checkCancellation()
                try store.saveCatalog(fresh)
                catalog = fresh
                catalogWarning = nil
                requested = Set(fresh.uniqueMarketIDs(for: pairs, includingUnavailable: true))
                loaded = try await loadPrices(catalog: fresh, marketIDs: requested, api: api, existing: loaded)
            } catch let error as PriceError {
                if case .rateLimited = error {
                    loaded.failure = error
                } else {
                    catalog = try postponeCatalogRefresh(catalog)
                    catalogWarning = LocalizedMessage("error.catalogSaved", .message(error.message))
                }
            }
        }
        catalog = try await reconcileTickerAvailability(&loaded, catalog: catalog, api: api)
        var rejected = loaded.unknownIDs.intersection(catalog.unavailableTickerIDs)
        // A newly rejected route can expose another candidate. Never retry a market
        // twice in the fallback pass or continue after a provider-wide cooldown.
        while !loaded.isRateLimited {
            var marketIDs = Set(catalog.uniqueMarketIDs(for: pairs))
            if canProbe, !rejected.isEmpty {
                marketIDs.formUnion(catalog.uniqueMarketIDs(for: pairs, excluding: rejected))
            }
            let fallback = marketIDs.subtracting(requested)
            guard !fallback.isEmpty else { break }
            requested.formUnion(fallback)
            let earlierFailure = loaded.failure
            loaded = try await loadPrices(catalog: catalog, marketIDs: fallback, api: api, existing: loaded)
            catalog = try await reconcileTickerAvailability(&loaded, catalog: catalog, api: api)
            rejected.formUnion(loaded.unknownIDs.intersection(catalog.unavailableTickerIDs))
            loaded.failure = loaded.failure ?? earlierFailure
        }
        let failureMessage = loaded.failure?.message
        try Task.checkCancellation()
        var quotes: [String: Quote] = [:]
        var errors: [String: LocalizedMessage] = [:]
        for pair in pairs {
            let id = pair.id.uuidString
            guard let route = catalog.route(for: pair) else {
                errors[id] = LocalizedMessage("error.noActiveMarket")
                continue
            }
            guard let value = route.value(prices: loaded.prices),
                  let receivedAt = route.marketIDs.compactMap({ loaded.receivedDates[$0] }).min() else {
                errors[id] = failureMessage ?? LocalizedMessage("error.krakenMissingPrice")
                continue
            }
            quotes[id] = Quote(value: value, receivedAt: receivedAt, isCalculated: route.isCalculated,
                               marketIDs: route.marketIDs)
        }
        let unresolvedFailure: LocalizedMessage?
        if case .unknownMarket? = loaded.failure, errors.isEmpty {
            unresolvedFailure = nil
        } else {
            unresolvedFailure = failureMessage
        }
        let message = unresolvedFailure ?? catalogWarning ?? (errors.isEmpty ? nil : LocalizedMessage("error.partialUpdate"))
        try Task.checkCancellation()
        let saved = try store.saveQuotes(quotes, for: pairs, errors: errors, message: message, attemptedAt: attemptedAt)
        await onKrakenQuotes?(saved)
        try Task.checkCancellation()
        guard !loaded.isRateLimited else { return }
        let historyPairs = historyPair == nil ? pairs.filter { quotes[$0.id.uuidString] != nil } : pairs
        guard !historyPairs.isEmpty else { return }
        try await loadHistory(catalog: catalog, pairs: historyPairs, historyPair: historyPair, api: api)
    }

    private func saveKrakenFailure(_ error: PriceError, pairs: [TrackedPair], attemptedAt: Date) throws {
        let message = error.message
        let errors = Dictionary(uniqueKeysWithValues: pairs.map { ($0.id.uuidString, message) })
        try store.saveQuotes([:], for: pairs, errors: errors, message: message, attemptedAt: attemptedAt)
    }

    private func refreshYahoo(pairs: [TrackedPair], attemptedAt: Date) async throws {
        guard !pairs.isEmpty, try store.reserveYahooRequest() else { return }
        var quotes: [String: Quote] = [:]
        var errors: [String: LocalizedMessage] = [:]
        do {
            let quote = try await YahooAPI.shared.fetchPrice()
            for pair in pairs where pair.isVanguard {
                quotes[pair.id.uuidString] = quote
            }
            try store.recordYahooSuccess()
        } catch is CancellationError {
            if try store.recordYahooCancellation() {
                let message = LocalizedMessage("error.yahooCanceled")
                let canceledErrors = Dictionary(uniqueKeysWithValues: pairs.map { ($0.id.uuidString, message) })
                try store.saveQuotes([:], for: pairs, errors: canceledErrors, message: nil,
                                     attemptedAt: attemptedAt, updateMessage: false)
            }
            throw CancellationError()
        } catch let error as PriceError {
            let requestedDate: Date?
            if case .yahooRateLimited(let retryAt) = error {
                requestedDate = retryAt
            } else {
                requestedDate = nil
            }
            _ = try store.recordYahooFailure(retryAt: requestedDate)
            for pair in pairs {
                errors[pair.id.uuidString] = error.message
            }
        }
        try store.saveQuotes(quotes, for: pairs, errors: errors, message: nil, attemptedAt: attemptedAt, updateMessage: false)
    }

    private func loadHistory(catalog: MarketCatalog, pairs: [TrackedPair], historyPair: TrackedPair?, api: KrakenAPI) async throws {
        let cache = try store.readHistory()
        let now = Date()
        let marketIDs: Set<String>
        let requestCount: Int
        if let historyPair {
            guard pairs.contains(historyPair), let route = catalog.route(for: historyPair) else { return }
            marketIDs = Set(route.marketIDs)
            requestCount = 2
        } else {
            marketIDs = Set(catalog.uniqueMarketIDs(for: pairs))
            requestCount = 1
        }
        let stale = marketIDs.filter { cache.markets[$0]?.shouldRefresh(at: now) ?? true }
        guard !stale.isEmpty else { return }
        let markets = catalog.markets.filter { stale.contains($0.id) }.sorted { left, right in
            let leftDate = max(cache.markets[left.id]?.fetchedAt ?? .distantPast, cache.markets[left.id]?.retryAt ?? .distantPast)
            let rightDate = max(cache.markets[right.id]?.fetchedAt ?? .distantPast, cache.markets[right.id]?.retryAt ?? .distantPast)
            return leftDate == rightDate ? left.id < right.id : leftDate < rightDate
        }
        for market in markets.prefix(requestCount) {
            try Task.checkCancellation()
            do {
                let history = try await api.fetchHistory(market: market, previous: cache.markets[market.id])
                try Task.checkCancellation()
                try store.saveHistory(history, for: market.id)
            } catch let error as PriceError {
                try Task.checkCancellation()
                var saved = cache.markets[market.id] ?? MarketHistory(points: [], fetchedAt: .distantPast)
                saved.error = error.message
                let retry = Date().addingTimeInterval(120)
                if case .rateLimited(let retryAt) = error {
                    saved.retryAt = max(retryAt, retry)
                    try store.saveHistory(saved, for: market.id)
                    return
                }
                saved.retryAt = retry
                try store.saveHistory(saved, for: market.id)
            }
        }
    }

    private func fetchCatalog(api: KrakenAPI, preserving previous: MarketCatalog?) async throws -> MarketCatalog {
        let fresh = try await api.fetchCatalog()
        guard let previous, !previous.unavailableTickerIDs.isEmpty else { return fresh }
        let unavailable = previous.unavailableTickerIDs.intersection(fresh.markets.map(\.id))
        return fresh.withAvailability(unavailable: unavailable, retryAt: unavailable.isEmpty ? nil : previous.retryAt)
    }

    private func postponeCatalogRefresh(_ catalog: MarketCatalog) throws -> MarketCatalog {
        let savedCatalog = catalog.withAvailability(unavailable: catalog.unavailableTickerIDs,
                                                    retryAt: Date().addingTimeInterval(120))
        try Task.checkCancellation()
        try store.saveCatalog(savedCatalog)
        return savedCatalog
    }

    private func reconcileTickerAvailability(_ loaded: inout PriceBatch, catalog: MarketCatalog,
                                             api: KrakenAPI) async throws -> MarketCatalog {
        var unavailable = catalog.unavailableTickerIDs
        var retryAt = catalog.retryAt
        if case .unknownMarket? = loaded.failure {
            do {
                let affected = catalog.markets.filter { loaded.unknownIDs.contains($0.id) }
                if affected.count > 1 {
                    // A rejected batch may contain healthy markets. Unfiltered tickers identify them.
                    let recovered = try await api.fetchPrices(markets: affected, allMarkets: true)
                    loaded.merge(recovered)
                    loaded.unknownIDs.subtract(recovered.keys)
                }
                unavailable.formUnion(loaded.unknownIDs)
                retryAt = Date().addingTimeInterval(120)
                if loaded.unknownIDs.isEmpty { loaded.failure = nil }
            } catch let error as PriceError {
                loaded.failure = error
            }
        }
        let recovered = unavailable.intersection(loaded.prices.keys)
        unavailable.subtract(recovered)
        if !recovered.isEmpty && unavailable.isEmpty { retryAt = nil }
        guard unavailable != catalog.unavailableTickerIDs || retryAt != catalog.retryAt else { return catalog }
        let updated = catalog.withAvailability(unavailable: unavailable, retryAt: retryAt)
        try Task.checkCancellation()
        try store.saveCatalog(updated)
        return updated
    }

    private struct PriceBatch {
        var prices: [String: Decimal] = [:]
        var receivedDates: [String: Date] = [:]
        var unknownIDs: Set<String> = []
        var failure: PriceError?

        var isRateLimited: Bool {
            if case .rateLimited? = failure { return true }
            return false
        }

        mutating func merge(_ values: [String: Decimal]) {
            let now = Date()
            for (id, value) in values {
                prices[id] = value
                receivedDates[id] = now
            }
        }
    }

    private func loadPrices(catalog: MarketCatalog, marketIDs: Set<String>, api: KrakenAPI,
                            existing: PriceBatch = PriceBatch()) async throws -> PriceBatch {
        // Kraken keys both ticker requests and responses by market identity. On a catalog
        // retry, keep prices already returned for those IDs within this same refresh.
        let markets = catalog.markets.filter { marketIDs.contains($0.id) && existing.prices[$0.id] == nil }
        var loaded = existing
        loaded.failure = nil
        loaded.unknownIDs = []
        batches: for start in stride(from: 0, to: markets.count, by: 50) {
            try Task.checkCancellation()
            let batch = Array(markets[start..<min(start + 50, markets.count)])
            do {
                let values = try await api.fetchPrices(markets: batch)
                loaded.merge(values)
            } catch let error as PriceError {
                switch error {
                case .rateLimited:
                    loaded.failure = error
                    break batches
                case .unknownMarket:
                    // The error only describes this batch. Other batches can still yield fresh quotes.
                    loaded.unknownIDs.formUnion(batch.map(\.id))
                    loaded.failure = error
                default:
                    if loaded.failure == nil { loaded.failure = error }
                }
            }
        }
        try Task.checkCancellation()
        return loaded
    }
}
