import Foundation
import Testing
import ZirmetoEngine
import ZirmetoNotebook

@Suite struct SpeechModelPolicyTests {
    private func policy(_ installation: ParakeetInstallation = .missing,
                        cohere: ParakeetInstallation = .missing,
                        cohereLinked: Bool = true) -> SpeechModelPolicy {
        SpeechModelPolicy(whistleAvailable: false, parakeetLinked: true,
            physicalMemory: SpeechCapability.minimumPhysicalMemory,
            availableMemory: ParakeetMemory.beforeLoadBytes,
            parakeetInstallation: installation, availableDiskBytes: .max,
            downloadPlan: ModelPlan.of(ready: { _ in false }, speech: ModelCatalog.parakeet),
            cohereLinked: cohereLinked, cohereInstallation: cohere)
    }

    @Test func cohereIsDefaultAndWhistleIsRetired() {
        for state in [ParakeetInstallation.missing, .checking, .installing, .unavailable] {
            let facts = policy(.missing, cohere: state)
            #expect(facts.selected() == nil, "Unverified models are never selected; Whistle is retired")
            #expect(facts.recognizer(platform: .iOS18) == .cohereNano, "Default setup downloads Cohere")
            #expect(facts.recognizer(platform: .iOS26) == .cohereNano, "Cohere is preferred over Apple Speech when capable")
        }
        let verifiedCohere = policy(.missing, cohere: .verified)
        #expect(verifiedCohere.selected() == .cohereNano)
        #expect(verifiedCohere.selected(preference: .whistle) == .cohereNano, "Legacy Whistle preference migrates to Cohere")
        #expect(verifiedCohere.recognizer(platform: .iOS18) == .cohereNano)
    }

    @Test func verifiedParakeetIsPreservedWhenExplicitOrCohereMissing() {
        let onlyParakeet = policy(.verified, cohere: .missing)
        #expect(onlyParakeet.selected(preference: .automatic) == .parakeet, "Reuse existing verified Parakeet without re-downloading")
        #expect(onlyParakeet.selected(preference: .parakeet) == .parakeet)

        let both = policy(.verified, cohere: .verified)
        #expect(both.selected(preference: .automatic) == .cohereNano)
        #expect(both.selected(preference: .parakeet) == .parakeet, "Explicit Parakeet choice is respected")
        #expect(both.selected(preference: .cohereNano) == .cohereNano)
    }

    @Test func lowMemoryOrUnlinkedFallsBackSafelyWithoutDownloading() {
        var lowRAM = policy(.verified, cohere: .verified)
        lowRAM.availableMemory = ParakeetMemory.beforeLoadBytes - 1
        #expect(!lowRAM.parakeetRunnable)
        // Cohere still runs if within Cohere memory threshold, else nil.
        lowRAM.availableMemory = CohereMemory.beforeLoadBytes - 1
        #expect(!lowRAM.cohereRunnable)
        #expect(lowRAM.selected() == nil)

        var smallDevice = policy(.missing, cohere: .missing)
        smallDevice.physicalMemory = 1 << 30
        #expect(!smallDevice.parakeetCapable)
        #expect(!smallDevice.cohereCapable)
        #expect(smallDevice.recognizer(platform: .iOS18) == nil)
        #expect(smallDevice.recognizer(platform: .iOS26) == .appleSpeech)

        var unlinked = policy(.missing, cohere: .missing, cohereLinked: false)
        unlinked.parakeetLinked = false
        #expect(unlinked.recognizer(platform: .iOS18) == nil)
        #expect(unlinked.recognizer(platform: .iOS26) == .appleSpeech)
    }

    @Test func explicitParakeetPreferenceAsksForParakeetWhenCapable() {
        let missing = policy(.missing, cohere: .missing)
        #expect(missing.recognizer(preference: .parakeet, platform: .iOS18) == .parakeet)
        #expect(missing.recognizer(preference: .parakeet, platform: .iOS26) == .parakeet)
    }
}
