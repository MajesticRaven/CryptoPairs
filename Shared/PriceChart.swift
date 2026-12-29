import SwiftUI

extension PriceMovement {
    func color(in scheme: ColorScheme) -> Color {
        switch self {
        case .up:
            scheme == .dark ? .green : Color(red: 0.06, green: 0.43, blue: 0.25)
        case .down:
            scheme == .dark ? .red : Color(red: 0.76, green: 0.12, blue: 0.18)
        case .unchanged, .unknown:
            .primary
        }
    }
}

enum ChartCoverage: Equatable {
    case none, partial, full

    static func visible(_ crypto: [PriceHistory]) -> Self {
        guard crypto.contains(where: { !$0.points.isEmpty }) else { return .none }
        return crypto.allSatisfy { $0.isComplete && $0.isContinuous } ? .full : .partial
    }
}

struct PriceHistory {
    let points: [HistoryPoint]
    let referenceDate: Date
    let isComplete: Bool
    var isQueued = false

    var isContinuous: Bool {
        points.count > 1 && zip(points, points.dropFirst()).allSatisfy { $1.date.timeIntervalSince($0.date) <= 600 }
    }

    var hasGaps: Bool { points.count > 1 && !isContinuous }

    init(route: PriceRoute?, cache: HistoryCache, quote: Quote?, now: Date = Date()) {
        let currentQuote = route.flatMap { route in
            quote?.matches(isCalculated: route.isCalculated, marketIDs: route.marketIDs) == true ? quote : nil
        }
        // MarketHistory normalizes closes on input. Inversion and timestamp joins preserve that order.
        self.init(ordered: route.map(cache.points(for:)) ?? [], quote: currentQuote, now: now)
        isQueued = route?.marketIDs.contains { cache.markets[$0]?.shouldRefresh(at: now) ?? true } == true
    }

    init(points: [HistoryPoint], quote: Quote?, now: Date = Date()) {
        self.init(ordered: HistoryPoint.orderedCloses(points), quote: quote, now: now)
    }

    func aged(to date: Date) -> PriceHistory {
        var updated = PriceHistory(ordered: points, quote: nil, now: date)
        updated.isQueued = isQueued
        return updated
    }

    private init(ordered points: [HistoryPoint], quote: Quote?, now: Date) {
        referenceDate = now
        let start = now.addingTimeInterval(-86_400)
        var samples = points
        if let last = samples.last, last.date > now {
            let end = Self.lowerBound(of: now, in: samples)
            let pastEnd = samples[end].date == now ? end + 1 : end
            samples.removeSubrange(pastEnd...)
        }
        if let quote, !quote.value.isNaN, quote.value > 0, let last = samples.last, quote.receivedAt > last.date,
           quote.receivedAt.timeIntervalSince(last.date) <= 600, quote.receivedAt <= now {
            samples.append(HistoryPoint(date: quote.receivedAt, value: quote.value))
        }
        let index = Self.lowerBound(of: start, in: samples)
        let preceding = index > 0 ? samples[index - 1] : nil
        var visible = index == 0 ? samples : Array(samples[index...])
        var coversStart = visible.first?.date == start
        if let preceding, let first = visible.first, preceding.date < start, first.date > start,
           first.date.timeIntervalSince(preceding.date) <= 600 {
            let elapsed = start.timeIntervalSince(preceding.date)
            let duration = first.date.timeIntervalSince(preceding.date)
            let value = preceding.value + (first.value - preceding.value) * Decimal(elapsed / duration)
            if !value.isNaN, value > 0 {
                visible.insert(HistoryPoint(date: start, value: value), at: 0)
                coversStart = true
            }
        }
        isComplete = coversStart && (visible.last.map { now.timeIntervalSince($0.date) <= 600 } ?? false)
        self.points = visible
    }

    private static func lowerBound(of date: Date, in points: [HistoryPoint]) -> Int {
        var lower = 0
        var upper = points.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if points[middle].date < date { lower = middle + 1 }
            else { upper = middle }
        }
        return lower
    }

    func point(near date: Date) -> HistoryPoint? {
        let i = Self.lowerBound(of: date, in: points)
        let previous = i > 0 ? points[i - 1] : nil
        let next = i < points.count ? points[i] : nil
        let before = previous.map { date.timeIntervalSince($0.date) } ?? .infinity
        let after = next.map { $0.date.timeIntervalSince(date) } ?? .infinity
        guard min(before, after) <= 300 else { return nil }
        return before <= after ? previous : next
    }

    var movement: PriceMovement {
        guard points.count >= 2 else { return .unknown }
        return PriceMovement(from: points.first?.value, to: points.last?.value)
    }

    var changePercent: Decimal? {
        guard isComplete, points.count > 1,
              let first = points.first, let last = points.last, first.value > 0 else { return nil }
        let change = (last.value / first.value - 1) * 100
        return change.isNaN ? nil : change
    }

    func changeText(in language: AppLanguage = .english) -> String? {
        changePercent.map {
            $0.formatted(.number.locale(language.locale)
                .precision(.fractionLength(0...2)).sign(strategy: .always(includingZero: false))) + "%"
        }
    }
}

// Presentation-only dates. Updating the chart never starts a provider task.
enum PricePresentation {
    static func dates(now: Date, latest: Date?, marketAt: Date?, calendar: Calendar = .current) -> [Date] {
        var dates: Set<Date> = [now]
        if let midnight = calendar.dateInterval(of: .day, for: now)?.end { dates.insert(midnight) }
        if let marketAt { dates.insert(marketAt.addingTimeInterval(Quote.marketGrace + 1)) }
        if let latest {
            dates.insert(latest.addingTimeInterval(601))
            dates.insert(latest.addingTimeInterval(86_401))
            // Advance the plotted window even with polling switched off.
            var date = now.addingTimeInterval(300)
            while date < min(latest, now).addingTimeInterval(86_400) {
                dates.insert(date)
                date.addTimeInterval(300)
            }
        }
        return dates.filter { $0 >= now }.sorted()
    }
}

struct PriceSparkline: View {
    @Environment(\.colorScheme) private var colorScheme
    let points: [HistoryPoint]
    let referenceDate: Date

    private var color: Color {
        guard let first = points.first, let last = points.last else { return .secondary }
        return PriceMovement(from: first.value, to: last.value).color(in: colorScheme)
    }

    var body: some View {
        GeometryReader { geometry in
            if !points.isEmpty {
                Path { path in
                    var low = points[0].value
                    var high = low
                    for point in points.dropFirst() {
                        low = min(low, point.value)
                        high = max(high, point.value)
                    }
                    let span = NSDecimalNumber(decimal: high - low).doubleValue
                    let start = referenceDate.addingTimeInterval(-86_400)
                    for (index, point) in points.enumerated() {
                        let x = point.date.timeIntervalSince(start) / 86_400
                        let fraction = span == 0 ? 0.5 : NSDecimalNumber(decimal: point.value - low).doubleValue / span
                        let position = CGPoint(
                            x: min(1, max(0, x)) * geometry.size.width,
                            y: 2 + (1 - fraction) * max(0, geometry.size.height - 4)
                        )
                        if index == 0 || point.date.timeIntervalSince(points[index - 1].date) > 600 {
                            path.move(to: position)
                            if index + 1 == points.count || points[index + 1].date.timeIntervalSince(point.date) > 600 {
                                path.addLine(to: CGPoint(x: position.x + 0.5, y: position.y))
                            }
                        } else { path.addLine(to: position) }
                    }
                }
                .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }
        .accessibilityHidden(true)
    }
}
