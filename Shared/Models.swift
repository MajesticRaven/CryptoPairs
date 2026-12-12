import Foundation
import os

enum AppIdentity {
    static var groupID: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "CryptoPairsAppGroup") as? String,
              value.hasPrefix("group.") else { return nil }
        return value
    }
    static let widgetKind = "CryptoPairsWidget"
}

struct TrackedPair: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var base: String
    var quote: String
    var source: PairSource?

    init(id: UUID = UUID(), base: String, quote: String, source: PairSource? = nil) {
        self.id = id
        self.base = base
        self.quote = quote
        self.source = source
    }

    var symbol: String { "\(base)/\(quote)" }
    var isYahooMarket: Bool { source == .yahooMarket }
    var isVanguard: Bool { isYahooMarket && base == "VWCE" && quote == "EUR" }

    static let vanguard = TrackedPair(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000005")!,
        base: "VWCE", quote: "EUR", source: .yahooMarket
    )
}

enum PairSource: String, Codable, Sendable {
    // Keep the stored identifier so installed watchlists retain their ETF.
    case yahooMarket = "yahooAsk"
}

struct AppSettings: Codable, Equatable, Sendable {
    var pairs: [TrackedPair]
    var refreshInterval: Int
    var yahooETFAdded: Bool?

    init(pairs: [TrackedPair] = Self.defaultPairs, refreshInterval: Int = 10, yahooETFAdded: Bool? = true) {
        self.pairs = pairs
        self.refreshInterval = refreshInterval
        self.yahooETFAdded = yahooETFAdded
    }

    func nextKrakenRefreshDate(interval: Int, retryAt: Date, since lastRefresh: Date) -> Date? {
        guard interval > 0, pairs.contains(where: { !$0.isYahooMarket }) else { return nil }
        return max(lastRefresh.addingTimeInterval(TimeInterval(interval)), retryAt)
    }

    func nextRefreshDate(interval: Int, krakenRetryAt: Date, yahooNextRequestAt: Date,
                         now: Date = Date(), lastKrakenRefresh: Date? = nil) -> Date? {
        guard interval > 0 else { return nil }
        var dates: [Date] = []
        if let kraken = nextKrakenRefreshDate(interval: interval, retryAt: krakenRetryAt, since: lastKrakenRefresh ?? now) {
            dates.append(kraken)
        }
        if pairs.contains(where: \.isYahooMarket) {
            dates.append(max(now.addingTimeInterval(1), yahooNextRequestAt))
        }
        return dates.min()
    }

    static let defaultPairs = [
        TrackedPair(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, base: "BTC", quote: "USD"),
        TrackedPair(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, base: "ETH", quote: "USD"),
        TrackedPair(id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!, base: "NEAR", quote: "USD"),
        .vanguard,
        TrackedPair(id: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!, base: "NEAR", quote: "ETH")
    ]
}

struct Market: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let base: String
    let quote: String
    let requestName: String
}

struct MarketCatalog: Codable, Sendable {
    let fetchedAt: Date
    let markets: [Market]
    let retryAt: Date?
    let unavailableTickerIDs: Set<String>
    private let marketIDs: [CurrencyPair: [String]]
    private let cachedAssets = OSAllocatedUnfairLock<[String]?>(initialState: nil)

    private struct CurrencyPair: Hashable {
        let base: String
        let quote: String
    }

    private enum CodingKeys: String, CodingKey { case fetchedAt, markets, retryAt, unavailableTickerIDs }

    init(fetchedAt: Date, markets: [Market], retryAt: Date? = nil, unavailableTickerIDs: Set<String> = []) {
        self.fetchedAt = fetchedAt
        self.markets = markets
        self.retryAt = retryAt
        self.unavailableTickerIDs = unavailableTickerIDs
        marketIDs = Dictionary(grouping: markets, by: { CurrencyPair(base: $0.base, quote: $0.quote) })
            .mapValues { $0.map(\.id) }
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(fetchedAt: fields.decode(Date.self, forKey: .fetchedAt),
                      markets: fields.decode([Market].self, forKey: .markets),
                      retryAt: fields.decodeIfPresent(Date.self, forKey: .retryAt),
                      unavailableTickerIDs: fields.decodeIfPresent(Set<String>.self, forKey: .unavailableTickerIDs) ?? [])
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(fetchedAt, forKey: .fetchedAt)
        try fields.encode(markets, forKey: .markets)
        try fields.encodeIfPresent(retryAt, forKey: .retryAt)
        if !unavailableTickerIDs.isEmpty {
            try fields.encode(unavailableTickerIDs.sorted(), forKey: .unavailableTickerIDs)
        }
    }

    var assets: [String] {
        // The widget never opens a picker. Build the sorted list only on first use.
        cachedAssets.withLock { assets in
            if let assets { return assets }
            var symbols = Set<String>()
            for market in markets {
                symbols.insert(market.base)
                symbols.insert(market.quote)
            }
            let sorted = symbols.sorted()
            assets = sorted
            return sorted
        }
    }

    func withAvailability(unavailable: Set<String>, retryAt: Date?) -> MarketCatalog {
        MarketCatalog(fetchedAt: fetchedAt, markets: markets, retryAt: retryAt, unavailableTickerIDs: unavailable)
    }

    func route(for pair: TrackedPair, includingUnavailable: Bool = false) -> PriceRoute? {
        route(for: pair, excluding: includingUnavailable ? [] : unavailableTickerIDs)
    }

    private func route(for pair: TrackedPair, excluding excluded: Set<String>) -> PriceRoute? {
        guard !pair.isYahooMarket, pair.base != pair.quote else { return nil }
        if let leg = leg(base: pair.base, quote: pair.quote, excluding: excluded) {
            return PriceRoute(numerator: leg, denominator: nil)
        }
        guard let base = dollarLeg(for: pair.base, excluding: excluded),
              let quote = dollarLeg(for: pair.quote, excluding: excluded) else { return nil }
        return PriceRoute(numerator: base, denominator: quote)
    }

    private func dollarLeg(for asset: String, excluding unavailable: Set<String>) -> PriceLeg? {
        if asset == "USD" { return PriceLeg(marketID: nil, inverted: false) }
        return leg(base: asset, quote: "USD", excluding: unavailable)
    }

    private func leg(base: String, quote: String, excluding unavailable: Set<String>) -> PriceLeg? {
        if let marketID = marketIDs[CurrencyPair(base: base, quote: quote)]?.first(where: { !unavailable.contains($0) }) {
            return PriceLeg(marketID: marketID, inverted: false)
        }
        if let marketID = marketIDs[CurrencyPair(base: quote, quote: base)]?.first(where: { !unavailable.contains($0) }) {
            return PriceLeg(marketID: marketID, inverted: true)
        }
        return nil
    }

    func uniqueMarketIDs(for pairs: [TrackedPair], includingUnavailable: Bool = false) -> [String] {
        uniqueMarketIDs(for: pairs, excluding: includingUnavailable ? [] : unavailableTickerIDs)
    }

    func uniqueMarketIDs(for pairs: [TrackedPair], excluding unavailable: Set<String>) -> [String] {
        Array(Set(pairs.compactMap { route(for: $0, excluding: unavailable) }.flatMap(\.marketIDs))).sorted()
    }

    func minimumInterval(for pairs: [TrackedPair]) -> Int {
        Self.minimumInterval(marketCount: uniqueMarketIDs(for: pairs).count)
    }

    static func minimumInterval(marketCount: Int) -> Int {
        let priceRequests = (marketCount + 49) / 50
        let historyRequests = marketCount == 0 ? 0 : 1
        return max(5, 2 * (priceRequests + historyRequests))
    }
}

struct PriceLeg: Hashable, Sendable {
    let marketID: String?
    let inverted: Bool

    func value(prices: [String: Decimal]) -> Decimal? {
        guard let marketID else { return 1 }
        guard let price = prices[marketID], price > 0 else { return nil }
        return converted(price)
    }

    private func converted(_ price: Decimal) -> Decimal? {
        let value = inverted ? 1 / price : price
        return !value.isNaN && value > 0 ? value : nil
    }

    func history(from markets: [String: MarketHistory]) -> [HistoryPoint]? {
        guard let marketID, let points = markets[marketID]?.points else { return nil }
        guard inverted else { return points }
        return points.compactMap { point in
            converted(point.value).map { HistoryPoint(date: point.date, value: $0) }
        }
    }
}

struct PriceRoute: Hashable, Sendable {
    let numerator: PriceLeg
    let denominator: PriceLeg?

    var marketIDs: [String] { [numerator.marketID, denominator?.marketID].compactMap { $0 } }
    var isCalculated: Bool { denominator != nil || numerator.inverted }

    func value(prices: [String: Decimal]) -> Decimal? {
        guard let base = numerator.value(prices: prices) else { return nil }
        if let denominator {
            guard let quote = denominator.value(prices: prices), quote > 0 else { return nil }
            return ratio(base, quote)
        }
        return base
    }

    private func ratio(_ base: Decimal, _ quote: Decimal) -> Decimal? {
        let value = base / quote
        return !value.isNaN && value > 0 ? value : nil
    }

    func history(from markets: [String: MarketHistory]) -> [HistoryPoint] {
        let bases = numerator.history(from: markets)
        guard let denominator, denominator.marketID != nil else { return bases ?? [] }
        guard let quotes = denominator.history(from: markets) else { return [] }
        if numerator.marketID == nil {
            return quotes.compactMap { point in
                ratio(1, point.value).map { HistoryPoint(date: point.date, value: $0) }
            }
        }
        guard let bases else { return [] }
        var quoteIndex = 0
        return bases.compactMap { base in
            while quoteIndex < quotes.count, quotes[quoteIndex].date < base.date { quoteIndex += 1 }
            guard quoteIndex < quotes.count, quotes[quoteIndex].date == base.date,
                  let value = ratio(base.value, quotes[quoteIndex].value) else { return nil }
            return HistoryPoint(date: base.date, value: value)
        }
    }
}

struct HistoryPoint: Codable, Hashable, Sendable {
    let date: Date
    let value: Decimal

    static func orderedCloses(_ points: [Self]) -> [Self] {
        let ordered = points.indices.allSatisfy { i in
            let point = points[i]
            return !point.value.isNaN && point.value > 0 && (i == 0 || points[i - 1].date < point.date)
        }
        guard !ordered else { return points }
        // Keep the last valid close when a provider repeats a candle.
        var closes: [Date: Decimal] = [:]
        for point in points where !point.value.isNaN && point.value > 0 { closes[point.date] = point.value }
        return closes.map { Self(date: $0.key, value: $0.value) }.sorted { $0.date < $1.date }
    }
}

struct MarketHistory: Codable, Equatable, Sendable {
    let points: [HistoryPoint]
    let fetchedAt: Date
    var retryAt: Date?
    var error: LocalizedMessage?

    private enum CodingKeys: String, CodingKey { case points, fetchedAt, retryAt, error }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(points: fields.decode([HistoryPoint].self, forKey: .points),
                      fetchedAt: fields.decode(Date.self, forKey: .fetchedAt),
                      retryAt: fields.decodeIfPresent(Date.self, forKey: .retryAt),
                      error: fields.decodeIfPresent(LocalizedMessage.self, forKey: .error))
    }

    init(points: [HistoryPoint], fetchedAt: Date, retryAt: Date? = nil, error: LocalizedMessage? = nil) {
        self.points = HistoryPoint.orderedCloses(points)
        self.fetchedAt = fetchedAt
        self.retryAt = retryAt
        self.error = error
    }
}

struct HistoryCache: Codable, Sendable {
    private enum CodingKeys: String, CodingKey { case markets }
    private typealias Series = OSAllocatedUnfairLock<[PriceRoute: [HistoryPoint]]>
    private var calculated = Series(initialState: [:])
    var markets: [String: MarketHistory] {
        // Copies of an old snapshot keep their own derived series.
        didSet { calculated = Series(initialState: [:]) }
    }

    init(markets: [String: MarketHistory] = [:]) {
        self.markets = markets
    }

    func points(for route: PriceRoute) -> [HistoryPoint] {
        guard route.isCalculated else { return route.history(from: markets) }
        if let points = calculated.withLock({ $0[route] }) { return points }
        let points = route.history(from: markets)
        calculated.withLock { series in
            if series.count >= 32, let key = series.keys.first { series.removeValue(forKey: key) }
            series[route] = points
        }
        return points
    }
}

struct Quote: Codable, Hashable, Sendable {
    let value: Decimal
    let receivedAt: Date
    let isCalculated: Bool
    let previousValue: Decimal?
    let marketAt: Date?
    let marketIDs: [String]?

    init(value: Decimal, receivedAt: Date, isCalculated: Bool, previousValue: Decimal? = nil, marketAt: Date? = nil,
         marketIDs: [String]? = nil) {
        self.value = value
        self.receivedAt = receivedAt
        self.isCalculated = isCalculated
        self.previousValue = previousValue
        self.marketAt = marketAt
        self.marketIDs = marketIDs
    }

    func matches(isCalculated: Bool, marketIDs: [String]?) -> Bool {
        guard self.isCalculated == isCalculated else { return false }
        return self.marketIDs == nil || marketIDs == nil || self.marketIDs == marketIDs
    }

    func convertedValue(amount text: String, reversed: Bool, language: AppLanguage = .english) -> Decimal? {
        guard let amount = PriceFormat.quantity(text, language: language), value > 0 else { return nil }
        let result = reversed ? amount / value : amount * value
        guard !result.isNaN, result >= 0, amount == 0 || result > 0 else { return nil }
        return result
    }

    var movement: PriceMovement {
        PriceMovement(from: previousValue, to: value)
    }
}

enum PriceMovement: Sendable {
    case up
    case down
    case unchanged
    case unknown

    init(from previous: Decimal?, to current: Decimal?) {
        guard let previous, let current else {
            self = .unknown
            return
        }
        if current > previous { self = .up }
        else if current < previous { self = .down }
        else { self = .unchanged }
    }
}

struct QuoteCache: Codable, Equatable, Sendable {
    var quotes: [String: Quote] = [:]
    var errors: [String: LocalizedMessage] = [:]
    var message: LocalizedMessage?
    var lastAttempt: Date?
    var pairs: [TrackedPair]?
    var vanguardQuote: Quote?
}

enum PriceError: LocalizedError {
    case storageUnavailable
    case refreshBusy
    case catalogUnavailable
    case invalidResponse
    case provider(LocalizedMessage)
    case rateLimited(Date)
    case unknownMarket
    case yahooRateLimited(Date?)

    var errorDescription: String? { Translations(language: .current)(message) }

    var message: LocalizedMessage {
        switch self {
        case .storageUnavailable:
            return LocalizedMessage("error.appGroup")
        case .refreshBusy:
            return LocalizedMessage("error.refreshBusy")
        case .catalogUnavailable:
            return LocalizedMessage("error.catalogUnavailable")
        case .invalidResponse:
            return LocalizedMessage("error.krakenResponse")
        case .provider(let message):
            return message
        case .rateLimited(let date):
            return LocalizedMessage("error.krakenRateLimit", .date(date))
        case .unknownMarket:
            return LocalizedMessage("error.krakenUnknownMarkets")
        case .yahooRateLimited:
            return LocalizedMessage("error.yahooRateLimit")
        }
    }
}

enum PriceFormat {
    private static let numberStyle = Decimal.FormatStyle.number
        .precision(.fractionLength(0...6))

    private static let dateStyle = Date.FormatStyle()
        .day(.twoDigits).month(.twoDigits).year(.twoDigits)
        .hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)

    static func value(_ value: Decimal, language: AppLanguage = .english) -> String {
        let numberStyle = numberStyle.locale(language.locale)
        if value > 0 && value < Decimal(1) / 1_000_000 {
            return value.formatted(numberStyle.notation(.scientific))
        }
        let formatted = value.formatted(numberStyle)
        return formatted.count > 24 ? value.formatted(numberStyle.notation(.scientific)) : formatted
    }

    static func quantity(_ text: String, language: AppLanguage = .english) -> Decimal? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Accept the thousands separators used by the display formatter and pasted amounts.
        guard raw.utf8.count <= 64 else { return nil }
        let normalized: String
        // "0,125" is a decimal amount even on an English screen with a comma keypad.
        if (language == .english || raw.contains(".")),
           raw.wholeMatch(of: #/[1-9][0-9]{0,2}(?:,[0-9]{3})+(?:\.[0-9]*)?/#) != nil {
            normalized = raw.replacingOccurrences(of: ",", with: "")
        } else {
            normalized = raw.replacingOccurrences(of: ",", with: ".")
        }
        let groups = normalized.components(separatedBy: CharacterSet(charactersIn: " \u{00A0}\u{202F}"))
        if groups.count > 1 {
            guard normalized.wholeMatch(of: #/[0-9]{1,3}(?:[ \u{00A0}\u{202F}][0-9]{3})+(?:\.[0-9]*)?/#) != nil else { return nil }
        } else {
            guard normalized.wholeMatch(of: #/(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)/#) != nil else { return nil }
        }
        let number = groups.joined()
        guard number.filter({ $0.isNumber }).count <= 28,
              let value = Decimal(string: number, locale: Locale(identifier: "en_US_POSIX")),
              !value.isNaN, value >= 0 else { return nil }
        return value
    }

    static func time(_ date: Date, language: AppLanguage = .english) -> String {
        date.formatted(dateStyle.locale(language.locale))
    }
}
