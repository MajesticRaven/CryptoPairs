import Foundation

struct KrakenAPI {
    let store: SharedStore
    private let session: URLSession = .shared

    private struct Response<T: Decodable>: Decodable {
        let error: [String]
        let result: T?

        private enum CodingKeys: String, CodingKey { case error, result }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            error = try fields.decode([String].self, forKey: .error).filter { !$0.hasPrefix("W") }
            result = error.isEmpty ? try fields.decodeIfPresent(T.self, forKey: .result) : nil
        }
    }

    private struct CatalogMarket: Decodable {
        let base: String
        let quote: String
        let altname: String
        let status: String
    }

    // Keep the position of malformed rows so dropping the final (open) candle
    // can never discard a valid close or promote a partial candle.
    private struct Row<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) {
            value = try? Value(from: decoder)
        }
    }

    private struct Ticker: Decodable {
        let close: String?

        private enum CodingKeys: String, CodingKey { case c }

        init(from decoder: Decoder) {
            // A malformed row must not discard other markets returned in the same batch.
            guard let fields = try? decoder.container(keyedBy: CodingKeys.self),
                  var lastTrade = try? fields.nestedUnkeyedContainer(forKey: .c) else {
                close = nil
                return
            }
            close = try? lastTrade.decode(String.self)
        }
    }

    private static func positivePrice(_ raw: String) -> Decimal? {
        // Decimal(string:) accepts numeric prefixes, including a truncated exponent.
        guard raw.wholeMatch(of: #/[+]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?/#) != nil,
              let price = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
              !price.isNaN, price > 0 else { return nil }
        return price
    }

    private struct Candle: Decodable {
        let openedAt: Date
        let close: Decimal

        init(from decoder: Decoder) throws {
            var values = try decoder.unkeyedContainer()
            let timestamp = try values.decode(Int64.self)
            _ = try values.decode(String.self) // Open
            _ = try values.decode(String.self) // High
            _ = try values.decode(String.self) // Low
            let rawClose = try values.decode(String.self)
            guard timestamp > 0, let close = KrakenAPI.positivePrice(rawClose) else {
                throw PriceError.invalidResponse
            }
            openedAt = Date(timeIntervalSince1970: TimeInterval(timestamp))
            self.close = close
        }
    }

    private struct OHLCResult: Decodable {
        let candles: [String: [Row<Candle>]]

        private struct MarketKey: CodingKey {
            let stringValue: String
            let intValue: Int? = nil

            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: MarketKey.self)
            var candles: [String: [Row<Candle>]] = [:]
            for key in values.allKeys where key.stringValue != "last" {
                candles[key.stringValue] = try? values.decode([Row<Candle>].self, forKey: key)
            }
            self.candles = candles
        }
    }

    func fetchCatalog(preserving previous: MarketCatalog? = nil) async throws -> MarketCatalog {
        let markets: [String: Row<CatalogMarket>] = try await request(
            endpoint: "AssetPairs",
            query: [URLQueryItem(name: "aclass_base", value: "currency")]
        )
        var active: [Market] = []
        var invalid: Set<String> = []
        for (id, row) in markets {
            guard let market = row.value, !id.isEmpty, !market.status.isEmpty,
                  !market.base.isEmpty, !market.quote.isEmpty, market.base != market.quote,
                  !market.altname.isEmpty, !market.altname.contains(",") else {
                invalid.insert(id)
                continue
            }
            if market.status == "online" {
                active.append(Market(id: id, base: market.base, quote: market.quote, requestName: market.altname))
            }
        }
        guard !active.isEmpty else { throw PriceError.invalidResponse }
        if let previous { active += previous.markets.filter { invalid.contains($0.id) } }
        let ids = Set(active.map(\.id))
        let unavailable = previous?.unavailableTickerIDs.intersection(ids) ?? []
        let retry = invalid.isEmpty ? (unavailable.isEmpty ? nil : previous?.retryAt) : Date().addingTimeInterval(120)
        return MarketCatalog(fetchedAt: Date(), markets: active.sorted { $0.id < $1.id }, retryAt: retry,
                             unavailableTickerIDs: unavailable, missingTickerIDs: previous?.missingTickerIDs.intersection(ids) ?? [],
                             incomplete: !invalid.isEmpty)
    }

    func fetchPrices(markets: [Market], allMarkets: Bool = false) async throws -> [String: Decimal] {
        guard !markets.isEmpty else { return [:] }
        let query = allMarkets ? [] : [URLQueryItem(name: "pair", value: markets.map(\.requestName).joined(separator: ","))]
        let tickers: [String: Ticker] = try await request(
            endpoint: "Ticker",
            query: query
        )
        var prices: [String: Decimal] = [:]
        for market in markets {
            guard let raw = tickers[market.id]?.close, let value = Self.positivePrice(raw) else { continue }
            prices[market.id] = value
        }
        return prices
    }

    func fetchHistory(market: Market, previous: MarketHistory? = nil) async throws -> MarketHistory {
        let now = Date()
        let cutoff = now.addingTimeInterval(-86_400)
        // Keep one overlapping closed candle so an exchange correction replaces our cached close.
        // A cache without the start of the 24h window still needs the full range.
        var since = cutoff.addingTimeInterval(-600)
        if let previous, let first = previous.points.first, let last = previous.points.last,
           first.date <= cutoff, last.date > cutoff, last.date <= now {
            since = last.date.addingTimeInterval(-600)
        }
        let result: OHLCResult = try await request(
            endpoint: "OHLC",
            query: [
                URLQueryItem(name: "pair", value: market.requestName),
                URLQueryItem(name: "interval", value: "5"),
                URLQueryItem(name: "since", value: String(Int(since.timeIntervalSince1970)))
            ]
        )
        guard let candles = result.candles[market.id], !candles.isEmpty else {
            throw PriceError.invalidResponse
        }
        // Kraken always includes the unfinished current candle as its last entry.
        let fetchedAt = Date()
        let closed = candles.dropLast().compactMap { row -> HistoryPoint? in
            guard let candle = row.value else { return nil }
            let date = candle.openedAt.addingTimeInterval(300)
            return date <= fetchedAt ? HistoryPoint(date: date, value: candle.close) : nil
        }
        guard closed.contains(where: { $0.date >= fetchedAt.addingTimeInterval(-86_400) }) else {
            throw PriceError.provider(LocalizedMessage("error.krakenNoCloses"))
        }
        var closes: [Date: Decimal] = [:]
        for point in previous?.points ?? [] where point.date <= fetchedAt { closes[point.date] = point.value }
        for point in closed { closes[point.date] = point.value }
        let windowStart = fetchedAt.addingTimeInterval(-86_400)
        var points = closes.compactMap { date, value in
            date >= windowStart ? HistoryPoint(date: date, value: value) : nil
        }.sorted { $0.date < $1.date }
        if let baseline = closes.keys.filter({ $0 < windowStart }).max(), let value = closes[baseline] {
            points.insert(HistoryPoint(date: baseline, value: value), at: 0)
        }
        return MarketHistory(points: points, fetchedAt: fetchedAt)
    }

    private func request<T: Decodable>(endpoint: String, query: [URLQueryItem]) async throws -> T {
        try await store.reserveRequest()
        try Task.checkCancellation()
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.kraken.com"
        components.path = "/0/public/\(endpoint)"
        components.queryItems = query + [URLQueryItem(name: "assetVersion", value: "1")]
        guard let url = components.url else { throw PriceError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            if error.code == .timedOut {
                throw PriceError.provider(LocalizedMessage("error.krakenTimeout"))
            }
            throw PriceError.provider(LocalizedMessage("error.krakenConnection"))
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw PriceError.invalidResponse }
        let retryAt = RequestBudget.retryDate(http.value(forHTTPHeaderField: "Retry-After"))
        if http.statusCode == 429 || (http.statusCode == 503 && retryAt != nil) {
            try Task.checkCancellation()
            throw PriceError.rateLimited(try store.recordRateLimit(retryAt: retryAt))
        }
        guard (200...299).contains(http.statusCode) else {
            throw PriceError.provider(LocalizedMessage("error.krakenHTTP", .text(String(http.statusCode))))
        }
        let payload: Response<T>
        do {
            payload = try JSONDecoder().decode(Response<T>.self, from: data)
        } catch {
            throw PriceError.invalidResponse
        }
        let errors = payload.error
        if !errors.isEmpty {
            if let throttled = errors.first(where: { $0.contains("Rate limit") || $0.contains("Throttled") }) {
                let rawTimestamp = throttled.split(separator: ":").last.map(String.init)
                let timestamp = rawTimestamp.flatMap {
                    Double($0.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                let retryAt: Date?
                if let timestamp, timestamp.isFinite, timestamp >= 0 {
                    retryAt = Date(timeIntervalSince1970: timestamp)
                } else {
                    retryAt = nil
                }
                try Task.checkCancellation()
                throw PriceError.rateLimited(try store.recordRateLimit(retryAt: retryAt))
            }
            if errors.contains("EQuery:Unknown asset pair") {
                throw PriceError.unknownMarket
            }
            throw PriceError.provider(LocalizedMessage("error.krakenAPI", .text(errors.joined(separator: "; "))))
        }
        guard let result = payload.result else { throw PriceError.invalidResponse }
        try Task.checkCancellation()
        try store.recordRequestSuccess()
        return result
    }

}
