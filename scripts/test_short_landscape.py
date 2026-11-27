#!/usr/bin/env python3
"""Exercise short-video rotation, pager ownership and share, and check app wiring."""
from pathlib import Path
import subprocess
import tempfile

from test_outer_landscape import SOURCES, release_source, swift_block


HARNESS = r'''
import Foundation
import CoreGraphics
import Observation

typealias Coordinator = DYLandscapeCoordinator
typealias Snapshot = DYLandscapeRegistration.Snapshot
typealias Owner = DYLandscapeRegistration.Owner
typealias Target = DYLandscapeRotation.Target

let token = UUID()
let scene = UUID()
let owner = Owner(token: token, id: "video", kind: .shortVideo)
let wrongID = Owner(token: token, id: "other", kind: .shortVideo)
let wrongKind = Owner(token: token, id: "video", kind: .live)
let wrongHost = Owner(token: UUID(), id: "video", kind: .shortVideo)
let wide = DYLandscapeSize(width: 120, height: 100)

func context(id: String? = "video", active: Bool = true, covered: Bool = false,
             interactive: Bool = true, images: Bool = false, live: Bool = false,
             size: DYLandscapeSize = wide) -> Snapshot {
    .shortVideo(.init(itemID: id, active: active, covered: covered, interactive: interactive,
                     hasImages: images, isLive: live, videoSize: size))
}

var registration = DYLandscapeRegistration()
precondition(registration.register(context(), token: token))
for invalid in [wrongID, wrongKind, wrongHost] {
    precondition(!registration.update(context(), replacing: invalid))
    precondition(!registration.clear(invalid))
    precondition(!registration.canEnterShort(invalid))
}

func observe(_ state: inout Coordinator, _ pose: Target?, foreground: Bool = true) -> Coordinator.Effect {
    state.observe(pose, at: 1, process: foreground, enforcePortrait: true, registration: registration)
}

func press(_ state: inout Coordinator, owner target: Owner = owner, mode: DYLandscapeMode = .experiment,
           display: DYLandscapeEligibility = .outerConfirmed, active: Bool = true,
           presented: Bool = false) -> Coordinator.Effect {
    state.enterShort(target, mode: mode, eligibility: display, registration: registration,
                     foreground: active, presented: presented)
}

func sample(_ state: inout Coordinator, _ pose: DYDeviceAttitude) -> Coordinator.Effect {
    state.sample(pose, mode: .experiment, eligibility: .outerConfirmed, registration: registration, presented: false)
}

func fail(_ state: inout Coordinator, _ request: Coordinator.Request, actual: Target?) -> Coordinator.Effect {
    state.requestFailed(request, actual: actual, at: 2, enforcePortrait: true, registration: registration)
}

func request(_ effect: Coordinator.Effect, _ target: Target) -> Coordinator.Request {
    guard case .request(let request) = effect, request.target == target else {
        preconditionFailure("expected \(target), got \(effect)")
    }
    return request
}

func portrait() -> Coordinator {
    var state = Coordinator()
    precondition(observe(&state, .portrait) == .none)
    return state
}

func landscape() -> Coordinator {
    var state = portrait()
    _ = request(press(&state), .landscape(.right))
    precondition(observe(&state, .landscape(.right)) == .none)
    return state
}

var button = portrait()
precondition(press(&button, owner: wrongID) == .none)
precondition(press(&button, owner: wrongKind) == .none)
precondition(press(&button, owner: wrongHost) == .none)
precondition(press(&button, mode: .off) == .none)
precondition(press(&button, mode: .portraitLock) == .none)
precondition(press(&button, display: .innerOrUnknownDuo) == .none)
precondition(press(&button, active: false) == .none)
precondition(press(&button, presented: true) == .none)
precondition(sample(&button, .landscapeLeft) == .none && button.owner == nil)
precondition(!button.shouldSample(mode: .experiment, registration: registration, presented: false))
let initial = request(press(&button, display: .notDuo), .landscape(.right))
precondition(button.shortPagingOwner == owner && !button.displaysFullscreen(owner))
precondition(press(&button) == .none)
precondition(sample(&button, .portrait) == .none)
precondition(observe(&button, .portrait) == .none)
precondition(button.shortPagingOwner == owner)
precondition(observe(&button, .landscape(.right)) == .none)
for attitude in [DYDeviceAttitude.portrait, .flat, .unknown, .portrait] {
    precondition(sample(&button, attitude) == .none, "effective geometry never counts as physical landscape")
}
precondition(button.displaysFullscreen(owner) && button.shortPagingOwner == owner)
precondition(fail(&button, initial, actual: .portrait) == .none)
for invalid in [wrongID, wrongKind, wrongHost] {
    precondition(button.pressBack(invalid) == .none)
    precondition(button.beginShortShare(invalid, scene: scene) == .none)
}
let flip = request(sample(&button, .landscapeRight), .landscape(.left))
precondition(observe(&button, .landscape(.left)) == .none)
precondition(fail(&button, flip, actual: .portrait) == .none)
precondition(observe(&button, .landscape(.left), foreground: false) == .none)
precondition(button.shortPagingOwner == owner, "background alone keeps ownership")
_ = request(sample(&button, .portrait), .portrait)
precondition(button.shortPagingOwner == owner)
precondition(observe(&button, .portrait) == .portraitSettled)
precondition(button.shortPagingOwner == nil)

var denied = portrait()
let deniedRequest = request(press(&denied), .landscape(.right))
precondition(fail(&denied, deniedRequest, actual: .portrait) == .portraitSettled)
precondition(denied.shortPagingOwner == nil)
let newRequest = request(press(&denied), .landscape(.right))
precondition(newRequest != deniedRequest)
precondition(fail(&denied, deniedRequest, actual: .portrait) == .none)
precondition(fail(&denied, newRequest, actual: nil) == .refreshMask(retryAt: nil))
precondition(denied.shortPagingOwner == nil)

var changed = landscape()
var newItem = registration
precondition(newItem.update(context(id: "other"), replacing: owner))
precondition(!newItem.clear(owner))
_ = request(changed.contextChanged(newItem), .portrait)
precondition(changed.shortPagingOwner == owner)
precondition(observe(&changed, .portrait) == .portraitSettled)

var deactivated = landscape()
var noHost = registration
precondition(noHost.clear(owner))
_ = request(deactivated.contextChanged(noHost), .portrait)
deactivated.reset()
precondition(deactivated.shortPagingOwner == nil && !deactivated.armed)

var covered = landscape()
_ = request(covered.setCover(UUID(), presented: true), .portrait)
precondition(covered.armed && covered.shortPagingOwner == owner)
precondition(observe(&covered, .portrait) == .portraitSettled)

for excluded in [context(active: false), context(covered: true), context(interactive: false),
                 context(images: true), context(live: true), context(size: .zero),
                 context(size: DYLandscapeSize(width: 119, height: 100)), context(id: nil)] {
    var eligibility = registration
    precondition(eligibility.update(excluded, replacing: owner))
    precondition(!eligibility.canEnterShort(excluded.owner(token: token)))
}

func status(_ state: Coordinator, _ intent: DYShortLandscapeShareIntent,
            scene currentScene: UUID = scene, owner currentOwner: Owner? = owner,
            portrait: Bool, idle: Bool = true) -> DYShortLandscapeShareIntent.Status {
    intent.status(scene: currentScene, currentOwner: currentOwner, exit: state.shortShareExit,
                  actualPortrait: portrait, presenterIdle: idle)
}

var sharing = landscape()
let firstShare = request(sharing.beginShortShare(owner, scene: scene), .portrait)
let staleIntent = sharing.shortShareExit!.intent
let shareRequest = request(sharing.beginShortShare(owner, scene: scene), .portrait)
let intent = sharing.shortShareExit!.intent
precondition(firstShare != shareRequest && intent.exitGeneration == shareRequest.generation)
precondition(status(sharing, staleIntent, portrait: false) == .invalid)
precondition(status(sharing, intent, portrait: false) == .waiting)
precondition(status(sharing, intent, portrait: true) == .waiting, "must receive the actual exit event")
precondition(status(sharing, intent, scene: UUID(), portrait: true) == .invalid)
precondition(status(sharing, intent, owner: wrongID, portrait: true) == .invalid)
precondition(status(sharing, intent, owner: wrongHost, portrait: true) == .invalid)
precondition(fail(&sharing, firstShare, actual: .portrait) == .none)
precondition(observe(&sharing, .portrait) == .portraitSettled)
precondition(status(sharing, intent, portrait: false) == .waiting)
precondition(status(sharing, intent, portrait: true, idle: false) == .waiting)
precondition(status(sharing, intent, portrait: true) == .ready)
var consumed = sharing
consumed.clearShortShare(intent)
precondition(status(consumed, intent, portrait: true) == .invalid)
_ = request(press(&sharing), .landscape(.right))
precondition(status(sharing, intent, portrait: true) == .invalid)

var failedShare = landscape()
let returning = request(failedShare.beginShortShare(owner, scene: scene), .portrait)
let cancelledIntent = failedShare.shortShareExit!.intent
precondition(fail(&failedShare, returning, actual: .landscape(.right)) == .refreshMask(retryAt: 2.5))
precondition(status(failedShare, cancelledIntent, portrait: false) == .invalid)
precondition(observe(&failedShare, .portrait) == .portraitSettled)
precondition(status(failedShare, cancelledIntent, portrait: true) == .invalid)

var interruptedShare = landscape()
_ = request(interruptedShare.beginShortShare(owner, scene: scene), .portrait)
let interruptedIntent = interruptedShare.shortShareExit!.intent
precondition(interruptedShare.contextChanged(newItem) == .none)
precondition(status(interruptedShare, interruptedIntent, portrait: true) == .invalid)

var queued = portrait()
let pager = PagerProbe()
pager.turnState = { (queued.shortPagingOwner?.token == token, queued.shortEntryGeneration) }
pager.turnGeneration = queued.shortEntryGeneration
precondition(pager.canFinishTurn)
_ = request(press(&queued), .landscape(.right))
precondition(!pager.canFinishTurn)
pager.turnGeneration = queued.shortEntryGeneration
precondition(!pager.canFinishTurn)
pager.turnGeneration = queued.shortEntryGeneration - 1
_ = request(queued.exitShort(owner), .portrait)
precondition(observe(&queued, .portrait) == .portraitSettled)
precondition(!pager.canFinishTurn, "a pre-entry settle cannot write after a fast return")
pager.turnGeneration = queued.shortEntryGeneration
precondition(pager.canFinishTurn)

let playback = PlaybackProbe(owner: owner)
for engine in ["AV", "VLC", "background audio"] {
    var state = portrait()
    playback.session = state
    playback.reset()
    precondition(playback.advanceAfterPlaybackEnd() && playback.offlineCalls == 1)
    _ = request(press(&state), .landscape(.right))
    precondition(observe(&state, .landscape(.right)) == .none)
    playback.session = state
    playback.reset()
    precondition(!playback.advanceAfterPlaybackEnd() && playback.offlineCalls == 0 &&
                 playback.nextCalls == 0, "\(engine) must loop before trying offline continuation")
    _ = request(state.exitShort(owner), .portrait)
    precondition(observe(&state, .portrait) == .portraitSettled)
    playback.session = state
    playback.reset()
    playback.offlineContinues = false
    precondition(playback.advanceAfterPlaybackEnd() && playback.nextCalls == 1)
}

// The short registration coexists with live registration, which remains gravity driven.
let load = DYLiveLandscapeContext.Load(generation: UUID(), id: 1)
let live = DYLiveLandscapeContext(roomID: "video", selected: true, entered: true, visible: true,
                                 covered: false, pipOwnsPlayback: false, ready: true,
                                 currentLoad: load, measuredLoad: load, videoSize: wide)
precondition(registration.register(.live(live), token: token))
var liveRotation = portrait()
_ = request(sample(&liveRotation, .landscapeLeft), .landscape(.right))
precondition(liveRotation.owner == wrongKind && liveRotation.shortPagingOwner == nil)
precondition(observe(&liveRotation, .landscape(.right)) == .none)
precondition(liveRotation.pressBack(owner) == .none)
_ = request(liveRotation.pressBack(wrongKind), .portrait)
precondition(!liveRotation.armed)
precondition(observe(&liveRotation, .portrait) == .portraitSettled)
precondition(sample(&liveRotation, .landscapeLeft) == .none)
precondition(sample(&liveRotation, .portrait) == .none && liveRotation.armed)

// Returning from a button-owned short video does not disarm a ready live room.
for exitKind in ["back", "share", "cover", "context cover"] {
    var state = landscape()
    let cover = UUID()
    switch exitKind {
    case "back": _ = request(state.pressBack(owner), .portrait)
    case "share": _ = request(state.beginShortShare(owner, scene: scene), .portrait)
    case "cover": _ = request(state.setCover(cover, presented: true), .portrait)
    default:
        var hidden = registration
        precondition(hidden.update(context(covered: true), replacing: owner))
        _ = request(state.contextChanged(hidden), .portrait)
    }
    precondition(observe(&state, .portrait) == .portraitSettled)
    _ = state.setCover(cover, presented: false)
    _ = request(sample(&state, .landscapeLeft), .landscape(.right))
    precondition(state.owner == wrongKind, "\(exitKind) must preserve P1 entry in the same grip")
}
var alreadyDisarmed = portrait()
alreadyDisarmed.armed = false
_ = request(press(&alreadyDisarmed), .landscape(.right))
precondition(observe(&alreadyDisarmed, .landscape(.right)) == .none)
_ = request(alreadyDisarmed.pressBack(owner), .portrait)
precondition(observe(&alreadyDisarmed, .portrait) == .portraitSettled)
precondition(sample(&alreadyDisarmed, .landscapeLeft) == .none, "a short exit also cannot rearm live")

@MainActor
func verifyCancelledEOF() async {
    let page = PlaybackProbe(owner: owner)
    let av = AVPlayer()
    page.player = av
    page.session = portrait()
    precondition(page.advanceAfterPlaybackEnd())
    let previousTurn = page.pending!
    page.clearAwaitingAutoAdvance() // A became inactive or playback restarted.
    _ = request(press(&page.session), .landscape(.right))
    previousTurn.cancelForFullscreen(owner: owner, generation: page.session.shortEntryGeneration)
    precondition(observe(&page.session, .landscape(.right)) == .none)
    page.resolveShortEntry(page.session.shortEntryResolution!, allowsAutoNext: true)
    precondition(av.seeks == 0, "a stale turn from A must not rewind the revisited A")

    _ = request(page.session.pressBack(owner), .portrait)
    precondition(observe(&page.session, .portrait) == .portraitSettled)
    precondition(page.advanceAfterPlaybackEnd())
    _ = request(press(&page.session), .landscape(.right))
    let generation = page.session.shortEntryGeneration
    page.pending!.cancelForFullscreen(owner: owner, generation: generation)
    let premature = Coordinator.ShortEntryResolution(owner: owner, generation: generation, outcome: .arrived)
    precondition(page.session.shortEntryResolution == nil)
    page.resolveShortEntry(premature, allowsAutoNext: true)
    precondition(av.seeks == 0, "accepting the button must not rewind in portrait")

    precondition(observe(&page.session, .landscape(.right)) == .none)
    let arrived = page.session.shortEntryResolution!
    page.resolveShortEntry(.init(owner: owner, generation: generation - 1, outcome: .arrived), allowsAutoNext: true)
    page.resolveShortEntry(.init(owner: wrongHost, generation: generation, outcome: .arrived), allowsAutoNext: true)
    precondition(av.seeks == 0, "a stale or foreign resolution must not consume the current turn")
    page.resolveShortEntry(arrived, allowsAutoNext: true)
    precondition(av.seeks == 1 && av.rate == 0, "AV EOF waits for the rewind to land")
    av.completion?(true)
    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    precondition(av.rate == page.playRate, "AV EOF must resume at the configured rate")
    page.resolveShortEntry(arrived, allowsAutoNext: true)
    precondition(av.seeks == 1, "the cancellation can be consumed only once")

    page.vlc = VLCPlayerController()
    _ = request(page.session.pressBack(owner), .portrait)
    precondition(observe(&page.session, .portrait) == .portraitSettled)
    _ = request(press(&page.session), .landscape(.right))
    precondition(page.advanceAfterPlaybackEnd() && page.vlc!.seeks == 0, "EOF during entry waits for landscape")
    precondition(observe(&page.session, .landscape(.right)) == .none)
    page.resolveShortEntry(page.session.shortEntryResolution!, allowsAutoNext: true)
    precondition(page.vlc!.seeks == 1 && page.vlc!.resumes == 1)
}

@MainActor
func cancelTurnForEntry(_ host: FeedProbe, in session: DYLandscapeSession) -> Coordinator.Request {
    let issued = request(session.updateCoordinator { press(&$0) }, .landscape(.right))
    host.shortLandscape.revision += 1
    host.shortLandscape.pendingAdvance?.cancelForFullscreen(owner: owner, generation: session.shortEntryGeneration)
    host.shortLandscape.pendingAdvance = nil
    return issued
}

@MainActor
func verifyDeniedEntryAndReentrantEOF() async {
    let session = DYLandscapeSession()
    session.updateCoordinator { $0 = portrait() }
    let host = FeedProbe(session: session, token: token)
    let page = PlaybackProbe(owner: owner)
    let av = AVPlayer()
    page.player = av
    page.feedHost = host
    page.offlineContinues = false

    // A queued animation is restored via ordinary next-item selection after denial.
    let initialRequests = DYPagerAdvance.requests
    precondition(page.advanceAfterPlaybackEnd() && DYPagerAdvance.requests == initialRequests + 1)
    let original = page.awaitingAutoAdvance!
    let denied = cancelTurnForEntry(host, in: session)
    precondition(session.shortEntryResolution == nil && av.seeks == 0)
    precondition(session.updateCoordinator { fail(&$0, denied, actual: .portrait) } == .portraitSettled)
    let resolution = session.shortEntryResolution!
    precondition(resolution.outcome == .denied)
    page.resolveShortEntry(resolution, allowsAutoNext: true)
    precondition(av.seeks == 0 && av.rate == 0 && DYPagerAdvance.requests == initialRequests + 2)
    let restored = host.shortLandscape.pendingAdvance!
    precondition(restored !== original && restored.generation == resolution.generation)
    page.resolveShortEntry(resolution, allowsAutoNext: true)
    precondition(DYPagerAdvance.requests == initialRequests + 2)

    // A stale onEnded callback still exists, but Auto Next can be turned off before denial.
    let disabled = cancelTurnForEntry(host, in: session)
    precondition(session.updateCoordinator { fail(&$0, disabled, actual: .portrait) } == .portraitSettled)
    page.resolveShortEntry(session.shortEntryResolution!, allowsAutoNext: false)
    precondition(av.seeks == 0 && DYPagerAdvance.requests == initialRequests + 2)
    precondition(host.shortLandscape.pendingAdvance == nil)

    // Exercise the host directly, including repeated callbacks while loadMore is suspended.
    host.feed.items = [Item(id: "video")]
    host.playNext(after: "video")
    let pendingLoad = host.shortLandscape.pendingAdvance!
    while !host.feed.loading { await Task.yield() }
    for _ in 0..<3 { host.playNext(after: "video") }
    precondition(host.shortLandscape.pendingAdvance === pendingLoad && host.feed.loadCalls == 1)
    await Task.yield()
    precondition(host.shortLandscape.pendingAdvance === pendingLoad && host.feed.loadCalls == 1)

    // Bind the EOF to the existing pending load, then deny entry before that load completes.
    precondition(page.advanceAfterPlaybackEnd() && page.awaitingAutoAdvance === pendingLoad)
    let deniedWhileLoading = cancelTurnForEntry(host, in: session)
    precondition(session.updateCoordinator { fail(&$0, deniedWhileLoading, actual: nil) } == .refreshMask(retryAt: nil))
    precondition(session.shortEntryResolution == nil, "unknown geometry is not portrait")
    precondition(session.updateCoordinator { observe(&$0, .portrait) } == .none)
    page.resolveShortEntry(session.shortEntryResolution!, allowsAutoNext: true)
    let restoredLoad = host.shortLandscape.pendingAdvance!
    precondition(restoredLoad !== pendingLoad && av.seeks == 0)
    await Task.yield()
    host.feed.completeLoad()
    while DYPagerAdvance.requests == initialRequests + 2 { await Task.yield() }
    precondition(DYPagerAdvance.requests == initialRequests + 3 && host.feed.loadCalls == 1)
    precondition(host.shortLandscape.pendingAdvance === restoredLoad && av.seeks == 0)

    host.playNext(after: "video") // EOF can re-enter again during the animated turn.
    precondition(host.shortLandscape.pendingAdvance === restoredLoad && DYPagerAdvance.requests == initialRequests + 3)
    DYPagerAdvance.cancel()
    precondition(host.shortLandscape.pendingAdvance == nil, "only cancellation of the active animation clears its turn")
}

@MainActor
func verifyHostTurnAndWaiters() async {
    let session = DYLandscapeSession()
    let host = FeedProbe(session: session, token: token)
    host.feed.onlineContinuationID = owner.id
    precondition(host.continueOnlineAfterOfflineVideo("video"))
    let cancelled = host.shortLandscape.pendingAdvance!
    precondition(host.feed.onlineContinuationID == "video" && host.currentID == "video")
    session.updateCoordinator { $0 = landscape() }
    cancelled.cancelForFullscreen(owner: owner, generation: session.shortEntryGeneration)
    host.shortLandscape.pendingAdvance = nil
    precondition(!host.continueOnlineAfterOfflineVideo("video"))
    precondition(host.feed.onlineContinuationID == "video", "a cancelled turn leaves offline continuation armed")
    _ = session.updateCoordinator { observe(&$0, .portrait) }
    precondition(host.continueOnlineAfterOfflineVideo("video"))
    host.currentID = "next"
    host.reportWatch(old: "video", new: "next")
    precondition(host.feed.onlineContinuationID == nil && host.shortLandscape.pendingAdvance == nil)

    host.currentID = "video"
    session.updateCoordinator { $0 = landscape() }
    let refresh = Task { await host.refreshRecommendations() }
    while session.shortUnlockWaiters.isEmpty { await Task.yield() }
    precondition(host.refreshing && host.feed.toastActive)
    let alsoWaiting = Task { await host.waitForShortLandscapeExit() }
    while session.shortUnlockWaiters.count < 2 { await Task.yield() }

    var pending = Coordinator.Request(target: .portrait, generation: session.coordinator.rotation.requestGeneration)
    let failures: [TimeInterval] = [2, 3, 5, 8]
    let deadlines: [TimeInterval?] = [2.5, 4, 7, nil]
    for (index, at) in failures.enumerated() {
        let deadline = deadlines[index]
        let effect = session.updateCoordinator {
            $0.requestFailed(pending, actual: .landscape(.right), at: at,
                             enforcePortrait: true, registration: registration)
        }
        precondition(effect == .refreshMask(retryAt: deadline))
        if let deadline {
            precondition(session.coordinator.shortExitOutcome == nil && host.refreshing)
            pending = request(session.updateCoordinator {
                $0.observe(.landscape(.right), at: deadline, process: true,
                           enforcePortrait: true, registration: registration)
            }, .portrait)
        }
    }
    await refresh.value
    let secondResult = await alsoWaiting.value
    precondition(!secondResult && session.shortUnlockWaiters.isEmpty)
    precondition(!host.refreshing && !host.feed.toastActive && host.focusCalls == 1, "refresh defer must run on exhaustion")
    precondition(host.currentID == "video" && host.feed.replacements == 0)
    precondition(session.coordinator.rotation.phase == .waitingForPortrait && session.shortPagingOwner == owner)
    let repeatedFailure = await host.waitForShortLandscapeExit()
    precondition(!repeatedFailure, "late waiters return immediately after exhaustion")

    _ = request(session.updateCoordinator { $0.pressBack(owner) }, .portrait)
    let recovery = Task { await host.waitForShortLandscapeExit() }
    while session.shortUnlockWaiters.isEmpty { await Task.yield() }
    precondition(session.updateCoordinator { observe(&$0, .portrait) } == .portraitSettled)
    let recovered = await recovery.value
    precondition(recovered && session.shortPagingOwner == nil)

    for reset in [false, true] {
        session.updateCoordinator { $0 = landscape() }
        let interrupted = Task { await host.waitForShortLandscapeExit() }
        while session.shortUnlockWaiters.isEmpty { await Task.yield() }
        session.updateCoordinator { if reset { $0.reset() } else { $0.clearRotation() } }
        let result = await interrupted.value
        precondition(!result && session.shortUnlockWaiters.isEmpty, "unbind/reset must fail the wait")
    }
}

func verifyZoom() {
    let viewport = CGSize(width: 400, height: 240)
    let anchor = CGPoint(x: 300, y: 80)
    let zoom = DYShortLandscapeZoom.identity.transformed(
        magnification: 2, anchor: anchor, centroid: anchor, video: viewport, viewport: viewport)
    precondition(zoom == .init(scale: 2, x: -100, y: 40))
    let viewportCenter = CGPoint(x: 200, y: 120)
    precondition(viewportCenter.x + (anchor.x - viewportCenter.x) * zoom.scale + zoom.x == anchor.x)
    precondition(viewportCenter.y + (anchor.y - viewportCenter.y) * zoom.scale + zoom.y == anchor.y)
    let dragged = zoom.transformed(magnification: 1, anchor: anchor, centroid: CGPoint(x: 330, y: 105),
                                  video: viewport, viewport: viewport)
    precondition(dragged == .init(scale: 2, x: -70, y: 65), "equal finger distance pans without adding scale")
    let clamped = dragged.transformed(magnification: 5, anchor: anchor, centroid: CGPoint(x: -999, y: 999),
                                      video: viewport, viewport: viewport)
    precondition(clamped == .init(scale: 3, x: -400, y: 240))
    precondition(dragged.transformed(magnification: 0.5, anchor: anchor, centroid: CGPoint(x: 0, y: 0),
                                    video: viewport, viewport: viewport) == .identity)
    precondition(DYShortLandscapeZoom.identity.transformed(magnification: 0.8, anchor: anchor, centroid: CGPoint(x: 0, y: 0),
                                                          video: viewport, viewport: viewport) == .identity)

    let wideVideo = CGSize(width: 400, height: 100)
    let small = zoom.transformed(magnification: 1, anchor: anchor, centroid: CGPoint(x: 300, y: 999),
                                 video: wideVideo, viewport: viewport)
    precondition(small.y == 0, "keep the natural letterbox centered until scaled video covers the viewport")
    let large = zoom.transformed(magnification: 1.5, anchor: anchor, centroid: CGPoint(x: 300, y: 999),
                                 video: wideVideo, viewport: viewport)
    precondition(large.y == 30, "after covering the viewport, pan can reach the edge without revealing a gap")
}

@MainActor
func verifyCapsuleAvailability() {
    let session = DYLandscapeSession()
    session.updateCoordinator { $0 = portrait() }
    let adapter = AvailabilityAdapter()
    let host = FeedProbe(session: session, token: owner.token)
    let cover = UUID()
    host.shortLandscape.visible = true
    host.shortPresenterBusy = true
    host.syncShortContext()
    _ = session.updateCoordinator { $0.setCover(cover, presented: true) }

    // Keep the real actions that the page got while Settings was open.
    let page = CapsulePageProbe(actions: host.shortLandscapeActions(for: "video"), session: session)
    func offered() -> Bool { page.shortCapsule?.offered == true }

    adapter.refreshShortEntryAvailability(in: session)
    precondition(!offered() && page.shortCapsule?.context?.covered == true)
    adapter.mode = .off
    adapter.refreshShortEntryAvailability(in: session)
    adapter.mode = .experiment
    adapter.refreshShortEntryAvailability(in: session)
    precondition(!offered(), "re-enabling must not bypass the Settings cover")

    // The host dismissal and the scene lease can settle in either order.
    _ = session.updateCoordinator { $0.setCover(cover, presented: false) }
    let changes = ObservationCounter()
    withObservationTracking {
        precondition(!offered())
    } onChange: {
        changes.count += 1
    }
    host.shortPresenterBusy = false
    host.syncShortContext()
    precondition(changes.count == 1 && offered(), "dismissal must restore the capsule on the same mounted page")

    withObservationTracking {
        precondition(offered())
    } onChange: {
        changes.count += 1
    }
    adapter.mode = .off
    adapter.refreshShortEntryAvailability(in: session)
    precondition(!offered() && changes.count == 2)

    withObservationTracking {
        precondition(!offered())
    } onChange: {
        changes.count += 1
    }
    adapter.mode = .experiment
    adapter.refreshShortEntryAvailability(in: session)
    precondition(offered() && changes.count == 3,
                 "the same mounted item must regain its capsule on enable")
    precondition(session.coordinator.shortEntryGeneration == 0)

    adapter.mode = .portraitLock
    adapter.refreshShortEntryAvailability(in: session)
    precondition(!offered())
    adapter.mode = .experiment
    adapter.eligible = false
    adapter.refreshShortEntryAvailability(in: session)
    precondition(!offered())
    adapter.eligible = true
    adapter.refreshShortEntryAvailability(in: session)
    precondition(offered())

    host.shortCleanScreen = true
    host.syncShortContext()
    precondition(!offered())
    host.shortCleanScreen = false
    host.shortCommentsOpen = true
    host.syncShortContext()
    precondition(!offered())
    host.shortCommentsOpen = false
    host.shortVideoInteractive = false
    host.syncShortContext()
    precondition(!offered())
    host.shortVideoInteractive = true
    host.currentID = "next"
    host.syncShortContext()
    precondition(!offered() && page.shortCapsule?.context == nil)
    host.currentID = "video"
    host.syncShortContext()
    precondition(offered())
    host.shortLandscape.visible = false
    host.syncShortContext()
    precondition(!offered())
}

@MainActor
func verifyLatePresentationDismissal() async throws {
    let session = DYLandscapeSession()
    session.scene = ChromeSceneProbe()
    session.updateCoordinator { $0 = portrait() }
    AvailabilityAdapter().refreshShortEntryAvailability(in: session)
    let host = FeedProbe(session: session, token: owner.token)
    host.shortLandscape.visible = true
    host.shortPresenterBusy = true
    host.syncShortContext()
    let page = CapsulePageProbe(actions: host.shortLandscapeActions(for: "video"), session: session)
    let controller = CoverAdapterProbe()
    let swiftUI = UUID()
    let playback = UUID()

    controller.presenter = UUID()
    controller.setCover(swiftUI, presented: true, in: session)
    controller.setCover(playback, presented: true, in: session)
    precondition(session.coordinator.hasPresentedController && session.coordinator.hasCoverTokens)
    host.shortPresenterBusy = false
    host.syncShortContext()
    controller.setCover(swiftUI, presented: false, in: session)
    precondition(session.presentationDismissalCheck == nil && session.coordinator.hasCoverTokens)
    controller.setCover(playback, presented: false, in: session)
    precondition(!session.coordinator.hasCoverTokens && session.coordinator.hasPresentedController)
    let dismissal = session.presentationDismissalCheck

    try await Task.sleep(for: .milliseconds(320))
    precondition(page.shortCapsule?.offered == false, "UIKit is still presenting after 250 ms")
    controller.presenter = nil // UIKit transition finishes. No further cover or foreground signal.
    await dismissal?.value
    precondition(!session.coordinator.isCovered && page.shortCapsule?.offered == true,
                 "late UIKit dismissal must clear the chain and restore the same capsule without another event")

    // A dismissal callback can arrive after the real tokens have already been released.
    controller.presenter = UUID()
    controller.reconcilePresentedCover(in: session)
    controller.coverPresentationDidDismiss(in: session)
    let previous = session.presentationDismissalCheck
    precondition(previous != nil)
    controller.setCover(swiftUI, presented: true, in: session)
    precondition(previous?.isCancelled == true && session.presentationDismissalCheck == nil)
    controller.presenter = nil
    await previous?.value
    precondition(session.coordinator.hasCoverTokens && page.shortCapsule?.offered == false)
    controller.setCover(swiftUI, presented: false, in: session)
    precondition(!session.coordinator.isCovered && page.shortCapsule?.offered == true)
}

@MainActor
func afterMainQueue() async {
    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
}

@MainActor
func verifyLayoutReconcile() async {
    let pager = LayoutPagerProbe()
    pager.locked = true
    pager.scroll!.bounds.size.height = 338
    pager.reconcileAfterLayout()
    precondition(pager.scroll!.writes == 1 && pager.scroll!.contentOffset.y == 672,
                 "locked rotation must keep the current item at the new page height")

    let changed = LayoutPagerProbe()
    changed.reconcileAfterLayout()
    let confirmedWrites = changed.scroll!.writes
    changed.scroll!.contentOffset = .zero
    changed.locked = true
    try? await Task.sleep(for: .milliseconds(65))
    precondition(changed.scroll!.writes == confirmedWrites, "pre-lock retries must not move the pager")
    changed.generation += 1
    changed.locked = false
    try? await Task.sleep(for: .milliseconds(110))
    precondition(changed.scroll!.writes == confirmedWrites, "old retries must not survive a fast enter and exit")

    changed.reconcileAfterLayout()
    precondition(changed.scroll!.writes == confirmedWrites + 1 && changed.scroll!.contentOffset.y == 396)
}

@MainActor
func verifyDeferredChrome() async {
    let controller = ChromeAdapterProbe()
    let session = DYLandscapeSession()
    let scene = ChromeSceneProbe()
    let window = ChromeWindowProbe()
    let transition = ChromeTransitionProbe()
    window.rootViewController!.transitionCoordinator = transition
    session.scene = scene
    session.window = window
    session.coordinator = landscape()
    scene.effectiveGeometry.interfaceOrientation = .landscapeRight
    controller.reconcileShortChrome(in: session)
    await afterMainQueue()
    let staleCompletion = transition.completion!
    // Simulate a completion already queued when UIKit delivered Back and background geometry.
    // Bypass the session notification here to exercise the commit-time validation independently.
    _ = request(session.coordinator.pressBack(owner), .portrait)
    UIApplication.shared.applicationState = .background
    scene.activationState = .background
    scene.effectiveGeometry.interfaceOrientation = .portrait
    _ = observe(&session.coordinator, .portrait, foreground: false)
    staleCompletion(0)
    precondition(session.shortChromeOwner == nil && session.shortChromeUpdate == nil)

    UIApplication.shared.applicationState = .active
    scene.activationState = .foregroundActive
    session.coordinator = landscape()
    scene.effectiveGeometry.interfaceOrientation = .landscapeRight
    window.rootViewController!.transitionCoordinator = nil
    controller.reconcileShortChrome(in: session)
    await afterMainQueue()
    let staleFallback = session.shortChromeFallback!
    _ = request(session.coordinator.pressBack(owner), .portrait)
    UIApplication.shared.applicationState = .background
    scene.activationState = .background
    scene.effectiveGeometry.interfaceOrientation = .portrait
    _ = observe(&session.coordinator, .portrait, foreground: false)
    await staleFallback.value
    precondition(session.shortChromeOwner == nil && session.shortChromeFallback == nil)

    UIApplication.shared.applicationState = .active
    scene.activationState = .foregroundActive
    session.coordinator = landscape()
    scene.effectiveGeometry.interfaceOrientation = .landscapeRight
    controller.reconcileShortChrome(in: session)
    await afterMainQueue()
    let cancelledFallback = session.shortChromeFallback!
    controller.shortPresentationBecameInactive(in: session)
    precondition(cancelledFallback.isCancelled && session.shortChromeUpdate == nil && session.shortChromeOwner == nil)
    await cancelledFallback.value

    // Foreground reconciles again. A callback from an older rotation generation cannot mount chrome.
    window.rootViewController!.transitionCoordinator = transition
    controller.reconcileShortChrome(in: session)
    await afterMainQueue()
    let previousGeneration = transition.completion!
    session.coordinator.invalidateRequest()
    previousGeneration(0)
    precondition(session.shortChromeOwner == nil)
    await afterMainQueue()
    transition.completion!(0)
    precondition(session.shortChromeOwner == owner && controller.refreshes == 1)
}

@MainActor
func verifyFullscreenBoostArbitration() {
    let page = BoostPageProbe()
    let coordinator = GestureCoordinatorProbe(parent: page.actions)
    let hold = UILongPressGestureRecognizer()
    let pan = UIPanGestureRecognizer()
    coordinator.long = hold
    coordinator.pan = pan
    let transform = FullscreenTransformRecognizer()
    transform.claim = { coordinator.claimFullscreenTransform() }
    transform.release = { coordinator.releaseFullscreenTransform() }
    let first = UITouch(x: 10, y: 20)
    let second = UITouch(x: 40, y: 20)
    let event = UIEvent()

    transform.touchesBegan([first], with: event)
    hold.state = .began
    coordinator.handleLong(hold)
    precondition(page.actualRate == 2 && page.starts == 1)

    transform.touchesBegan([second], with: event)
    precondition(page.actualRate == page.liveRate && page.resets == 1 && !hold.isEnabled && !pan.isEnabled)
    hold.point = CGPoint(x: 10, y: 120)
    hold.state = .changed // UIKit can still deliver the old one-finger callback.
    coordinator.handleLong(hold)
    hold.point = CGPoint(x: 10, y: -120)
    coordinator.handleLong(hold)
    precondition(page.actualRate == page.liveRate && page.lockChanges == 0 && page.resets == 1)

    transform.touchesEnded([second], with: event)
    hold.state = .began
    coordinator.handleLong(hold)
    precondition(page.starts == 1 && !hold.isEnabled, "the remaining finger must not rearm 2x")
    transform.touchesEnded([first], with: event)
    transform.reset()
    precondition(hold.isEnabled && pan.isEnabled)
    coordinator.handleLong(hold)
    precondition(page.actualRate == 2 && page.starts == 2, "the next one-finger hold still works")

    hold.state = .changed
    hold.point = CGPoint(x: 10, y: 250)
    coordinator.handleLong(hold)
    precondition(page.lockedBoost && page.lockChanges == 1)
    transform.touchesBegan([first, second], with: event)
    precondition(!page.lockedBoost && page.actualRate == page.liveRate && page.resets == 2)
}

await verifyLayoutReconcile()
await verifyDeferredChrome()
verifyFullscreenBoostArbitration()
verifyZoom()
verifyCapsuleAvailability()
try await verifyLatePresentationDismissal()
await verifyCancelledEOF()
await verifyDeniedEntryAndReentrantEOF()
await verifyHostTurnAndWaiters()
'''


def read(name):
    return release_source((SOURCES / f"{name}.swift").read_text())


def run_policy():
    playback = read("ShortVideoPlayer")
    host = read("DYRecommendFeedHost")
    controller = read("DYLandscapeFullscreen")
    overlay = read("DYShortLandscapeOverlay")

    def method(source, signature, marker):
        return f"{signature} {{{swift_block(source, marker)}}}\n"

    playback_methods = (
        ("func advanceAfterPlaybackEnd(allowsAutoNext: Bool = true) -> Bool", "private func advanceAfterPlaybackEnd("),
        ("func clearAwaitingAutoAdvance()", "private func clearAwaitingAutoAdvance()"),
        ("func resolveShortEntry(_ resolution: Coordinator.ShortEntryResolution, allowsAutoNext: Bool)",
         "private func resolveShortEntry("),
        ("func loopVLCToStart(_ v: VLCPlayerController)", "private func loopVLCToStart("),
        ("func loopAVToStart(_ p: AVPlayer)", "private func loopAVToStart("),
    )
    session_methods = (
        ("func waitForShortPagingUnlock(owner: Owner, generation: Int) async -> Coordinator.ShortExitOutcome",
         "func waitForShortPagingUnlock("),
        ("func updateCoordinator<Result>(_ update: (inout Coordinator) -> Result) -> Result",
         "fileprivate func updateCoordinator"),
        ("func cancelShortChromeUpdate()", "fileprivate func cancelShortChromeUpdate()"),
        ("func cancelPresentationDismissalCheck()", "fileprivate func cancelPresentationDismissalCheck()"),
        ("func shortCapsule(for owner: Owner, hasInput: Bool) -> DYShortLandscapeCapsuleDecision", "func shortCapsule("),
    )
    host_methods = (
        ("func waitForShortLandscapeExit() async -> Bool", "func waitForShortLandscapeExit()"),
        ("func continueOnlineAfterOfflineVideo(_ id: String) -> Bool", "private func continueOnlineAfterOfflineVideo("),
        ("@discardableResult func advance(from: String, to: String, pending: DYRecommendationAdvance? = nil) -> Bool", "func advance("),
        ("func pendingAdvance(for id: String) -> DYRecommendationAdvance?", "private func pendingAdvance("),
        ("func makeAdvance(from id: String) -> DYRecommendationAdvance", "private func makeAdvance("),
        ("func playNext(after id: String)", "func playNext("),
        ("func canFinishAdvance(_ pending: DYRecommendationAdvance, from id: String) -> Bool", "private func canFinishAdvance("),
        ("func reportWatch(old: String?, new: String?)", "func reportWatch("),
        ("func refreshRecommendations() async", "func refreshRecommendations()"),
        ("var shortContext: DYShortLandscapeContext", "private var shortContext:"),
        ("func syncShortContext()", "func syncShortContext()"),
    )
    # The fixture is a reference type, so Swift requires explicit capture for the escaping actions.
    actions = method(host, "func shortLandscapeActions(for id: String) -> DYShortLandscapeActions", "func shortLandscapeActions(")
    for label in ("enter", "share", "pendingAdvance"):
        actions = actions.replace(f"{label}: {{", f"{label}: {{ [self] in")
    turn_body = swift_block(read("DYPagingSpeed"), "private var canFinishTurn")
    paging_body = swift_block(playback, "private var ownsShortPaging")
    fullscreen_body = swift_block(playback, "private var shortFullscreen")
    fixtures = f'''
extension Coordinator {{ var orientation: DYLandscapeSide? {{ rotation.orientation }} }}

class PagerProbe {{
    var turnState: () -> (locked: Bool, generation: Int) = {{ (false, 0) }}
    var turnGeneration: Int?
    var canFinishTurn: Bool {{{turn_body}}}
}}

@MainActor
final class DYRecommendationAdvance {{{swift_block(host, "final class DYRecommendationAdvance")}}}

final class AVPlayer {{
    final class Item {{}}
    var currentItem: Item? = Item()
    var rate: Float = 0
    var seeks = 0
    var completion: ((Bool) -> Void)?
    func seek(to: Int, toleranceBefore: Int, toleranceAfter: Int, completion: @escaping (Bool) -> Void) {{
        precondition(to == 0 && toleranceBefore == 0 && toleranceAfter == 0)
        seeks += 1
        self.completion = completion
    }}
}}

final class VLCPlayerController {{
    var seeks = 0
    var resumes = 0
    func seekTo(_ position: Int) {{ precondition(position == 0); seeks += 1 }}
    func resume() {{ resumes += 1 }}
}}

@MainActor
final class PlaybackProbe {{
    struct Landscape {{ let actions: Actions }}
    struct Actions {{
        let owner: Owner
        let pendingAdvance: () -> DYRecommendationAdvance?
    }}
    final class Audio {{
        let isEngaged = false
        func loopToZero(rate: Float, muted: Bool) {{ preconditionFailure("native playback fixture") }}
    }}
    let owner: Owner
    var shortLandscape: Landscape? {{ .init(actions: .init(owner: owner, pendingAdvance: {{ self.pending }})) }}
    var session = Coordinator()
    var feedHost: FeedProbe?
    var landscapeSession: Coordinator? {{ feedHost?.landscapeSession?.coordinator ?? session }}
    var simulatedAdvance: DYRecommendationAdvance?
    var pending: DYRecommendationAdvance? {{
        if let feedHost, let id = owner.id {{ return feedHost.pendingAdvance(for: id) }}
        return simulatedAdvance
    }}
    var awaitingAutoAdvance: DYRecommendationAdvance?
    var endDuringShortEntry: Int?
    var offlineContinues = true
    var offlineCalls = 0
    var nextCalls = 0
    var player: AVPlayer?
    var vlc: VLCPlayerController?
    var canControlPlayback = true
    var isPlaying = true
    var userPaused = false
    let seamAudio = Audio()
    let outMuted = false
    let playRate: Float = 1.5
    init(owner: Owner) {{ self.owner = owner }}
    func reset() {{
        offlineContinues = true
        offlineCalls = 0
        nextCalls = 0
        clearAwaitingAutoAdvance()
    }}
    var onEnded: (() -> Void)? {{
        {{
            self.nextCalls += 1
            if let host = self.feedHost, let id = self.owner.id {{
                host.playNext(after: id)
            }} else {{
                self.makeSimulatedAdvance()
            }}
        }}
    }}
    func makeSimulatedAdvance() {{
        simulatedAdvance = DYRecommendationAdvance(owner: owner, generation: session.shortEntryGeneration, hostRevision: 0)
    }}
    func completeOfflinePlayback() -> Bool {{
        offlineCalls += 1
        if offlineContinues {{ makeSimulatedAdvance() }}
        return offlineContinues
    }}
    var ownsShortPaging: Bool {{{paging_body}}}
    var shortFullscreen: Bool {{{fullscreen_body}}}
    {"".join(method(playback, *definition) for definition in playback_methods)}
}}

@MainActor @Observable
final class DYLandscapeSession {{
    static let feedThawNotification = Notification.Name("feedThaw")
    static let shortExitNotification = Notification.Name("shortExit")
    var coordinator = Coordinator()
    var registration = DYLandscapeRegistration()
    var hasExternalCover: Bool {{ coordinator.hasExternalCover }}
    var shortShareExit: Coordinator.ShortShareExit? {{ coordinator.shortShareExit }}
    var presentationCheck: Task<Void, Never>?
    var presentationDismissalCheck: Task<Void, Never>?
    var presentationDismissalGeneration = 0
    var scene: ChromeSceneProbe?
    var window: ChromeWindowProbe?
    var needsGeometryRequest = false
    var requestGeneration: Int {{ coordinator.rotation.requestGeneration }}
    var orientation: DYLandscapeSide? {{ rotation.orientation }}
    var shortChromeOwner: Owner?
    struct ShortChromeUpdate: Equatable {{{swift_block(controller, "struct ShortChromeUpdate:")}}}
    var shortChromeUpdate: ShortChromeUpdate?
    var shortChromeFallback: Task<Void, Never>?
    func displaysFullscreen(_ owner: Owner) -> Bool {{ coordinator.displaysFullscreen(owner) }}
    var allowsShortEntry = false
    var actualPortrait: Bool {{ coordinator.effective == .portrait }}
    var shortPagingOwner: Owner? {{ coordinator.shortPagingOwner }}
    var shortEntryGeneration: Int {{ coordinator.shortEntryGeneration }}
    var shortEntryResolution: Coordinator.ShortEntryResolution? {{ coordinator.shortEntryResolution }}
    var rotation: DYLandscapeRotation {{ coordinator.rotation }}
    var freezeWide: Bool {{ rotation.freezeWide }}
    var shortUnlockWaiters: [UUID: AsyncStream<Coordinator.ShortExitOutcome>.Continuation] = [:]
    {"".join(method(controller, *definition) for definition in session_methods)}
}}
final class ObservationCounter: @unchecked Sendable {{ var count = 0 }}
@MainActor
final class AvailabilityAdapter {{
    var mode = DYLandscapeMode.experiment
    var eligible = true
    func canRotate(_ session: DYLandscapeSession) -> Bool {{ eligible }}
    {method(controller, "func refreshShortEntryAvailability(in session: DYLandscapeSession)",
            "private func refreshShortEntryAvailability(")}
}}

struct DYShortLandscapeActions {{{swift_block(overlay, "struct DYShortLandscapeActions")}}}
@MainActor
final class CapsulePageProbe {{
    struct Video {{
        let actions: DYShortLandscapeActions
        let hasInput = false
    }}
    let shortLandscape: Video?
    let landscapeSession: DYLandscapeSession?
    init(actions: DYShortLandscapeActions, session: DYLandscapeSession) {{
        shortLandscape = Video(actions: actions)
        landscapeSession = session
    }}
    {method(playback, "var shortCapsule: DYShortLandscapeCapsuleDecision?", "private var shortCapsule:")}
}}

@MainActor
final class DYOrientationController {{
    static let shared = DYOrientationController()
    func register(_ snapshot: Snapshot, token: UUID, in session: DYLandscapeSession) {{
        _ = session.registration.register(snapshot, token: token)
    }}
    func update(_ snapshot: Snapshot, replacing owner: Owner, in session: DYLandscapeSession) {{
        _ = session.registration.update(snapshot, replacing: owner)
    }}
    func clear(_ owner: Owner, in session: DYLandscapeSession) {{ _ = session.registration.clear(owner) }}
    func enterShort(_ owner: Owner, in session: DYLandscapeSession, onAccepted: () -> Void) {{ preconditionFailure() }}
    func exitShortForShare(_ owner: Owner, in session: DYLandscapeSession,
                           onAccepted: (DYShortLandscapeShareIntent) -> Void) {{ preconditionFailure() }}
    func exitShort(_ owner: Owner, in session: DYLandscapeSession) {{
        _ = session.updateCoordinator {{ $0.exitShort(owner) }}
    }}
}}

enum DYPagingSpeedHost {{
    static func lockForShortEntry(hostToken: UUID, anchorID: String) {{ preconditionFailure() }}
}}

struct Item {{
    let id: String
    let duration = 1.0
    let live: Bool? = nil
    let width: CGFloat = 160
    let height: CGFloat = 90
    let images: [String] = []
}}
@MainActor
final class MockFeed {{
    var loading = false
    var loadCalls = 0
    var loadContinuation: CheckedContinuation<Void, Never>?
    var toastActive = false
    var replacements = 0
    var onlineContinuationID: String?
    var finishedOfflineID: String?
    var offlinePlayback = false
    let error: String? = nil
    var items = [Item(id: "video"), Item(id: "next")]
    func showRefreshingToast() {{ toastActive = true }}
    func endRefreshingToast() {{ toastActive = false }}
    func prepareRefresh(_ bridge: Bridge) async throws -> MockFeed {{ MockFeed() }}
    func replaceRecommendations(with replacement: MockFeed) {{ replacements += 1; items = replacement.items }}
    func loadMore(_ bridge: Bridge) async {{
        loadCalls += 1
        guard !loading else {{ return }}
        loading = true
        await withCheckedContinuation {{ loadContinuation = $0 }}
        items.append(Item(id: "next"))
        loading = false
    }}
    func completeLoad() {{
        loadContinuation?.resume()
        loadContinuation = nil
    }}
}}
struct Bridge {{ func reportWatch(_ item: Item, preID: String?, preSeen: Bool) async {{}} }}
struct DYSeenHistory {{ static let shared = Self(); func mark(_ id: String) {{}} }}
enum DDNowPlaying {{ static let id = ""; static let time = 0.0 }}
enum DYOfflineDownloads {{
    static let shared = Self.self
    static let isOffline = false
}}
@MainActor
enum DYPagerAdvance {{
    private(set) static var requests = 0
    static var onCancelled: (() -> Void)?
    static func request(from: String, to: String, hostToken: UUID, onCancelled: (() -> Void)?) -> Bool {{
        precondition(from == "video" && to == "next")
        requests += 1
        self.onCancelled = onCancelled
        return true
    }}
    static func cancel() {{
        onCancelled?()
        onCancelled = nil
    }}
}}
enum DYLiveModel {{ static func log(_ message: String) {{}} }}
func withAnimation(_ work: () -> Void) {{ work() }}

@MainActor
final class FeedProbe {{
    final class State {{
        let token: UUID
        let attachment = 0
        var revision = 0
        var pendingAdvance: DYRecommendationAdvance?
        var visible = false
        var registeredOwner: Owner?
        var pendingShare: DYShortLandscapeShareIntent?
        var presentedShare: Item?
        var settleTask: Task<Void, Never>?
        init(token: UUID) {{ self.token = token }}
    }}
    struct Preloader {{ func clear() {{}} }}
    let shortLandscape: State
    let landscapeSession: DYLandscapeSession?
    let feed = MockFeed()
    let bridge = Bridge()
    let preloader = Preloader()
    var currentID: String? = "video"
    var currentIndex: Int? {{ feed.items.firstIndex {{ $0.id == currentID }} }}
    var current: Item? {{ currentIndex.map {{ feed.items[$0] }} }}
    var shortHostSelected = true
    var shortPresenterBusy = false
    var shortVideoInteractive = true
    var shortCleanScreen = false
    var shortCommentsOpen = false
    var shortPagingLocked: Bool {{ landscapeSession?.shortPagingOwner?.token == shortLandscape.token }}
    var canAdvanceRecommendation: Bool {{ !shortPagingLocked }}
    var refreshing = false
    var focusCalls = 0
    var showComments = false
    var scrollEndTask: Task<Void, Never>?
    var userScrolling = false
    var resume: [String: Double] = [:]
    var scrollID: String?
    var lastFeedPull = Date()
    init(session: DYLandscapeSession, token: UUID) {{
        landscapeSession = session
        shortLandscape = State(token: token)
    }}
    func shortOwner(id: String?) -> Owner {{ Owner(token: shortLandscape.token, id: id, kind: .shortVideo) }}
    func nextOfflineRecommendation(after index: Int) -> Item? {{ nil }}
    func invalidateShortShare() {{}}
    func focusCurrent() {{ focusCalls += 1 }}
    func saveSession() {{}}
    func showToast(_ text: String) {{}}
    func updateOfflineFeed(_ offline: Bool, refresh: Bool) async {{}}
    {"".join(method(host, *definition) for definition in host_methods)}
    {actions}
}}
'''
    with tempfile.TemporaryDirectory() as folder:
        main = Path(folder) / "main.swift"
        binary = Path(folder) / "short-landscape"
        main.write_text(HARNESS + fixtures + review_fixtures(playback, controller, method))
        subprocess.run(["swiftc", str(SOURCES / "DYLandscapePolicy.swift"), str(main), "-o", str(binary)], check=True)
        subprocess.run([str(binary)], check=True, cwd=folder, timeout=15)
    print("PASS short-landscape policy, resolved entry, reentrant EOF, continuation, waiter cleanup, zoom, capsule observation and late dismissal")


def review_fixtures(playback, controller, method):
    pager = read("DYPagingSpeed")
    pager_delegate = swift_block(pager, "final class DYPagingDelegate:")
    gestures = read("PlayerGestureView")
    chrome_methods = (
        ("func shortPresentationBecameInactive(in session: DYLandscapeSession)", "private func shortPresentationBecameInactive("),
        ("func shortChromeIsActive(in session: DYLandscapeSession) -> Bool", "private func shortChromeIsActive("),
        ("func desiredShortChrome(in session: DYLandscapeSession) -> Owner?", "private func desiredShortChrome("),
        ("func reconcileShortChrome(in session: DYLandscapeSession)", "private func reconcileShortChrome("),
        ("func completeShortChrome(_ update: DYLandscapeSession.ShortChromeUpdate, in session: DYLandscapeSession)",
         "private func completeShortChrome("),
    )
    cover_methods = (
        ("func setCover(_ token: UUID, presented: Bool, in session: DYLandscapeSession)", "func setCover("),
        ("func reconcilePresentedCover(in session: DYLandscapeSession)", "private func reconcilePresentedCover("),
        ("func coverPresentationDidDismiss(in session: DYLandscapeSession)", "fileprivate func coverPresentationDidDismiss("),
        ("func checkPresentationDismissal(in session: DYLandscapeSession)", "private func checkPresentationDismissal("),
    )
    boost_methods = (
        ("func handleLong(_ g: UILongPressGestureRecognizer)", "@objc func handleLong("),
        ("func finishLongPress(_ gesture: UILongPressGestureRecognizer, notify: Bool = true)", "private func finishLongPress("),
        ("func claimFullscreenTransform()", "func claimFullscreenTransform()"),
        ("func releaseFullscreenTransform()", "func releaseFullscreenTransform()"),
    )
    return f'''
class UIView {{
    var bounds = CGRect(x: 0, y: 0, width: 400, height: 200)
    var superview: UIView?
    var window: UIView?
}}

class UIGestureRecognizer {{
    enum State {{ case possible, began, changed, ended, failed, cancelled }}
    var state: State = .possible
    var view: UIView?
    var isEnabled = true
    func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {{ true }}
    func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {{}}
    func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {{}}
    func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {{}}
    func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {{}}
    func reset() {{ state = .possible }}
}}
final class UIEvent {{}}
final class UITouch: NSObject {{
    let point: CGPoint
    init(x: CGFloat, y: CGFloat) {{ point = CGPoint(x: x, y: y) }}
    func location(in view: UIView?) -> CGPoint {{ point }}
}}
final class UILongPressGestureRecognizer: UIGestureRecognizer {{
    var allowableMovement: CGFloat = 12
    var point = CGPoint.zero
    var numberOfTouches = 1
    func location(in view: UIView?) -> CGPoint {{ point }}
}}
final class UIPanGestureRecognizer: UIGestureRecognizer {{}}
struct UIImpactFeedbackGenerator {{
    enum Style {{ case light, medium }}
    init(style: Style) {{}}
    func impactOccurred() {{}}
}}

final class UIScrollView: UIView {{
    let panGestureRecognizer = UIPanGestureRecognizer()
    var delegate: AnyObject?
    var isDragging = false
    var isDecelerating = false
    var isTracking = false
    var contentSize = CGSize(width: 400, height: 600)
    var adjustedContentInset = (top: CGFloat(4), bottom: CGFloat(0))
    var writes = 0
    var contentOffset = CGPoint.zero
    func setContentOffset(_ point: CGPoint, animated: Bool) {{
        precondition(!animated)
        writes += 1
        contentOffset = point
    }}
}}
@MainActor
enum DDAudioFloor {{
    static func cancel(_ reason: String) {{}}
}}
@MainActor
final class LayoutPagerProbe {{
    let scroll: UIScrollView? = UIScrollView()
    var locked = false
    var generation = 1
    var stops = 0
    init() {{ scroll?.delegate = self }}
    func turnState() -> (locked: Bool, generation: Int) {{ (locked, generation) }}
    func stop() {{ stops += 1 }}
    func currentID() -> String? {{ "current" }}
    func ids() -> [String] {{ ["a", "b", "current"] }}
    var link: Int?
    var realignGeneration = 0
    {method(pager_delegate, "private func realign(tag: String)", "private func realign(")}
    {method(pager_delegate, "func reconcileAfterLayout()", "func reconcileAfterLayout()")}
    {method(pager, "static func anchor(_ scroll: UIScrollView, at index: Int)", "static func anchor(")}
}}

enum ChromeActivation {{ case active, foregroundActive, background }}
@MainActor
final class UIApplication {{
    static let shared = UIApplication()
    var applicationState = ChromeActivation.active
}}
final class ChromeSceneProbe {{
    struct Geometry {{ var interfaceOrientation = ChromeOrientation.portrait }}
    enum ChromeOrientation {{
        case portrait, landscapeRight
        var isLandscape: Bool {{ self == .landscapeRight }}
    }}
    var effectiveGeometry = Geometry()
    var activationState = ChromeActivation.foregroundActive
}}
@MainActor
final class ChromeTransitionProbe {{
    var completion: ((Int) -> Void)?
    func animate(alongsideTransition: (() -> Void)?, completion: @escaping (Int) -> Void) -> Bool {{
        self.completion = completion
        return true
    }}
}}
final class ChromeWindowProbe {{
    final class Root {{ var transitionCoordinator: ChromeTransitionProbe? }}
    let rootViewController: Root? = Root()
}}
@MainActor
final class ChromeAdapterProbe {{
    var refreshes = 0
    func refreshForeground() {{ refreshes += 1 }}
    {"".join(method(controller, *definition) for definition in chrome_methods)}
}}

@MainActor
final class CoverAdapterProbe {{
    let mode = DYLandscapeMode.experiment
    var presenter: UUID?
    private weak var session: DYLandscapeSession?
    func presentedController(in session: DYLandscapeSession) -> UUID? {{ presenter }}
    func presentationChain(startingAt first: UUID?) -> [UUID] {{ first.map {{ [$0] }} ?? [] }}
    func apply(_ effect: Coordinator.Effect, in session: DYLandscapeSession, reason: String) {{
        precondition(effect == .none)
        self.session = session
    }}
    func refreshForeground() {{
        if let session {{ reconcilePresentedCover(in: session) }}
    }}
    {"".join(method(controller, *definition) for definition in cover_methods)}
}}

struct GestureActionsProbe {{
    var onLongPress: (Bool) -> Void
    var onLongPressLock: () -> Void
    var onLongPressUnlock: () -> Void
    var onFullscreenTransformClaimed: () -> Void
    var onFullscreenTransform: ((UIGestureRecognizer.State, CGFloat, CGPoint) -> Void)? = {{ _, _, _ in }}
    var onContextMenu: (() -> Void)? = nil
}}
final class GestureCoordinatorProbe {{
    var parent: GestureActionsProbe
    let view: UIView? = UIView()
    var long: UILongPressGestureRecognizer?
    var pan: UIPanGestureRecognizer?
    var ownsFullscreenTransform = false
    var longActive = false
    var pressStartY: CGFloat = 0
    var pressLocked = false
    var pressOpensMenu = false
    var frozenScroll: UIScrollView?
    var lastLongEnd = Date.distantPast
    var bandSeek = false
    init(parent: GestureActionsProbe) {{ self.parent = parent }}
    {"".join(method(gestures, *definition) for definition in boost_methods)}
}}
final class FullscreenTransformRecognizer: UIGestureRecognizer {{{swift_block(gestures, "final class FullscreenTransformRecognizer:")}}}
final class BoostPageProbe {{
    final class Audio {{
        var rate: Float = 1.25
        func setRate(_ value: Float) {{ rate = value }}
        func pause() {{}}
    }}
    let seamAudio = Audio()
    let vlc: Audio? = nil
    let isPlaying = true
    let liveRate = 1.25
    var rateBoost = false
    var lockedBoost = false
    var starts = 0
    var resets = 0
    var lockChanges = 0
    var actualRate: Double {{ Double(seamAudio.rate) }}
    var actions: GestureActionsProbe {{
        GestureActionsProbe(onLongPress: {{ [self] active in
            if active {{ starts += 1 }}
            rateBoost = active
            seamAudio.setRate(active || lockedBoost ? 2 : Float(liveRate))
        }}, onLongPressLock: {{ [self] in
            lockChanges += 1
            lockedBoost = true
        }}, onLongPressUnlock: {{ [self] in
            lockChanges += 1
            unlockBoost()
        }}, onFullscreenTransformClaimed: {{ [self] in {swift_block(playback, "onFullscreenTransformClaimed:")} }})
    }}
    func resetBandSeek() {{}}
    func unlockBoost() {{
        resets += 1
        {swift_block(playback, "private func unlockBoost()")}
    }}
}}
'''


def verify_entry_exit_wiring(playback, controller):
    assert "var shortEntryResolution: DYLandscapeCoordinator.ShortEntryResolution? { coordinator.shortEntryResolution }" in controller
    handler = swift_block(playback, ".onChange(of: landscapeSession?.shortEntryResolution)")
    assert "resolveShortEntry(resolution, allowsAutoNext:" in handler, "entry resolution must reach the player"

    assert "publisher(for: shortExitNotification)" in controller
    session_update = swift_block(controller, "fileprivate func updateCoordinator")
    exit_branch = swift_block(session_update, "if let previousShortOwner, previousTarget != .portrait")
    assert "NotificationCenter.default.post(name: Self.shortExitNotification, object: self" in exit_branch
    assert 'userInfo: ["owner": previousShortOwner]' in exit_branch
    zoom_reset = swift_block(playback, ".onReceive(DYLandscapeSession.shortExitRequested)")
    assert "transaction.disablesAnimations = true" in zoom_reset
    assert "withTransaction(transaction) { landscapeZoom = .identity }" in zoom_reset
    assert "landscapeTransformStart = nil" in zoom_reset
    assert "withAnimation" not in zoom_reset, "exit zoom reset must not run in an animation"
    assert "landscapeZoom = .identity" not in swift_block(playback, ".onChange(of: showsShortChrome)")


def verify_wiring():
    policy = read("DYLandscapePolicy")
    assert [line for line in policy.splitlines() if line.startswith("import ")] == ["import Foundation"]
    controller = read("DYLandscapeFullscreen")
    entry = swift_block(controller, "func enterShort(")
    assert entry.index("$0.enterShort(owner") < entry.index("onAccepted()") < entry.index("apply(effect")
    assert "short-button" in entry and "registeredSession(for: scene) === session" in entry
    actual = swift_block(controller, "func shareStatus(")
    assert "effectiveGeometry.interfaceOrientation == .portrait" in actual and "presenterIdle: isPresenterIdle" in actual
    share = swift_block(controller, "func exitShortForShare(")
    assert share.index("onAccepted(exit.intent)") < share.index("apply(effect")

    host = read("DYRecommendFeedHost")
    delayed_next = swift_block(host, "func playNext(").split("await feed.loadMore(bridge)", 1)[1]
    assert "canFinishAdvance(pending, from: id)" in delayed_next
    finish_advance = swift_block(host, "private func canFinishAdvance(")
    assert "canAdvanceRecommendation" in finish_advance and "currentID == id" in finish_advance
    assert "pendingAdvance(for: id) === pending" in finish_advance
    pending_advance = swift_block(host, "private func pendingAdvance(")
    assert "turn.generation == landscapeSession?.shortEntryGeneration" in pending_advance
    assert "turn.hostRevision == shortLandscape.revision" in pending_advance
    assert "canAdvanceRecommendation" in swift_block(host, "func advance(")
    assert "DYForwardScreen" in swift_block(host, "func withShortLandscape<")
    resolve = swift_block(host, "private func resolveShortShare")
    assert resolve.index("invalidateShortShare()") < resolve.index("presentedShare = item")
    assert "feedThawed" not in resolve and "Task.sleep" not in resolve
    assert all(flag in swift_block(host, "private var shortContext") for flag in ("shortPresenterBusy", "shortVideoInteractive", "images", "live"))
    feed_view = read("DouyinFeedView")
    assert feed_view.count("shortLandscape: shortLandscapeActions(for: item.id)") == 2
    settings_dismiss = ".dyLandscapeSheet(isPresented: $showSettings, onDismiss:"
    dismiss_handlers = feed_view.split(settings_dismiss)[1:]
    assert len(dismiss_handlers) == 2
    assert all("syncShortContext()" in handler.split("})", 1)[0] for handler in dismiss_handlers)
    short_host = swift_block(host, "func withShortLandscape<")
    assert ".onChange(of: shortContext) { syncShortContext() }" in short_host
    assert ".onChange(of: landscapeSession?.allowsShortEntry) { syncShortContext() }" in short_host

    pager = read("DYFeedPager")
    assert "jumpToken: jumpToken" in pager and "landscapeHostToken: landscapeHostToken" in pager
    assert "guard !locked, let id, id == currentID" in swift_block(pager, ".onChange(of: scrollID)")
    assert "DDAudioFloor.commit(id, via:" in pager
    assert "scheduleShift()" in pager and "ForEach(slots," in pager
    assert ".scrollDisabled" not in pager and ".onGeometryChange" not in pager
    assert "pinCurrentPage" not in pager and ".onChange(of: generation)" not in pager
    accepted = swift_block(host, "DYOrientationController.shared.enterShort(owner, in: landscapeSession)")
    assert "scrollEndTask?.cancel()" in accepted
    assert "DYPagingSpeedHost.lockForShortEntry(hostToken: owner.token, anchorID: id)" in accepted
    assert "withTransaction" not in accepted and "scrollID =" not in accepted
    assert "generation == dragGeneration" in pager
    bridge = read("DYPagingSpeed")
    assert "!state.locked, state.generation == generation" in swift_block(bridge, "view.didSettle =")
    assert "guard canFinishTurn" in swift_block(bridge, "func tick(_ displayLink:")
    assert "view.cancelPageTurn()" in bridge
    locking = swift_block(bridge, "static func lockForShortEntry")
    assert locking.index("cancelPageTurn()") < locking.index("setShortPagingLocked(true)") < locking.index("DYPagingDelegate.anchor")
    assert "scroll.isScrollEnabled = false" in swift_block(bridge, "func setShortPagingLocked")
    delegate = swift_block(bridge, "final class DYPagingDelegate:")
    assert "reconcileAfterLayout()" not in swift_block(delegate, "func cancelPageTurn()")
    assert "abs(scroll.contentOffset.y - y) > 0.5" in swift_block(delegate, "static func anchor(")

    playback = read("ShortVideoPlayer")
    for callback, loop in (
        ("seamAudio.onBackgroundEnded =", "seamAudio.loopToZero"),
        ("v.onEnd =", "loopVLCToStart(v)"),
        ("endObserver = NotificationCenter.default.addObserver", "loopAVToStart(p)"),
    ):
        ended = swift_block(playback, callback)
        assert ended.index("advanceAfterPlaybackEnd()") < ended.index(loop)
    active_handler = swift_block(playback, ".onChange(of: isActive) { _, active in\n            clearAwaitingAutoAdvance()")
    assert "playbackIsActive = active" in active_handler
    assert "clearAwaitingAutoAdvance()" in swift_block(playback, "private func seekTo(")
    assert "cancelForFullscreen(owner: owner" in swift_block(host, "func shortLandscapeActions(")
    verify_entry_exit_wiring(playback, controller)
    assert "onEnded: autoNext ? onEnded : nil" in read("DouyinFeedView")
    body = swift_block(playback, "struct PlayerPage:")
    assert "DYShortLandscapeOverlay(" in body and "togglePlay: togglePlay" in body
    assert "if shortFullscreen { togglePlay() } else { onDoubleTap?() }" in body
    assert "onContextMenu: shortFullscreen ? nil" in body and "onHorizontalSwipe: !shortFullscreen" in body
    assert "onHorizontalDrag: shortFullscreen ?" in body and "changeSeekGesture(dx, width)" in body
    pinch = swift_block(body, "onPinchEnded:")
    assert pinch.index("if !pinchStartedFullscreen && !shortFullscreen") < pinch.index("applyPinchEnd")
    capsule = swift_block(body, "private var shortCapsule:")
    assert "landscapeSession.shortCapsule(for: shortLandscape.actions.owner, hasInput: shortLandscape.hasInput)" in capsule
    assert "else if shortCapsule?.offered == true" in body and "entryContext" not in body + host
    assert "shortFullscreen" not in swift_block(body, "private var fillsVideoPlane")
    assert "shortFullscreen" not in swift_block(body, "private var displayedVideoScale")
    assert "landscapeZoom.scale" in body and body.count(".offset(x: landscapeZoom.x, y: landscapeZoom.y)") == 2
    zoom_change = swift_block(playback, "private func updateLandscapeZoom(")
    assert "guard canZoomShortFullscreen" in zoom_change and "start.zoom.transformed(" in zoom_change
    assert "landscapeZoom = start.zoom" in zoom_change
    zoom_button = swift_block(playback, "private func resetLandscapeZoom()")
    assert "withAnimation(" in zoom_button and "landscapeZoom = .identity" in zoom_button
    assert "onFullscreenTransform: canZoomShortFullscreen ?" in body
    overlay = read("DYShortLandscapeOverlay")
    assert "DDClockReader(clock: clock)" in overlay and "Task.sleep(for: .seconds(3))" in overlay
    auto_hide = swift_block(overlay, "private var autoHideRevision")
    assert "!dragging && !seeking" in auto_hide and "landscapeSession?.orientation != nil" in auto_hide
    assert '"douyin_danmaku_v1"' in overlay
    assert "video.actions.owner: controls.shown" in overlay
    assert "geometry.size.height / 2 + fitted.height / 2" in overlay and '"全屏观看"' in overlay
    assert '"评论"' not in overlay and "PlayerSurface(" not in overlay
    assert 'Label("还原"' in overlay and "Button(action: resetZoom)" in overlay
    gestures = read("PlayerGestureView")
    transform = swift_block(gestures, "final class FullscreenTransformRecognizer:")
    claim = swift_block(transform, "override func touchesBegan")
    assert claim.index("claim?()") < claim.index("state = .began")
    assert "touchesInSequence.count >= 2" in claim and "samplePair() / startingDistance" in transform
    assert "gesture.centroid" in swift_block(gestures, "@objc func handleFullscreenTransform(")
    verify_device_fix_wiring(playback, controller, host)
    print("PASS short-landscape host, rotation trace, player, pager, zoom and reactive capsule wiring")


def verify_device_fix_wiring(playback, controller, host):
    debug_controller = (SOURCES / "DYLandscapeFullscreen.swift").read_text()
    debug_playback = (SOURCES / "ShortVideoPlayer.swift").read_text()
    debug_host = (SOURCES / "DYRecommendFeedHost.swift").read_text()
    probe = swift_block(debug_controller, "private final class DYShortRotationFrameProbe")
    assert "CADisplayLink" in probe and "CACurrentMediaTime()" in probe
    assert "gap > 0.033" in probe and ".now() + .seconds(1)" in swift_block(probe, "func effective(")
    assert all(field in probe for field in ("tap=", "request=", "effective=", "overlayShown", "overlayHidden", "maxGapMs=", "over33ms="))
    assert "startShortRotation(entering: true" in debug_host
    assert "startShortRotation(entering: false" in swift_block(debug_controller, "func pressBack(")
    assert "shortRotationRequest(request, in: session)" in swift_block(debug_controller, "private func issue(")
    assert "shortRotationEffective(effective, in: session)" in swift_block(debug_controller, "private func geometryDidChange(")
    assert "shortOverlayChanged(visible: true" in debug_playback and "shortOverlayChanged(visible: false" in debug_playback
    assert not any(token in controller + playback + host for token in
                   ("DYShortRotationFrameProbe", "DDLAND short-frames", "startShortRotation(", "shortOverlayChanged("))

    chrome = swift_block(controller, "private func reconcileShortChrome(")
    assert "transition?.animate(alongsideTransition: nil" in chrome and "shortChromeFallback = Task" in chrome
    desired = swift_block(controller, "private func desiredShortChrome(")
    assert "session.displaysFullscreen(" in desired and "effectiveGeometry.interfaceOrientation.isLandscape" in desired
    assert "weak var probe: DYShortRotationFrameProbe?" in probe and "CADisplayLink(target: target" in probe
    assert "shortFrameProbe?.failure(generation: request.generation)" in debug_controller
    assert 'shortFrameProbe?.finishEntry(reason: "exit")' in debug_controller
    assert "reconcileShortChrome(in: session)" in swift_block(controller, "private func geometryDidChange(")
    assert "reconcileShortChrome(" not in swift_block(controller, "private func issue(")
    assert "shortChromeOwner == session.shortPagingOwner" in swift_block(controller, "private func shouldSample(")
    assert "if showsShortChrome {" in playback
    assert "shortChromeOwner" in swift_block(host, "var hidesShortChrome")
    assert "@MainActor @Observable\nfinal class DYLandscapeSession" in controller
    assert "fileprivate(set) var allowsShortEntry = false" in controller
    capsule = swift_block(controller, "func shortCapsule(")
    assert "registration.shortContext(for: owner)" in capsule and "allowsEntry: allowsShortEntry" in capsule
    cover = swift_block(controller, "private struct DYLandscapeCoverPresentation")
    assert "coverPresentationDidDismiss(in: session)" in swift_block(cover, "let dismissed =")
    assert ".onChange(of: shortCapsuleTrace, initial: true)" in debug_playback
    assert "DDLAND short-capsule" in debug_controller and "shortCapsuleChanged" not in controller + playback
    trace = swift_block(debug_controller, "static func shortCapsuleChanged(")
    assert all(f"{component}=" in trace for component in ("presentationsCovered", "tokenCovered", "coverHold", "uikitPresented"))
    for method in ("private func modeChanged()", "func bind(", "func hingeChanged("):
        assert "refreshShortEntryAvailability(in: session)" in swift_block(controller, method)


if __name__ == "__main__":
    run_policy()
    verify_wiring()
