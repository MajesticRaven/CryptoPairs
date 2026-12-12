import Foundation

@main
private struct LocalizationChecks {
    static func main() throws {
        let bundleURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        guard let bundle = Bundle(url: bundleURL) else { preconditionFailure("Missing translations bundle") }
        let english = Translations(language: .english, bundle: bundle)
        let russian = Translations(language: .russian, bundle: bundle)

        let temporarySuite = "CryptoPairs.LocalizationChecks." + UUID().uuidString
        let preferences = UserDefaults(suiteName: temporarySuite)!
        defer { preferences.removePersistentDomain(forName: temporarySuite) }
        precondition(AppLanguage.selection(in: preferences) == .english)
        preferences.set(AppLanguage.russian.rawValue, forKey: AppLanguage.preferenceKey)
        let reopened = UserDefaults(suiteName: temporarySuite)!
        precondition(AppLanguage.selection(in: reopened) == .russian)
        reopened.set(AppLanguage.english.rawValue, forKey: AppLanguage.preferenceKey)
        precondition(AppLanguage.selection(in: UserDefaults(suiteName: temporarySuite)!) == .english)
        reopened.set("unrecognized", forKey: AppLanguage.preferenceKey)
        precondition(AppLanguage.selection(in: preferences) == .english)

        let keys = try compiledKeys(in: bundle, language: .english)
        precondition(!keys.isEmpty && keys == (try? compiledKeys(in: bundle, language: .russian)))
        for key in keys {
            precondition(english(key) != key && russian(key) != key, "Missing translation: \(key)")
        }

        precondition(english("settings.title") == "Settings" && russian("settings.title") == "Настройки")
        precondition(english("widget.page", 2, 5) == "Page 2 of 5")
        precondition(russian("widget.page", 2, 5) == "Страница 2 из 5")
        precondition(english("intent.refresh") == "Refresh prices" && russian("intent.refresh") == "Обновить цены")

        let oldCache = Data(#"{"quotes":{},"errors":{"eth":"Kraken не ответил вовремя. Предыдущие цены сохранены."},"message":"Каталог валют не обновлён. Используется сохранённый каталог. Ошибка Kraken: EGeneral:Internal error"}"#.utf8)
        let migrated = try JSONDecoder().decode(QuoteCache.self, from: oldCache)
        guard let tickerWarning = migrated.errors["eth"], let catalogWarning = migrated.message else {
            preconditionFailure("The old cache must remain readable")
        }
        precondition(english(tickerWarning) == "Kraken timed out. Previous prices were kept.")
        precondition(russian(tickerWarning) == "Kraken не ответил вовремя. Предыдущие цены сохранены.")
        precondition(english(catalogWarning).contains("Kraken error: EGeneral:Internal error"))

        let retry = Date(timeIntervalSince1970: 1_800_000_000)
        let limited = PriceError.rateLimited(retry).message
        let encoded = try JSONEncoder().encode(limited)
        let decoded = try JSONDecoder().decode(LocalizedMessage.self, from: encoded)
        precondition(english(decoded).hasSuffix(PriceFormat.time(retry, language: .english) + "."))
        precondition(russian(decoded).hasSuffix(PriceFormat.time(retry, language: .russian) + "."))

        let amount = Decimal(string: "12345.67")!
        for language in AppLanguage.allCases {
            let display = PriceFormat.value(amount, language: language)
            precondition(PriceFormat.quantity(display, language: language) == amount)
            precondition(PriceFormat.quantity("0,125", language: language) == Decimal(1) / 8)
            let quote = Quote(value: 2000, receivedAt: Date(), isCalculated: false)
            precondition(quote.convertedValue(amount: "0,001", reversed: false, language: language) == 2)
        }
        precondition(PriceFormat.quantity("1,234", language: .english) == 1234)
        precondition(PriceFormat.quantity("1,234", language: .russian) == Decimal(string: "1.234"))
        print("Passed language persistence, both compiled translations, formatting and cached-error migration.")
    }

    private static func compiledKeys(in bundle: Bundle, language: AppLanguage) throws -> Set<String> {
        let strings = bundle.resourceURL!.appendingPathComponent("\(language.rawValue).lproj/Translations.strings")
        let data = try Data(contentsOf: strings)
        let table = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: String]
        precondition(table.values.allSatisfy { !$0.isEmpty }, "Catalog has an empty translation")
        return Set(table.keys)
    }
}
