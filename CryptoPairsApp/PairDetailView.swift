import SwiftUI
import Charts

struct PairDetailView: View {
    @Environment(\.translations) private var tr
    @EnvironmentObject private var prices: PriceStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var editorPair: TrackedPair?
    @Binding var editing: Bool
    let pair: TrackedPair

    private var currentPair: TrackedPair {
        prices.settings.pairs.first { $0.id == pair.id } ?? pair
    }

    private var quote: Quote? { prices.cache.quotes[pair.id.uuidString] }

    var body: some View {
        let route = prices.catalog?.route(for: currentPair)
        let markets = route?.marketIDs.compactMap { prices.history.markets[$0] } ?? []
        let history = PriceHistory(route: route, cache: prices.history, quote: quote)
        let historyError = markets.compactMap(\.error).first
        let dates = PricePresentation.dates(now: history.referenceDate, latest: history.points.last?.date, marketAt: quote?.marketAt)
        NavigationStack {
            ScrollView {
                TimelineView(.explicit(dates)) { context in
                    let current = PriceHistory(route: route, cache: prices.history, quote: quote, now: context.date)
                    VStack(alignment: .leading, spacing: 16) {
                        priceHeader(now: context.date)
                        if currentPair.isYahooMarket {
                            etfInformation
                        } else {
                            historyChart(current, error: historyError)
                        }
                        if let quote {
                            PriceCalculator(pair: currentPair, quote: quote)
                                .id(currentPair)
                        }
                        details(history: current, markets: markets, error: historyError)
                    }
                }
                .padding(16)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(currentPair.symbol)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(tr("common.done")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(tr("common.edit"), systemImage: "pencil") { editorPair = currentPair }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: editorPair) { _, pair in editing = pair != nil }
            .sheet(item: $editorPair) { PairEditorView(pair: $0) }
            .task(id: prices.isActive ? currentPair : nil) {
                if prices.isActive && !currentPair.isYahooMarket {
                    await prices.refreshHistory(for: currentPair, ifNeeded: true)
                }
            }
        }
    }

    private func priceHeader(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Text(currentPair.isYahooMarket ? tr("quote.etfPriceHeading") : tr("quote.priceHeading", currentPair.base))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let quote {
                    let layout = dynamicTypeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                        : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
                    layout {
                        Text(PriceFormat.value(quote.value, language: tr.language))
                            .font(.largeTitle.weight(.bold))
                            .foregroundStyle(quote.movement.color(in: colorScheme))
                            .monospacedDigit()
                            .minimumScaleFactor(0.65)
                            .lineLimit(1)
                        Text(currentPair.quote)
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    if currentPair.isYahooMarket {
                        if let date = quote.marketAt {
                            Label(tr("quote.marketTime", PriceFormat.time(date, language: tr.language)), systemImage: "clock")
                                .font(.subheadline)
                                .monospacedDigit()
                        } else {
                            Text(tr("quote.unknownMarketTime"))
                                .font(.subheadline)
                        }
                    }
                    if quote.hasOldMarketPrice(at: now) || quote.hasDelayedLeg {
                        Label(tr(quote.hasDelayedLeg ? "quote.skew" : "quote.oldMarket"), systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    movementDescription(quote.movement)
                        .font(.caption)
                        .foregroundStyle(quote.movement.color(in: colorScheme))
                } else {
                    Text(tr("quote.none"))
                        .font(.title2.weight(.semibold))
                    Text(tr("quote.waitingForPrice"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)

            Divider()
            if currentPair.isYahooMarket {
                let availableAt = prices.yahooNextRequestAt
                TimelineView(.explicit([Date.distantPast, availableAt])) { _ in
                    let waiting = availableAt > Date.now && !prices.yahooBlocked
                    VStack(alignment: .leading, spacing: 18) {
                        refreshRow(waitingForYahoo: waiting && prices.settings.pairs.allSatisfy(\.isYahooMarket))
                        VStack(alignment: .leading, spacing: 4) {
                            Label(tr("quote.nextYahooCheck"), systemImage: "clock")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(prices.yahooBlocked ? tr("error.yahooBudget") : waiting ? PriceFormat.time(availableAt, language: tr.language) : tr("quote.availableNow"))
                                .font(.subheadline)
                                .monospacedDigit()
                            Text(prices.effectiveInterval == 0 ? tr("quote.refreshByTap") : tr("quote.refreshByAppOrWidget"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                refreshRow(waitingForYahoo: false)
            }

            if let error = prices.cache.errors[pair.id.uuidString] {
                VStack(alignment: .leading, spacing: 6) {
                    Label(tr(error), systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                    if quote != nil {
                        Text(tr("quote.showingSavedPrice"))
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.footnote)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
    }

    private func refreshRow(waitingForYahoo: Bool) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(tr("refresh.allPairs")).font(.caption.weight(.medium))
                Text(currentPair.isYahooMarket ? tr("quote.lastYahooPrice") : tr("quote.lastPriceCheck"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(quote.map { PriceFormat.time($0.receivedAt, language: tr.language) } ?? tr("quote.notReceived"))
                    .font(.subheadline)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
            Button(action: refresh) {
                Group {
                    if prices.isRefreshing {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .fontWeight(.semibold)
                    }
                }
                .frame(width: 28, height: 28)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .disabled(prices.isRefreshing || waitingForYahoo)
            .accessibilityLabel(tr("refresh.allPairs"))
        }
    }

    @ViewBuilder
    private func movementDescription(_ movement: PriceMovement) -> some View {
        switch movement {
        case .up:
            Label(tr("quote.rose"), systemImage: "arrow.up.right")
        case .down:
            Label(tr("quote.fell"), systemImage: "arrow.down.right")
        case .unchanged:
            Label(tr("quote.unchanged"), systemImage: "equal")
        case .unknown:
            Text(tr("quote.firstPrice"))
        }
    }

    private func refresh() {
        Task {
            if currentPair.isYahooMarket {
                await prices.refreshNow()
            } else {
                await prices.refreshHistory(for: currentPair)
            }
        }
    }

    private var etfInformation: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Vanguard FTSE All-World", systemImage: "chart.bar.xaxis")
                .font(.headline)
            Text("VWCE.DE · ETF · EUR")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(tr("quote.etfMarketDetail"))
        }
        .font(.footnote)
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
    }

    private func historyChart(_ history: PriceHistory, error: LocalizedMessage?) -> some View {
        let color = history.movement.color(in: colorScheme)
        let changeSymbol = switch history.movement {
        case .up: "arrow.up.right"
        case .down: "arrow.down.right"
        case .unchanged, .unknown: "equal"
        }
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(tr("chart.past24Hours")).font(.headline)
                Button(tr("chart.refresh"), systemImage: "arrow.clockwise") {
                    Task { await prices.refreshChart(for: currentPair) }
                }
                .disabled(prices.isRefreshing || prices.catalog?.route(for: currentPair) == nil)
                if history.hasGaps { Text(tr("chart.gaps")).font(.caption) }
                if history.isQueued { Text(tr("chart.queued")).font(.caption) }
                if let latest = history.points.last?.date {
                    Text(tr("chart.lastPoint", PriceFormat.time(latest, language: tr.language))).font(.caption)
                }
                if let change = history.changeText(in: tr.language) {
                    Label("≈ \(change)", systemImage: changeSymbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(color)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(color.opacity(0.1), in: Capsule())
                        .accessibilityLabel(tr("chart.changeApproximate", change))
                }
            }
            if !history.points.isEmpty {
                DailyPriceChart(history: history, currency: currentPair.quote)
                    .id(currentPair)
                    .frame(height: dynamicTypeSize.isAccessibilitySize ? 300 : 240)
                Text(tr("chart.gestureHelp"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                let loading = prices.isRefreshing && error == nil
                ContentUnavailableView {
                    Label(loading ? tr("chart.loading") : tr("chart.unavailable"), systemImage: "chart.xyaxis.line")
                } description: {
                    Text(error.map { tr($0) } ?? (loading ? tr("chart.loadingDetail") : tr("chart.unavailableDetail")))
                }
                .frame(minHeight: 240)
            }
        }
        .padding(20)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
    }

    private func details(history: PriceHistory, markets: [MarketHistory], error: LocalizedMessage?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("quote.about"))
                .font(.headline)
                .foregroundStyle(.primary)
            if currentPair.isYahooMarket {
                Label("Yahoo · Xetra", systemImage: "network")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Text(tr("quote.yahooDelay"))
                Text(tr("quote.marketClosed"))
            } else {
                cryptoDetails(history: history, markets: markets, error: error)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
    }

    @ViewBuilder
    private func cryptoDetails(history: PriceHistory, markets: [MarketHistory], error: LocalizedMessage?) -> some View {
        Label(tr("chart.krakenSampling"), systemImage: "network")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
        if quote?.isCalculated == true {
            Text(tr("chart.calculatedHelp"))
        }
        if let date = markets.filter({ !$0.points.isEmpty }).map(\.fetchedAt).min() {
            Text(tr("chart.lastCheck", PriceFormat.time(date, language: tr.language)))
        }
        if !history.points.isEmpty && !history.isComplete {
            Text(tr("chart.incompleteHelp"))
        }
        if let error, !history.points.isEmpty {
            Label(tr("chart.updateFailure", tr(error)), systemImage: "exclamationmark.circle")
                .foregroundStyle(.orange)
        }
        Text(tr("chart.approximationHelp"))
    }
}

private struct PriceCalculator: View {
    @Environment(\.translations) private var tr
    let pair: TrackedPair
    let quote: Quote
    @State private var amount = "1"
    @State private var reverseConversion = false
    @FocusState private var amountFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(tr("calculator.title"), systemImage: "equal.circle")
                .font(.headline)
            HStack(spacing: 12) {
                TextField(tr("calculator.amount"), text: $amount)
                    .keyboardType(.decimalPad)
                    .focused($amountFocused)
                    .font(.title2.weight(.medium))
                    .accessibilityLabel(tr("calculator.amountIn", reverseConversion ? pair.quote : pair.base))
                Text(reverseConversion ? pair.quote : pair.base)
                    .foregroundStyle(.secondary)
                Button {
                    reverseConversion.toggle()
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .accessibilityLabel(tr("calculator.reverse"))
            }
            Divider()
            let quantity = PriceFormat.typedQuantity(amount)
            if let grouped = PriceFormat.groupedAlternative(amount), let quantity {
                Text(tr("calculator.interpreted", PriceFormat.value(quantity, language: tr.language)))
                    .font(.caption)
                Button(tr("calculator.grouped", PriceFormat.value(grouped, language: tr.language))) {
                    amount = NSDecimalNumber(decimal: grouped).stringValue
                }
            }
            if let quantity, let value = quote.convertedValue(amount: quantity, reversed: reverseConversion) {
                Text("≈ \(PriceFormat.value(value, language: tr.language)) \(reverseConversion ? pair.base : pair.quote)")
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
                    .textSelection(.enabled)
            } else {
                Text(quantity == nil
                     ? tr("calculator.amountError")
                     : tr("calculator.rangeError"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text(tr("calculator.help"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(tr("common.done")) { amountFocused = false }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
    }
}

private struct DailyPriceChart: View {
    @Environment(\.translations) private var tr
    @Environment(\.colorScheme) private var colorScheme
    let history: PriceHistory
    let currency: String
    @State private var selectedDate: Date?

    private var color: Color {
        history.movement.color(in: colorScheme)
    }

    private struct Sample: Identifiable {
        let date: Date
        let value: Double
        var id: Date { date }
    }

    private let segments: [[Sample]]
    private let priceRange: ClosedRange<Double>

    init(history: PriceHistory, currency: String) {
        self.history = history
        self.currency = currency
        var segments: [[Sample]] = []
        var low = Double.infinity
        var high = -Double.infinity
        for point in history.points {
            let value = NSDecimalNumber(decimal: point.value).doubleValue
            let sample = Sample(date: point.date, value: value)
            low = min(low, value)
            high = max(high, value)
            if let previous = segments.last?.last, point.date.timeIntervalSince(previous.date) <= 600 {
                segments[segments.count - 1].append(sample)
            } else {
                segments.append([sample])
            }
        }
        self.segments = segments
        if segments.isEmpty {
            priceRange = 0...1
        } else {
            let padding = high == low ? high * 0.01 : (high - low) * 0.12
            priceRange = max(0, low - padding)...(high + padding)
        }
    }

    var body: some View {
        let selectedPoint = selectedDate.flatMap(history.point(near:))
        VStack(alignment: .leading, spacing: 10) {
            Group {
                if let point = selectedPoint {
                    let date = PriceFormat.time(point.date, language: tr.language)
                    Text("\(date) · \(PriceFormat.value(point.value, language: tr.language)) \(currency)")
                } else if selectedDate != nil {
                    Text(tr("chart.noPoint"))
                        .foregroundStyle(.secondary)
                } else {
                    Text(tr("chart.currencyWindow", currency))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .monospacedDigit()
            Chart {
                ForEach(Array(segments.enumerated()), id: \.offset) { segmentIndex, points in
                    if points.count == 1, let point = points.first {
                        PointMark(x: .value(tr("chart.time"), point.date), y: .value(tr("quote.price"), point.value))
                            .foregroundStyle(color)
                    } else {
                        ForEach(points) { point in
                            AreaMark(x: .value(tr("chart.time"), point.date), yStart: .value(tr("chart.baseline"), priceRange.lowerBound),
                                     yEnd: .value(tr("quote.price"), point.value), series: .value(tr("chart.segment"), segmentIndex))
                                .foregroundStyle(LinearGradient(colors: [color.opacity(0.2), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                                .accessibilityHidden(true)
                            LineMark(x: .value(tr("chart.time"), point.date), y: .value(tr("quote.price"), point.value), series: .value(tr("chart.segment"), segmentIndex))
                                .foregroundStyle(color)
                                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        }
                    }
                }
                if let point = selectedPoint {
                    RuleMark(x: .value(tr("chart.selectedTime"), point.date))
                        .foregroundStyle(.secondary.opacity(0.5))
                        .accessibilityHidden(true)
                    PointMark(x: .value(tr("chart.time"), point.date), y: .value(tr("quote.price"), NSDecimalNumber(decimal: point.value).doubleValue))
                        .foregroundStyle(color)
                        .accessibilityHidden(true)
                }
            }
            .chartXScale(domain: history.referenceDate.addingTimeInterval(-86_400)...history.referenceDate)
            .chartYScale(domain: priceRange)
            .chartXSelection(value: $selectedDate)
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 6)) { tick in
                    AxisValueLabel {
                        if let date = tick.as(Date.self) {
                            Text(PriceFormat.clock(date, seconds: false)).foregroundStyle(Color.secondary)
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { axisValue in
                    AxisGridLine().foregroundStyle(.secondary.opacity(0.12))
                    AxisValueLabel {
                        if let value = axisValue.as(Double.self) {
                            Text(PriceFormat.axisValue(value, step: (priceRange.upperBound - priceRange.lowerBound) / 10,
                                                       language: tr.language))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .chartLegend(.hidden)
        }
    }
}
