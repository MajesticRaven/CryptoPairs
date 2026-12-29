import SwiftUI

struct PairEditorView: View {
    @Environment(\.translations) private var tr
    @EnvironmentObject private var prices: PriceStore
    @Environment(\.dismiss) private var dismiss
    let pair: TrackedPair?
    @State private var id: UUID
    @State private var base: String
    @State private var quote: String
    @State private var isETF: Bool
    @State private var saveError: LocalizedMessage?
    @State private var isSaving = false
    @State private var catalogAttempt = 0

    init(pair: TrackedPair?) {
        self.pair = pair
        _id = State(initialValue: pair?.id ?? UUID())
        if let pair, !pair.isYahooMarket {
            _base = State(initialValue: pair.base)
            _quote = State(initialValue: pair.quote)
        } else {
            _base = State(initialValue: "")
            _quote = State(initialValue: "USD")
        }
        _isETF = State(initialValue: pair?.isYahooMarket ?? false)
    }

    private var draft: TrackedPair {
        if isETF {
            return TrackedPair(id: id, base: "VWCE", quote: "EUR", source: .yahooMarket)
        }
        return TrackedPair(id: id, base: base, quote: quote)
    }

    private var validationMessage: LocalizedMessage? {
        prices.validationMessage(for: draft)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(tr("editor.quoteType"), selection: $isETF) {
                        Text(tr("editor.crypto")).tag(false)
                        Text("ETF VWCE").tag(true)
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    VStack(spacing: 8) {
                        Text(draft.base.isEmpty || draft.quote.isEmpty ? tr("editor.currencies") : draft.symbol)
                            .font(.largeTitle.weight(.semibold))
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                        Text(isETF ? "Vanguard FTSE All-World" : base.isEmpty || quote.isEmpty ? tr("error.chooseCurrencies") : tr("editor.priceHeading", base, quote))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .accessibilityElement(children: .combine)
                }
                .listRowBackground(Color.clear)

                if isETF {
                    Section {
                        LabeledContent(tr("editor.yahooTicker"), value: "VWCE.DE")
                        LabeledContent(tr("editor.quoteCurrency"), value: "EUR")
                        LabeledContent(tr("quote.timestamp"), value: tr("quote.marketPrice"))
                        LabeledContent(tr("settings.source"), value: "Yahoo · Xetra")
                    } header: {
                        Text("ETF")
                    } footer: {
                        Text(tr("editor.etfHelp"))
                    }
                } else if prices.catalog != nil {
                    currencies
                } else {
                    Section(tr("editor.catalogTitle")) {
                        if let error = prices.catalogLoadError {
                            Label(tr(error), systemImage: "exclamationmark.circle")
                                .foregroundStyle(.secondary)
                            Button(tr("editor.retryCatalog")) { catalogAttempt += 1 }
                        } else {
                            ProgressView(tr("editor.loadingCatalog"))
                        }
                    }
                    .task(id: prices.isActive ? catalogAttempt : nil) {
                        if prices.isActive { await prices.loadMissingCatalog() }
                    }
                }

                if isETF || (prices.catalog != nil && !base.isEmpty && !quote.isEmpty) {
                    validation
                }
            }
            .disabled(isSaving || prices.isSavingSettings)
            .navigationTitle(pair == nil ? tr("editor.newQuote") : tr("editor.editQuote"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(tr("common.cancel")) { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? tr("common.saving") : tr("common.save")) {
                        guard !isSaving else { return }
                        let pairToSave = draft
                        isSaving = true
                        Task {
                            defer { isSaving = false }
                            if let message = await prices.savePair(pairToSave) {
                                saveError = message
                            } else {
                                dismiss()
                            }
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(isSaving || prices.isSavingSettings || validationMessage != nil)
                }
            }
            .alert(prices.isReady ? tr("editor.saveFailure") : tr("storage.title"), isPresented: Binding(
                get: { saveError != nil }, set: { if !$0 { saveError = nil } }
            )) {
                if !prices.isReady && prices.storageError != nil {
                    Button(tr("storage.retryRead")) { prices.retryStorage() }
                }
                Button(tr("common.ok"), role: .cancel) { saveError = nil }
            } message: {
                Text(saveError.map { tr($0) } ?? "")
            }
        }
        .interactiveDismissDisabled(isSaving)
        .onChange(of: prices.storageError) { _, error in
            if !prices.isReady, let error { saveError = error }
        }
    }

    private var validation: some View {
        Section {
            if let validationMessage {
                Label(tr(validationMessage), systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
            } else {
                Label(isETF ? tr("editor.etfAvailable") : tr("editor.rateAvailable"), systemImage: "checkmark.circle")
            }
        } footer: {
            if !isETF {
                Text(tr("editor.fallbackHelp"))
            }
        }
    }

    private var currencies: some View {
        Section {
            NavigationLink {
                CurrencyPickerView(
                    title: tr("editor.baseCurrency"), assets: prices.catalog?.assets ?? [], selection: $base
                )
            } label: {
                LabeledContent {
                    Text(base.isEmpty ? tr("editor.select") : base).fontWeight(.medium)
                } label: {
                    Text(tr("editor.baseCurrency"))
                }
            }
            NavigationLink {
                CurrencyPickerView(
                    title: tr("editor.quoteCurrency"), assets: prices.catalog?.assets ?? [], selection: $quote
                )
            } label: {
                LabeledContent {
                    Text(quote.isEmpty ? tr("editor.select") : quote).fontWeight(.medium)
                } label: {
                    Text(tr("editor.quoteCurrency"))
                }
            }
            Button(tr("editor.swap"), systemImage: "arrow.up.arrow.down") {
                let previousBase = base
                base = quote
                quote = previousBase
            }
        } header: {
            Text(tr("editor.currencies"))
        } footer: {
            Text(tr("editor.distinctCurrencies"))
        }
    }
}

private struct CurrencyPickerView: View {
    @Environment(\.translations) private var tr
    @Environment(\.dismiss) private var dismiss
    let title: String
    let assets: [String]
    @Binding var selection: String
    @State private var search = ""
    private let commonSymbols = ["BTC", "ETH", "ADA", "NEAR", "SOL", "USD", "EUR", "USDT", "USDC"]

    private var currencyNames: [String: String] {
        [
            "BTC": tr("currency.bitcoin"),
            "ETH": "Ethereum",
            "ADA": "Cardano",
            "NEAR": "NEAR Protocol",
            "SOL": "Solana",
            "USD": tr("currency.usd"),
            "EUR": tr("currency.eur"),
            "USDT": "Tether",
            "USDC": "USD Coin"
        ]
    }

    private var commonAssets: [String] {
        let available = Set(assets)
        return commonSymbols.filter { available.contains($0) }
    }

    private var otherAssets: [String] {
        let common = Set(commonSymbols)
        return assets.filter { !common.contains($0) }
    }

    private var filteredAssets: [String] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return assets }
        let names = currencyNames
        return assets.filter { CurrencySearch.matches($0, name: names[$0], query: query) }
    }

    var body: some View {
        let matches = filteredAssets
        List {
            if search.isEmpty {
                if !commonAssets.isEmpty {
                    Section(tr("editor.popularCurrencies")) {
                        currencyRows(commonAssets)
                    }
                }
                Section(tr("editor.otherCurrencies")) {
                    currencyRows(otherAssets)
                }
            } else {
                currencyRows(matches)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.large)
        .searchable(text: $search, prompt: Text(tr("editor.searchPrompt")))
        .textInputAutocapitalization(.characters)
        .autocorrectionDisabled()
        .overlay {
            if matches.isEmpty {
                ContentUnavailableView(tr("editor.noResults"), systemImage: "magnifyingglass",
                                       description: Text(tr("editor.noResultsDetail")))
            }
        }
    }

    private func currencyRows(_ symbols: [String]) -> some View {
        let names = currencyNames
        return ForEach(symbols, id: \.self) { asset in
            Button {
                selection = asset
                dismiss()
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(asset)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        if let name = names[asset] {
                            Text(name)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if selection == asset {
                        Image(systemName: "checkmark")
                            .fontWeight(.semibold)
                            .foregroundStyle(.tint)
                    }
                }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection == asset ? .isSelected : [])
        }
    }
}
