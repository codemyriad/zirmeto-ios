// Generated from shared UX revision 610fbf2312cb30b3bc761c205844483fcec3640c; do not edit.
import Foundation

/// Shared Phase 1 meeting and speaker copy, resolved using the current app language.
enum MeetingPhase1Copy {
    static var cancel: String {
        String(localized: "common.cancel", table: "MeetingPhase1")
    }
    static var quoteTemplate: String {
        String(localized: "common.quote", table: "MeetingPhase1")
    }
    static func quote(_ quote: String) -> String {
        quoteTemplate.replacingOccurrences(of: "{quote}", with: quote)
    }
    static var savedVoices: String {
        String(localized: "common.savedVoices", table: "MeetingPhase1")
    }
    static var stop: String {
        String(localized: "common.stop", table: "MeetingPhase1")
    }
    static var undo: String {
        String(localized: "common.undo", table: "MeetingPhase1")
    }
    static var allMeetings: String {
        String(localized: "library.allMeetings", table: "MeetingPhase1")
    }
    static var backToAllMeetings: String {
        String(localized: "library.backToAllMeetings", table: "MeetingPhase1")
    }
    static var findPlaceholder: String {
        String(localized: "meeting.find.placeholder", table: "MeetingPhase1")
    }
    static var markedMomentsToggleA11y: String {
        String(localized: "moments.card.toggle.a11y", table: "MeetingPhase1")
    }
    static var markDuringRecording: String {
        String(localized: "moments.markDuringRecording", table: "MeetingPhase1")
    }
    static var markThisMoment: String {
        String(localized: "moments.markThisMoment", table: "MeetingPhase1")
    }
    static var markedMomentAtA11yTemplate: String {
        String(localized: "moments.markedAt.a11y", table: "MeetingPhase1")
    }
    static func markedMomentAtA11y(_ position: String) -> String {
        markedMomentAtA11yTemplate.replacingOccurrences(of: "{position}", with: position)
    }
    static var removeMarkedMoment: String {
        String(localized: "moments.remove", table: "MeetingPhase1")
    }
    static var markedMomentSeekA11yTemplate: String {
        String(localized: "moments.seek.a11y", table: "MeetingPhase1")
    }
    static func markedMomentSeekA11y(_ position: String) -> String {
        markedMomentSeekA11yTemplate.replacingOccurrences(of: "{position}", with: position)
    }
    static var resume: String {
        String(localized: "phone.row.resume", table: "MeetingPhase1")
    }
    static var pause: String {
        String(localized: "player.pause", table: "MeetingPhase1")
    }
    static var speakerBackgroundVoice: String {
        String(localized: "speakers.backgroundVoice", table: "MeetingPhase1")
    }
    static var speakerBackgroundVoiceDescription: String {
        String(localized: "speakers.backgroundVoice.description", table: "MeetingPhase1")
    }
    static var speakerBackgroundVoiceNamePlaceholder: String {
        String(localized: "speakers.backgroundVoice.namePlaceholder", table: "MeetingPhase1")
    }
    static var speakerBackgroundToastSingleTemplate: String {
        String(localized: "speakers.backgroundVoice.toast.single", table: "MeetingPhase1")
    }
    static func speakerBackgroundToastSingle(_ name: String) -> String {
        speakerBackgroundToastSingleTemplate.replacingOccurrences(of: "{name}", with: name)
    }
    static var speakerDialogLabel: String {
        String(localized: "speakers.dialog.a11y", table: "MeetingPhase1")
    }
    static var speakerDuplicateNoticeTemplate: String {
        String(localized: "speakers.duplicate.notice", table: "MeetingPhase1")
    }
    static func speakerDuplicateNotice(_ name: String) -> String {
        speakerDuplicateNoticeTemplate.replacingOccurrences(of: "{name}", with: name)
    }
    static var speakerSamePerson: String {
        String(localized: "speakers.duplicate.samePerson", table: "MeetingPhase1")
    }
    static var speakerSomeoneElse: String {
        String(localized: "speakers.duplicate.someoneElse", table: "MeetingPhase1")
    }
    static var speakerMergeInto: String {
        String(localized: "speakers.mergeInto", table: "MeetingPhase1")
    }
    static var speakerNameLabel: String {
        String(localized: "speakers.nameLabel", table: "MeetingPhase1")
    }
    static var speakerPlaySample: String {
        String(localized: "speakers.playSample", table: "MeetingPhase1")
    }
    static var speakerRememberBodyTemplate: String {
        String(localized: "speakers.rememberVoice.cardBody.iphone", table: "MeetingPhase1")
    }
    static func speakerRememberBody(_ name: String) -> String {
        speakerRememberBodyTemplate.replacingOccurrences(of: "{name}", with: name)
    }
    static var speakerRememberUnnamed: String {
        String(localized: "speakers.rememberVoice.cardBody.iphone.unnamed", table: "MeetingPhase1")
    }
    static var speakerRememberModelsNeeded: String {
        String(localized: "speakers.rememberVoice.modelsNeeded", table: "MeetingPhase1")
    }
    static var speakerRememberTitle: String {
        String(localized: "speakers.rememberVoice.title", table: "MeetingPhase1")
    }
    static var speakerRememberTooShort: String {
        String(localized: "speakers.rememberVoice.tooShort", table: "MeetingPhase1")
    }
    static var speakerSaveName: String {
        String(localized: "speakers.saveName", table: "MeetingPhase1")
    }
    static var speakerVoicesRanked: String {
        String(localized: "speakers.savedVoices.heading", table: "MeetingPhase1")
    }
    static var speakerLikely: String {
        String(localized: "speakers.savedVoices.likely", table: "MeetingPhase1")
    }
    static var speakerTalkTimeTemplate: String {
        String(localized: "speakers.talkTime", table: "MeetingPhase1")
    }
    static func speakerTalkTime(_ talkTime: String) -> String {
        speakerTalkTimeTemplate.replacingOccurrences(of: "{talkTime}", with: talkTime)
    }
    static var transcribingDetailsA11y: String {
        String(localized: "transcribing.details.a11y", table: "MeetingPhase1")
    }
    static var transcribingHeading: String {
        String(localized: "transcribing.heading", table: "MeetingPhase1")
    }
    static var speakerSuggestionNo: String {
        String(localized: "transcribing.speakerSuggestion.no", table: "MeetingPhase1")
    }
    static var speakerSuggestionYes: String {
        String(localized: "transcribing.speakerSuggestion.yes", table: "MeetingPhase1")
    }
    static var statAudioDone: String {
        String(localized: "transcribing.stat.audioDone", table: "MeetingPhase1")
    }
    static var statBatteryAtFinish: String {
        String(localized: "transcribing.stat.batteryAtFinish", table: "MeetingPhase1")
    }
    static var statTimeLeft: String {
        String(localized: "transcribing.stat.timeLeft", table: "MeetingPhase1")
    }
    static var statWordsSoFar: String {
        String(localized: "transcribing.stat.wordsSoFar", table: "MeetingPhase1")
    }
    static var stepPreparing: String {
        String(localized: "transcribing.step.preparing", table: "MeetingPhase1")
    }
    static var stepReading: String {
        String(localized: "transcribing.step.reading", table: "MeetingPhase1")
    }
    static var stepSaving: String {
        String(localized: "transcribing.step.saving", table: "MeetingPhase1")
    }
    static var stepSpeakers: String {
        String(localized: "transcribing.step.speakers", table: "MeetingPhase1")
    }
    static var stepWords: String {
        String(localized: "transcribing.step.words", table: "MeetingPhase1")
    }
    static var stopAndKeepProgress: String {
        String(localized: "transcribing.stopAndKeepProgress", table: "MeetingPhase1")
    }
    static var transcriptSoFar: String {
        String(localized: "transcribing.transcriptSoFar", table: "MeetingPhase1")
    }
    static func speakerSuggestion(name: String) -> String {
        var text = String(localized: "transcribing.speakerSuggestion", table: "MeetingPhase1")
        text = text.replacingOccurrences(of: "{name}", with: name)
        return text
    }
    static func audioDoneValue(done: String, total: String) -> String {
        var text = String(localized: "transcribing.stat.audioDoneValue", table: "MeetingPhase1")
        text = text.replacingOccurrences(of: "{done}", with: done)
        text = text.replacingOccurrences(of: "{total}", with: total)
        return text
    }
    static func markedMomentsHeading(singular: Bool, count: String) -> String {
        let template = singular
            ? String(localized: "moments.card.heading.one", table: "MeetingPhase1")
            : String(localized: "moments.card.heading.other", table: "MeetingPhase1")
        return template.replacingOccurrences(of: "{count}", with: count)
    }
    static func markedMomentsRowCountA11y(singular: Bool, count: String) -> String {
        let template = singular
            ? String(localized: "moments.rowCount.a11y.one", table: "MeetingPhase1")
            : String(localized: "moments.rowCount.a11y.other", table: "MeetingPhase1")
        return template.replacingOccurrences(of: "{count}", with: count)
    }
    static func speakerBackgroundHidden(singular: Bool, n: String) -> String {
        let template = singular
            ? String(localized: "speakers.backgroundVoice.hidden.one", table: "MeetingPhase1")
            : String(localized: "speakers.backgroundVoice.hidden.other", table: "MeetingPhase1")
        return template.replacingOccurrences(of: "{n}", with: n)
    }
    static func speakerBackgroundToastCount(singular: Bool, n: String) -> String {
        let template = singular
            ? String(localized: "speakers.backgroundVoice.toast.count.one", table: "MeetingPhase1")
            : String(localized: "speakers.backgroundVoice.toast.count.other", table: "MeetingPhase1")
        return template.replacingOccurrences(of: "{n}", with: n)
    }
    static func etaMinutes(singular: Bool, n: String) -> String {
        let template = singular
            ? String(localized: "transcribing.eta.minutes.one", table: "MeetingPhase1")
            : String(localized: "transcribing.eta.minutes.other", table: "MeetingPhase1")
        return template.replacingOccurrences(of: "{n}", with: n)
    }
    static func speakerBackgroundToastNamedAndBackground(singular: Bool, name: String, n: String) -> String {
        var text = singular
            ? String(localized: "speakers.backgroundVoice.toast.namedAndBackground.one", table: "MeetingPhase1")
            : String(localized: "speakers.backgroundVoice.toast.namedAndBackground.other", table: "MeetingPhase1")
        text = text.replacingOccurrences(of: "{name}", with: name)
        return text.replacingOccurrences(of: "{n}", with: n)
    }

    static func template(_ key: String, language: String, bundle: Bundle = .main) -> String {
        let locale = Locale(identifier: language)
        let selected = Bundle.preferredLocalizations(from: bundle.localizations,
            forPreferences: [language.replacingOccurrences(of: "_", with: "-")]).first ?? "en"
        let localized = bundle.path(forResource: selected, ofType: "lproj").flatMap(Bundle.init(path:)) ?? bundle
        switch key {
        case "common.cancel":
            return String(localized: "common.cancel", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "common.quote":
            return String(localized: "common.quote", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "common.savedVoices":
            return String(localized: "common.savedVoices", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "common.stop":
            return String(localized: "common.stop", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "common.undo":
            return String(localized: "common.undo", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "library.allMeetings":
            return String(localized: "library.allMeetings", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "library.backToAllMeetings":
            return String(localized: "library.backToAllMeetings", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "meeting.find.placeholder":
            return String(localized: "meeting.find.placeholder", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "moments.card.heading.one":
            return String(localized: "moments.card.heading.one", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "moments.card.heading.other":
            return String(localized: "moments.card.heading.other", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "moments.card.toggle.a11y":
            return String(localized: "moments.card.toggle.a11y", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "moments.markDuringRecording":
            return String(localized: "moments.markDuringRecording", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "moments.markThisMoment":
            return String(localized: "moments.markThisMoment", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "moments.markedAt.a11y":
            return String(localized: "moments.markedAt.a11y", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "moments.remove":
            return String(localized: "moments.remove", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "moments.rowCount.a11y.one":
            return String(localized: "moments.rowCount.a11y.one", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "moments.rowCount.a11y.other":
            return String(localized: "moments.rowCount.a11y.other", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "moments.seek.a11y":
            return String(localized: "moments.seek.a11y", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "phone.row.resume":
            return String(localized: "phone.row.resume", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "player.pause":
            return String(localized: "player.pause", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.backgroundVoice":
            return String(localized: "speakers.backgroundVoice", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.backgroundVoice.description":
            return String(localized: "speakers.backgroundVoice.description", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.backgroundVoice.hidden.one":
            return String(localized: "speakers.backgroundVoice.hidden.one", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.backgroundVoice.hidden.other":
            return String(localized: "speakers.backgroundVoice.hidden.other", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.backgroundVoice.namePlaceholder":
            return String(localized: "speakers.backgroundVoice.namePlaceholder", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.backgroundVoice.toast.count.one":
            return String(localized: "speakers.backgroundVoice.toast.count.one", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.backgroundVoice.toast.count.other":
            return String(localized: "speakers.backgroundVoice.toast.count.other", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.backgroundVoice.toast.namedAndBackground.one":
            return String(localized: "speakers.backgroundVoice.toast.namedAndBackground.one", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.backgroundVoice.toast.namedAndBackground.other":
            return String(localized: "speakers.backgroundVoice.toast.namedAndBackground.other", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.backgroundVoice.toast.single":
            return String(localized: "speakers.backgroundVoice.toast.single", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.dialog.a11y":
            return String(localized: "speakers.dialog.a11y", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.duplicate.notice":
            return String(localized: "speakers.duplicate.notice", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.duplicate.samePerson":
            return String(localized: "speakers.duplicate.samePerson", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.duplicate.someoneElse":
            return String(localized: "speakers.duplicate.someoneElse", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.mergeInto":
            return String(localized: "speakers.mergeInto", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.nameLabel":
            return String(localized: "speakers.nameLabel", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.playSample":
            return String(localized: "speakers.playSample", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.rememberVoice.cardBody.iphone":
            return String(localized: "speakers.rememberVoice.cardBody.iphone", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.rememberVoice.cardBody.iphone.unnamed":
            return String(localized: "speakers.rememberVoice.cardBody.iphone.unnamed", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.rememberVoice.modelsNeeded":
            return String(localized: "speakers.rememberVoice.modelsNeeded", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.rememberVoice.title":
            return String(localized: "speakers.rememberVoice.title", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.rememberVoice.tooShort":
            return String(localized: "speakers.rememberVoice.tooShort", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.saveName":
            return String(localized: "speakers.saveName", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.savedVoices.heading":
            return String(localized: "speakers.savedVoices.heading", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.savedVoices.likely":
            return String(localized: "speakers.savedVoices.likely", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "speakers.talkTime":
            return String(localized: "speakers.talkTime", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.details.a11y":
            return String(localized: "transcribing.details.a11y", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.eta.minutes.one":
            return String(localized: "transcribing.eta.minutes.one", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.eta.minutes.other":
            return String(localized: "transcribing.eta.minutes.other", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.heading":
            return String(localized: "transcribing.heading", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.speakerSuggestion":
            return String(localized: "transcribing.speakerSuggestion", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.speakerSuggestion.no":
            return String(localized: "transcribing.speakerSuggestion.no", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.speakerSuggestion.yes":
            return String(localized: "transcribing.speakerSuggestion.yes", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.stat.audioDone":
            return String(localized: "transcribing.stat.audioDone", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.stat.audioDoneValue":
            return String(localized: "transcribing.stat.audioDoneValue", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.stat.batteryAtFinish":
            return String(localized: "transcribing.stat.batteryAtFinish", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.stat.timeLeft":
            return String(localized: "transcribing.stat.timeLeft", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.stat.wordsSoFar":
            return String(localized: "transcribing.stat.wordsSoFar", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.step.preparing":
            return String(localized: "transcribing.step.preparing", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.step.reading":
            return String(localized: "transcribing.step.reading", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.step.saving":
            return String(localized: "transcribing.step.saving", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.step.speakers":
            return String(localized: "transcribing.step.speakers", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.step.words":
            return String(localized: "transcribing.step.words", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.stopAndKeepProgress":
            return String(localized: "transcribing.stopAndKeepProgress", table: "MeetingPhase1", bundle: localized, locale: locale)
        case "transcribing.transcriptSoFar":
            return String(localized: "transcribing.transcriptSoFar", table: "MeetingPhase1", bundle: localized, locale: locale)
        default:
            preconditionFailure("Unknown shared meeting key: \(key)")
        }
    }
}
