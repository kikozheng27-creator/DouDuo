import Foundation
import Testing

@Suite("短视频自动画中画偏好")
struct DYAutoPiPTests {
    @Test func missingKeyIsOff() {
        let defaults = UserDefaults(suiteName: "DYAutoPiPTests.missing")!
        defaults.removePersistentDomain(forName: "DYAutoPiPTests.missing")
        #expect(DYAutoPiP.enabled(in: defaults) == false)
    }

    @Test func preferenceOffDisablesPiPInEveryShortVideoPresentation() {
        for cleanScreen in [false, true] {
            #expect(!DYAutoPiP.shortVideoWantsAutomaticPiP(preference: false, cleanScreen: cleanScreen, isActive: true))
        }
    }

    @Test func preferenceOnAllowsPiPOnlyForActiveShortVideo() {
        for cleanScreen in [false, true] {
            #expect(DYAutoPiP.shortVideoWantsAutomaticPiP(preference: true, cleanScreen: cleanScreen, isActive: true))
            #expect(!DYAutoPiP.shortVideoWantsAutomaticPiP(preference: true, cleanScreen: cleanScreen, isActive: false))
        }
    }

    @Test func inactivePageNeverWantsPiP() {
        #expect(DYAutoPiP.shortVideoWantsAutomaticPiP(preference: true, cleanScreen: true, isActive: false) == false)
    }

    @Test func turningThePreferenceOffDropsTheIdleController() {
        #expect(DYAutoPiP.keepsPiPController(enabled: false, active: false, starting: false) == false)
        #expect(DYAutoPiP.keepsPiPController(enabled: true, active: false, starting: false))
    }

    @Test func turningThePreferenceOffKeepsAWindowThatIsAlreadyOpenUntilItStops() {
        #expect(DYAutoPiP.keepsPiPController(enabled: false, active: true, starting: false))
        #expect(DYAutoPiP.keepsPiPController(enabled: false, active: false, starting: true))
    }

    @Test func armedPlayingVideoKeepsPlayingOnExit() {
        #expect(DYAutoPiP.keepsInlinePlaybackOnExit(active: false, starting: false, armed: true, playing: true))
    }

    @Test func pausedOrUnarmedInlineVideoDoesNotKeepPlayingOnExit() {
        #expect(DYAutoPiP.keepsInlinePlaybackOnExit(active: false, starting: false, armed: true, playing: false) == false)
        #expect(DYAutoPiP.keepsInlinePlaybackOnExit(active: false, starting: false, armed: false, playing: true) == false)
    }

    @Test func startingAndActivePiPKeepPlaybackOnExit() {
        #expect(DYAutoPiP.keepsInlinePlaybackOnExit(active: false, starting: true, armed: false, playing: false))
        #expect(DYAutoPiP.keepsInlinePlaybackOnExit(active: true, starting: false, armed: false, playing: false))
    }

    @Test func piPResumesOnlyWhenItInterruptedPlaybackOnExit() {
        #expect(DYAutoPiP.resumesAfterPiPStart(playingWhenLeaving: true, playerPaused: true))
        #expect(DYAutoPiP.resumesAfterPiPStart(playingWhenLeaving: false, playerPaused: true) == false)
        #expect(DYAutoPiP.resumesAfterPiPStart(playingWhenLeaving: true, playerPaused: false) == false)
    }

    @Test func returningDuringStartupUsesExitIntent() {
        #expect(DYAutoPiP.shortVideoReturnPlaying(active: false, starting: true, playingWhenLeaving: true,
                                                  playingAtStop: false, playing: false))
        #expect(DYAutoPiP.shortVideoReturnPlaying(active: false, starting: true, playingWhenLeaving: false,
                                                  playingAtStop: true, playing: true) == false)
    }

    @Test func returningFromActivePiPPrefersStopSnapshotThenCurrentPlayback() {
        #expect(DYAutoPiP.shortVideoReturnPlaying(active: true, starting: false, playingWhenLeaving: true,
                                                  playingAtStop: false, playing: true) == false)
        #expect(DYAutoPiP.shortVideoReturnPlaying(active: true, starting: false, playingWhenLeaving: false,
                                                  playingAtStop: nil, playing: true))
    }

    @Test func preferencePersistsAcrossDefaultsInstances() {
        let suite = "DYAutoPiPTests.persistence"
        let first = UserDefaults(suiteName: suite)!
        defer { first.removePersistentDomain(forName: suite) }
        first.removePersistentDomain(forName: suite)
        first.set(true, forKey: DYAutoPiP.storageKey)
        #expect(DYAutoPiP.enabled(in: UserDefaults(suiteName: suite)!))
        first.set(false, forKey: DYAutoPiP.storageKey)
        #expect(!DYAutoPiP.enabled(in: UserDefaults(suiteName: suite)!))
    }
    @Test func piPUsesNativeAudioEvenAfterChangingSpeed() {
        #expect(DYAutoPiP.requiresNativeAudio(preference: true, cleanScreen: false))
        #expect(DYAutoPiP.requiresNativeAudio(preference: false, cleanScreen: true))
        #expect(DYAutoPiP.requiresNativeAudio(preference: true, cleanScreen: true))
        #expect(!DYAutoPiP.requiresNativeAudio(preference: false, cleanScreen: false))
    }
}
