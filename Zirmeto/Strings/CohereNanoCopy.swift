// Generated from shared UX revision 610fbf2312cb30b3bc761c205844483fcec3640c; do not edit.
import Foundation
import ZirmetoNotebook

/// Shared Cohere Transcribe 2 Nano copy, resolved using the current app language.
enum CohereNanoCopy {
    static var descriptionShort: String {
        String(localized: "models.cohereNano.description.short", table: "CohereNano")
    }
    static var name: String {
        String(localized: "models.cohereNano.name", table: "CohereNano")
    }
    static var nowDefault: String {
        String(localized: "models.cohereNano.nowDefault", table: "CohereNano")
    }
    static var tradeoffNote: String {
        String(localized: "models.cohereNano.tradeoffNote", table: "CohereNano")
    }

    static func template(_ key: String, language: String = DefaultLabels.appLanguage, bundle: Bundle = .main) -> String {
        let locale = Locale(identifier: language)
        let selected = Bundle.preferredLocalizations(from: bundle.localizations,
            forPreferences: [language.replacingOccurrences(of: "_", with: "-")]).first ?? "en"
        let localized = bundle.path(forResource: selected, ofType: "lproj").flatMap(Bundle.init(path:)) ?? bundle
        switch key {
        case "models.cohereNano.description.short":
            return String(localized: "models.cohereNano.description.short", table: "CohereNano", bundle: localized, locale: locale)
        case "models.cohereNano.name":
            return String(localized: "models.cohereNano.name", table: "CohereNano", bundle: localized, locale: locale)
        case "models.cohereNano.nowDefault":
            return String(localized: "models.cohereNano.nowDefault", table: "CohereNano", bundle: localized, locale: locale)
        case "models.cohereNano.tradeoffNote":
            return String(localized: "models.cohereNano.tradeoffNote", table: "CohereNano", bundle: localized, locale: locale)
        default:
            preconditionFailure("Unknown shared Cohere Nano key: \(key)")
        }
    }
}
