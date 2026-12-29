import SwiftUI

struct ContentView: View {
    @Environment(\.translations) private var tr
    @EnvironmentObject private var prices: PriceStore
    @Binding var language: AppLanguage
    @Binding var pendingURL: URL?
    @State private var confirmingRestore = false
    @State private var editingDetail = false
    @State private var detailPair: TrackedPair?
    @State private var showingNewPair = false
    @State private var showingSettings = false
    @State private var editMode: EditMode = .inactive

    var body: some View {
        NavigationStack {
            Group {
                if prices.isReady {
                    pairList
                } else if prices.storageError != nil {
                    storageFailure
                } else {
                    ProgressView(tr("list.loading"))
                }
            }
            .navigationTitle(tr("list.title"))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(tr("settings.title"), systemImage: "gearshape") { showingSettings = true }
                        .disabled(!prices.isReady)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(tr(editMode.isEditing ? "common.done" : "common.edit")) {
                        withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                    }
                        .disabled(!prices.isReady || prices.isSavingSettings || prices.settings.pairs.isEmpty)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(tr("list.addPair"), systemImage: "plus") { showingNewPair = true }
                        .disabled(!prices.isReady || prices.isSavingSettings)
                }
            }
            .sheet(item: $detailPair) { PairDetailView(editing: $editingDetail, pair: $0) }
            .sheet(isPresented: $showingNewPair) { PairEditorView(pair: nil) }
            .sheet(isPresented: $showingSettings) { SettingsView(language: $language) }
        }
        .environment(\.editMode, $editMode)
        .onChange(of: pendingURL, initial: true) { _, _ in resolveLink() }
        .onChange(of: canNavigate) { _, _ in resolveLink() }
        .confirmationDialog(tr("storage.restoreQuestion"), isPresented: $confirmingRestore, titleVisibility: .visible) {
            Button(tr("storage.restore"), role: .destructive) { prices.restoreSettings() }
            Button(tr("common.cancel"), role: .cancel) {}
        } message: { Text(tr("storage.restoreDetail")) }
        .onChange(of: prices.settings.pairs.isEmpty) { _, isEmpty in
            if isEmpty { editMode = .inactive }
        }
    }

    private var canNavigate: Bool {
        prices.isReady && prices.isActive && !prices.isOpening && !prices.isSavingSettings &&
            !showingNewPair && !showingSettings && !editingDetail
    }

    private func resolveLink() {
        guard canNavigate, let url = pendingURL else { return }
        pendingURL = nil
        editMode = .inactive
        let id = PairLink.pairID(in: url)
        detailPair = prices.settings.pairs.first { $0.id == id }
    }

    private var pairList: some View {
        List {
            if !prices.settings.pairs.isEmpty {
                refreshStatus
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 4, trailing: 20))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            if prices.krakenBlocked {
                Label(tr(PriceError.krakenBudget.message), systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if prices.yahooBlocked {
                Label(tr(PriceError.yahooBudget.message), systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if prices.storageError != nil || prices.krakenBlocked || prices.yahooBlocked {
                Button(tr("storage.retryRead")) { prices.retryStorage() }
            }
            if let message = prices.storageError ?? prices.cache.message {
                Label(tr(message), systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            if prices.settings.pairs.isEmpty {
                ContentUnavailableView {
                    Label(tr("list.emptyTitle"), systemImage: "chart.line.uptrend.xyaxis")
                } description: {
                    Text(tr("list.emptyDetail"))
                } actions: {
                    Button(tr("list.addPair"), systemImage: "plus") { showingNewPair = true }
                        .buttonStyle(.borderedProminent)
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            ForEach(prices.settings.pairs) { pair in
                let quote = prices.cache.quotes[pair.id.uuidString]
                let route = prices.catalog?.route(for: pair)
                Button {
                    detailPair = pair
                } label: {
                    let history = PriceHistory(route: route, cache: prices.history, quote: quote)
                    let dates = PricePresentation.dates(now: history.referenceDate, latest: history.points.last?.date, marketAt: quote?.marketAt)
                    TimelineView(.explicit(dates)) { context in
                        PairPriceCard(
                            pair: pair,
                            quote: quote,
                            error: prices.cache.errors[pair.id.uuidString],
                            history: PriceHistory(route: route, cache: prices.history, quote: quote, now: context.date),
                            nextYahoo: prices.yahooNextRequestAt
                        )
                    }
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .onAppear { prices.setVisible(pair, true) }
                .onDisappear { prices.setVisible(pair, false) }
                .deleteDisabled(prices.isSavingSettings)
                .moveDisabled(prices.isSavingSettings)
            }
            .onDelete(perform: prices.deletePairs)
            .onMove(perform: prices.movePairs)

            if !prices.settings.pairs.isEmpty {
                Text(tr("list.chartHelp"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 24, bottom: 20, trailing: 24))
            }
        }
        .listStyle(.plain)
        .listRowSpacing(12)
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: .systemGroupedBackground))
        .refreshable { await prices.refreshNow() }
    }

    private var refreshStatus: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(sourceName).foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    intervalButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(sourceName).foregroundStyle(.secondary)
                    intervalButton
                }
            }
            .font(.subheadline)

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(prices.batchProgress.map { tr($0) } ?? (prices.isRefreshing ? tr("refresh.loading") : tr("refresh.lastCheck")))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let date = prices.cache.lastAttempt {
                        Text(PriceFormat.time(date, language: tr.language))
                            .font(.subheadline.weight(.medium))
                            .monospacedDigit()
                            .accessibilityLabel(tr("refresh.lastAttempt", PriceFormat.time(date, language: tr.language)))
                    } else {
                        Text(tr("refresh.noPrices"))
                            .font(.subheadline)
                    }
                }
                Spacer(minLength: 8)
                if prices.settings.pairs.allSatisfy(\.isYahooMarket) {
                    let availableAt = prices.yahooNextRequestAt
                    TimelineView(.explicit([Date.distantPast, availableAt])) { _ in
                        if availableAt > Date.now && !prices.isRefreshing && !prices.yahooBlocked {
                            Label(tr("widget.yahooAvailable", PriceFormat.time(availableAt, language: tr.language)),
                                  systemImage: "hourglass")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        } else {
                            refreshButton
                        }
                    }
                } else {
                    refreshButton
                }
            }
        }
        .padding(.bottom, 4)
    }

    private var refreshButton: some View {
        Button {
            prices.requestRefresh()
        } label: {
            Group {
                if prices.isRefreshing {
                    ProgressView().tint(.accentColor)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.body.weight(.semibold))
                }
            }
            .frame(width: 44, height: 44)
            .background(Color.accentColor.opacity(0.12), in: Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        .accessibilityLabel(tr("refresh.allPairs"))
        .disabled(prices.isRefreshing)
    }

    private var intervalLabel: String {
        let interval = prices.effectiveInterval
        if interval == 0 { return tr("refresh.manual") }
        if interval >= 60 && interval.isMultiple(of: 60) { return tr("refresh.autoMinutes", interval / 60) }
        return tr("refresh.autoSeconds", interval)
    }

    private var intervalButton: some View {
        Button { showingSettings = true } label: {
            Label(
                intervalLabel,
                systemImage: prices.effectiveInterval == 0 ? "hand.tap" : "clock.arrow.circlepath"
            )
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.accentColor.opacity(0.1), in: Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        .accessibilityHint(tr("refresh.configure"))
    }

    private var sourceName: String {
        let hasETF = prices.settings.pairs.contains(where: \.isYahooMarket)
        let hasCrypto = prices.settings.pairs.contains { !$0.isYahooMarket }
        if hasETF { return hasCrypto ? "Kraken · Yahoo" : "Yahoo · Xetra" }
        return "Kraken"
    }

    private var storageFailure: some View {
        ContentUnavailableView {
            Label(tr("storage.title"), systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text(prices.storageError.map { tr($0) } ?? tr("storage.openFailure"))
        } actions: {
            if prices.canRestoreSettings {
                Button(tr("storage.restore")) { confirmingRestore = true }
            }
            Button(tr("common.retry")) { prices.retryStorage() }
                .buttonStyle(.borderedProminent)
        }
    }
}

private struct PairPriceCard: View {
    @Environment(\.translations) private var tr
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.colorScheme) private var colorScheme
    let pair: TrackedPair
    let quote: Quote?
    let error: LocalizedMessage?
    let history: PriceHistory
    let nextYahoo: Date

    private var warning: String? {
        if quote?.hasOldMarketPrice(at: history.referenceDate) == true { return tr("quote.oldMarket") }
        if quote?.hasDelayedLeg == true { return tr("quote.skew") }
        return nil
    }

    private var movement: PriceMovement { quote?.movement ?? .unknown }
    private var priceColor: Color { movement.color(in: colorScheme) }
    private var historyColor: Color {
        history.movement.color(in: colorScheme)
    }

    private var assetColor: Color {
        switch pair.base {
        case "BTC": .orange
        case "ETH": .indigo
        case "NEAR": .teal
        case "VWCE": .blue
        default: .cyan
        }
    }

    private var assetMark: String {
        switch pair.base {
        case "BTC": "₿"
        case "ETH": "Ξ"
        default: String(pair.base.prefix(1))
        }
    }

    private var pairDescription: String {
        if pair.isYahooMarket { return tr("pair.etfMarketPrice") }
        guard let quote else { return tr("pair.cryptoPair") }
        return quote.isCalculated ? tr("pair.calculated") : tr("pair.direct")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text(assetMark)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(assetColor)
                    .frame(width: 34, height: 34)
                    .background(assetColor.opacity(0.14), in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(pair.symbol)
                        .font(.headline)
                    Text(pairDescription)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }

            if textSize >= .xxLarge {
                VStack(alignment: .leading, spacing: 12) {
                    price
                    if !pair.isYahooMarket { chart.frame(height: 62) }
                }
            } else {
                HStack(alignment: .center, spacing: 16) {
                    price.frame(maxWidth: .infinity, alignment: .leading)
                    if !pair.isYahooMarket { chart.frame(width: 100, height: history.hasGaps ? 84 : 52) }
                }
            }

            if let latest = history.points.last?.date {
                Text(tr("chart.lastPoint", PriceFormat.timestamp(latest, now: history.referenceDate, language: tr.language)))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let warning { Text(warning).font(.caption).foregroundStyle(.orange) }
            if let error, pair.isYahooMarket {
                Text(tr(error)).font(.caption).foregroundStyle(.orange)
                if nextYahoo > history.referenceDate && nextYahoo < .distantFuture {
                    Text(tr("widget.yahooAvailable", PriceFormat.time(nextYahoo, language: tr.language))).font(.caption)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack {
                    timestamp
                    Spacer(minLength: 8)
                    availability
                }
                VStack(alignment: .leading, spacing: 6) {
                    timestamp
                    availability
                }
            }
            .font(.caption2)
        }
        .padding(16)
        .background {
            RoundedRectangle(cornerRadius: 22)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                .overlay {
                    RoundedRectangle(cornerRadius: 22)
                        .fill(LinearGradient(colors: [assetColor.opacity(0.06), .clear], startPoint: .topLeading, endPoint: .bottomTrailing))
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 22)
                .strokeBorder(assetColor.opacity(colorScheme == .dark ? 0.22 : 0.12), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(pair.isYahooMarket ? tr("pair.openETF") : tr("pair.openChart"))
    }

    private var price: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if movement == .up || movement == .down {
                Image(systemName: movement == .up ? "arrow.up.right" : "arrow.down.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(priceColor)
            }
            Text(quote.map { PriceFormat.value($0.value, language: tr.language) } ?? "—")
                .font(.system(.title2, design: .rounded, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(priceColor)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .layoutPriority(1)
            Text(pair.quote)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .frame(minHeight: 32, alignment: .leading)
    }

    private var chart: some View {
        VStack(alignment: .trailing, spacing: 5) {
            if !history.points.isEmpty {
                if history.hasGaps { Text(tr("chart.gaps")).font(.caption2) }
                PriceSparkline(points: history.points, referenceDate: history.referenceDate)
                    .frame(minHeight: 16)
                if let change = history.changeText(in: tr.language) {
                    HStack(spacing: 3) {
                        Text("≈ \(change)").foregroundStyle(historyColor)
                        Text(tr("chart.hoursShort")).foregroundStyle(.secondary)
                    }
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                } else {
                    Text(tr("chart.partial"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Image(systemName: "chart.xyaxis.line")
                    .font(.title3)
                    .foregroundStyle(assetColor.opacity(0.6))
                Text(tr(history.isQueued ? "chart.queued" : "chart.noHistory"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var timestamp: some View {
        HStack(spacing: 4) {
            Image(systemName: "clock")
            if quote != nil {
                Text(pair.isYahooMarket && quote?.marketAt != nil ? tr("quote.timestamp") : tr("quote.checked"))
            }
            if let date = pair.isYahooMarket ? quote?.marketAt ?? quote?.receivedAt : quote?.receivedAt {
                Text(PriceFormat.timestamp(date, now: history.referenceDate, language: tr.language))
            } else {
                Text(tr("quote.notReceived"))
            }
        }
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var availability: some View {
        if error != nil {
            Label(quote == nil ? tr("quote.unavailable") : tr("quote.saved"), systemImage: "exclamationmark.circle")
                .foregroundStyle(.orange)
        } else if pair.isYahooMarket {
            Text("Yahoo · Xetra").foregroundStyle(.secondary)
        } else {
            Text("Kraken").foregroundStyle(.secondary)
        }
    }

    private var accessibilityLabel: String {
        var label = "\(pair.symbol). "
        if let quote {
            label += tr("accessibility.priceSentence", pair.isYahooMarket ? tr("quote.marketPrice") : tr("quote.price"), PriceFormat.value(quote.value, language: tr.language), pair.quote) + " "
            switch movement {
            case .up: label += tr("accessibility.roseSentence") + " "
            case .down: label += tr("accessibility.fellSentence") + " "
            case .unchanged: label += tr("accessibility.unchangedSentence") + " "
            case .unknown: break
            }
            if pair.isYahooMarket, let date = quote.marketAt {
                label += tr("accessibility.marketTimeSentence", PriceFormat.time(date, language: tr.language)) + " "
            }
            label += tr("accessibility.checkedSentence", PriceFormat.time(quote.receivedAt, language: tr.language)) + " "
        } else {
            label += tr("accessibility.noPriceSentence") + " "
        }
        if quote?.isCalculated == true { label += tr("accessibility.calculatedSentence") + " " }
        if !pair.isYahooMarket, let change = history.changeText(in: tr.language) {
            label += tr("accessibility.changeSentence", change) + " "
        }
        if let warning { label += warning + ". " }
        if history.hasGaps { label += tr("chart.gaps") + ". " }
        if history.isQueued { label += tr("chart.queued") + ". " }
        if let latest = history.points.last?.date {
            label += tr("chart.lastPoint", PriceFormat.time(latest, language: tr.language)) + ". "
        }
        if let error {
            label += tr(error)
            if pair.isYahooMarket && nextYahoo > history.referenceDate && nextYahoo < .distantFuture {
                label += " " + tr("widget.yahooAvailable", PriceFormat.time(nextYahoo, language: tr.language))
            }
        }
        return label
    }
}
