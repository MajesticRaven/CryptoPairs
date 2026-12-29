import SwiftUI

struct SettingsView: View {
    @Environment(\.translations) private var tr
    @EnvironmentObject private var prices: PriceStore
    @Environment(\.dismiss) private var dismiss
    @Binding var language: AppLanguage
    @State private var selectedInterval = 10
    @State private var customInterval = "10"
    @State private var loadedInterval = false
    @State private var discardPending = false

    private var hasUnsavedInterval: Bool {
        selectedInterval == -1 && customValue != prices.settings.refreshInterval
    }
    @State private var saveError: LocalizedMessage?
    @State private var isSaving = false
    private let presets = [5, 10, 15, 30, 60]

    private var customValue: Int? {
        guard let seconds = Int(customInterval.trimmingCharacters(in: .whitespacesAndNewlines)),
              seconds >= prices.minimumInterval, seconds <= 86_400 else { return nil }
        return seconds
    }

    private var intervalHint: LocalizedMessage {
        LocalizedMessage("settings.intervalHint", .text(String(prices.minimumInterval)))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(selection: $language) {
                        ForEach(AppLanguage.allCases, id: \.self) { option in
                            Text(tr(option.titleKey)).tag(option)
                        }
                    } label: {
                        Label(tr("settings.language"), systemImage: "globe")
                    }
                    .pickerStyle(.navigationLink)
                }

                Section {
                    Picker(selection: Binding(
                        get: { selectedInterval },
                        set: { interval in
                            selectedInterval = interval
                            if interval >= 0 { saveInterval(interval) }
                        }
                    )) {
                        Text(tr("settings.refreshOff")).tag(0)
                        ForEach(presets, id: \.self) { seconds in
                            Text(tr("settings.everySeconds", seconds))
                                .tag(seconds)
                                .disabled(seconds < prices.minimumInterval)
                        }
                        Text(tr("settings.customInterval")).tag(-1)
                    } label: {
                        Label(tr("settings.frequency"), systemImage: "arrow.clockwise")
                    }
                    .pickerStyle(.navigationLink)
                    if selectedInterval == -1 {
                        HStack {
                            Text(tr("settings.intervalLabel"))
                            Spacer()
                            TextField(tr("settings.seconds"), text: $customInterval)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 120)
                        }
                        Button(tr("settings.applyInterval")) {
                            if let interval = customValue {
                                saveInterval(interval)
                            }
                        }
                        .disabled(customValue == nil)
                        if hasUnsavedInterval {
                            Button(tr("settings.discard"), role: .destructive) { discardPending = true }
                        }
                        if customValue == nil {
                            Text(tr(intervalHint))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if prices.isLowPowerMode {
                        Label(tr("settings.lowPower"), systemImage: "battery.25percent")
                            .foregroundStyle(.secondary)
                    }
                    if prices.settings.pairs.contains(where: { !$0.isYahooMarket }) {
                        LabeledContent(tr("settings.krakenMinimum"), value: tr("settings.secondsShort", prices.minimumInterval))
                        if prices.effectiveInterval > 0 {
                            LabeledContent(tr("settings.krakenInterval"), value: tr("settings.secondsShort", prices.effectiveInterval))
                        }
                    }
                } header: {
                    Text(tr("settings.priceUpdates"))
                } footer: {
                    Text(tr("settings.refreshHelp"))
                }

                Section {
                    Label(tr("settings.samePairs"), systemImage: "rectangle.grid.2x2")
                    LabeledContent(tr("settings.mediumWidget"), value: tr("settings.mediumCapacity"))
                    LabeledContent(tr("settings.largeWidget"), value: tr("settings.largeCapacity"))
                    LabeledContent(tr("settings.update"), value: tr("settings.onTap"))
                    LabeledContent(tr("settings.priceColor"), value: tr("settings.priceDirection"))
                    LabeledContent(tr("settings.miniCharts"), value: tr("settings.cryptoCharts"))
                } header: {
                    Text(tr("settings.widget"))
                } footer: {
                    Text(tr("settings.widgetHelp"))
                }

                Section {
                    LabeledContent(tr("settings.chartPeriod"), value: tr("settings.chartHours"))
                    LabeledContent(tr("settings.sampling"), value: tr("settings.fiveMinutes"))
                } header: {
                    Text(tr("settings.charts"))
                } footer: {
                    Text(tr("settings.chartHelp"))
                }

                Section {
                    LabeledContent {
                        Text("Kraken")
                    } label: {
                        Label(tr("settings.exchange"), systemImage: "globe")
                    }
                    if prices.catalog != nil {
                        LabeledContent(
                            tr("settings.marketCount"),
                            value: "\(prices.marketCount)"
                        )
                    }
                } header: {
                    Text(tr("settings.priceSource"))
                } footer: {
                    Text(tr("settings.krakenHelp"))
                }

                Section {
                    LabeledContent(tr("settings.source"), value: "Yahoo · Xetra")
                    LabeledContent("ETF", value: "VWCE.DE")
                    LabeledContent(tr("quote.price"), value: tr("settings.etfCurrency"))
                    LabeledContent(tr("settings.check"), value: tr("settings.yahooFrequency"))
                } header: {
                    Text(tr("settings.etfQuote"))
                } footer: {
                    Text(tr("settings.yahooHelp"))
                }
            }
            .disabled(isSaving || prices.isSavingSettings)
            .navigationTitle(tr("settings.title"))
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? tr("common.saving") : tr("common.done")) {
                        if selectedInterval == -1 {
                            guard let customValue else { saveError = intervalHint; return }
                            if customValue != prices.settings.refreshInterval {
                                saveInterval(customValue, dismissOnSuccess: true)
                                return
                            }
                        }
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(isSaving || prices.isSavingSettings)
                }
            }
            .alert(prices.isReady ? tr("settings.saveFailure") : tr("storage.title"), isPresented: Binding(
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
        .interactiveDismissDisabled(isSaving || hasUnsavedInterval)
        .confirmationDialog(tr("settings.discardQuestion"), isPresented: $discardPending, titleVisibility: .visible) {
            Button(tr("settings.discard"), role: .destructive) { dismiss() }
            Button(tr("common.cancel"), role: .cancel) {}
        }
        .onAppear {
            guard !loadedInterval else { return }
            loadedInterval = true
            loadSavedInterval()
        }
        .onChange(of: prices.storageError) { _, error in
            if !prices.isReady, let error { saveError = error }
        }
    }

    private func saveInterval(_ interval: Int, dismissOnSuccess: Bool = false) {
        guard !isSaving else { return }
        isSaving = true
        Task {
            defer { isSaving = false }
            if let message = await prices.setRefreshInterval(interval) {
                if selectedInterval != -1 { loadSavedInterval() }
                saveError = message
                return
            }
            if selectedInterval >= 0 {
                customInterval = String(max(interval, prices.minimumInterval))
            }
            if dismissOnSuccess { dismiss() }
        }
    }

    private func loadSavedInterval() {
        let interval = prices.settings.refreshInterval
        selectedInterval = interval == 0 || presets.contains(interval) ? interval : -1
        customInterval = String(max(interval, prices.minimumInterval))
    }
}
