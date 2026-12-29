import SwiftUI
import WidgetKit
import os

private struct WidgetPriceRow: Identifiable {
    let id: String
    let base: String
    let quote: String
    let value: String
    let receivedAt: Date?
    let marketAt: Date?
    let isCalculated: Bool
    let isYahooMarket: Bool
    let movement: PriceMovement
    let error: LocalizedMessage?
    var history: PriceHistory
    var delayedLeg = false
    var yahooRetry: Date?

    func oldMarket(at date: Date) -> Bool {
        marketAt.map { date.timeIntervalSince($0) > Quote.marketGrace } ?? false
    }
}

private struct PriceWidgetEntry: TimelineEntry {
    var date: Date
    var rows: [Int: WidgetPriceRow]
    let pairCount: Int
    let page: Int
    let refreshAvailableAt: Date?
    let message: LocalizedMessage?
    var storageError: LocalizedMessage?
    var busyUntil: Date?
    let language: AppLanguage

    static func preview(for family: WidgetFamily) -> PriceWidgetEntry {
        let date = Date()
        let language = AppLanguage.current
        let pairs: [(base: String, quote: String, value: Decimal, calculated: Bool)] = [
            ("ETH", "USD", Decimal(248942) / 100, false),
            ("NEAR", "USD", Decimal(38721) / 10000, false),
            ("NEAR", "ETH", Decimal(1555) / 1000000, true),
            ("VWCE", "EUR", Decimal(17218) / 100, false),
            ("BTC", "USD", Decimal(6328419) / 100, false),
            ("SOL", "USD", Decimal(14594) / 100, false)
        ]
        let count = family == .systemMedium ? 4 : 6
        let levels = [100, 102, 99, 95, 94, 98, 96, 101, 107, 105, 108, 111, 109,
                      107, 110, 114, 117, 113, 112, 115, 118, 116, 117, 119, 120]
        let rows = pairs.prefix(count).enumerated().map { index, pair in
            let values = index.isMultiple(of: 2) ? levels : Array(levels.reversed())
            let points: [HistoryPoint] = pair.base == "VWCE" ? [] : (0...288).map { pointIndex in
                let hour = pointIndex / 12
                let progress = Decimal(pointIndex % 12) / 12
                let start = Decimal(values[hour])
                let end = Decimal(values[min(hour + 1, 24)])
                return HistoryPoint(
                    date: date.addingTimeInterval(Double(pointIndex - 288) * 300),
                    value: pair.value * (start + (end - start) * progress) / Decimal(values[24])
                )
            }
            var previousValue = pair.value
            if index % 3 == 0 { previousValue *= Decimal(999) / 1000 }
            if index % 3 == 1 { previousValue *= Decimal(1001) / 1000 }
            let quote = Quote(value: pair.value, receivedAt: date, isCalculated: pair.calculated, previousValue: previousValue)
            return WidgetPriceRow(
                id: "\(pair.base)/\(pair.quote)",
                base: pair.base,
                quote: pair.quote,
                value: PriceFormat.value(pair.value, language: language),
                receivedAt: date,
                marketAt: pair.base == "VWCE" ? date.addingTimeInterval(-900) : nil,
                isCalculated: pair.calculated,
                isYahooMarket: pair.base == "VWCE",
                movement: quote.movement,
                error: nil,
                history: PriceHistory(points: points, quote: quote, now: date)
            )
        }
        return PriceWidgetEntry(
            date: date,
            rows: Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.offset, $0.element) }),
            pairCount: rows.count,
            page: 0,
            refreshAvailableAt: nil,
            message: nil,
            storageError: nil,
            language: language
        )
    }
}

private struct PriceWidgetProvider: TimelineProvider {
    private static let recent = OSAllocatedUnfairLock(initialState: [WidgetFamily: PriceWidgetEntry]())
    func placeholder(in context: Context) -> PriceWidgetEntry {
        .preview(for: context.family)
    }

    func getSnapshot(in context: Context, completion: @escaping (PriceWidgetEntry) -> Void) {
        completion(context.isPreview ? .preview(for: context.family) : readEntry(for: context.family))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PriceWidgetEntry>) -> Void) {
        // iOS can request a timeline while the widget is offscreen; read only the shared cache.
        let entry = readEntry(for: context.family)
        let timestamps = entry.rows.values.flatMap { [$0.receivedAt, $0.marketAt].compactMap { $0 } }
        let historyDates = entry.rows.values.flatMap { row -> [Date] in
            if let date = row.marketAt { return [date.addingTimeInterval(Quote.marketGrace + 1)] }
            let history = row.history
            guard let latest = history.points.last?.date else { return [] }
            // Schedule just after the inclusive cutoffs for the percentage and the last chart point.
            return [latest.addingTimeInterval(601), latest.addingTimeInterval(86_401)]
        }
        let schedule = WidgetTimelineSchedule(now: entry.date, timestamps: timestamps, refreshAvailableAt: entry.refreshAvailableAt,
                                              retryStorage: entry.storageError != nil, historyDates: historyDates, busyUntil: entry.busyUntil)
        let entries = schedule.dates.map { date in
            guard date > entry.date else { return entry }
            var copy = entry
            copy.date = date
            copy.rows = entry.rows.mapValues { row in
                var aged = row
                aged.history = row.history.aged(to: date)
                return aged
            }
            return copy
        }
        completion(Timeline(entries: entries, policy: schedule.policy))
    }

    private func readEntry(for family: WidgetFamily) -> PriceWidgetEntry {
        let language = AppLanguage.current
        do {
            let store = try SharedStore()
            let snapshot = try store.readSnapshot(pageScope: family == .systemMedium ? .medium : .large,
                                                  visibleIndices: { total, page in
                WidgetPage.indices(total: total, selection: page, family: family)
            })
            let cache = snapshot.cache
            let date = Date()
            let pairs = snapshot.settings.pairs
            let indices = WidgetPage.indices(total: pairs.count, selection: snapshot.page, family: family)
            var rows: [Int: WidgetPriceRow] = [:]
            for index in indices {
                let pair = pairs[index]
                let key = pair.id.uuidString
                let quote = cache.quotes[key]
                let route = snapshot.catalog?.route(for: pair)
                rows[index] = WidgetPriceRow(
                    id: key,
                    base: pair.base,
                    quote: pair.quote,
                    value: quote.map { PriceFormat.value($0.value, language: language) } ?? "—",
                    receivedAt: quote?.receivedAt,
                    marketAt: quote?.marketAt,
                    isCalculated: quote?.isCalculated ?? false,
                    isYahooMarket: pair.isYahooMarket,
                    movement: quote?.movement ?? .unknown,
                    error: cache.errors[key],
                    history: PriceHistory(route: route, cache: snapshot.history, quote: quote, now: date),
                    delayedLeg: quote?.hasDelayedLeg == true,
                    yahooRetry: pair.isYahooMarket && !snapshot.yahooBlocked ? snapshot.yahooNextRequestAt : nil
                )
            }
            let entry = PriceWidgetEntry(
                date: date,
                rows: rows,
                pairCount: pairs.count,
                page: snapshot.page,
                refreshAvailableAt: !snapshot.yahooBlocked && !pairs.isEmpty && pairs.allSatisfy(\.isYahooMarket) ? snapshot.yahooNextRequestAt : nil,
                message: cache.message,
                storageError: nil,
                busyUntil: snapshot.widgetBusyUntil,
                language: language
            )
            Self.recent.withLock { $0[family] = entry }
            return entry
        } catch {
            if case PriceError.storageBusy = error, var saved = Self.recent.withLock({ $0[family] }) {
                saved.date = Date()
                saved.storageError = PriceError.storageBusy.message
                saved.rows = saved.rows.mapValues { row in
                    var current = row
                    current.history = row.history.aged(to: saved.date)
                    return current
                }
                return saved
            }
            return PriceWidgetEntry(
                date: Date(),
                rows: [:],
                pairCount: 0,
                page: 0,
                refreshAvailableAt: nil,
                message: nil,
                storageError: LocalizedMessage(storageError: error),
                language: language
            )
        }
    }
}

private struct PriceWidgetView: View {
    @Environment(\.translations) private var tr
    @Environment(\.widgetFamily) private var family
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.colorScheme) private var colorScheme
    let entry: PriceWidgetEntry

    private var rowsPerPage: Int {
        WidgetPage.capacity(family: family, textSize: textSize)
    }

    private var page: WidgetPage {
        WidgetPage(total: entry.pairCount, selection: entry.page, capacity: rowsPerPage)
    }

    private var visibleRows: [WidgetPriceRow] {
        page.range.compactMap { entry.rows[$0] }
    }

    private var oldestQuoteAt: Date? {
        visibleRows.compactMap(\.receivedAt).min()
    }

    private var waitingUntil: Date? {
        guard let date = entry.refreshAvailableAt, date > entry.date else { return nil }
        return date
    }

    private var busy: Bool { (entry.busyUntil ?? .distantPast) > entry.date }

    private var controlSize: CGFloat { WidgetPage.controlSize(family: family) }

    private var coverage: ChartCoverage {
        ChartCoverage.visible(visibleRows.filter { !$0.isYahooMarket }.map(\.history))
    }

    private func hasWarning(_ row: WidgetPriceRow) -> Bool {
        row.error != nil || row.oldMarket(at: entry.date) || row.delayedLeg
    }

    private var hasWarning: Bool {
        entry.storageError != nil || entry.message != nil || visibleRows.contains(where: hasWarning)
    }

    private var warningTitle: String {
        visibleRows.contains { $0.error != nil && $0.receivedAt != nil }
            ? tr("widget.savedPrices")
            : tr("widget.warning")
    }

    var body: some View {
        VStack(spacing: family == .systemMedium ? 3 : 8) {
            if entry.rows.isEmpty {
                emptyState
            } else {
                priceList
            }
            if entry.pairCount > 0 || entry.storageError != nil { status }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .containerBackground(Color(uiColor: .systemGroupedBackground), for: .widget)
        .widgetURL(PairLink.list)
    }

    private var priceList: some View {
        VStack(spacing: family == .systemMedium ? 3 : 6) {
            ForEach(visibleRows) { row in
                Link(destination: UUID(uuidString: row.id).map(PairLink.url(for:)) ?? PairLink.list) {
                    priceRow(row)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilityLabel(row))
                .accessibilityValue(accessibilityValue(row))
            }
        }
        .frame(maxHeight: .infinity)
        .invalidatableContent(true)
    }

    private func priceRow(_ row: WidgetPriceRow) -> some View {
        Group {
            if textSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    pairLabel(row)
                    price(row)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        pairLabel(row)
                        Spacer(minLength: 0)
                        sparkline(row)
                            .frame(width: family == .systemMedium ? 36 : 48, height: 18)
                        price(row)
                    }
                    HStack(spacing: 4) {
                        pairLabel(row)
                        Spacer(minLength: 0)
                        price(row)
                    }
                    if family == .systemLarge || rowsPerPage <= 2 {
                        VStack(alignment: .leading, spacing: 0) {
                            pairLabel(row)
                            price(row)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .dynamicTypeSize(...DynamicTypeSize.large)
                    } else {
                        HStack(spacing: 3) {
                            pairLabel(row)
                            Spacer(minLength: 0)
                            price(row)
                        }
                        .dynamicTypeSize(...DynamicTypeSize.small)
                    }
                }
            }
        }
        .padding(.horizontal, 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(rowAccent(row).opacity(0.07))
                }
        }
        .overlay(alignment: .leading) {
            Capsule()
                .fill(rowAccent(row))
                .frame(width: 3)
                .padding(.vertical, family == .systemMedium ? 6 : 8)
        }
        .accessibilityElement(children: .ignore)
        .contentShape(Rectangle())
    }

    private func pairLabel(_ row: WidgetPriceRow) -> some View {
        Text("\(row.base)/\(row.quote)")
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    private func priceColor(_ row: WidgetPriceRow) -> Color {
        row.movement.color(in: colorScheme)
    }

    private func rowAccent(_ row: WidgetPriceRow) -> Color {
        if hasWarning(row) { return .orange }
        switch row.movement {
        case .up, .down: return priceColor(row)
        case .unchanged, .unknown: return .blue
        }
    }

    private func sparkline(_ row: WidgetPriceRow) -> some View {
        Group {
            if row.isYahooMarket {
                Group {
                    if let date = row.marketAt {
                        if Calendar.current.isDate(date, inSameDayAs: entry.date) {
                            Text(PriceFormat.clock(date, seconds: false))
                        } else {
                            Text(date, format: .dateTime.locale(tr.language.locale)
                                .day(.twoDigits).month(.twoDigits))
                        }
                    } else {
                        Text("ETF")
                    }
                }
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            } else if !row.history.points.isEmpty {
                PriceSparkline(points: row.history.points, referenceDate: row.history.referenceDate)
            } else {
                Text(row.history.isQueued ? tr("chart.queueShort") : "—")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .accessibilityHidden(true)
    }

    private func accessibilityLabel(_ row: WidgetPriceRow) -> String {
        if row.isYahooMarket {
            let value = row.receivedAt == nil ? tr("widget.noQuoteShort") : "\(row.value) \(row.quote)"
            return tr("widget.etfPrice", row.base, value)
        }
        if row.receivedAt == nil {
            return tr("widget.pairNoQuote", row.base, row.quote)
        }
        return tr("widget.pairValue", row.base, row.value, row.quote, row.isCalculated ? tr("widget.calculatedSuffix") : "")
    }

    private func accessibilityValue(_ row: WidgetPriceRow) -> String {
        var descriptions: [String] = []
        if let error = row.error {
            descriptions.append(tr(error))
            if let retry = row.yahooRetry, retry > entry.date {
                descriptions.append(tr("widget.yahooAvailable", PriceFormat.time(retry, language: tr.language)))
            }
        }
        if row.oldMarket(at: entry.date) { descriptions.append(tr("quote.oldMarket")) }
        if row.delayedLeg { descriptions.append(tr("quote.skew")) }
        if row.history.hasGaps { descriptions.append(tr("chart.gaps")) }
        if row.history.isQueued { descriptions.append(tr("chart.queued")) }
        if let latest = row.history.points.last?.date {
            descriptions.append(tr("chart.lastPoint", PriceFormat.time(latest, language: tr.language)))
        }
        if row.isYahooMarket, let date = row.marketAt {
            descriptions.append(tr("widget.marketTime", PriceFormat.time(date, language: tr.language)))
        }
        if let date = row.receivedAt {
            descriptions.append(tr("widget.checked", PriceFormat.time(date, language: tr.language)))
        }
        switch row.movement {
        case .up: descriptions.append(tr("widget.priceRose"))
        case .down: descriptions.append(tr("widget.priceFell"))
        case .unchanged: descriptions.append(tr("widget.priceUnchanged"))
        case .unknown: break
        }
        if row.isYahooMarket {
            descriptions.append(tr("widget.yahooFrequency"))
        } else if let change = row.history.changeText(in: tr.language) {
            descriptions.append(tr("widget.dayChange", change))
        } else if row.history.points.count >= 2 {
            descriptions.append(tr("widget.partialHistory"))
        } else {
            descriptions.append(tr("widget.noChart"))
        }
        return descriptions.joined(separator: ". ")
    }

    private func price(_ row: WidgetPriceRow) -> some View {
        HStack(spacing: 3) {
            if hasWarning(row) {
                Image(systemName: row.oldMarket(at: entry.date) || row.delayedLeg ? "clock.badge.exclamationmark" : "exclamationmark.circle")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            if row.isCalculated && row.receivedAt != nil {
                Text("≈")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if row.movement == .up || row.movement == .down {
                Image(systemName: row.movement == .up ? "arrow.up.right" : "arrow.down.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(priceColor(row))
            }
            Text(row.value)
                .font(family == .systemMedium ? .callout.weight(.semibold) : .title3.weight(.semibold))
                .foregroundStyle(row.receivedAt == nil ? Color.secondary : priceColor(row))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(row.quote)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .layoutPriority(1)
    }

    private var status: some View {
        HStack(spacing: 4) {
            if busy {
                Text(tr("widget.busy"))
                    .accessibilityLabel(tr("error.refreshBusy"))
            } else if hasWarning {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel(warningTitle)
                    .accessibilityHint((entry.storageError ?? entry.message).map { tr($0) } ?? tr("widget.openApp"))
            }
            if page.count > 1 {
                pageControls
            } else if !busy && coverage == .full {
                Text(tr("chart.hoursShort"))
                    .accessibilityLabel(tr("widget.chartWindow"))
            } else if !busy && coverage == .partial {
                Text(tr("chart.partial"))
                    .accessibilityLabel(tr("widget.partialHistory"))
            } else if oldestQuoteAt == nil && !entry.rows.isEmpty {
                Text(tr("widget.noPrices"))
            } else if visibleRows.allSatisfy(\.isYahooMarket) && !visibleRows.isEmpty {
                Text("Yahoo")
            } else if visibleRows.contains(where: \.isYahooMarket) {
                Text(tr("list.title"))
            } else if !visibleRows.isEmpty {
                Text("Kraken")
            }
            Spacer(minLength: 4)
            if let date = oldestQuoteAt {
                Label {
                    ViewThatFits(in: .horizontal) {
                        Text(PriceFormat.timestamp(date, now: entry.date, language: tr.language))
                        if Calendar.current.isDate(date, inSameDayAs: entry.date) {
                            Text(PriceFormat.clock(date, seconds: false))
                        } else {
                            Text(date, format: .dateTime.locale(tr.language.locale).day(.twoDigits).month(.twoDigits).year(.twoDigits))
                        }
                    }
                } icon: {
                    Image(systemName: "clock")
                }
                .monospacedDigit()
                .accessibilityLabel(tr("widget.earliestCheck", PriceFormat.time(date, language: tr.language)))
            }
            Button(intent: RefreshPricesIntent(rowsPerPage: rowsPerPage, largeWidget: family == .systemLarge)) {
                Image(systemName: waitingUntil == nil ? "arrow.clockwise" : "hourglass")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: controlSize, height: controlSize)
                    .background(.blue.opacity(0.12), in: Circle())
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(waitingUntil == nil ? Color.blue : Color.secondary)
            .accessibilityLabel(waitingUntil.map { tr("widget.yahooAvailable", PriceFormat.time($0, language: tr.language)) } ?? tr("widget.refreshAll"))
            .disabled(waitingUntil != nil)
        }
        .font(.caption2)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    private var pageControls: some View {
        HStack(spacing: 2) {
            Button(intent: ChangeWidgetPageIntent(delta: -1, rowsPerPage: rowsPerPage, largeWidget: family == .systemLarge)) {
                Image(systemName: "chevron.left")
                    .frame(width: controlSize, height: controlSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(tr("widget.previousPairs"))
            Text("\(page.index + 1)/\(page.count)")
                .monospacedDigit()
                .accessibilityLabel(tr("widget.page", page.index + 1, page.count))
                .accessibilityValue(coverage == .partial ? tr("widget.partialHistory") : coverage == .full ? tr("widget.chartWindow") : "")
            Button(intent: ChangeWidgetPageIntent(delta: 1, rowsPerPage: rowsPerPage, largeWidget: family == .systemLarge)) {
                Image(systemName: "chevron.right")
                    .frame(width: controlSize, height: controlSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(tr("widget.nextPairs"))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.blue)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Text(entry.storageError == nil ? tr("widget.addPairs") : tr("widget.storageUnavailable"))
                .font(.headline)
            Text(entry.storageError.map { tr($0) } ?? tr("widget.selectInApp"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@main
struct CryptoPairsWidget: Widget {
    var body: some WidgetConfiguration {
        let tr = Translations(language: .current)
        return StaticConfiguration(kind: AppIdentity.widgetKind, provider: PriceWidgetProvider()) { entry in
            PriceWidgetView(entry: entry)
                .environment(\.locale, entry.language.locale)
                .environment(\.translations, Translations(language: entry.language))
        }
        .configurationDisplayName(tr("widget.title"))
        .description(tr("widget.description"))
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}
