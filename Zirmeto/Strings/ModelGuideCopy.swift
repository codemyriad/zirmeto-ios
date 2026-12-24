// Generated from shared UX revision 610fbf2312cb30b3bc761c205844483fcec3640c; do not edit.
import Foundation
import ZirmetoNotebook

/// Shared offline model guide copy, resolved using the current app language.
enum ModelGuideCopy {
    static var details: String {
        String(localized: "models.guide.details", table: "ModelGuide")
    }
    static var detailsAddress: String {
        String(localized: "models.guide.details.address", table: "ModelGuide")
    }
    static var detailsChecksum: String {
        String(localized: "models.guide.details.checksum", table: "ModelGuide")
    }
    static var detailsCredits: String {
        String(localized: "models.guide.details.credits", table: "ModelGuide")
    }
    static var detailsInstalled: String {
        String(localized: "models.guide.details.installed", table: "ModelGuide")
    }
    static var detailsLicence: String {
        String(localized: "models.guide.details.licence", table: "ModelGuide")
    }
    static var detailsSource: String {
        String(localized: "models.guide.details.source", table: "ModelGuide")
    }
    static var draft: String {
        String(localized: "models.guide.draft", table: "ModelGuide")
    }
    static var entry: String {
        String(localized: "models.guide.entry", table: "ModelGuide")
    }
    static var nano: String {
        String(localized: "models.guide.nano", table: "ModelGuide")
    }
    static var nanoLanguages: String {
        String(localized: "models.guide.nano.languages", table: "ModelGuide")
    }
    static var nanoOffer: String {
        String(localized: "models.guide.nano.offer", table: "ModelGuide")
    }
    static var nanoQuestion: String {
        String(localized: "models.guide.nano.question", table: "ModelGuide")
    }
    static var offline: String {
        String(localized: "models.guide.offline", table: "ModelGuide")
    }
    static var parakeet: String {
        String(localized: "models.guide.parakeet", table: "ModelGuide")
    }
    static var parakeetLanguages: String {
        String(localized: "models.guide.parakeet.languages", table: "ModelGuide")
    }
    static var readyQuestion: String {
        String(localized: "models.guide.ready.question", table: "ModelGuide")
    }
    static var readyRecordFirst: String {
        String(localized: "models.guide.ready.recordFirst", table: "ModelGuide")
    }
    static var refine: String {
        String(localized: "models.guide.refine", table: "ModelGuide")
    }
    static var remaining: String {
        String(localized: "models.guide.remaining", table: "ModelGuide")
    }
    static var search: String {
        String(localized: "models.guide.search", table: "ModelGuide")
    }
    static var searchQuestion: String {
        String(localized: "models.guide.search.question", table: "ModelGuide")
    }
    static var speakersQuestion: String {
        String(localized: "models.guide.speakers.question", table: "ModelGuide")
    }
    static var speechQuestion: String {
        String(localized: "models.guide.speech.question", table: "ModelGuide")
    }
    static var title: String {
        String(localized: "models.guide.title", table: "ModelGuide")
    }
    static var titlesQuestion: String {
        String(localized: "models.guide.titles.question", table: "ModelGuide")
    }
    static var voices: String {
        String(localized: "models.guide.voices", table: "ModelGuide")
    }
    static var wait: String {
        String(localized: "models.guide.wait", table: "ModelGuide")
    }
    static var wifiQuestion: String {
        String(localized: "models.guide.wifi.question", table: "ModelGuide")
    }
    static var words: String {
        String(localized: "models.guide.words", table: "ModelGuide")
    }
    static var offerGuideLink: String {
        String(localized: "models.offer.guide.link", table: "ModelGuide")
    }
    static var noAutoRouting: String {
        String(localized: "models.selection.noAutoRouting", table: "ModelGuide")
    }
    static var statusDownloaded: String {
        String(localized: "models.status.downloaded", table: "ModelGuide")
    }
    static var statusDownloading: String {
        String(localized: "models.status.downloading", table: "ModelGuide")
    }
    static var statusInUse: String {
        String(localized: "models.status.inUse", table: "ModelGuide")
    }
    static var statusNeedsTellApart: String {
        String(localized: "models.status.needsTellApart", table: "ModelGuide")
    }
    static var statusNotDownloaded: String {
        String(localized: "models.status.notDownloaded", table: "ModelGuide")
    }
    static var statusOffUntilTellApart: String {
        String(localized: "models.status.offUntilTellApart", table: "ModelGuide")
    }
    static var tellSpeakersApartDescription: String {
        String(localized: "models.tellSpeakersApart.description", table: "ModelGuide")
    }

    static func template(_ key: String, language: String = DefaultLabels.appLanguage, bundle: Bundle = .main) -> String {
        let locale = Locale(identifier: language)
        let selected = Bundle.preferredLocalizations(from: bundle.localizations,
            forPreferences: [language.replacingOccurrences(of: "_", with: "-")]).first ?? "en"
        let localized = bundle.path(forResource: selected, ofType: "lproj").flatMap(Bundle.init(path:)) ?? bundle
        switch key {
        case "models.guide.details":
            return String(localized: "models.guide.details", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.details.address":
            return String(localized: "models.guide.details.address", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.details.checksum":
            return String(localized: "models.guide.details.checksum", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.details.credits":
            return String(localized: "models.guide.details.credits", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.details.installed":
            return String(localized: "models.guide.details.installed", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.details.licence":
            return String(localized: "models.guide.details.licence", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.details.source":
            return String(localized: "models.guide.details.source", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.draft":
            return String(localized: "models.guide.draft", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.entry":
            return String(localized: "models.guide.entry", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.nano":
            return String(localized: "models.guide.nano", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.nano.languages":
            return String(localized: "models.guide.nano.languages", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.nano.offer":
            return String(localized: "models.guide.nano.offer", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.nano.question":
            return String(localized: "models.guide.nano.question", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.offline":
            return String(localized: "models.guide.offline", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.parakeet":
            return String(localized: "models.guide.parakeet", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.parakeet.languages":
            return String(localized: "models.guide.parakeet.languages", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.ready.question":
            return String(localized: "models.guide.ready.question", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.ready.recordFirst":
            return String(localized: "models.guide.ready.recordFirst", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.refine":
            return String(localized: "models.guide.refine", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.remaining":
            return String(localized: "models.guide.remaining", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.search":
            return String(localized: "models.guide.search", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.search.question":
            return String(localized: "models.guide.search.question", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.speakers.question":
            return String(localized: "models.guide.speakers.question", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.speech.question":
            return String(localized: "models.guide.speech.question", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.title":
            return String(localized: "models.guide.title", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.titles.question":
            return String(localized: "models.guide.titles.question", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.voices":
            return String(localized: "models.guide.voices", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.wait":
            return String(localized: "models.guide.wait", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.wifi.question":
            return String(localized: "models.guide.wifi.question", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.guide.words":
            return String(localized: "models.guide.words", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.offer.guide.link":
            return String(localized: "models.offer.guide.link", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.selection.noAutoRouting":
            return String(localized: "models.selection.noAutoRouting", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.status.downloaded":
            return String(localized: "models.status.downloaded", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.status.downloading":
            return String(localized: "models.status.downloading", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.status.inUse":
            return String(localized: "models.status.inUse", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.status.needsTellApart":
            return String(localized: "models.status.needsTellApart", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.status.notDownloaded":
            return String(localized: "models.status.notDownloaded", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.status.offUntilTellApart":
            return String(localized: "models.status.offUntilTellApart", table: "ModelGuide", bundle: localized, locale: locale)
        case "models.tellSpeakersApart.description":
            return String(localized: "models.tellSpeakersApart.description", table: "ModelGuide", bundle: localized, locale: locale)
        default:
            preconditionFailure("Unknown shared model guide key: \(key)")
        }
    }
}
