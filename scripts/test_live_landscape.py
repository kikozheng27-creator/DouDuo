#!/usr/bin/env python3
"""Exercise live fullscreen ownership and check its application wiring."""
from pathlib import Path
import re
import subprocess
import tempfile

from test_outer_landscape import ROOT, SOURCES, release_source, swift_block

HARNESS = r'''
import Foundation
import CoreGraphics

let host = UUID()
let newHost = UUID()
let generation = UUID()
let load = DYLiveLandscapeContext.Load(generation: generation, id: 1)
let replacement = DYLiveLandscapeContext.Load(generation: generation, id: 2)
let nextGeneration = DYLiveLandscapeContext.Load(generation: UUID(), id: 1)
let wide = DYLandscapeSize(width: 120, height: 100)
let tall = DYLandscapeSize(width: 100, height: 120)
let nearSquare = DYLandscapeSize(width: 119, height: 100)

func context(room: String? = "room", selected: Bool = true, entered: Bool = true,
             visible: Bool = true, covered: Bool = false, pip: Bool = false, ready: Bool = true,
             current: DYLiveLandscapeContext.Load? = load, measured: DYLiveLandscapeContext.Load? = load,
             size: DYLandscapeSize = wide) -> DYLiveLandscapeContext {
    DYLiveLandscapeContext(roomID: room, selected: selected, entered: entered, visible: visible,
                           covered: covered, pipOwnsPlayback: pip, ready: ready,
                           currentLoad: current, measuredLoad: measured, videoSize: size)
}

var registration = DYLandscapeRegistration()
precondition(!registration.register(.live(context(selected: false)), token: host))
precondition(!registration.shouldSample(fullscreen: nil))
precondition(registration.register(.live(context()), token: host))
let owner = registration.entryOwner!
precondition(owner == .init(token: host, id: "room", kind: .live))
precondition(registration.shouldSample(fullscreen: nil))
precondition(!registration.update(.live(context()), replacing: owner))

func verify(_ snapshot: DYLiveLandscapeContext, entry: Bool, retention: DYLandscapeRegistration.Retention) {
    var state = registration
    precondition(state.update(.live(snapshot), replacing: owner))
    precondition((state.entryOwner != nil) == entry)
    precondition(state.shouldSample(fullscreen: nil) == entry)
    precondition(state.retention(for: owner) == retention)
    precondition(state.shouldSample(fullscreen: owner) == (retention == .keep))
}

verify(context(ready: false), entry: false, retention: .keep)
verify(context(current: nil, measured: nil, size: .zero), entry: false, retention: .keep)
verify(context(current: replacement, size: tall), entry: false, retention: .keep)
verify(context(current: nextGeneration, size: tall), entry: false, retention: .keep)
verify(context(ready: false, current: replacement, measured: replacement, size: tall), entry: false, retention: .keep)
verify(context(current: replacement, measured: replacement), entry: true, retention: .keep)
verify(context(current: replacement, measured: replacement, size: tall), entry: false, retention: .portraitStream)
verify(context(size: nearSquare), entry: false, retention: .keep)
verify(context(size: .zero), entry: false, retention: .keep)
verify(context(size: DYLandscapeSize(width: CGFloat.infinity, height: 100)), entry: false, retention: .keep)
verify(context(pip: true), entry: false, retention: .keep)
verify(context(pip: true, size: tall), entry: false, retention: .keep)
verify(context(size: tall), entry: false, retention: .portraitStream)
verify(context(visible: false, covered: true), entry: false, retention: .covered)
verify(context(covered: true, pip: true, ready: false), entry: false, retention: .covered)
verify(context(visible: false), entry: false, retention: .itemChanged)
verify(context(entered: false), entry: false, retention: .itemChanged)
verify(context(selected: false), entry: false, retention: .itemChanged)
verify(context(room: "new"), entry: true, retention: .itemChanged)
verify(context(room: nil), entry: false, retention: .itemChanged)

precondition(registration.register(.live(context(room: "new")), token: newHost))
precondition(!registration.update(.live(context()), replacing: owner))
precondition(!registration.clear(owner))
precondition(registration.retention(for: owner) == .itemChanged)
let newOwner = DYLandscapeRegistration.Owner(token: newHost, id: "new", kind: .live)
precondition(registration.entryOwner == newOwner)
precondition(registration.clear(newOwner))
precondition(!registration.update(.live(context()), replacing: newOwner))
precondition(!registration.shouldSample(fullscreen: nil))

precondition(registration.register(.live(context()), token: host))
precondition(registration.update(.live(context(ready: false)), replacing: owner))
precondition(registration.shouldSample(fullscreen: owner))
precondition(DYLandscapePolicy.decision(mode: .experiment, eligibility: .outerConfirmed,
    orientation: .left, attitude: .portrait, armed: true) == .exit)
precondition(DYLandscapePolicy.decision(mode: .off, eligibility: .outerConfirmed,
    orientation: nil, attitude: .landscapeLeft, armed: true) == .none)
precondition(!DYLandscapePolicy.rearmed(false, after: .landscapeLeft))
precondition(DYLandscapePolicy.rearmed(false, after: .portrait))
typealias Coordinator = DYLandscapeCoordinator
typealias Target = DYLandscapeRotation.Target

func request(_ effect: Coordinator.Effect, targeting target: Target) -> Coordinator.Request {
    guard case .request(let request) = effect, request.target == target else {
        preconditionFailure("expected request for \(target), got \(effect)")
    }
    return request
}

func sample(_ attitude: DYDeviceAttitude, _ coordinator: inout Coordinator,
            mode: DYLandscapeMode = .experiment, presented: Bool = false) -> Coordinator.Effect {
    coordinator.sample(attitude, mode: mode, eligibility: .outerConfirmed, registration: registration, presented: presented)
}

func geometry(_ actual: Target?, _ coordinator: inout Coordinator, at time: TimeInterval,
              live: DYLandscapeRegistration? = nil) -> Coordinator.Effect {
    coordinator.observe(actual, at: time, process: true, enforcePortrait: true, registration: live ?? registration)
}

func failure(_ issued: Coordinator.Request, _ coordinator: inout Coordinator, actual: Target? = .landscape(.right),
             at time: TimeInterval = 2, live: DYLandscapeRegistration? = nil) -> Coordinator.Effect {
    coordinator.requestFailed(issued, actual: actual, at: time, enforcePortrait: true, registration: live ?? registration)
}

func presentation(_ chain: [UUID], dialog: DYLiveLandscapeDialog? = nil, _ coordinator: inout Coordinator) -> [Coordinator.Effect] {
    var effects: [Coordinator.Effect] = []
    Coordinator.reconcilePresentedCover(chain, liveDialog: dialog, update: { $0(&coordinator) }) {
        effects.append($0)
    }
    return effects
}

func showsBackButton(_ coordinator: Coordinator, roomID: String? = "room") -> Bool {
    coordinator.displaysFullscreen(.init(token: host, id: roomID, kind: .live))
}

func enteredLandscape() -> Coordinator {
    var coordinator = Coordinator()
    precondition(geometry(.portrait, &coordinator, at: 0) == .none)
    _ = request(sample(.landscapeLeft, &coordinator), targeting: .landscape(.right))
    precondition(!showsBackButton(coordinator), "layout waits for actual landscape")
    precondition(geometry(.landscape(.right), &coordinator, at: 1) == .none)
    precondition(showsBackButton(coordinator))
    return coordinator
}

precondition(registration.update(.live(context()), replacing: owner))
var debugTraceLines: [String] = []
let adapter = LandscapeAdapterFixture()
let portraitSession = DYLandscapeSession()
portraitSession.scene = TestScene()
portraitSession.registration = registration
precondition(geometry(.portrait, &portraitSession.coordinator, at: 0) == .none)
_ = request(sample(.landscapeLeft, &portraitSession.coordinator), targeting: .landscape(.right))
let portraitRequest = request(
    portraitSession.coordinator.modeChanged(.portraitLock, actual: .portrait, eligible: true), targeting: .portrait
)
precondition(portraitSession.freezeWide)
adapter.submit(portraitRequest, in: portraitSession)
precondition(portraitSession.scene?.submissions == 1)
precondition(!portraitSession.freezeWide && portraitSession.coordinator.owner == nil,
             "issue immediately reads unchanged portrait geometry without waiting for UIKit")

adapter.submit(portraitRequest, in: portraitSession)
let nextPortraitRequest = portraitSession.coordinator.begin(nil)
adapter.submit(nextPortraitRequest, in: portraitSession)
adapter.submit(portraitRequest, in: portraitSession)
precondition(debugTraceLines.filter { $0.hasPrefix("DDLAND request ") }.count == 2,
             "DDLAND emits at most one request line per generation")

let coldSession = DYLandscapeSession()
adapter.hingeChanged(closed: true, observed: false, in: coldSession)
adapter.hingeChanged(closed: true, observed: true, in: coldSession)
precondition(coldSession.hingeClosed == true)
var coldLaunch = coldSession.coordinator
precondition(geometry(.portrait, &coldLaunch, at: 0) == .none && !coldLaunch.rotation.freezeWide)
precondition(!coldLaunch.shouldSample(mode: .experiment, registration: DYLandscapeRegistration(), presented: false))
// P1 receives no portrait samples before the room becomes eligible. Its first
// stable gravity reading can be landscape if the user tilts during loading.
var loadingTilt = DYGravityClassifier()
for t in [1.0, 1.1, 1.2, 1.3] {
    let pose = loadingTilt.sample(x: -1, y: 0, z: 0, timestamp: t)
    precondition(sample(pose, &coldLaunch) == .none)
}
let firstEligiblePose = loadingTilt.sample(x: -1, y: 0, z: 0, timestamp: 1.41)
precondition(firstEligiblePose == .landscapeLeft)
let firstEligibleDecision = sample(firstEligiblePose, &coldLaunch)
precondition(firstEligibleDecision != .none,
             "cold launch in a closed Duo must enter on its first eligible stable landscape pose")
_ = request(firstEligibleDecision, targeting: .landscape(.right))

adapter.hingeChanged(closed: false, observed: true, in: coldSession)
// Isolate the re-close disarm from the disarm already performed on unfold.
coldSession.armed = true
adapter.hingeChanged(closed: true, observed: true, in: coldSession)
var reclosed = coldSession.coordinator
precondition(!reclosed.armed, "re-close disarms even when armed immediately before closing")
precondition(sample(.landscapeLeft, &reclosed) == .none)
precondition(sample(.portrait, &reclosed) == .none && reclosed.armed)
_ = request(sample(.landscapeLeft, &reclosed), targeting: .landscape(.right))

var idleModeChange = Coordinator()
precondition(geometry(.portrait, &idleModeChange, at: 0) == .none)
precondition(idleModeChange.modeChanged(.off, actual: .portrait, eligible: true) == .none)
precondition(idleModeChange.modeChanged(.experiment, actual: .portrait, eligible: true) == .none)
precondition(!idleModeChange.rotation.freezeWide)
_ = request(sample(.landscapeLeft, &idleModeChange), targeting: .landscape(.right))

var coveredWithoutOwner = Coordinator()
let settingsCover = UUID()
precondition(geometry(.portrait, &coveredWithoutOwner, at: 0) == .none)
precondition(coveredWithoutOwner.owner == nil)
precondition(coveredWithoutOwner.setCover(settingsCover, presented: true) == .none)
precondition(sample(.landscapeLeft, &coveredWithoutOwner) == .none)
precondition(coveredWithoutOwner.setCover(settingsCover, presented: false) == .none)
_ = request(sample(.landscapeLeft, &coveredWithoutOwner), targeting: .landscape(.right))

var toggled = Coordinator()
precondition(geometry(.portrait, &toggled, at: 0) == .none)
let oldRequest = request(sample(.landscapeLeft, &toggled), targeting: .landscape(.right))
precondition(toggled.modeChanged(.off, actual: .portrait, eligible: true) == .none)
precondition(toggled.owner == nil && !toggled.rotation.freezeWide)
precondition(sample(.landscapeLeft, &toggled, mode: .off) == .none)
precondition(toggled.modeChanged(.experiment, actual: .portrait, eligible: true) == .none)
precondition(failure(oldRequest, &toggled, actual: .portrait) == .none)
_ = request(geometry(.landscape(.right), &toggled, at: 2), targeting: .portrait)
precondition(toggled.owner == nil && !showsBackButton(toggled), "stale landscape after re-enable cannot take ownership")
precondition(sample(.landscapeLeft, &toggled) == .none)
precondition(geometry(.portrait, &toggled, at: 3) == .portraitSettled)
precondition(sample(.landscapeLeft, &toggled) == .none, "held landscape cannot re-enter")

var rejectedEntry = Coordinator()
precondition(geometry(.portrait, &rejectedEntry, at: 0) == .none)
let rejected = request(sample(.landscapeLeft, &rejectedEntry), targeting: .landscape(.right))
precondition(failure(rejected, &rejectedEntry, actual: .portrait) == .portraitSettled)
precondition(sample(.landscapeLeft, &rejectedEntry) == .none, "the same held pose cannot repeat a rejected entry")
precondition(sample(.unknown, &rejectedEntry) == .none)
precondition(sample(.landscapeLeft, &rejectedEntry) == .none, "unknown does not release the rejected pose")
var turnedUpright = rejectedEntry
precondition(sample(.portrait, &turnedUpright) == .none)
_ = request(sample(.landscapeLeft, &turnedUpright), targeting: .landscape(.right))
_ = request(sample(.landscapeRight, &rejectedEntry), targeting: .landscape(.left))

var unconfirmed = Coordinator()
precondition(geometry(.portrait, &unconfirmed, at: 0) == .none)
let unknownEntry = request(sample(.landscapeLeft, &unconfirmed), targeting: .landscape(.right))
precondition(failure(unknownEntry, &unconfirmed, actual: nil) == .refreshMask(retryAt: 2.5))
precondition(unconfirmed.rotation.freezeWide, "unknown geometry cannot thaw using an earlier portrait")
precondition(geometry(.portrait, &unconfirmed, at: 3) == .portraitSettled)

var covered = enteredLandscape()
let cover = UUID(), overlaidCover = UUID()
_ = request(covered.setCover(cover, presented: true), targeting: .portrait)
precondition(!covered.armed && showsBackButton(covered), "cover itself requests exit and disarms")
precondition(covered.setCover(overlaidCover, presented: true) == .none)
precondition(sample(.landscapeRight, &covered) == .none)
precondition(geometry(.landscape(.right), &covered, at: 2) == .none && showsBackButton(covered))
precondition(geometry(.portrait, &covered, at: 4) == .portraitSettled && !showsBackButton(covered))
precondition(covered.setCover(cover, presented: false) == .none && covered.isCovered)
precondition(sample(.portrait, &covered) == .none && !covered.armed)
precondition(covered.setCover(overlaidCover, presented: false) == .none && !covered.isCovered)
precondition(sample(.landscapeLeft, &covered) == .none && !covered.armed)
precondition(sample(.portrait, &covered) == .none && covered.armed)
_ = request(sample(.landscapeLeft, &covered), targeting: .landscape(.right))

var failed = enteredLandscape()
precondition(failed.armed)
let firstBack = request(failed.pressBack(owner), targeting: .portrait)
precondition(!failed.armed, "Back disarms immediately")
precondition(failure(firstBack, &failed) == .refreshMask(retryAt: nil))
precondition(failure(firstBack, &failed) == .none, "errors from the first attempt are stale")
precondition(failed.owner == owner && showsBackButton(failed))
let secondBack = request(failed.pressBack(owner), targeting: .portrait)
precondition(failure(secondBack, &failed) == .refreshMask(retryAt: nil))
precondition(failed.owner == owner && showsBackButton(failed), "both portrait failures preserve the visible Back button")
precondition(!showsBackButton(failed, roomID: "new") && !showsBackButton(failed, roomID: nil))
_ = request(failed.pressBack(owner), targeting: .portrait)
precondition(geometry(.portrait, &failed, at: 4) == .portraitSettled && failed.owner == nil)

var deferred = enteredLandscape()
let beforeBackground = request(deferred.pressBack(owner), targeting: .portrait)
let afterForeground = deferred.resumeRequest()!
precondition(afterForeground.target == .portrait && afterForeground != beforeBackground)
precondition(failure(beforeBackground, &deferred) == .none)
precondition(failure(afterForeground, &deferred) == .refreshMask(retryAt: nil))
precondition(showsBackButton(deferred))

func verifyInvalidRegistration(_ invalid: DYLandscapeRegistration, prospectiveRoom: String?) {
    var coordinator = enteredLandscape()
    let first = request(coordinator.contextChanged(invalid), targeting: .portrait)
    precondition(!showsBackButton(coordinator, roomID: prospectiveRoom))
    precondition(failure(first, &coordinator, at: 2, live: invalid) == .refreshMask(retryAt: 2.5))
    precondition(coordinator.rotation.freezeWide && coordinator.rotation.orientation == nil)
    precondition(geometry(.landscape(.right), &coordinator, at: 2.1, live: invalid) == .check(2.5))
    let second = request(geometry(.landscape(.right), &coordinator, at: 2.5, live: invalid), targeting: .portrait)
    precondition(failure(first, &coordinator, at: 2.6, live: invalid) == .none)
    precondition(failure(second, &coordinator, at: 3, live: invalid) == .refreshMask(retryAt: 4))
    precondition(coordinator.rotation.freezeWide && coordinator.rotation.orientation == nil)
    let third = request(geometry(.landscape(.right), &coordinator, at: 4, live: invalid), targeting: .portrait)
    precondition(failure(third, &coordinator, at: 5, live: invalid) == .refreshMask(retryAt: 7))
    let last = request(geometry(.landscape(.right), &coordinator, at: 7, live: invalid), targeting: .portrait)
    precondition(failure(last, &coordinator, at: 8, live: invalid) == .refreshMask(retryAt: nil))
    precondition(coordinator.setCover(UUID(), presented: true) == .none, "another cover cannot restart the exhausted budget")
    precondition(geometry(.landscape(.right), &coordinator, at: 20, live: invalid) == .none)
    precondition(geometry(nil, &coordinator, at: 21, live: invalid) == .none)
    precondition(coordinator.rotation.freezeWide && coordinator.rotation.orientation == nil)
    precondition(geometry(.portrait, &coordinator, at: 22, live: invalid) == .portraitSettled)
    precondition(coordinator.owner == nil && !coordinator.rotation.freezeWide)
}

var replacedRoom = registration
precondition(replacedRoom.update(.live(context(room: "new")), replacing: owner))
verifyInvalidRegistration(replacedRoom, prospectiveRoom: "new")
var inactiveTab = registration
precondition(inactiveTab.clear(owner))
verifyInvalidRegistration(inactiveTab, prospectiveRoom: nil)

func verifyBackRestartsPortraitRecovery(afterFailures count: Int) {
    var coordinator = enteredLandscape()
    var hiddenRoom = registration
    precondition(hiddenRoom.update(.live(context(visible: false)), replacing: owner))
    var pending = request(coordinator.contextChanged(hiddenRoom), targeting: .portrait)
    let failureTimes: [TimeInterval] = [2, 3, 5, 8]
    let retryTimes: [TimeInterval] = [2.5, 4, 7]
    for step in 0..<count {
        let retryAt = step < retryTimes.count ? retryTimes[step] : nil
        precondition(failure(pending, &coordinator, at: failureTimes[step], live: hiddenRoom) == .refreshMask(retryAt: retryAt))
        if step + 1 < count, let retryAt {
            pending = request(geometry(.landscape(.right), &coordinator, at: retryAt, live: hiddenRoom), targeting: .portrait)
        }
    }
    precondition(coordinator.rotation.phase == .waitingForPortrait && showsBackButton(coordinator))
    let manual = request(coordinator.pressBack(owner), targeting: .portrait)
    precondition(manual != pending, "Back issues a fresh request")
    precondition(failure(manual, &coordinator, at: 10, live: hiddenRoom) == .refreshMask(retryAt: 10.5),
                 "Back resets the failure budget")
}

verifyBackRestartsPortraitRecovery(afterFailures: 1)
verifyBackRestartsPortraitRecovery(afterFailures: 4)

var unknownBackoff = enteredLandscape()
let beforeUnknown = request(unknownBackoff.contextChanged(inactiveTab), targeting: .portrait)
precondition(failure(beforeUnknown, &unknownBackoff, at: 2, live: inactiveTab) == .refreshMask(retryAt: 2.5))
precondition(geometry(nil, &unknownBackoff, at: 2.25, live: inactiveTab) == .check(2.5),
             "unknown geometry keeps the original retry deadline")
_ = request(geometry(nil, &unknownBackoff, at: 2.5, live: inactiveTab), targeting: .portrait)

var restored = enteredLandscape()
let hidden = request(restored.contextChanged(inactiveTab), targeting: .portrait)
precondition(failure(hidden, &restored, live: inactiveTab) == .refreshMask(retryAt: 2.5))
precondition(geometry(.landscape(.right), &restored, at: 2.25) == .refreshMask(retryAt: nil))
precondition(restored.owner == owner && showsBackButton(restored))

var flip = enteredLandscape()
let flipRequest = request(sample(.landscapeRight, &flip), targeting: .landscape(.left))
precondition(failure(flipRequest, &flip) == .refreshMask(retryAt: nil))
precondition(flip.owner == owner && flip.rotation.orientation == .right && showsBackButton(flip))
precondition(sample(.landscapeRight, &flip) == .none, "holding the failed flip pose does not spam UIKit")
precondition(sample(.landscapeLeft, &flip) == .none)
_ = request(sample(.landscapeRight, &flip), targeting: .landscape(.left))
precondition(geometry(.landscape(.left), &flip, at: 3) == .none && showsBackButton(flip))

let alert = UUID()
var fallbackWithoutOwner = Coordinator()
precondition(geometry(.portrait, &fallbackWithoutOwner, at: 0) == .none)
precondition(!fallbackWithoutOwner.shouldSample(mode: .experiment, registration: registration, presented: true))
precondition(sample(.landscapeLeft, &fallbackWithoutOwner, presented: true) == .none)
precondition(presentation([alert], &fallbackWithoutOwner) == [.none])
precondition(sample(.landscapeLeft, &fallbackWithoutOwner) == .none && fallbackWithoutOwner.owner == nil)
precondition(presentation([], &fallbackWithoutOwner) == [.none])
_ = request(sample(.landscapeLeft, &fallbackWithoutOwner), targeting: .landscape(.right))

var fallback = enteredLandscape()
precondition(!fallback.shouldSample(mode: .experiment, registration: registration, presented: true))
precondition(sample(.landscapeRight, &fallback, presented: true) == .none, "an unwrapped modal blocks flipping")
let submitted = presentation([alert], &fallback)
precondition(submitted.count == 1, "the fallback delivers its effect to the scene adapter")
_ = request(submitted[0], targeting: .portrait)
precondition(!fallback.armed)
precondition(presentation([], &fallback) == [.none])

let pipNotice = UUID()
var localDialog = enteredLandscape()
precondition(presentation([pipNotice], dialog: .pictureInPicture, &localDialog) == [.none])
precondition(!localDialog.shouldSample(mode: .experiment, registration: registration, presented: true))
precondition(presentation([pipNotice], &localDialog) == [.none], "binding clears before the same instance dismisses")
precondition(presentation([], &localDialog) == [.none] && showsBackButton(localDialog))
precondition(localDialog.shouldSample(mode: .experiment, registration: registration, presented: false))
precondition(presentation([pipNotice], dialog: .pictureInPicture, &localDialog) == [.none])
_ = request(presentation([pipNotice, alert], dialog: .pictureInPicture, &localDialog)[0], targeting: .portrait)

var replacedDialog = enteredLandscape()
precondition(presentation([pipNotice], dialog: .pictureInPicture, &replacedDialog) == [.none])
_ = request(presentation([alert], dialog: .pictureInPicture, &replacedDialog)[0], targeting: .portrait)

var chat = DYLiveDanmakuBaseline()
precondition(chat.receive([String](), id: { $0 }).isEmpty)
precondition(chat.receive(["im:949", "dom:32"], id: { $0 }).isEmpty, "first poll is only a baseline")
precondition(chat.receive(["dom:32", "im:21", "dom:3"], id: { $0 }) == ["im:21", "dom:3"])
precondition(chat.receive(["im:21", "dom:3"], id: { $0 }).isEmpty)
precondition(chat.receive(["dom:4", "im:8"], id: { $0 }) == ["dom:4", "im:8"])
chat.reset(to: "last")
precondition(chat.receive(["earlier", "last", "next"], id: { $0 }) == ["next"])
precondition(chat.receive([String](), id: { $0 }).isEmpty)
precondition(chat.receive(["fresh-room-history"], id: { $0 }).isEmpty, "an empty feed clears the baseline")
chat.reset(to: nil)
precondition(chat.receive(["resume"], id: { $0 }).isEmpty, "resume skips history")

precondition(DYLivePlaybackGate.mask(isCurrent: true, ready: false, failed: false, usesAVPlayerSurface: true) == .showVideo)
precondition(DYLivePlaybackGate.mask(isCurrent: true, ready: false, failed: true, usesAVPlayerSurface: true) == .showVideo)
precondition(DYLivePlaybackGate.mask(isCurrent: false, ready: false, failed: false, usesAVPlayerSurface: true) == .coverPrevious)
print("PASS live coordinator events, registration, geometry, covers, retry and re-arm")
'''


def read(name):
    return release_source((SOURCES / f"{name}.swift").read_text())


def landscape_adapter_fixture(controller):
    # Compile the production adapter methods with a scene that never emits a geometry callback.
    def extract(marker):
        start = controller.index(marker)
        signature = controller[start:controller.index("{", start)]
        return f"{signature} {{{swift_block(controller, marker)}}}\n"

    return """
enum DYDuoMetrics {
    static let isDuoHardware = true
}
func ddWrite(_ message: String) { debugTraceLines.append(message) }
enum DYLandscapeTrace {
    static func rotation(_ reason: String, in session: DYLandscapeSession) {}
    static func traceAfterRotation(in session: DYLandscapeSession) {}
    static func shortRotationRequest(_ request: Coordinator.Request, in session: DYLandscapeSession) {}
    static func shortRotationEffective(_ orientation: UIInterfaceOrientation, in session: DYLandscapeSession) {}
}
enum UIInterfaceOrientation: Int {
    case unknown, portrait, landscapeLeft, landscapeRight
}
enum TestActivation { case active, foregroundActive }
final class UIApplication {
    static let shared = UIApplication()
    let applicationState = TestActivation.active
}
struct TestMask { let rawValue: Int }
enum TestGeometryPreferences { case iOS(interfaceOrientations: TestMask) }
final class TestScene {
    struct Geometry { var interfaceOrientation = UIInterfaceOrientation.portrait }
    let activationState = TestActivation.foregroundActive
    let keyWindow: Int? = nil
    var effectiveGeometry = Geometry()
    var submissions = 0

    func requestGeometryUpdate(_ preferences: TestGeometryPreferences, errorHandler: (Error) -> Void) {
        submissions += 1
    }
}
final class DYLandscapeSession {
    let number = 1
    var hingeClosed: Bool?
    var requiresPortraitOnClose = false
    var scene: TestScene?
    var registration = DYLandscapeRegistration()
    var coordinator = Coordinator()
    var needsGeometryRequest = false
    var effective = UIInterfaceOrientation.unknown
    var freezeToken = 0
    var lastTracedRequestGeneration = -1
    var requestGeneration: Int { rotation.requestGeneration }
    var rotation: DYLandscapeRotation { coordinator.rotation }
    var orientation: DYLandscapeSide? { rotation.orientation }
    var shortPagingOwner: DYLandscapeRegistration.Owner? { coordinator.shortPagingOwner }
    func syncWindowSafeFrame() {}
    var freezeWide: Bool { rotation.freezeWide }
    var eligibility: DYLandscapeEligibility {
        .forDisplay(isDuo: DYDuoMetrics.isDuoHardware, hingeClosed: hingeClosed)
    }
    var armed: Bool {
        get { coordinator.armed }
        set { coordinator.armed = newValue }
    }
    func updateCoordinator<Result>(_ update: (inout Coordinator) -> Result) -> Result {
        update(&coordinator)
    }
}
final class LandscapeAdapterFixture {
    let mode = DYLandscapeMode.portraitLock

    func submit(_ request: Coordinator.Request, in session: DYLandscapeSession) {
        issue(request, in: session, reason: "test")
    }
    func exitForUnfold(_ session: DYLandscapeSession) {
        session.requiresPortraitOnClose = true
        session.coordinator.reset()
    }
    static func uiMask(isPad: Bool, mode: DYLandscapeMode, eligibility: DYLandscapeEligibility,
                       orientation: DYLandscapeSide?) -> TestMask { TestMask(rawValue: 1) }
    func maskMode(in session: DYLandscapeSession?) -> DYLandscapeMode { mode }
    func canRotate(_ session: DYLandscapeSession) -> Bool { true }
    func resetRotation(_ session: DYLandscapeSession) { preconditionFailure("expected a rotatable scene") }
    func requestFailed(_ session: DYLandscapeSession, request: Coordinator.Request, reason: String) {}
    func shouldEnforcePortrait(in session: DYLandscapeSession) -> Bool { true }
    func apply(_ effect: Coordinator.Effect, in session: DYLandscapeSession, reason: String) {}
    func cancelGeometryCheck(_ session: DYLandscapeSession) {}
    func invalidateOrientations(in scene: TestScene) {}
    func refreshForeground() {}
    func refreshShortEntryAvailability(in session: DYLandscapeSession) {}
    func reconcileShortChrome(in session: DYLandscapeSession) {}
    func stopMotionAfterShortExit(in session: DYLandscapeSession) {}
""" + "".join(map(extract, ("func hingeChanged(", "private func issue(", "private func geometryDidChange("))) + "}\n" + "".join(
        map(extract, ("private extension UIInterfaceOrientation", "private extension DYLandscapeRotation.Target"))
    )


def verify_landscape_ui(feed, page, overlay):
    controls = swift_block(overlay, "if controlsVisible {")
    # Header and composer share the same safe-area leading edge.
    assert ".padding(.leading, safeInsets.leading + 12)" in controls
    assert "header" in swift_block(controls, "if showHeader {")
    bottom = swift_block(controls, "HStack(alignment: .bottom, spacing: 12)")
    input_width = re.search(
        r"input\(noteInteraction\)\.frame\(maxWidth: editing \? (\d+) : (\d+), alignment: \.leading\)", bottom
    )
    assert input_width and 260 < int(input_width[1]) <= 420 and int(input_width[2]) <= 260
    assert bottom.index("input(noteInteraction)") < bottom.index("Spacer(") < bottom.index('Image(systemName: "ellipsis")')
    assert ".frame(width: 36, height: 36)" in bottom and ".frame(width: 44, height: 44)" in bottom
    assert '.accessibilityIdentifier("live.landscape.more")' in bottom
    assert ".padding(.bottom, keyboardOverlap > 1 ? keyboardOverlap + 4 : safeInsets.bottom + 8)" in controls

    assert "input: AnyView(commentInput())" in feed
    assert "landscapeInput: { onInteraction in AnyView(commentInput(compact: true, onInteraction: onInteraction)) }" in feed
    composer_source = feed[feed.index("private func commentInput(compact: Bool = false"):]
    composer = swift_block(composer_source, "-> some View {")
    assert "controls.frame(height: 44).ddMediaGlassCapsule()" in composer
    capsule = re.search(r"Color\.clear\.frame\(height: (\d+)\)\.ddMediaGlassCapsule\(\)", composer)
    assert capsule and 34 <= int(capsule[1]) <= 36
    hit_target = re.search(r"\.frame\(height: (\d+)\)\s+\.background", composer)
    assert hit_target and int(hit_target[1]) >= 44 and ".contentShape(Rectangle())" in composer

    header = swift_block(overlay, "private var header:")
    assert "HStack(alignment: .center" in header
    assert header.index('Label("返回"') < header.index("Text(owner)") < header.index("DYLivePiPStatusBadge(status: pipStatus)")
    assert "landscapePiPStatus: owner != nil && active && model.entered ? model.manualPiPIndicator : nil" in feed
    assert "pipStatus: landscapePiPStatus" in swift_block(page, "if fullscreen, let exitLandscape")
    video_badge = "DYLivePiPStatusBadge(status: model.manualPiPIndicator)"
    assert feed.count(video_badge) == 1 and video_badge in swift_block(feed, "if !landscapeFullscreen {")

    drawer_layer = swift_block(overlay, ".overlay(alignment: .trailing)")
    assert "settingsDrawer" in swift_block(drawer_layer, "if menuOpen && !editing")
    playback_controls = swift_block(overlay, "if !editing, !model.usesAVPlayerSurface, model.playbackOverlay != .none")
    assert ".allowsHitTesting(!menuOpen)" in controls, "drawer must block the header and composer"
    assert ".allowsHitTesting(!menuOpen)" in playback_controls, "drawer must block playback controls"
    assert ".keyboardShortcut(menuOpen ? .cancelAction : nil)" in overlay
    assert ".transition(reduceMotion ? .opacity : .move(edge: .trailing))" in drawer_layer
    assert ".animation(" in drawer_layer and "value: menuOpen && !editing" in drawer_layer
    drawer = swift_block(overlay, "private var settingsDrawer:")
    assert ".frame(width: 236 + safeInsets.trailing)" in drawer and ".frame(maxHeight: .infinity" in drawer
    assert ".padding(.trailing, safeInsets.trailing)" in drawer
    assert ".padding(.top, safeInsets.top + 12)" in drawer and ".padding(.bottom, safeInsets.bottom + 12)" in drawer
    assert 'Text("播放设置")' in drawer and '.accessibilityIdentifier("live.landscape.drawer")' in drawer
    assert '.accessibilityAction(.escape) { closeSettings() }' in drawer
    assert ".onTapGesture {}" in drawer, "taps inside the drawer background must not reach the video"
    assert "closeSettings()" in swift_block(overlay, "private func toggleControls()")
    assert "if editing { menuOpen = false }" in swift_block(overlay, ".onChange(of: editing)")

    tiles = swift_block(drawer, "HStack(alignment: .top, spacing:")
    assert 'Toggle("静音", isOn: renewing($model.muted))' in tiles
    assert 'Toggle("弹幕", isOn: renewing($danmakuOn))' in tiles
    assert "model.requestLivePiP()" in tiles and ".disabled(pipStarting || pipActive)" in tiles
    assert 'pipStarting ? "启动中…" : "画中画"' in tiles
    for tile in ("mute", "danmaku", "pip"):
        assert f'.accessibilityIdentifier("live.landscape.tile.{tile}")' in tiles
    tile_view = swift_block(overlay, "private struct DYLiveLandscapeTile<")
    assert ".frame(width: 62, height: 62)" in tile_view and "cornerRadius: 14" in tile_view
    tile_toggle = swift_block(overlay, "private struct DYLiveLandscapeTileToggleStyle")
    assert ".accessibilityRepresentation" in tile_toggle and "Toggle(isOn: configuration.$isOn)" in tile_toggle

    grid = swift_block(drawer, "LazyVGrid(")
    assert 'Text("清晰度")' in drawer and "count: 3)" in drawer
    assert r'ForEach(model.qualityDialogOptions, id: \.self)' in grid
    assert "selected: quality == model.quality" in grid
    assert "qualityChip(model.automaticQualityTitle, quality: nil, selected: model.quality == nil)" in grid
    assert ".disabled(!model.canChooseLandscapeQuality)" in drawer
    chip = swift_block(overlay, "private func qualityChip(")
    assert "Color.accentColor" in chip
    chip_action = swift_block(chip, "Button {")
    assert len(re.findall(r"\bselectQuality\s*\(", chip)) == 1, "each chip must switch quality at most once"
    selected_guard = "guard quality != model.quality else { return }"
    assert chip_action.index("closeSettings()") < chip_action.index(selected_guard) < chip_action.index("selectQuality(quality)")
    assert "selectQuality: selectLandscapeQuality" in swift_block(page, "if fullscreen, let exitLandscape")
    pages = swift_block(feed, "private func pages(")
    assert "model.canChangeFailedQuality" in swift_block(pages, "changeQuality: {")
    assert "selectLandscapeQuality: { applyQuality($0, in: room.id, landscape: true) }" in pages
    portrait_quality_dialog = swift_block(feed, "titleVisibility: .visible) { request in")
    assert "applyQuality(quality, in: request.roomID)" in portrait_quality_dialog
    quality_switch = swift_block(feed, "private func applyQuality(")
    assert "landscapeFullscreen && model.canChooseLandscapeQuality" in quality_switch
    room_guard = "guard active, model.currentID == roomID else { return }"
    assert room_guard in quality_switch, "the shared quality switch must check the active room"
    assert quality_switch.index(room_guard) < quality_switch.index("model.setQuality(quality)")
    assert "model.setQuality(quality)" in quality_switch and "model.setQuality" not in overlay
    assert "qualityDialog =" not in overlay and "moreOptions" not in overlay
    assert "qualityDialog?.landscape" not in feed and "landscapeDialogOpen" not in page


def verify_sources():
    controller = read("DYLandscapeFullscreen")
    debug_controller = (SOURCES / "DYLandscapeFullscreen.swift").read_text()
    assert "traceGravityDecision" not in controller
    debug_trace = swift_block(debug_controller, "private func traceGravityDecision")
    for field in ("attitude", "armed", "actedOnAttitude", "phase", "target", "freezeWide",
                  "effective", "canEnter", "presented", "covered", "effect"):
        assert f"{field}=" in debug_trace
    assert "let state = session.coordinator" in debug_trace
    assert "systemUptime" in debug_trace and "session.gravityTraceByStage[stage]" in debug_trace
    assert "if effect == .none" in debug_trace
    assert "decision != previous.decision, now - previous.time >= 1" in debug_trace
    assert "traceBlockedGravity" not in controller
    blocked = swift_block(debug_controller, "private func traceBlockedGravity")
    assert "$0.gravity" in blocked and "classifier.instantaneousAttitude" in blocked
    sampling_start = swift_block(debug_controller, "private func startMotion")
    for stage in ("presented", "ineligible"):
        assert f'traceBlockedGravity(sample, in: session, stage: "{stage}")' in sampling_start
    presented = swift_block(sampling_start, "if self.presentedController(in: session) != nil")
    assert presented.index("self.refreshForeground()") < presented.index("self.traceBlockedGravity(sample"), (
        "a presented cover must be reconciled before logging its state"
    )
    refresh = swift_block(debug_controller, "private func refreshForeground")
    assert 'traceBlockedGravity(nil, in: session, stage: presented ? "presented" : "ineligible")' in refresh
    gravity_decision = swift_block(debug_controller, "private func handleGravity")
    assert gravity_decision.index("$0.sample(") < gravity_decision.index("traceGravityDecision(attitude, in: session, effect: effect)")
    assert "roomID" not in debug_trace and "URL" not in debug_trace
    settings = read("DYSettingsScreen")
    assert 'enabledKey = "douyin_outer_landscape_v1"' in controller
    assert "object(forKey: enabledKey) as? Bool ?? true" in controller
    assert "guard enabled else { return .off }" in swift_block(controller, "private var mode")
    setting = swift_block(controller, "func setEnabled(")
    assert 'stopMotion(reason: "setting-off")' in setting and "motion = nil" in setting
    assert "modeChanged()" in setting and "UserDefaults.standard.set(enabled" in setting
    changed = swift_block(controller, "private func modeChanged")
    assert "cancelRequest(session)" in changed and "$0.modeChanged(mode, actual: actual" in changed
    assert "invalidateOrientations(in: scene)" in changed
    assert controller.count("CMMotionManager()") == 1
    assert "CMMotionManager()" in swift_block(controller, "private func startMotion")
    assert "guard shouldSample(session) else" in swift_block(controller, "private func refreshForeground")
    assert "self.shouldSample(session)" in swift_block(controller, "private func startMotion")
    sampling = swift_block(controller, "private func shouldSample")
    assert "session.coordinator.shouldSample(" in sampling and "presentedController(in: session) != nil" in sampling
    fallback = swift_block(controller, "private func presentedController")
    assert "session.window?.rootViewController?.presentedViewController" in fallback and "keyWindow" not in fallback
    assert "controller = presented.presentedViewController" in swift_block(controller, "private func presentationChain")
    bind = swift_block(controller, "func bind(")
    assert "let scene = window.windowScene" in bind and "session.window = window" in bind
    apply_fallback = swift_block(controller, "private func reconcilePresentedCover")
    assert "DYLandscapeCoordinator.reconcilePresentedCover(" in apply_fallback
    assert 'self.apply(effect, in: session, reason: "presented-cover")' in apply_fallback
    cover_signal = swift_block(controller, "func setCover(")
    assert "$0.setCover(token, presented: presented)" in cover_signal and "apply(effect, in: session" in cover_signal
    assert "self.setCover(self.playbackCoverToken" in swift_block(controller, "addObserver(forName: DDPlayback.coverChanged")
    assert "coordinator.displaysFullscreen(owner)" in swift_block(controller, "func displaysFullscreen")
    assert "accepts(request: request.generation)" in swift_block(controller, "private func requestFailed")
    assert "$0.observe(effective.landscapeTarget" in swift_block(controller, "private func geometryDidChange")
    assert "$0.requestFailed(request, actual: actual" in swift_block(controller, "private func requestFailed")
    effect = swift_block(controller, "private func apply(")
    assert "invalidateOrientations(in: scene)" in effect.split("case .refreshMask", 1)[1]
    policy = read("DYLandscapePolicy")
    for marker in ("mutating func observe(_ actual:", "mutating func requestFailed(_ request:"):
        assert "return reconcile(" in swift_block(policy, marker)
    cover = swift_block(controller, "private struct DYLandscapeCoverPresentation")
    assert "fullScreenCover(item: $item" in cover and "sheet(item: $item" in cover
    assert ".onChange(of: item != nil || displayed, initial: true)" in cover
    assert "lease.update(item != nil, in: session)" in swift_block(cover, "let dismissed =")
    assert "canPresentExternalCover" not in controller
    playback_settings = settings[settings.index('Toggle("环境光"'):settings.index('Text("播放")')]
    assert 'Toggle("外屏横屏全屏"' in playback_settings and "setEnabled($0)" in playback_settings
    for action in ("register", "update", "clear"):
        block = swift_block(controller, f"func {action}(")
        assert f"registration.{action}(" in block
        assert "reconcileContext(session)" in block
    assert "$0.contextChanged(registration)" in swift_block(controller, "private func reconcileContext")
    manual = swift_block(controller, "func pressBack")
    assert "$0.pressBack(owner)" in manual and 'reason: "back"' in manual
    gravity = swift_block(controller, "private func handleGravity")
    assert "presentedController(in: session) != nil" in gravity and "presented: presented" in gravity

    playback = read("ShortVideoPlayer")
    for marker in ("func beginSettingsCover", "func endSettingsCover", "private func pauseAll", "func releaseCover"):
        assert "notifyCoverChange(" in swift_block(playback, marker)
    room = read("DouyinLiveRoom")
    debug_room = (SOURCES / "DouyinLiveRoom.swift").read_text()
    debug_badge = swift_block(debug_room, "if !landscapeFullscreen {")
    assert 'DYLiveTrace.mark("ready-indicator"' not in debug_badge
    trace = swift_block(debug_room, ".onChange(of: model.manualPiPIndicator, initial: true)")
    assert 'DYLiveTrace.mark("ready-indicator"' in swift_block(trace, "if landscapeFullscreen")
    assert 'placement=overlay' in trace and 'fits=' in trace
    assert 'DYLiveTrace.mark("ready-indicator"' not in room
    context = swift_block(room, "func landscapeContext(")
    assert "loadedRoom == currentID && roomRef?.id == currentID" in context
    assert "ready: ready && playbackError == nil" in context
    assert "pipOwnsPlayback: usesAVPlayerSurface" in context
    assert "vlc.loadID" in context and "measuredLoad: landscapeSizeLoad" in context
    model_size = swift_block(room, "c.onVideoSize =")
    assert "c === self.vlc" in model_size and "id: c.loadID" in model_size
    assert "room == self.currentID, room == self.roomRef?.id" in model_size
    warm = swift_block(room, "private func adoptWarm(")
    assert "playbackVideoSize = w.controller.videoSize" in warm
    assert "landscapeSizeLoad = .init(generation: streamGeneration, id: w.controller.loadID)" in warm

    feed = swift_block(room, "struct DYLiveFeed: View")
    assert "covered: landscapeSession?.hasExternalCover == true" in feed
    assert "displaysFullscreen(.init(token: landscapeOwner.token, id: roomID, kind: .live))" in feed
    assert "liveDialog: liveLandscapeDialog" in feed
    dialog = swift_block(feed, "private var liveLandscapeDialog")
    assert "model.manualPiPNotice != nil && landscapeFullscreen ? .pictureInPicture : nil" in dialog
    assert ".onChange(of: landscapeContext) { syncLandscapeContext() }" in feed
    sync_context = swift_block(feed, "private func syncLandscapeContext")
    assert "guard landscapeHostVisible, landscapeSelected else" in sync_context
    for action in ("register", "update", "clear"):
        assert f"controller.{action}(" in sync_context
    assert feed.count("DYLiveVideoHost(") == feed.count("DYLivePiPVideoSurface(") == 1
    assert "VLCPlayerSurface(" not in feed
    assert "if model.mountsPiPLayer" in feed and "if !model.usesAVPlayerSurface" in feed
    assert "fillWidth = model.fillScreen && !landscapeFullscreen" in feed and "Color.ddBackground : Color.black" in feed
    assert "keyboardLocksPaging: Bool { landscapeFullscreen ||" in feed
    assert ".onPreferenceChange(DYLandscapeSystemBarsKey.self) { landscapeBars = $0 }" in feed
    bars = swift_block(feed, "private var landscapeControlsVisible")
    assert "landscapeSession?.fullscreenOwner, owner == landscapeOwner" in bars
    assert "return landscapeBars[owner]" in bars
    assert "active && model.entered && (!landscapeFullscreen || landscapeControlsVisible != true)" in feed
    assert "DDStatusBarPolicy.shared.liveRoom = hide" in feed
    paging = swift_block(feed, "private func pages(")
    assert ".scrollDisabled(landscapeFullscreen)" in paging
    for drag in (".onChanged { value in", ".onEnded { value in"):
        assert swift_block(paging, drag).strip().startswith("value in\n                guard !landscapeFullscreen")
    assert "if keyboardLocksPaging" in swift_block(paging, ".onChange(of: scrollID)")
    on_enter = swift_block(feed, ".onChange(of: landscapeFullscreen)")
    for action in ("scrollEndTask?.cancel()", "userScrolling = false", "gestureStartID = nil", "pinCurrentPage()"):
        assert action in on_enter
    keyboard = swift_block(feed, "private func applyKeyboard")
    assert "applyLandscapeKeyboard(frame, notification: note)" in swift_block(keyboard, "if landscapeFullscreen")
    assert "keyboardMinY: frame.minY" in keyboard and "keyboardMaxY: frame.maxY" in keyboard
    viewport = swift_block(feed, "private func syncViewport")
    assert "refresh" not in viewport and "keyboardOverlap" not in viewport
    assert "refreshLandscapeKeyboardOverlap()" in swift_block(feed, "private func syncWindowViewport")
    landscape_keyboard = swift_block(feed, "private func refreshLandscapeKeyboardOverlap")
    assert "guard landscapeFullscreen" in landscape_keyboard
    assert "reader.convert(frame, from: screen.coordinateSpace)" in landscape_keyboard
    assert "keyboardMinY: localFrame.minY, keyboardMaxY: localFrame.maxY" in landscape_keyboard
    assert ".ignoresSafeArea(.keyboard)" in feed

    page = swift_block(room, "private struct DYLiveRoomPage")
    overlay = read("DYLiveLandscapeOverlay")
    assert "let fullscreen = isCurrent && exitLandscape != nil" in page
    assert "if fullscreen, let exitLandscape" in page and "DYLiveLandscapeOverlay(model: model" in page
    verify_landscape_ui(feed, page, overlay)
    assert "fullscreen ? landscapePlaybackError(error) : error" in page
    assert ".replacingOccurrences(of: \"或上滑换台\", with: \"\")" in page
    assert "继续播放" in page and "model.resumePausedPiP" in page
    assert "if !editing, !model.usesAVPlayerSurface, model.playbackOverlay != .none" in overlay
    for forbidden in ("vlc.", "VLCPlayerSurface", ".onTapGesture(count:", "model.pause(", "model.leaveRoom"):
        assert forbidden not in overlay
    assert '.preference(key: DYLandscapeSystemBarsKey.self, value: [landscapeOwner: controlsVisible])' in overlay
    assert "editing || menuOpen || model.manualPiPNotice != nil" in overlay
    assert "Task.sleep(for: .seconds(3))" in swift_block(overlay, ".task(id: autoHideRevision)")
    assert "controlRevision &+= 1" in swift_block(overlay, "func noteInteraction")
    for action in ("model.resumePausedPiP()", "model.reconnect()", "changeQuality()", "openLandscapeQuality()"):
        assert f"onInteraction()\n" in page[page.rindex("Button(", 0, page.index(action)):page.index(action)]
    assert "playbackState(noteInteraction) { menuOpen = true }" in overlay
    assert "openLandscapeQuality: openQuality" in swift_block(page, "if fullscreen, let exitLandscape")
    assert "input(noteInteraction)" in overlay
    assert "onInteraction()" in swift_block(feed, "private func sendComment")
    composer = feed.split("private func commentInput(", 1)[1].split("private func sendComment(", 1)[0]
    assert 'accessibilityIdentifier("live.chat.emoji")' in composer
    assert ".onSubmit { sendComment(onInteraction: onInteraction) }" in composer
    assert "inputFocused: inputFocused || emojiOpen" in feed
    assert "usesAVPlayerSurface: model.usesAVPlayerSurface) == .coverPrevious" in page
    assert '"douyin_danmaku_v1"' in overlay and "if danmakuOn" in overlay
    assert "messages: [DYLiveIMEvent]" in overlay and "$0.kind == .chat" in overlay
    assert "clock: .live" in overlay and "let offset = DYDanmakuClock.liveTime()" in overlay
    assert "baseline.receive(current.messages, id:" in overlay and "baseline.reset(to: current.messages.last?.id)" in overlay
    assert "if liveChat { pruneLiveHistory(at: t) }" in read("DYDanmakuEngine")

    hosts = read("DouyinFeedView")
    assert hosts.count(".onPreferenceChange(DYLandscapeSystemBarsKey.self)") == 2
    assert "landscapeSelected: interactive && mainTab == .home" in hosts
    assert ".dyLandscapeFullScreenCover(isPresented: $showMessages" in hosts
    login_sheet = ".sheet(isPresented: $showAppLogin, onDismiss: { reloadAfterLogin() }) { DYAppLoginScreen() }"
    assert hosts.count(login_sheet + "\n        .dyLandscapeCoverSignal(showAppLogin)") == 2
    assert hosts.count(".dyLandscapeSheet(isPresented: $showSettings") == 2
    assert hosts.count(".dyLandscapeFullScreenCover(item: $web") == 2
    assert hosts.count(".modifier(DDReleaseNotesModifier())") == 2
    assert "DYFeedReleaseNotesPresentation" not in read("DYRecommendFeedHost")
    assert "gatedSearchSession" not in hosts
    classic = swift_block(hosts, "struct DYClassicFeedScreen:")
    assert "openMessages: { showMessages = true }" in classic
    assert "mainTab = newValue ? .messages : .home" in classic
    assert "landscapeSelected: interactive && mainTab == .home" in classic
    bars = swift_block(read("DouyinDuoLayout"), "func dyFeedSystemBars")
    assert "for: .statusBar" in bars and "statusBarHidden(" in bars and ".persistentSystemOverlays(" in bars
    print("PASS live fullscreen source wiring")


def main():
    with tempfile.TemporaryDirectory(prefix="doudou-live-landscape-") as temp:
        main_swift = Path(temp, "main.swift")
        executable = Path(temp, "live-policy")
        controller = (SOURCES / "DYLandscapeFullscreen.swift").read_text()
        main_swift.write_text(HARNESS + landscape_adapter_fixture(controller))
        room = read("DouyinLiveRoom")
        mask_type = swift_block(room, "enum DYLiveSurfaceMask")
        method_start = room.index("static func mask(isCurrent:")
        signature = room[method_start:room.index("{", method_start)]
        mask_method = swift_block(room, signature)
        mask_swift = Path(temp, "SurfaceMask.swift")
        mask_swift.write_text(f"enum DYLiveSurfaceMask: Equatable {{{mask_type}}}\n"
                              f"enum DYLivePlaybackGate {{ {signature} {{{mask_method}}} }}")
        subprocess.run(["swiftc", "-D", "DEBUG", str(SOURCES / "DYLandscapePolicy.swift"), str(mask_swift), str(main_swift),
                        "-o", str(executable)], cwd=ROOT, check=True)
        subprocess.run([str(executable)], cwd=ROOT, check=True)
    verify_sources()


if __name__ == "__main__":
    main()
