// Generated from shared UX revision 610fbf2312cb30b3bc761c205844483fcec3640c; do not edit.
import Foundation
import ZirmetoNotebook

/// Shared Semantic Search model copy, resolved using the current app language.
enum SemanticSearchCopy {
    static var descriptionShort: String {
        String(localized: "models.semanticSearch.description.short", table: "SemanticSearch")
    }
    static var downloadFailed: String {
        String(localized: "models.semanticSearch.downloadFailed", table: "SemanticSearch")
    }
    static var downloadNoSpace: String {
        String(localized: "models.semanticSearch.downloadNoSpace", table: "SemanticSearch")
    }
    static var downloadOffline: String {
        String(localized: "models.semanticSearch.downloadOffline", table: "SemanticSearch")
    }
    static var downloadTimedOut: String {
        String(localized: "models.semanticSearch.downloadTimedOut", table: "SemanticSearch")
    }
    static var name: String {
        String(localized: "models.semanticSearch.name", table: "SemanticSearch")
    }
    static var removeFailed: String {
        String(localized: "models.semanticSearch.removeFailed", table: "SemanticSearch")
    }

    static func template(_ key: String, language: String = DefaultLabels.appLanguage, bundle: Bundle = .main) -> String {
        let locale = Locale(identifier: language)
        let selected = Bundle.preferredLocalizations(from: bundle.localizations,
            forPreferences: [language.replacingOccurrences(of: "_", with: "-")]).first ?? "en"
        let localized = bundle.path(forResource: selected, ofType: "lproj").flatMap(Bundle.init(path:)) ?? bundle
        switch key {
        case "models.semanticSearch.description.short":
            return String(localized: "models.semanticSearch.description.short", table: "SemanticSearch", bundle: localized, locale: locale)
        case "models.semanticSearch.downloadFailed":
            return String(localized: "models.semanticSearch.downloadFailed", table: "SemanticSearch", bundle: localized, locale: locale)
        case "models.semanticSearch.downloadNoSpace":
            return String(localized: "models.semanticSearch.downloadNoSpace", table: "SemanticSearch", bundle: localized, locale: locale)
        case "models.semanticSearch.downloadOffline":
            return String(localized: "models.semanticSearch.downloadOffline", table: "SemanticSearch", bundle: localized, locale: locale)
        case "models.semanticSearch.downloadTimedOut":
            return String(localized: "models.semanticSearch.downloadTimedOut", table: "SemanticSearch", bundle: localized, locale: locale)
        case "models.semanticSearch.name":
            return String(localized: "models.semanticSearch.name", table: "SemanticSearch", bundle: localized, locale: locale)
        case "models.semanticSearch.removeFailed":
            return String(localized: "models.semanticSearch.removeFailed", table: "SemanticSearch", bundle: localized, locale: locale)
        default:
            preconditionFailure("Unknown shared Semantic Search key: \(key)")
        }
    }
}
