#!/usr/bin/env python3
"""Exercise the orientation policy and verify production wiring and Debug isolation."""
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "DouDuo"

TESTS = r'''
import Foundation
import CoreGraphics

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
}

func hold(_ classifier: inout DYGravityClassifier, _ gravity: (Double, Double, Double),
          startingAt start: TimeInterval, expecting expected: DYDeviceAttitude, transitioning: Bool = true) {
    let pending: DYDeviceAttitude = transitioning ? .unknown : expected
    for elapsed in [0.0, 0.125, 0.25, 0.39] {
        let result = classifier.sample(x: gravity.0, y: gravity.1, z: gravity.2, timestamp: start + elapsed)
        check(result == pending, "unexpected attitude within the debounce window at \(elapsed)s for \(expected)")
    }
    check(classifier.sample(x: gravity.0, y: gravity.1, z: gravity.2, timestamp: start + 0.41) == expected,
          "wrong stable attitude for \(gravity): expected \(expected)")
}

func atAngle(_ degrees: Double) -> (Double, Double, Double) {
    let angle = degrees * .pi / 180
    return (sin(angle), -cos(angle), 0)
}

let poses: [(attitude: DYDeviceAttitude, gravity: (Double, Double, Double))] = [
    (.portrait, (0, -1, 0)),
    (.landscapeLeft, (-1, 0, 0)),
    (.landscapeRight, (1, 0, 0)),
    (.flat, (0, 0, -1)),
    (.unknown, (0, 0, 0)),
]
for from in poses {
    for to in poses where to.attitude != from.attitude {
        var classifier = DYGravityClassifier()
        hold(&classifier, from.gravity, startingAt: 0, expecting: from.attitude)
        // The sentinel also proves that a transition to unknown discards the old pose immediately.
        hold(&classifier, to.gravity, startingAt: 0.625, expecting: to.attitude)
    }
}
check(DYDeviceAttitude.landscapeLeft.interfaceSide == .right, "left device means right interface")
check(DYDeviceAttitude.landscapeRight.interfaceSide == .left, "right device means left interface")

var classifier = DYGravityClassifier()
hold(&classifier, (1, 0, 0), startingAt: 0.625, expecting: .landscapeRight)
hold(&classifier, atAngle(30), startingAt: 1.25, expecting: .landscapeRight, transitioning: false)
hold(&classifier, atAngle(20), startingAt: 1.875, expecting: .portrait)
hold(&classifier, atAngle(30), startingAt: 2.5, expecting: .portrait, transitioning: false)
hold(&classifier, atAngle(40), startingAt: 3.125, expecting: .landscapeRight)
hold(&classifier, (0.55, 0, -0.84), startingAt: 3.75, expecting: .flat)
hold(&classifier, (0, 0, 1), startingAt: 4.375, expecting: .flat, transitioning: false)
hold(&classifier, (.nan, 0, 0), startingAt: 5, expecting: .unknown)
hold(&classifier, (0, 1, 0), startingAt: 5.625, expecting: .unknown, transitioning: false)
hold(&classifier, (0, 0, 0), startingAt: 6.25, expecting: .unknown, transitioning: false)
check(classifier.sample(x: 1, y: 0, z: 0, timestamp: 7) == .unknown, "new candidate")
check(classifier.sample(x: 1, y: 0, z: 0, timestamp: 10) == .unknown, "a gap is not stable sampling")
check(classifier.sample(x: 1, y: 0, z: 0, timestamp: 9) == .unknown, "ignore out-of-order samples")
check(classifier.sample(x: .infinity, y: 0, z: 0, timestamp: 10.125) == .unknown, "ignore invalid samples")

func decide(_ pose: DYDeviceAttitude, mode: DYLandscapeMode = .experiment,
            display: DYLandscapeEligibility = .outerConfirmed, session: DYLandscapeSide? = nil,
            armed: Bool = true) -> DYLandscapePolicy.Action {
    DYLandscapePolicy.decision(mode: mode, eligibility: display, orientation: session,
                               attitude: pose, armed: armed)
}

check(decide(.landscapeLeft) == .enter(.right), "enter on confirmed outer display")
check(decide(.landscapeRight, display: .notDuo) == .enter(.left), "ordinary iPhone is eligible")
check(decide(.landscapeLeft, display: .innerOrUnknownDuo) == .none, "Duo closed must be confirmed")
check(decide(.landscapeRight, mode: .off) == .none, "off mode has no automatic session")
check(decide(.landscapeRight, mode: .portraitLock) == .none, "portrait lock has no automatic session")
check(decide(.landscapeRight, session: .right) == .flip(.left), "flip right to left")
check(decide(.landscapeLeft, session: .left) == .flip(.right), "flip left to right")
check(decide(.landscapeLeft, session: .right) == .none, "same side is a no-op")
check(decide(.portrait, session: .right) == .exit, "upright portrait exits")
check(decide(.flat, display: .innerOrUnknownDuo, session: .right) == .exit, "eligibility loss exits")
check(decide(.unknown, mode: .off, session: .right) == .exit, "disabling experiment exits")
for pose in [DYDeviceAttitude.flat, .unknown] {
    check(decide(pose) == .none, "non-actionable pose must not enter")
    check(decide(pose, session: .right) == .none, "non-actionable pose must not exit or flip")
}

var armed = false // Manual portrait exit and hinge re-close both reset this state.
for pose in [DYDeviceAttitude.landscapeLeft, .flat, .unknown, .landscapeRight] {
    armed = DYLandscapePolicy.rearmed(armed, after: pose)
    check(!armed && decide(pose, armed: armed) == .none, "must see stable portrait before re-entry")
}
armed = DYLandscapePolicy.rearmed(armed, after: .portrait)
check(armed && decide(.portrait, armed: armed) == .none, "portrait rearms without entering")
check(decide(.landscapeRight, armed: armed) == .enter(.left), "next landscape re-enters")

// Reclosing starts disarmed before any motion sample.
let firstClosed = DYLandscapeEligibility.forDisplay(isDuo: true, hingeClosed: true)
var firstCloseClassifier = DYGravityClassifier()
hold(&firstCloseClassifier, (1, 0, 0), startingAt: 0, expecting: .landscapeRight)
let heldLandscape = firstCloseClassifier.sample(x: 1, y: 0, z: 0, timestamp: 0.5)
var firstCloseArmed = DYLandscapePolicy.rearmed(false, after: heldLandscape)
check(decide(heldLandscape, display: firstClosed, armed: firstCloseArmed) == .none,
      "reclosing while held landscape must not enter")
for elapsed in [0.0, 0.125, 0.25, 0.39] {
    let pose = firstCloseClassifier.sample(x: 0, y: -1, z: 0, timestamp: 0.625 + elapsed)
    firstCloseArmed = DYLandscapePolicy.rearmed(firstCloseArmed, after: pose)
    check(!firstCloseArmed, "portrait must settle before rearming after first closure")
}
let stablePortrait = firstCloseClassifier.sample(x: 0, y: -1, z: 0, timestamp: 1.035)
firstCloseArmed = DYLandscapePolicy.rearmed(firstCloseArmed, after: stablePortrait)
check(firstCloseArmed && decide(.landscapeRight, display: firstClosed, armed: firstCloseArmed) == .enter(.left),
      "a later stable portrait enables automatic rotation")

var rotation = DYLandscapeRotation()
check(!rotation.freezeWide && rotation.orientation == nil, "an idle scene cannot own a freeze")
rotation.begin(.right)
let landscapeRequest = rotation.requestGeneration
check(rotation.phase == .requesting(.landscape(.right)) && rotation.freezeWide && rotation.isRequesting,
      "freeze before the first UIKit request")
rotation.stayLandscape(.right)
check(rotation.phase == .arrived(.landscape(.right)) && rotation.freezeWide && !rotation.isRequesting,
      "landscape arrival keeps the effective side and the freeze")
check(!rotation.accepts(request: landscapeRequest), "late errors stop being eligible once the request arrives")
rotation.begin(nil)
let portraitRequest = rotation.requestGeneration
check(rotation.phase == .requesting(.portrait) && rotation.freezeWide && rotation.orientation == nil,
      "returning to portrait holds the freeze and asks for the portrait mask")
rotation.waitForPortrait()
check(!rotation.accepts(request: portraitRequest) && rotation.freezeWide && rotation.orientation == nil,
      "a failed return keeps the portrait mask and freeze while waiting for geometry")
rotation.clear()
check(rotation.phase == .idle && !rotation.freezeWide && rotation.orientation == nil,
      "portrait completion clears both the session and the freeze")

var unowned = DYLandscapeCoordinator()
let noLiveRoom = DYLandscapeRegistration()
check(unowned.observe(.portrait, at: 0, process: true, enforcePortrait: true, registration: noLiveRoom) == .none,
      "idle portrait needs no request")
if case .request(let correction) = unowned.observe(.landscape(.right), at: 1, process: true,
                                                   enforcePortrait: true, registration: noLiveRoom) {
    check(correction.target == .portrait && unowned.rotation.freezeWide,
          "a late landscape arrival cannot revive ownership and is corrected")
    check(unowned.requestFailed(correction, actual: .landscape(.right), at: 2,
                                enforcePortrait: true, registration: noLiveRoom) == .refreshMask(retryAt: 2.5),
          "outstanding landscape keeps the portrait mask and schedules the first retry")
    check(unowned.observe(.portrait, at: 2.25, process: true, enforcePortrait: true, registration: noLiveRoom) == .portraitSettled
          && !unowned.rotation.freezeWide, "observed portrait thaws even before the fallback timer")
    check(unowned.requestFailed(correction, actual: .landscape(.right), at: 2.5,
                                enforcePortrait: true, registration: noLiveRoom) == .none,
          "a stale result cannot restore a thawed session")
} else {
    preconditionFailure("expected a portrait request for an unowned landscape window")
}

check(!DYLandscapePolicy.isLandscape(width: 119.99, height: 100), "just under 1.2 is not landscape")
check(DYLandscapePolicy.isLandscape(width: 120, height: 100), "1.2 is inclusive")
check(DYLandscapePolicy.isLandscape(width: 160, height: 90), "wide aspect")
check(!DYLandscapePolicy.isLandscape(width: 0, height: 0), "unmeasured extent is not landscape")

check(DYLandscapeEligibility.forDisplay(isDuo: true, hingeClosed: nil) == .innerOrUnknownDuo,
      "Duo starts with unknown eligibility")
check(DYLandscapeEligibility.forDisplay(isDuo: true, hingeClosed: false) == .innerOrUnknownDuo,
      "an unfolded Duo is ineligible")
check(DYLandscapeEligibility.forDisplay(isDuo: true, hingeClosed: true) == .outerConfirmed,
      "a confirmed closed Duo is eligible")
check(DYLandscapeEligibility.forDisplay(isDuo: false, hingeClosed: nil) == .notDuo,
      "a non-Duo iPhone needs no hinge observation")

typealias Mask = Set<DYLandscapePolicy.Orientation>
let phoneOriginal: Mask = [.portrait, .landscapeLeft, .landscapeRight]
let padOriginal: Mask = [.portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight]
let originalMasks = Array(repeating: phoneOriginal, count: 3)
let portraitMasks: [Mask] = [[.portrait], [.portrait], [.portrait]]
let experimentMasks: [Mask] = [[.portrait], [.landscapeLeft], [.landscapeRight]]
let maskCases: [(DYLandscapeEligibility, DYLandscapeMode, [Mask])] = [
    (.outerConfirmed, .off, originalMasks),
    (.outerConfirmed, .portraitLock, portraitMasks),
    (.outerConfirmed, .experiment, experimentMasks),
    (.notDuo, .off, originalMasks),
    (.notDuo, .portraitLock, portraitMasks),
    (.notDuo, .experiment, experimentMasks),
    (.innerOrUnknownDuo, .off, originalMasks),
    (.innerOrUnknownDuo, .portraitLock, originalMasks),
    (.innerOrUnknownDuo, .experiment, originalMasks),
]
let sides: [DYLandscapeSide?] = [nil, .left, .right]
let masks = DYLandscapePolicy.orientations
for (eligibility, mode, expected) in maskCases {
    for (side, phoneMask) in zip(sides, expected) {
        check(masks(false, mode, eligibility, side) == phoneMask,
              "wrong iPhone mask for \(eligibility), \(mode), \(String(describing: side))")
        check(masks(true, mode, eligibility, side) == padOriginal, "iPad uses the Info.plist mask")
    }
}
print("PASS outer-landscape Swift policy")
'''


def release_source(source):
    """Strip the explicitly Debug-only regions of these Swift sources."""
    active = True
    parents = []
    output = []
    for line in source.splitlines():
        directive = line.strip()
        if directive.startswith("#if "):
            is_debug = directive == "#if DEBUG"
            parents.append((active, is_debug))
            active = active and not is_debug
        elif directive == "#else":
            parent_active, is_debug = parents[-1]
            active = parent_active if is_debug else active
        elif directive == "#endif":
            active, _ = parents.pop()
        elif active:
            output.append(line)
    assert not parents
    return "\n".join(output)


def swift_block(source, marker):
    start = source.index("{", source.index(marker))
    depth = 1
    for end in range(start + 1, len(source)):
        if source[end] == "{":
            depth += 1
        elif source[end] == "}":
            depth -= 1
            if depth == 0:
                return source[start + 1:end]
    raise AssertionError(f"unclosed Swift block for {marker}")


def verify_sources():
    def read(name):
        return (SOURCES / f"{name}.swift").read_text()

    delegate = read("DouDuoApp")
    controller = read("DYLandscapeFullscreen")
    release = release_source(controller)
    assert "supportedInterfaceOrientationsFor window: UIWindow?" in delegate
    assert "DYOrientationController.shared.mask(for: window)" in delegate
    assert "return mask" in swift_block(delegate, "supportedInterfaceOrientationsFor")
    assert "configurationForConnecting" not in delegate
    assert "supportedInterfaceOrientationsFor" in release_source(delegate)
    assert "DYOrientationController.shared.mask(for: window)" in release_source(delegate)
    assert "final class DYOrientationController" in release
    assert "final class DYLandscapeSession" in release
    assert "func manual(" not in release and "enum DYLandscapeTrace" not in release
    assert "func setDebugMode(" not in release and "dd_outer_landscape_mode_debug" not in release
    assert "DYLandscapeSession.feedThawed" in release_source(read("DouyinFeedView"))
    assert "func reconcileWideAfterThaw(" in release_source(read("DYRecommendFeedHost"))
    lifecycle = re.search(r"for name in \[([^\]]*UIApplication.willResignActiveNotification[^\]]*)\]", controller)
    assert lifecycle, "expected a lifecycle observer for application resign"
    assert "UIApplication.didEnterBackgroundNotification" in lifecycle[1]
    handlers = swift_block(controller, lifecycle[0])
    app_handler = swift_block(handlers, "addObserver(forName: name")
    assert 'for session in self.registeredSessions' in app_handler
    assert 'self.shortPresentationBecameInactive(in: session)' in app_handler
    assert 'self.stopMotion(reason: "inactive")' in app_handler
    scene_handler = swift_block(controller, "addObserver(forName: UIScene.willDeactivateNotification")
    assert "registeredSession(for: scene)" in scene_handler
    assert "self.shortPresentationBecameInactive(in: session)" in scene_handler
    assert 'if self.motionSubscriber?.scene === scene { self.stopMotion(reason: "inactive") }' in scene_handler

    bind = swift_block(controller, "func bind(")
    detach = swift_block(bind, "guard let window, let scene = window.windowScene, scene.activationState != .unattached else")
    assert detach.strip().splitlines()[0].strip() == "unbind(session)"
    unbind = swift_block(controller, "private func unbind(")
    assert "return" not in unbind
    assert "cancelRequest(session)" in unbind
    assert 'if motionSubscriber === session { stopMotion(reason: "unbind") }' in unbind
    assert "session.clearRotation()" in unbind
    assert unbind.index("let previousMask") < unbind.index("sessions.removeObject(forKey: scene)")
    assert unbind.index("session.clearRotation()") < unbind.index("previousMask != mask")
    requery = swift_block(unbind, "if let scene, let idiom, let previousMask")
    assert "UIApplication.shared.connectedScenes.contains(scene)" in unbind
    assert requery.strip() == "invalidateOrientations(in: scene)"
    dismantle = swift_block(controller, "static func dismantleUIView")
    assert "DYOrientationController.shared.bind(session, to: nil)" in dismantle
    thaw = swift_block(controller, "fileprivate func updateCoordinator")
    assert thaw.index("coordinator = next") < thaw.index("post(name: Self.feedThawNotification, object: self)")
    assert "if wasFrozen && !freezeWide" in thaw
    disconnect = swift_block(controller, "addObserver(forName: UIScene.didDisconnectNotification")
    assert "registeredSession(for: scene)" in disconnect and "self.bind(session, to: nil)" in disconnect

    mask = swift_block(controller, "func mask(for window")
    assert "registeredSession(for: window.windowScene)" in mask
    assert "mask(idiom: idiom, session: session)" in mask
    session_mask = swift_block(controller, "private func mask(idiom:")
    assert "session?.eligibility ?? .forDisplay" in session_mask
    assert "eligibility: eligibility" in session_mask
    assert "eligibility: eligibility" in swift_block(controller, "private static func uiMask")
    hinge = swift_block(controller, "func hingeChanged")
    eligible = swift_block(hinge, "else if next == true")
    assert "let reclosing = previous != nil || session.requiresPortraitOnClose" in eligible
    assert "$0.confirmedOuterDisplay(reclosing: reclosing)" in eligible
    assert "invalidateOrientations(in: scene)" in eligible
    invalidate = swift_block(controller, "private func invalidateOrientations")
    assert "root.setNeedsUpdateOfSupportedInterfaceOrientations()" in invalidate
    assert "fullWindow?.setNeedsUpdateOfSupportedInterfaceOrientations()" in invalidate
    foreground = swift_block(controller, "private func refreshForeground")
    assert 'stopMotion(reason: "no-active-subscriber")' in foreground
    assert 'stopMotion(reason: "no-eligible-subscriber")' in swift_block(foreground, "guard canRotate(session) else")
    assert "exitForUnfold(session)" in swift_block(foreground, "guard canRotate(session) else")
    assert "geometryDidChange(session)" in foreground
    assert "guard shouldSample(session) else" in foreground
    assert "mode == .experiment" in swift_block(controller, "private func shouldSample")
    assert "motion?.stopDeviceMotionUpdates()" in swift_block(controller, "private func stopMotion")

    request = swift_block(controller, "private func request(_")
    assert request.index("updateCoordinator { $0.begin(side) }") < request.index("issue(request, in: session")
    issue = swift_block(controller, "private func issue(")
    assert issue.index("invalidateOrientations(in: scene)") < issue.index("requestGeometryUpdate")
    failure = swift_block(controller, "private func requestFailed")
    assert 'ddWrite("DDLAND late-error' in swift_block(failure, "guard session.rotation.isRequesting else")
    assert failure.index('ddWrite("DDLAND late-error') < failure.index("$0.requestFailed(request, actual:")
    geometry = swift_block(controller, "private func geometryDidChange")
    assert "$0.observe(effective.landscapeTarget" in geometry and "apply(effect, in: session" in geometry
    policy = read("DYLandscapePolicy")
    assert "return reconcile(" in swift_block(policy, "mutating func observe(_ actual:")
    assert "return reconcile(" in swift_block(policy, "mutating func requestFailed(_ request:")
    reconciler = swift_block(policy, "private mutating func reconcile(")
    assert "rotation.stayLandscape(side)" in reconciler and "return recoverPortrait(at:" in reconciler
    assert "clearRotation()" in reconciler
    reset = swift_block(controller, "private func resetRotation")
    assert "session.armed = false" in reset
    assert "session.clearRotation()" in reset
    assert "invalidateOrientations(in: scene)" in reset
    assert "var freezeWide: Bool { rotation.freezeWide }" in controller

    feed = release_source(read("DouyinFeedView"))
    for name in ["DYUpstreamFeedScreen", "DYClassicFeedScreen"]:
        shell = swift_block(feed, f"struct {name}:")
        assert "@State private var wideToken = UUID()" in shell
        layout = swift_block(shell, "private var layoutRoot")
        appear = swift_block(layout, ".onAppear {\n                    wideHostVisible = true")
        assert appear.index("freezeWide") < appear.index("feed.screenWide = wide")
        change = swift_block(layout, ".onChange(of: wide)")
        assert "scheduleWideUpdate(w, session: landscapeSession" in change
        assert ".onReceive(DYLandscapeSession.feedThawed)" in layout
        assert "reconcileWideAfterThaw(note, session: landscapeSession" in layout
        disappear = swift_block(layout, ".onDisappear")
        assert "wideHostVisible = false" in disappear and "wideToken = UUID()" in disappear
    shared = release_source(read("DYRecommendFeedHost"))
    schedule = swift_block(shared, "func scheduleWideUpdate")
    assert schedule.index("freezeWide") < schedule.index("let token = UUID()")
    delayed = swift_block(schedule, "DispatchQueue.main.asyncAfter")
    assert delayed.index("visible.wrappedValue") < delayed.index("feed.screenWide = wide")
    assert delayed.index("freezeWide") < delayed.index("feed.screenWide = wide")
    assert delayed.index("freezeToken == freezeToken") < delayed.index("remixUpcoming()")
    assert "scheduleWideUpdate(wide, session: session" in swift_block(shared, "func reconcileWideAfterThaw")

    assert "hingeChanged(closed: closed, observed: context.hinge != nil" in release_source(read("DouyinDuoLayout"))
    assert "exitForUnfold(session)" in swift_block(controller, "func hingeChanged")
    assert "resetRotation(session)" in swift_block(controller, "private func exitForUnfold")
    assert ".observe(" not in swift_block(read("DYPagingSpeed"), "final class DYPagingSpeedHost")
    live = read("DouyinLiveRoom")
    assert r"observe(\.drawable" not in live
    assert "landscapeDrawableObservation" not in live
    snapshot = swift_block(live, ".onReceive(DYLandscapeTrace.rotationEvents)")
    assert "DYLandscapeTrace.isEnabled" in snapshot and "mediaPlayer?.drawable != nil" in snapshot and "vlc.loadID" in snapshot

    settings = read("DYSettingsScreen")
    assert 'Section("外屏横屏实验")' in settings
    assert "外屏横屏实验" not in release_source(settings)
    assert ".modifier(DYLandscapeSceneScope())" in release_source(delegate)
    for name in ["DouDuoApp", "DYLandscapeFullscreen", "DYRecommendFeedHost",
                 "ShortVideoPlayer", "DouyinLiveRoom", "DYPagingSpeed"]:
        assert "DDLAND" in read(name)
        assert "DDLAND" not in release_source(read(name)), f"diagnostics leaked into Release in {name}"

    config = (ROOT / "project.yml").read_text()
    assert 'INFOPLIST_KEY_UISupportedInterfaceOrientations: "UIInterfaceOrientationPortrait UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight"' in config
    assert 'INFOPLIST_KEY_UISupportedInterfaceOrientations_iPad: "UIInterfaceOrientationPortrait UIInterfaceOrientationPortraitUpsideDown UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight"' in config
    assert "NSMotionUsageDescription" not in config
    subprocess.run(["git", "diff", "--exit-code", "HEAD", "--", "project.yml", ":(glob)**/Info.plist"],
                   cwd=ROOT, check=True)
    print("PASS outer-landscape source wiring")


def main():
    with tempfile.TemporaryDirectory(prefix="doudou-outer-landscape-") as temp:
        main_swift = Path(temp, "main.swift")
        executable = Path(temp, "policy")
        main_swift.write_text(TESTS)
        subprocess.run(["swiftc", str(SOURCES / "DYLandscapePolicy.swift"), str(main_swift),
                        "-o", str(executable)], cwd=ROOT, check=True)
        subprocess.run([str(executable)], cwd=ROOT, check=True)
    verify_sources()


if __name__ == "__main__":
    main()
