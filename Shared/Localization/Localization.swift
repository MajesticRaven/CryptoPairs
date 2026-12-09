import Foundation
import SwiftUI

enum AppLanguage: String, CaseIterable, Sendable {
    case english = "en"
    case russian = "ru"

    static let preferenceKey = "displayLanguage"
    static let defaultLanguage = AppLanguage.english

    static var preferences: UserDefaults {
        AppIdentity.groupID.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    static var current: AppLanguage { selection(in: preferences) }

    static func selection(in preferences: UserDefaults) -> AppLanguage {
        preferences.string(forKey: preferenceKey).flatMap(AppLanguage.init(rawValue:)) ?? defaultLanguage
    }

    var locale: Locale {
        Locale(identifier: self == .russian ? "ru_RU" : "en_US")
    }

    var titleKey: String {
        switch self {
        case .english: "language.english"
        case .russian: "language.russian"
        }
    }
}

struct Translations: Sendable {
    let language: AppLanguage
    private let bundle: Bundle
    private let fallbackBundle: Bundle
    private static let table = "Translations"

    init(language: AppLanguage, bundle: Bundle = .main) {
        self.language = language
        fallbackBundle = Self.localizedBundle(.english, in: bundle) ?? bundle
        self.bundle = Self.localizedBundle(language, in: bundle) ?? fallbackBundle
    }

    private static func localizedBundle(_ language: AppLanguage, in bundle: Bundle) -> Bundle? {
        bundle.url(forResource: language.rawValue, withExtension: "lproj").flatMap(Bundle.init(url:))
    }

    func callAsFunction(_ key: String, _ arguments: any CustomStringConvertible...) -> String {
        render(key, arguments: arguments.map(\.description))
    }

    func callAsFunction(_ message: LocalizedMessage) -> String {
        message.render(using: self)
    }

    fileprivate func render(_ key: String, arguments: [String]) -> String {
        let localized = bundle.localizedString(forKey: key, value: nil, table: Self.table)
        let template = localized == key ? fallbackBundle.localizedString(forKey: key, value: nil, table: Self.table) : localized
        guard !arguments.isEmpty, template != key else { return template }
        return String(format: template, locale: language.locale, arguments: arguments)
    }
}

private struct TranslationsKey: EnvironmentKey {
    static let defaultValue = Translations(language: .english)
}

extension EnvironmentValues {
    var translations: Translations {
        get { self[TranslationsKey.self] }
        set { self[TranslationsKey.self] = newValue }
    }
}

/// Persist message keys and arguments so a saved warning follows the current display language.
struct LocalizedMessage: Codable, Equatable, Sendable {
    indirect enum Argument: Codable, Equatable, Sendable {
        case text(String)
        case date(Date)
        case message(LocalizedMessage)
    }

    private let key: String
    private let arguments: [Argument]

    init(_ key: String, _ arguments: Argument...) {
        self.key = key
        self.arguments = arguments
    }

    init(storageError: any Error) {
        self = (storageError as? PriceError)?.message ?? LocalizedMessage("storage.openFailure")
    }

    private init(key: String, arguments: [Argument]) {
        self.key = key
        self.arguments = arguments
    }

    init(from decoder: Decoder) throws {
        if let legacy = try? decoder.singleValueContainer().decode(String.self) {
            self = Self.migrate(legacy)
        } else {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            self.init(key: try fields.decode(String.self, forKey: .key),
                      arguments: try fields.decode([Argument].self, forKey: .arguments))
        }
    }

    fileprivate func render(using translations: Translations) -> String {
        let rendered = arguments.map { argument in
            switch argument {
            case .text(let value): value
            case .date(let value): PriceFormat.time(value, language: translations.language)
            case .message(let value): translations(value)
            }
        }
        return translations.render(key, arguments: rendered)
    }

    private static func migrate(_ legacy: String) -> LocalizedMessage {
        if let key = legacyKeys[legacy] { return LocalizedMessage(key) }
        for (prefix, suffix, key) in legacyTemplates where legacy.hasPrefix(prefix) && legacy.hasSuffix(suffix) {
            let argument = String(legacy.dropFirst(prefix.count).dropLast(suffix.count))
            if key == "error.catalogSaved" {
                return LocalizedMessage(key, .message(migrate(argument)))
            }
            return LocalizedMessage(key, .text(argument))
        }
        return LocalizedMessage(legacy)
    }

    // Matches the Russian text stored by versions that predate localized messages.
    private static let legacyKeys: [String: String] = [
        "Kraken не вернул закрытые свечи. Сохранённая история не изменена.": "error.krakenNoCloses",
        "Kraken не ответил вовремя. Предыдущие цены сохранены.": "error.krakenTimeout",
        "Не удалось подключиться к Kraken. Проверьте интернет. Предыдущие цены сохранены.": "error.krakenConnection",
        "Общий контейнер недоступен. Проверьте App Groups у приложения и виджета в Xcode.": "error.appGroup",
        "Откройте приложение, чтобы загрузить каталог валют Kraken.": "error.catalogUnavailable",
        "Kraken вернул некорректные данные. Предыдущие цены сохранены.": "error.krakenResponse",
        "Kraken больше не распознаёт часть рынков. Предыдущие цены сохранены.": "error.krakenUnknownMarkets",
        "Yahoo Finance временно ограничил доступ к котировкам.": "error.yahooRateLimit",
        "Пара недоступна: нет активного рынка или курса через USD.": "error.noActiveMarket",
        "Kraken не вернул цену. Предыдущее значение сохранено.": "error.krakenMissingPrice",
        "Часть пар не обновлена. Сохранённые цены отмечены в списке.": "error.partialUpdate",
        "Загрузка Yahoo прервана. Можно повторить после указанного времени.": "error.yahooCanceled",
        "Источник вернул более старую котировку. Последняя цена сохранена.": "error.olderQuote",
        "Не удалось подключиться к Yahoo Finance.": "error.yahooConnection",
        "Yahoo Finance вернул некорректный ответ.": "error.yahooResponse",
        "Yahoo Finance вернул некорректные данные.": "error.yahooData",
        "Yahoo Finance не вернул VWCE.DE.": "error.yahooSymbol",
        "Yahoo Finance не подтвердил цену VWCE в EUR. Значение в другой валюте не используется.": "error.yahooCurrency",
        "Yahoo Finance не предоставил рыночную цену VWCE и время котировки.": "error.yahooMissingPrice",
    ]

    private static let legacyTemplates: [(prefix: String, suffix: String, key: String)] = [
        ("Kraken временно недоступен (HTTP ", "). Предыдущие цены сохранены.", "error.krakenHTTP"),
        ("Ошибка Kraken: ", "", "error.krakenAPI"),
        ("Kraken ограничил запросы. Повтор возможен после ", ".", "error.krakenRateLimit"),
        ("Используется сохранённый каталог валют. Следующая попытка обновить каталог после ", ".", "error.catalogRetry"),
        ("Каталог валют не обновлён. Используется сохранённый каталог. ", "", "error.catalogSaved"),
        ("Yahoo Finance недоступен (HTTP ", ").", "error.yahooHTTP"),
    ]
}
