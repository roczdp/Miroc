import SwiftUI

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case english = "en"
    case chinese = "zh-Hans"

    static let storageKey = "appLanguage"

    var id: Self { self }

    var locale: Locale {
        switch self {
        case .system: .autoupdatingCurrent
        case .english, .chinese: Locale(identifier: rawValue)
        }
    }
}

enum AppLocalization {
    /// Navigation titles are resolved before being handed to the native toolbar.
    static func string(_ key: String, locale: Locale) -> String {
        let language = Bundle.preferredLocalizations(
            from: ["en", "zh-Hans"],
            forPreferences: [locale.identifier]
        ).first ?? "en"

        guard let path = Bundle.main.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            return key
        }

        return bundle.localizedString(forKey: key, value: key, table: nil)
    }
}

/// Apply the same saved language to every app window, including Settings.
struct LanguageScope<Content: View>: View {
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .environment(\.locale, language.locale)
    }
}
