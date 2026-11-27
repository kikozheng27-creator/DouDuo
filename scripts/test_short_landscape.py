#!/usr/bin/env python3
"""Exercise short-video rotation, pager ownership, the comment drawer, and portrait presentation."""
import argparse
from pathlib import Path
import re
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
    precondition(button.beginShortPresentation(invalid, scene: scene) == .none)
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

func status(_ state: Coordinator, _ intent: DYShortLandscapePresentationIntent,
            scene currentScene: UUID = scene, owner currentOwner: Owner? = owner,
            portrait: Bool, idle: Bool = true) -> DYShortLandscapePresentationIntent.Status {
    intent.status(scene: currentScene, currentOwner: currentOwner, exit: state.shortPresentationExit,
                  actualPortrait: portrait, presenterIdle: idle)
}

var sharing = landscape()
let firstShare = request(sharing.beginShortPresentation(owner, scene: scene), .portrait)
let staleIntent = sharing.shortPresentationExit!.intent
let shareRequest = request(sharing.beginShortPresentation(owner, scene: scene), .portrait)
let intent = sharing.shortPresentationExit!.intent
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
consumed.clearShortPresentation(intent)
precondition(status(consumed, intent, portrait: true) == .invalid)
_ = request(press(&sharing), .landscape(.right))
precondition(status(sharing, intent, portrait: true) == .invalid)

var failedShare = landscape()
let returning = request(failedShare.beginShortPresentation(owner, scene: scene), .portrait)
let cancelledIntent = failedShare.shortPresentationExit!.intent
precondition(fail(&failedShare, returning, actual: .landscape(.right)) == .refreshMask(retryAt: 2.5))
precondition(status(failedShare, cancelledIntent, portrait: false) == .invalid)
precondition(observe(&failedShare, .portrait) == .portraitSettled)
precondition(status(failedShare, cancelledIntent, portrait: true) == .invalid)

var interruptedShare = landscape()
_ = request(interruptedShare.beginShortPresentation(owner, scene: scene), .portrait)
let interruptedIntent = interruptedShare.shortPresentationExit!.intent
precondition(interruptedShare.contextChanged(newItem) == .none)
precondition(status(interruptedShare, interruptedIntent, portrait: true) == .invalid)

// The drawer is owned by the current short video and does not affect its rotation or lock.
var drawerState = landscape()
let drawerRotation = drawerState.rotation
let drawerResolution = drawerState.shortEntryResolution
for staleOwner in [wrongID, wrongHost, wrongKind] {
    drawerState.openShortDrawer(for: staleOwner)
    precondition(drawerState.shortDrawer == nil)
}
drawerState.openShortDrawer(for: owner)
let firstDrawer = drawerState.shortDrawer!
precondition(firstDrawer.owner == owner)
precondition(drawerState.rotation == drawerRotation && drawerState.shortEntryResolution == drawerResolution)
precondition(drawerState.shortPagingOwner == owner && drawerState.displaysFullscreen(owner))
precondition(drawerState.pressBack(wrongHost) == .none && drawerState.shortDrawer == firstDrawer)
precondition(drawerState.pressBack(owner) == .none && drawerState.shortDrawer == nil, "Back closes drawer first")
precondition(drawerState.rotation == drawerRotation && drawerState.shortPagingOwner == owner)
drawerState.openShortDrawer(for: owner)
precondition(drawerState.shortDrawer != firstDrawer, "each opening has its own identity")
precondition(drawerState.beginShortPresentation(owner, scene: scene, from: firstDrawer) == .none,
             "a callback from an earlier opening must die even if the item matches")
precondition(drawerState.closeShortDrawer(for: owner))
_ = request(drawerState.pressBack(owner), .portrait)
drawerState.openShortDrawer(for: owner)
precondition(drawerState.shortDrawer == nil, "cannot reopen during the portrait transition")

var flippedDrawer = landscape()
flippedDrawer.openShortDrawer(for: owner)
_ = request(sample(&flippedDrawer, .landscapeRight), .landscape(.left))
precondition(flippedDrawer.shortDrawer == nil && flippedDrawer.shortPagingOwner == owner,
             "landscape flip drops the drawer without releasing the pager")
precondition(observe(&flippedDrawer, .landscape(.left)) == .none)
var observedFlip = landscape()
observedFlip.openShortDrawer(for: owner)
precondition(observe(&observedFlip, .landscape(.left)) == .refreshMask(retryAt: nil))
precondition(observedFlip.shortDrawer == nil && observedFlip.shortPagingOwner == owner)

for exit in ["tap", "back", "item", "host", "cover", "gravity", "programmatic", "reset"] {
    var state = landscape()
    state.openShortDrawer(for: owner)
    let original = state.shortDrawer!
    let panel = DrawerDraftProbe(aweme: .init(id: exit))
    panel.restoreDraft()
    panel.inputFocused = true
    panel.editDraftText("keep \(exit) draft")
    switch exit {
    case "tap": precondition(state.closeShortDrawer(for: original.owner))
    case "back": precondition(state.pressBack(owner) == .none)
    case "item": _ = request(state.contextChanged(newItem), .portrait)
    case "host": _ = request(state.contextChanged(noHost), .portrait)
    case "cover": _ = request(state.setCover(UUID(), presented: true), .portrait)
    case "gravity":
        precondition(sample(&state, .landscapeLeft) == .none)
        _ = request(sample(&state, .portrait), .portrait)
    case "programmatic": _ = request(state.exitShort(owner), .portrait)
    default: state.reset()
    }
    precondition(state.shortDrawer == nil, "drawer must close on \(exit)")
    panel.endPanelSession()
    precondition(!panel.inputFocused)
    let reopened = DrawerDraftProbe(aweme: .init(id: exit))
    reopened.restoreDraft()
    precondition(reopened.draft == panel.draft, "draft must survive \(exit)")
}

// On send the composer clears its text. If a native cover closes it and the send
// then fails definitively, keep the original reply draft without replacing newer text.
let sendingPanel = DrawerDraftProbe(aweme: .init(id: "official-verification"))
sendingPanel.restoreDraft()
let rejectedJob = DYPendingSend(text: "first draft", top: "parent", replyTo: "reply")
let rejectedKey = DYCommentDraftStore.id(sendingPanel.aweme.id, top: rejectedJob.top, to: rejectedJob.replyTo)
sendingPanel.drawerDraftRecovery.restoreRejected(awemeID: sendingPanel.aweme.id, job: rejectedJob, text: " first draft ")
precondition(DYCommentDraftStore.load(rejectedKey) == nil, "an open drawer keeps the failed row")
sendingPanel.endPanelSession()
sendingPanel.drawerDraftRecovery.restoreRejected(awemeID: sendingPanel.aweme.id, job: rejectedJob, text: " first draft ")
precondition(DYCommentDraftStore.load(rejectedKey) == " first draft ", "a rejected send survives native verification")
DYCommentDraftStore.save(rejectedKey, text: "newer draft")
sendingPanel.drawerDraftRecovery.restoreRejected(awemeID: sendingPanel.aweme.id, job: rejectedJob, text: " first draft ")
precondition(DYCommentDraftStore.load(rejectedKey) == "newer draft")

// Send clears the first draft; a new opening sees empty before the send fails.
let firstOpening = DrawerDraftProbe(aweme: .init(id: "late-rejection"))
firstOpening.restoreDraft()
firstOpening.editDraftText("keep my outgoing text")
DYCommentDraftStore.remove(firstOpening.currentDraftKey)
firstOpening.draft = ""
firstOpening.endPanelSession()
let secondOpening = DrawerDraftProbe(aweme: firstOpening.aweme)
secondOpening.restoreDraft()
precondition(secondOpening.draft.isEmpty)
let outgoing = DYPendingSend(text: "keep my outgoing text", top: nil, replyTo: nil)
firstOpening.drawerDraftRecovery.restoreRejected(awemeID: firstOpening.aweme.id, job: outgoing, text: outgoing.text)
secondOpening.endPanelSession()
let thirdOpening = DrawerDraftProbe(aweme: firstOpening.aweme)
thirdOpening.restoreDraft()
precondition(thirdOpening.draft == outgoing.text, "an unedited reopen must not delete a restored draft")
thirdOpening.editDraftText("")
thirdOpening.endPanelSession()
precondition(DYCommentDraftStore.load(firstOpening.currentDraftKey) == nil, "an intentional clear must persist")

let repliesPage = DrawerRepliesProbe()
let parent = DYComment(id: "parent")
let child = DYComment(id: "child")
let previous = DYComment(id: "previous")
repliesPage.isLandscapeDrawer = false
repliesPage.openDrawerReplies(parent, focusComposer: true)
precondition(repliesPage.drawerReplyPage == nil, "portrait must not open a drawer reply page")
repliesPage.isLandscapeDrawer = true
repliesPage.openDrawerReplies(.init(id: "local-pending"), focusComposer: true)
precondition(repliesPage.drawerReplyPage == nil)
repliesPage.selectDrawerReply(previous, parent: "older-thread")
repliesPage.editDraftText("older target draft")
let previousKey = repliesPage.currentDraftKey
repliesPage.openDrawerReplies(parent, focusComposer: false)
let parentKey = repliesPage.currentDraftKey
precondition(repliesPage.replyTo?.id == parent.id && repliesPage.draft.isEmpty && !repliesPage.inputFocused)
repliesPage.editDraftText("parent draft")
repliesPage.tapDrawerComment(child, parent: parent.id)
let childKey = repliesPage.currentDraftKey
precondition(repliesPage.replyTo?.id == child.id && repliesPage.replyParent == parent.id &&
             repliesPage.draft.isEmpty && repliesPage.inputFocused)
repliesPage.editDraftText("child draft")
repliesPage.returnToDrawerComments()
precondition(repliesPage.drawerReplyPage == nil && repliesPage.currentDraftKey == previousKey &&
             repliesPage.draft == "older target draft" && !repliesPage.inputFocused)
repliesPage.tapDrawerComment(parent, parent: nil)
precondition(repliesPage.drawerReplyPage?.parent.id == parent.id && repliesPage.inputFocused &&
             repliesPage.draft == "parent draft" && repliesPage.currentDraftKey == parentKey)
precondition(DYCommentDraftStore.load(childKey) == "child draft")
var drawerCloses = 0
repliesPage.onClose = { drawerCloses += 1 }
repliesPage.tapDrawerBackdrop()
precondition(!repliesPage.inputFocused && drawerCloses == 0 &&
             repliesPage.drawerReplyPage?.parent.id == parent.id && repliesPage.draft == "parent draft",
             "a tap while typing only dismisses the keyboard, even on the Replies page")
repliesPage.tapDrawerBackdrop()
precondition(drawerCloses == 1)
let editor = DrawerRepliesProbe()
editor.selectDrawerReply(parent, parent: nil)
let failedID = "local-failed-edit"
editor.pending[failedID] = .init(text: "failed A", top: parent.id, replyTo: nil, replyTarget: parent)
editor.replies[parent.id] = [.init(id: failedID)]
editor.editDraftText("new B")
editor.editLocal(failedID)
precondition(editor.pending[failedID] != nil && editor.replies[parent.id]?.first?.id == failedID &&
             editor.draft == "new B" && DYCommentDraftStore.load(editor.currentDraftKey) == "new B" &&
             editor.sendErr != nil, "edit must keep the failed row and newer draft for the same target")
editor.selectDrawerReply(child, parent: parent.id)
editor.editLocal(failedID)
precondition(editor.pending[failedID] != nil && editor.replyTo?.id == child.id, "protect saved text for another target")
editor.selectDrawerReply(parent, parent: nil)
editor.editDraftText("")
editor.draft = "visible B"
editor.editLocal(failedID)
precondition(editor.pending[failedID] != nil && editor.draft == "visible B", "protect current text even before it is saved")
editor.editDraftText("")
editor.editLocal(failedID)
precondition(editor.pending[failedID] == nil && editor.replies[parent.id]?.isEmpty == true && editor.draft == "failed A")
draftDefaults.removePersistentDomain(forName: draftSuite)

@MainActor
func verifyReplyPaginationAndReceipts() async {
    let panel = DrawerRepliesProbe()
    let thread = DYComment(id: "thread")
    let a = DYComment(id: "reply-A")
    let b = DYComment(id: "reply-B")
    panel.replies[thread.id] = [.init(id: "local-A"), .init(id: "local-B")]
    panel.openDrawerReplies(thread, focusComposer: false)
    let firstPage = panel.drawerReplyPage!
    panel.bridge.pages = [
        ([a, a], 4, true),       // Pagination wins the race with receipt A.
        ([b, a, b], 4, true),    // Receipt B wins. The server also stalls at cursor 4.
        ([a], 9, true),          // Explicit retry advances beyond the stalled cursor.
        ([a], 0, true),         // Fresh callback returns to an earlier cursor.
    ]
    await panel.loadDrawerReplies(firstPage, expectedCursor: 0)
    precondition(panel.replies[thread.id]?.map(\.id) == ["local-A", "local-B", a.id], "dedupe an individual page")
    panel.replaceLocal("local-A", with: a, top: thread.id)
    panel.replaceLocal("local-B", with: b, top: thread.id)
    precondition(panel.replies[thread.id]?.map(\.id) == [b.id, a.id], "receipt drops the placeholder when the ID is already visible")
    await panel.loadDrawerReplies(firstPage, expectedCursor: 0)
    await panel.loadDrawerReplies(firstPage, expectedCursor: 77)
    precondition(panel.bridge.requests == [0], "a stale cursor must not trigger another fetch")
    panel.returnToDrawerComments()
    panel.openDrawerReplies(thread, focusComposer: false)
    let reopened = panel.drawerReplyPage!
    await panel.loadDrawerReplies(firstPage, expectedCursor: 4)
    precondition(panel.bridge.requests == [0], "a callback from the earlier opening of the same thread is stale")
    await panel.loadDrawerReplies(reopened, expectedCursor: 4)
    precondition(panel.replies[thread.id]?.map(\.id) == [b.id, a.id], "pagination must skip confirmed receipts")
    precondition(panel.replyErr[thread.id] != nil && panel.replyCursor[thread.id] == 4, "stall must offer retry")
    await panel.loadDrawerReplies(reopened, expectedCursor: 4)
    precondition(panel.bridge.requests == [0, 4], "scrolling around a stall must not automatically retry it")
    await panel.loadDrawerReplies(reopened, expectedCursor: 4, retry: true)
    precondition(panel.replyErr[thread.id] == nil && panel.replyCursor[thread.id] == 9)
    await panel.loadDrawerReplies(reopened, expectedCursor: 9)
    precondition(panel.bridge.requests == [0, 4, 4, 9] && panel.replyCursor[thread.id] == 9 &&
                 panel.replyErr[thread.id] != nil, "a cursor cycle must offer retry without going backwards")

    panel.items = [.init(id: "local-top"), .init(id: "top")]
    panel.total = 1
    panel.replaceLocal("local-top", with: .init(id: "top"), top: nil)
    precondition(panel.items.map(\.id) == ["top"] && panel.total == 1, "top-level receipt must not double-count")
    var topRows = panel.items
    DrawerRepliesProbe.appendCommentPage([.init(id: "top"), .init(id: "other"), .init(id: "other")], to: &topRows)
    precondition(topRows.map(\.id) == ["top", "other"])
}

let drawerViewport = CGSize(width: 844, height: 390)
let drawerWidth = DYShortCommentLayout.width(for: drawerViewport.width)
precondition(abs(drawerWidth - 337.6) < 0.001)
for side in [false, true] {
    let minX = side ? drawerWidth : 0
    let maxX = side ? drawerViewport.width : drawerViewport.width - drawerWidth
    for aspect in [16.0 / 9, 9.0 / 16, 2.7] {
        let placement = DYShortCommentLayout.videoPlacement(viewport: drawerViewport, videoAspect: aspect,
                                                           drawerOnLeft: side)
        let fitted = DYVideoFit.contentSize(container: drawerViewport, videoAspect: aspect, fillWidth: false)
        let center = drawerViewport.width / 2 + placement.offset.width
        let halfWidth = fitted.width * placement.scale / 2
        precondition(abs(center - (minX + maxX) / 2) < 0.001 && placement.offset.height == 0)
        precondition(center - halfWidth >= minX - 0.001 && center + halfWidth <= maxX + 0.001)
        if aspect > 1 {
            precondition(abs(center - halfWidth - minX) < 0.001 && abs(center + halfWidth - maxX) < 0.001,
                         "landscape video must touch the screen edge and the drawer edge")
        }
        precondition((aspect < 1 ? placement.scale == 1 : placement.scale < 1) && placement.scale > 0)
    }
}

let keyboardViewport = CGRect(origin: .zero, size: drawerViewport)
func keyboardOverlap(_ frame: CGRect) -> CGFloat {
    DYShortCommentLayout.keyboardOverlap(in: keyboardViewport, frame: frame)
}
precondition(keyboardOverlap(CGRect(x: 0, y: 200, width: 844, height: 190)) == 190)
precondition(keyboardOverlap(CGRect(x: 44, y: 268, width: 756, height: 160)) == 122,
             "a bottom keyboard leaving the side safe areas clear still docks")
precondition(keyboardOverlap(CGRect(x: 0, y: 190, width: 844, height: 100)) == 0,
             "even a wide keyboard that does not reach the bottom must leave the composer home")
precondition(keyboardOverlap(CGRect(x: 20, y: 268, width: 490, height: 160)) == 0,
             "a narrow keyboard does not dock even if it touches the bottom")
precondition(keyboardOverlap(CGRect(x: 0, y: 390, width: 844, height: 190)) == 0)
precondition(keyboardOverlap(CGRect(x: 844, y: 200, width: 300, height: 190)) == 0)
precondition(keyboardOverlap(.null) == 0)
precondition(DYShortCommentLayout.composerLines(aboveKeyboard: 150) == 3)
precondition(DYShortCommentLayout.composerLines(aboveKeyboard: 120) == 2)
precondition(DYShortCommentLayout.composerLines(aboveKeyboard: 60) == 1)
precondition(DYShortCommentLayout.composerTop(viewportHeight: 390, height: 90, overlap: 190, headerBottom: 68) == 110)
precondition(DYShortCommentLayout.composerTop(viewportHeight: 390, height: 90, overlap: 260, headerBottom: 68) == 68,
             "clamp the measured bar below the close button if even the compact bar cannot fit")

var dock = DYShortCommentLayout.KeyboardDock()
dock.frameChanged(overlap: 190)
precondition(dock.dockedOverlap == 0, "a keyboard frame alone must not start a dock")
dock.focusChanged(true)
precondition(dock.dockedOverlap == 190, "focus may start a dock on an already-visible keyboard")
dock.focusChanged(false)
precondition(dock.dockedOverlap == 190, "resigning focus alone must not move the dock")
dock.frameChanged(overlap: 84)
precondition(dock.dockedOverlap == 84, "continue following the keyboard after focus ends")
dock.frameChanged(overlap: 0)
precondition(dock.dockedOverlap == 0)
dock.frameChanged(overlap: 190)
precondition(dock.dockedOverlap == 0, "a fresh dock still needs focus after the keyboard leaves")
dock.focusChanged(true)
dock.frameChanged(overlap: 0)
precondition(dock.dockedOverlap == 0, "invalidated or hidden keyboard sends the composer home even if focused")

@MainActor
func checkDrawerRoutes() {
    for route in ["login", "search", "pickImage", "viewImage", "resend", "delete"] {
        let session = DYLandscapeSession()
        let host = FeedProbe(session: session, token: token)
        host.shortLandscape.visible = true
        host.syncShortContext()
        session.coordinator = landscape()
        session.coordinator.openShortDrawer(for: owner)
        let drawer = session.coordinator.shortDrawer!
        let actions = host.shortLandscapeActions(for: "video")
        actions.present(.comment(.fixture(route)), drawer)
        precondition(session.coordinator.shortDrawer == nil && session.shortPagingOwner == owner)
        precondition(host.shortLandscape.pendingPresentation?.route == .comment(.fixture(route)))
        host.resolveShortPresentation()
        precondition(host.shortLandscape.presented == nil, "never present in landscape")
        precondition(observe(&session.coordinator, .portrait) == .portraitSettled)
        host.resolveShortPresentation()
        precondition(host.shortLandscape.presented == nil, "the exit acknowledgement alone does not imply actual portrait")
        session.isForegroundPortrait = true
        session.isPresenterIdle = false
        host.resolveShortPresentation()
        precondition(host.shortLandscape.presented == nil, "wait for the presenter")
        session.isPresenterIdle = true
        host.resolveShortPresentation()
        let presented = host.shortLandscape.presented!
        precondition(presented.item.id == "video" && presented.route == .comment(.fixture(route)))
        precondition(host.shortLandscape.pendingPresentation == nil && session.shortPresentationExit == nil)
        host.shortLandscape.presented = nil
        host.resolveShortPresentation()
        precondition(host.shortLandscape.presented == nil, "a consumed route cannot fire twice")
    }

    for invalidate in ["item", "host", "scene", "rotation"] {
        let session = DYLandscapeSession()
        let host = FeedProbe(session: session, token: token)
        host.shortLandscape.visible = true
        host.syncShortContext()
        session.coordinator = landscape()
        session.coordinator.openShortDrawer(for: owner)
        host.shortLandscapeActions(for: "video").present(.comment(.fixture("login")), session.coordinator.shortDrawer!)
        switch invalidate {
        case "item": host.currentID = "next"; host.syncShortContext()
        case "host": host.shortHostSelected = false; host.syncShortContext()
        case "scene": session.sceneIdentity = UUID()
        default:
            let exit = session.coordinator.shortPresentationExit!.intent
            _ = fail(&session.coordinator, .init(target: .portrait, generation: exit.exitGeneration), actual: .landscape(.right))
        }
        _ = observe(&session.coordinator, .portrait)
        session.isForegroundPortrait = true
        host.resolveShortPresentation()
        precondition(host.shortLandscape.pendingPresentation == nil && host.shortLandscape.presented == nil,
                     "must invalidate after \(invalidate)")
    }
}
checkDrawerRoutes()

var queued = portrait()
let pager = PagerProbe()
pager.turnState = { (queued.shortPagingOwner?.token == token, queued.shortEntryGeneration) }
pager.turnGeneration = queued.shortEntryGeneration
precondition(pager.canFinishTurn)
_ = request(press(&queued), .landscape(.right))
precondition(!pager.canFinishTurn)
pager.turnGeneration = queued.shortEntryGeneration
precondition(!pager.canFinishTurn)
precondition(observe(&queued, .landscape(.right)) == .none)
queued.openShortDrawer(for: owner)
precondition(queued.shortDrawer != nil && !pager.canFinishTurn)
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
    for drawerOpen in [false, true] {
        if drawerOpen { state.openShortDrawer(for: owner) }
        precondition((state.shortDrawer != nil) == drawerOpen)
        playback.session = state
        playback.reset()
        precondition(!playback.advanceAfterPlaybackEnd() && playback.offlineCalls == 0 &&
                     playback.nextCalls == 0, "\(engine) must loop before trying offline continuation")
    }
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
for exitKind in ["back", "share", "comment", "cover", "context cover"] {
    var state = landscape()
    let cover = UUID()
    switch exitKind {
    case "back": _ = request(state.pressBack(owner), .portrait)
    case "share": _ = request(state.beginShortPresentation(owner, scene: scene), .portrait)
    case "comment":
        state.openShortDrawer(for: owner)
        _ = request(state.beginShortPresentation(owner, scene: scene, from: state.shortDrawer!), .portrait)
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
func verifyUnwrappedShortCover() async throws {
    for pendingChild in [false, true] {
        let session = DYLandscapeSession()
        session.scene = ChromeSceneProbe()
        let host = FeedProbe(session: session, token: owner.token)
        host.shortLandscape.visible = true
        host.syncShortContext()
        session.updateCoordinator { $0 = landscape(); $0.openShortDrawer(for: owner) }
        let page = CapsulePageProbe(actions: host.shortLandscapeActions(for: "video"), session: session)
        AvailabilityAdapter().refreshShortEntryAvailability(in: session)
        let controller = CoverAdapterProbe()
        if pendingChild {
            page.shortLandscape?.actions.present(.comment(.fixture("search")), session.coordinator.shortDrawer!)
            precondition(host.shortLandscape.pendingPresentation != nil)
        }

        // Represents the native verification controller. No SwiftUI cover token or callback.
        controller.presenter = UUID()
        controller.reconcilePresentedCover(in: session)
        precondition(session.coordinator.shortDrawer == nil && session.coordinator.isCovered)
        precondition(session.shortPagingOwner == owner, "keep the pager locked until portrait")
        if !pendingChild { _ = request(controller.effects.last!, .portrait) }
        host.resolveShortPresentation()
        precondition(host.shortLandscape.pendingPresentation == nil, "native cover supersedes a queued route")

        precondition(session.updateCoordinator { observe(&$0, .portrait) } == .portraitSettled)
        session.isForegroundPortrait = true
        precondition(session.shortPagingOwner == nil && page.shortCapsule?.offered == false)
        let firstPoll = session.presentationCheck
        precondition(firstPoll != nil)
        await firstPoll?.value  // Native sheet stays up past settling and through a poll.
        let nextPoll = session.presentationCheck
        precondition(nextPoll != nil, "keep checking the native cover after releasing the rotation owner")
        controller.presenter = nil
        await nextPoll?.value
        precondition(!session.coordinator.isCovered && session.presentationCheck == nil)
        precondition(page.shortCapsule?.offered == true, "same mounted page can enter again after verification")
        host.resolveShortPresentation()
        precondition(host.shortLandscape.presented == nil)
    }
}

@MainActor
func verifyShareWaitsForUIKitDismissal() async {
    let session = DYLandscapeSession()
    let host = FeedProbe(session: session, token: owner.token)
    host.shortLandscape.visible = true
    host.syncShortContext()
    session.coordinator = landscape()
    host.shortLandscapeActions(for: "video").present(.share, nil)
    let intent = host.shortLandscape.pendingPresentation!.intent
    let controller = CoverAdapterProbe()
    controller.presenter = UUID()
    controller.reconcilePresentedCover(in: session)
    precondition(session.updateCoordinator { observe(&$0, .portrait) } == .portraitSettled)
    session.isForegroundPortrait = true
    host.resolveShortPresentation()
    precondition(host.shortLandscape.pendingPresentation?.intent == intent && host.shortLandscape.presented == nil)
    let poll = session.presentationCheck!
    controller.presenter = nil
    await poll.value
    host.resolveShortPresentation()
    precondition(host.shortLandscape.presented?.route == .share && host.shortLandscape.pendingPresentation == nil)
}

@MainActor
func verifyShareExpiresWhilePresenterStaysUp() async throws {
    let session = DYLandscapeSession()
    let host = FeedProbe(session: session, token: owner.token)
    host.shortLandscape.visible = true
    host.syncShortContext()
    session.coordinator = landscape()
    let actions = host.shortLandscapeActions(for: "video")
    actions.present(.share, nil)
    let old = host.shortLandscape.pendingPresentation!.intent
    session.scheduleShortShareExpiry(old, timeout: .milliseconds(20))
    actions.present(.share, nil)
    let intent = host.shortLandscape.pendingPresentation!.intent
    precondition(intent != old)
    try await Task.sleep(for: .milliseconds(35))
    precondition(session.shortPresentationExit?.intent == intent, "old timeout must not clear a replacement")

    let controller = CoverAdapterProbe()
    controller.presenter = UUID()
    controller.reconcilePresentedCover(in: session)
    precondition(session.updateCoordinator { observe(&$0, .portrait) } == .portraitSettled)
    session.isForegroundPortrait = true
    precondition(session.presentationCheck != nil)
    for _ in 0..<120 where session.shortPresentationExit != nil { try await Task.sleep(for: .milliseconds(10)) }
    precondition(session.shortPresentationExit == nil && session.presentationCheck == nil,
                 "a stuck presenter must not keep share or its poll alive")
    controller.reconcilePresentedCover(in: session)
    precondition(session.presentationCheck == nil, "a subsequent refresh must not rearm the share poll")
    host.resolveShortPresentation()
    precondition(host.shortLandscape.pendingPresentation == nil && host.shortLandscape.presented == nil)
}

@MainActor
func verifyPortraitChildRetries() async {
    let session = DYLandscapeSession()
    let host = FeedProbe(session: session, token: token)
    host.shortLandscape.visible = true
    host.syncShortContext()
    session.coordinator = landscape()
    session.coordinator.openShortDrawer(for: owner)
    host.shortLandscapeActions(for: "video").present(.comment(.composer), session.coordinator.shortDrawer)
    precondition(session.updateCoordinator { observe(&$0, .portrait) } == .portraitSettled)
    session.isForegroundPortrait = true
    host.resolveShortPresentation()
    let issued = host.shortLandscape.presented!
    session.isForegroundPortrait = false
    var sceneChecks = 0
    var presenterIdle = false
    let decision = Task {
        await DYShortPortraitActionStatus.waitForDecision(status: {
            sceneChecks += 1
            return host.shortComposerStatus(issued)
        }, presenterIdle: { presenterIdle }, timeout: .seconds(1))
    }
    for _ in 0..<25 where sceneChecks < 2 { try? await Task.sleep(for: .milliseconds(20)) }
    precondition(sceneChecks >= 2, "keep waiting for scene activation")
    session.isForegroundPortrait = true
    for _ in 0..<25 where sceneChecks < 3 { try? await Task.sleep(for: .milliseconds(20)) }
    precondition(sceneChecks >= 3, "keep waiting for UIKit appearance")
    presenterIdle = true
    let ready = await decision.value
    precondition(ready == .present, "resume the action when the original portrait sheet is ready")

    let expired = await DYShortPortraitActionStatus.waitForDecision(status: { .ready }, presenterIdle: { false },
                                                                    timeout: .milliseconds(60))
    precondition(expired == .offerRetry)
    _ = request(press(&session.coordinator), .landscape(.right))
    let stale = await DYShortPortraitActionStatus.waitForDecision(status: { host.shortComposerStatus(issued) },
                                                                  presenterIdle: { true })
    precondition(stale == .dismiss, "never deliver an action from an older entry")
}

@MainActor
func verifyDrawerSendAndCache() {
    let session = DYLandscapeSession()
    session.coordinator = landscape()
    session.coordinator.openShortDrawer(for: owner)
    let first = DrawerRouteProbe(session: session, drawer: session.coordinator.shortDrawer!)
    let delivered = first.mergeCacheAfterDrawerSend()!
    let delivery = first.beginCommentDelivery(onAbandoned: {})!
    first.requestPortrait(.fixture("image"))
    precondition(first.routes.isEmpty)
    precondition(session.coordinator.closeShortDrawer(for: owner))
    first.drawerDraftRecovery.close()
    session.coordinator.openShortDrawer(for: owner)
    let second = DrawerRouteProbe(session: session, drawer: session.coordinator.shortDrawer!)
    second.requestPortrait(.fixture("search"))
    precondition(second.routes.isEmpty && second.beginCommentDelivery(onAbandoned: {}) == nil,
                 "a reopen shares the in-flight owner")

    let cache = DYCommentMemory.shared, id = first.aweme.id
    let revision = cache.revision(for: id)
    let a = DYComment(id: "A"), b = DYComment(id: "B"), reply = DYComment(id: "B-reply")
    let optimistic = DYComment(id: "local-A")
    var portrait = DYCommentMemory.Entry(items: [b, optimistic], cursor: 17, hasMore: true, total: 1,
                                         replies: [b.id: [reply]], replyCursor: [b.id: 9], replyMore: [:],
                                         digged: [b.id], diggShown: [b.id: 3], topID: b.id)
    cache.put(id, portrait, revision: revision)
    delivered(a, optimistic.id, nil)
    delivered(a, optimistic.id, nil)
    precondition(cache.take(id)?.items.map(\.id) == [b.id, a.id], "replace local A exactly once and keep B")
    precondition(cache.take(id)?.total == 2 && cache.revision(for: id) === revision)
    // An already-open portrait panel saves B and a new row from its older snapshot.
    portrait.items = [b, DYComment(id: "C")]
    cache.put(id, portrait, revision: revision)
    let merged = cache.take(id)!
    precondition(merged.items.map(\.id) == [a.id, b.id, "C"], "portrait save must keep A and B")
    precondition(merged.replies[b.id]?.map(\.id) == [reply.id] && merged.replyCursor[b.id] == 9 &&
                 merged.cursor == 17 && merged.topID == b.id && merged.diggShown[b.id] == 3)
    let lateReply = DYComment(id: "late-reply")
    delivered(lateReply, "local-reply", b.id)
    delivered(lateReply, "local-reply", b.id)
    precondition(cache.take(id)?.replies[b.id]?.map(\.id) == [lateReply.id, reply.id] && cache.take(id)?.total == 2)
    delivered(DYComment(id: "C-reply"), "local-C-reply", "C")
    precondition(cache.take(id)?.replies["C"]?.map(\.id) == ["C-reply"] && cache.take(id)?.replyMore["C"] == true,
                 "a late receipt is not the entire reply list for an unopened thread")
    delivery.finish()
    second.requestPortrait(.fixture("search"))
    precondition(second.routes == [.fixture("search")])
}

@MainActor
func verifyStalledDrawerSend() async throws {
    for exit in ["timeout", "item", "detach", "unbind"] {
        let session = DYLandscapeSession()
        let host = FeedProbe(session: session, token: owner.token)
        host.shortLandscape.visible = true
        host.syncShortContext()
        session.coordinator = landscape()
        session.coordinator.openShortDrawer(for: owner)
        let first = DrawerRouteProbe(session: session, drawer: session.coordinator.shortDrawer!)
        let key = "local-stalled"
        first.pending[key] = .init(text: "outgoing", top: nil, replyTo: nil)
        var commits = 0
        let inFlight = Task { await first.deliver(key, onDelivered: { _, _, _ in commits += 1 }) }
        for _ in 0..<30 where first.bridge.receipt == nil { try await Task.sleep(for: .milliseconds(2)) }
        precondition(first.bridge.receipt != nil && first.sending && session.isShortCommentSending(for: owner))
        switch exit {
        case "item": host.currentID = "next"; host.syncShortContext()
        case "detach": host.shortLandscape.visible = false; host.syncShortContext()
        case "unbind": session.abandonShortCommentSends()
        default:
            for _ in 0..<30 where first.sending { try await Task.sleep(for: .milliseconds(10)) }
        }
        precondition(!first.sending && !session.isShortCommentSending(for: owner), "release stalled lock on \(exit)")
        if case .unknown = first.pending[key]?.state {} else { preconditionFailure("abandon must mark unconfirmed") }
        session.coordinator.openShortDrawer(for: owner)
        let second = first.beginCommentDelivery(onAbandoned: {})!
        first.sending = true
        first.bridge.receipt?.resume(returning: .init(id: "old-server"))
        await inFlight.value
        precondition(commits == 0 && first.sending && second.isCurrent(), "late receipt cannot affect the new send")
        second.finish()
    }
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

@MainActor
func verifyDrawerCancelsRecognizedGestures() {
    let page = BoostPageProbe()
    let coordinator = GestureCoordinatorProbe(parent: page.actions)
    let hold = UILongPressGestureRecognizer()
    let pan = UIPanGestureRecognizer()
    let transform = FullscreenTransformRecognizer()
    coordinator.long = hold
    coordinator.pan = pan
    coordinator.fullscreenTransform = transform
    coordinator.view?.gestureRecognizers = [hold, pan, transform]
    let scroll = UIScrollView()
    scroll.isScrollEnabled = false
    coordinator.view?.superview = scroll
    coordinator.parent.allowsGesture = { coordinator.parent.gesturesEnabled }
    var seeks = 0, zoomCommits = 0
    coordinator.parent.onSeekEnded = { seeks += 1 }
    coordinator.parent.onFullscreenTransform = { _, _, _ in zoomCommits += 1 }

    hold.state = .began
    coordinator.handleLong(hold)
    precondition(coordinator.longActive && page.starts == 1)
    coordinator.parent.gesturesEnabled = false
    pan.state = .ended
    coordinator.handlePan(pan)
    precondition(seeks == 0, "an already queued pan cannot commit after the drawer opens")
    coordinator.updateInteractionMode()
    precondition(!coordinator.longActive && !hold.isEnabled && !pan.isEnabled && !transform.isEnabled)
    precondition(!scroll.panGestureRecognizer.isEnabled, "canceling hold must not unlock the outer pager")

    coordinator.parent.gesturesEnabled = true
    coordinator.updateInteractionMode()
    precondition(hold.isEnabled && pan.isEnabled && transform.isEnabled)
    coordinator.handlePan(pan)
    precondition(seeks == 1)
    coordinator.claimFullscreenTransform()
    coordinator.parent.gesturesEnabled = false
    transform.state = .ended
    coordinator.handleFullscreenTransform(transform)
    coordinator.updateInteractionMode()
    precondition(zoomCommits == 0 && !coordinator.ownsFullscreenTransform && !transform.isEnabled)
}

await verifyLayoutReconcile()
await verifyDeferredChrome()
verifyFullscreenBoostArbitration()
verifyDrawerCancelsRecognizedGestures()
verifyZoom()
verifyCapsuleAvailability()
try await verifyLatePresentationDismissal()
try await verifyUnwrappedShortCover()
await verifyShareWaitsForUIKitDismissal()
try await verifyShareExpiresWhilePresenterStaysUp()
await verifyPortraitChildRetries()
await verifyReplyPaginationAndReceipts()
verifyDrawerSendAndCache()
try await verifyStalledDrawerSend()
await verifyCancelledEOF()
await verifyDeniedEntryAndReentrantEOF()
await verifyHostTurnAndWaiters()
'''


def read(name):
    return release_source((SOURCES / f"{name}.swift").read_text())


def run_policy(mutation_check=False):
    playback = read("ShortVideoPlayer")
    host = read("DYRecommendFeedHost")
    controller = read("DYLandscapeFullscreen")
    overlay = read("DYShortLandscapeOverlay")
    panel = swift_block(read("DouyinFeedView"), "struct DYCommentPanel: View")
    draft_store = swift_block(read("DYCommentPending"), "enum DYCommentDraftStore").replace("= .standard", "= draftDefaults")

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
        ("func presentationStatus(_ intent: DYShortLandscapePresentationIntent, currentOwner: Owner?) -> DYShortLandscapePresentationIntent.Status",
         "func presentationStatus("),
        ("func clearShortPresentation(_ intent: DYShortLandscapePresentationIntent)", "func clearShortPresentation("),
        ("func shortDrawer(for owner: Owner) -> DYShortLandscapeDrawer?", "func shortDrawer("),
        ("var needsPresentationPolling: Bool", "var needsPresentationPolling:"),
        ("func scheduleShortShareExpiry(_ intent: DYShortLandscapePresentationIntent, timeout: Duration = .milliseconds(650))",
         "func scheduleShortShareExpiry("),
        ("func isShortCommentSending(for owner: Owner) -> Bool", "func isShortCommentSending("),
        ("func beginShortCommentSend(from drawer: DYShortLandscapeDrawer, timeout: Duration = .milliseconds(150), onAbandoned: @escaping () -> Void) -> UUID?",
         "func beginShortCommentSend("),
        ("func isCurrentShortCommentSend(for owner: Owner, generation: UUID) -> Bool", "func isCurrentShortCommentSend("),
        ("func endShortCommentSend(for owner: Owner, generation: UUID, abandoned: Bool = false)", "func endShortCommentSend("),
        ("func abandonShortCommentSend(for owner: Owner)", "func abandonShortCommentSend(for owner:"),
        ("func abandonShortCommentSends()", "func abandonShortCommentSends("),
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
        ("var shortPresentationStatus: DYShortLandscapePresentationIntent.Status?", "private var shortPresentationStatus:"),
        ("func invalidateShortPresentation()", "private func invalidateShortPresentation()"),
        ("func resolveShortPresentation()", "private func resolveShortPresentation()"),
        ("func shortComposerStatus(_ presentation: DYShortLandscapeHostState.Presented) -> DYShortPortraitActionStatus",
         "private func shortComposerStatus("),
    )
    # The fixture is a reference type, so Swift requires explicit capture for the escaping actions.
    actions = method(host, "func shortLandscapeActions(for id: String) -> DYShortLandscapeActions", "func shortLandscapeActions(")
    for label in ("enter", "pendingAdvance"):
        actions = actions.replace(f"{label}: {{", f"{label}: {{ [self] in")
    actions = actions.replace("present: { route, drawer in", "present: { [self] route, drawer in")
    turn_body = swift_block(read("DYPagingSpeed"), "private var canFinishTurn")
    paging_body = swift_block(playback, "private var ownsShortPaging")
    fullscreen_body = swift_block(playback, "private var shortFullscreen")
    deliver = method(panel, "func deliver(_ localID: String, onRejected: ((DYPendingSend) -> Void)? = nil, onDelivered: ((DYComment, String, String?) -> Void)? = nil) async",
                     "private func deliver(").replace("onAbandoned: {", "onAbandoned: { [self] in")
    fixtures = f'''
extension Coordinator {{ var orientation: DYLandscapeSide? {{ rotation.orientation }} }}

let draftSuite = "ShortLandscapeTest." + UUID().uuidString
let draftDefaults = UserDefaults(suiteName: draftSuite)!
enum DYCommentDraftStore {{{draft_store}}}
struct CommentID {{ let id: String }}
typealias DYImageXUploadResult = String
struct DYCommentImageDraft {{ let data = Data(); let fileName = ""; let measured = "" }}
struct DYPendingSend {{
    static func isLocal(_ id: String) -> Bool {{ id.hasPrefix("local-") }}
    enum State {{ case sending, unknown(String), failed(String) }}
    let text: String
    let top: String?
    let replyTo: String?
    var imageDraft: DYCommentImageDraft? = nil
    var uploaded: String? = nil
    var replyTarget: DYComment? = nil
    var state = State.sending
}}
@MainActor
final class DYShortCommentDraftRecovery {{{swift_block(read("DouyinFeedView"), "final class DYShortCommentDraftRecovery")}}}
@MainActor
final class DrawerDraftProbe {{
    let aweme: CommentID
    var replyTo: CommentID?
    var replyParent: String?
    var draftKey: String?
    var draft = ""
    var inputFocused = false
    let isLandscapeDrawer = true
    let drawerDraftRecovery = DYShortCommentDraftRecovery()
    init(aweme: CommentID) {{ self.aweme = aweme }}
    {method(panel, "var currentDraftKey: String", "private var currentDraftKey:")}
    {method(panel, "func restoreDraft()", "private func restoreDraft()")}
    {method(panel, "func endPanelSession()", "private func endPanelSession()")}
    {method(panel, "func editDraftText(_ text: String)", "private func editDraftText(")}
}}

struct DYComment {{ let id: String; var parent: String? = nil; var text = "" }}
enum DYShortCommentLayout {{{swift_block(overlay, "enum DYShortCommentLayout")}}}

@MainActor
final class DrawerRepliesProbe {{
    struct DrawerReplyPage {{{swift_block(panel, "private struct DrawerReplyPage")}}}
    final class Bridge {{
        var requests: [Int] = []
        var pages: [([DYComment], Int, Bool)] = []
        func fetchReplies(_ id: String, commentID: String, cursor: Int) async throws -> (items: [DYComment], cursor: Int, hasMore: Bool) {{
            requests.append(cursor)
            return pages.removeFirst()
        }}
    }}
    let bridge = Bridge()
    let aweme = CommentID(id: "drawer-replies-test")
    var isLandscapeDrawer = true
    let replyAutoKeyboard = true
    var inputFocused = false
    var onClose: (() -> Void)?
    var drawerReplyPage: DrawerReplyPage?
    var expandedActionsID: String?
    var replyTo: DYComment?
    var replyParent: String?
    var draftKey: String?
    var draft = ""
    var pending: [String: DYPendingSend] = [:]
    var items: [DYComment] = []
    var replies: [String: [DYComment]] = [:]
    var total = 0
    var imageDraft: DYCommentImageDraft?
    var imageUploaded: DYImageXUploadResult?
    var sendErr: String?
    var replyCursor: [String: Int] = [:]
    var replyMore: [String: Bool] = [:]
    var replyLoading: Set<String> = []
    var replyErr: [String: String] = [:]
    var drawerRequestedReplyCursors: [String: Set<Int>] = [:]
    {method(panel, "var currentDraftKey: String", "private var currentDraftKey:")}
    {method(panel, "func openDrawerReplies(_ parent: DYComment, focusComposer: Bool)", "private func openDrawerReplies(")}
    {method(panel, "func returnToDrawerComments()", "private func returnToDrawerComments(")}
    {method(panel, "func selectDrawerReply(_ comment: DYComment?, parent: String?)", "private func selectDrawerReply(")}
    {method(panel, "func tapDrawerComment(_ comment: DYComment, parent: String?)", "private func tapDrawerComment(")}
    {method(panel, "func dismissDrawerKeyboard() -> Bool", "private func dismissDrawerKeyboard(")}
    {method(panel, "func tapDrawerBackdrop()", "private func tapDrawerBackdrop(")}
    {method(panel, "func editDraftText(_ text: String)", "private func editDraftText(")}
    {method(panel, "func editLocal(_ localID: String)", "private func editLocal(")}
    {method(panel, "func removeLocal(_ localID: String)", "private func removeLocal(")}
    {method(panel, "func replaceLocal(_ localID: String, with c: DYComment, top: String?)", "private func replaceLocal(")}
    {method(panel, "static func confirmLocal(_ localID: String, with comment: DYComment, in rows: inout [DYComment]) -> Bool",
            "private static func confirmLocal(")}
    {method(panel, "static func appendCommentPage(_ page: [DYComment], to rows: inout [DYComment])",
            "private static func appendCommentPage(")}
    {method(panel, "func loadReplies(_ c: DYComment) async", "private func loadReplies(")}
    {method(panel, "func loadDrawerReplies(_ page: DrawerReplyPage, expectedCursor: Int, retry: Bool = false) async",
            "private func loadDrawerReplies(")}
}}
@MainActor
final class DYCommentMemory {{{swift_block(read("DouyinFeedView"), "final class DYCommentMemory")}}}
struct DYCommentDeliveryLease {{{swift_block(read("DouyinFeedView"), "struct DYCommentDeliveryLease")}}}
struct DYLoginExpired: Error {{}}
struct DYCommentUnconfirmed: Error {{ let message: String }}
enum DYError: Error {{ case bad(String) }}
enum DYNative {{
    static let enabled = false
    static let writeEnabled = false
}}

@MainActor
final class DrawerSendBridge {{
    let signReady = true
    var receipt: CheckedContinuation<DYComment, Never>?
    func publishComment(_ id: String, text: String, replyID: String?, replyToReplyID: String?, image: String?) async throws -> DYComment {{
        await withCheckedContinuation {{ receipt = $0 }}
    }}
    func uploadCommentImage(_ data: Data, fileName: String, measured: String) async throws -> String {{ "" }}
}}

@MainActor
final class DrawerRouteProbe {{
    let aweme = CommentID(id: "video")
    let landscapeSession: DYLandscapeSession?
    let landscapeDrawer: DYShortLandscapeDrawer?
    let isLandscapeDrawer = true
    var sending = false
    let bridge = DrawerSendBridge()
    var pending: [String: DYPendingSend] = [:]
    var total = 0
    var sendErr: String?
    enum ComposerAction {{ case login }}
    func presentComposerAction(_ action: ComposerAction) {{ preconditionFailure("unexpected login") }}
    func replaceLocal(_ localID: String, with comment: DYComment, top: String?) {{}}
    func waitForSigning() {{}}
    var inputFocused = true
    var routes: [CommentRoute] = []
    var presentFromDrawer: ((CommentRoute) -> Void)? {{ {{ [self] in routes.append($0) }} }}
    let drawerDraftRecovery = DYShortCommentDraftRecovery()
    init(session: DYLandscapeSession, drawer: DYShortLandscapeDrawer) {{
        landscapeSession = session
        landscapeDrawer = drawer
    }}
    {method(panel, "var drawerChildBlocked: Bool", "private var drawerChildBlocked:")}
    {method(panel, "func beginCommentDelivery(onAbandoned: @escaping () -> Void) -> DYCommentDeliveryLease?", "private func beginCommentDelivery(")}
    {method(panel, "func requestPortrait(_ request: CommentRoute)", "private func requestPortrait(")}
    {method(panel, "func mergeCacheAfterDrawerSend() -> ((DYComment, String, String?) -> Void)?", "private func mergeCacheAfterDrawerSend(")}
    {deliver}
}}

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
    var shortPresentationExit: Coordinator.ShortPresentationExit? {{ coordinator.shortPresentationExit }}
    var sceneIdentity = UUID()
    private var presenterIdle = true
    var isPresenterIdle: Bool {{
        get {{ presenterIdle && !coordinator.isCovered }}
        set {{ presenterIdle = newValue }}
    }}
    private struct ShortCommentSend {{{swift_block(controller, "private struct ShortCommentSend")}}}
    private var shortCommentSends: [Owner: ShortCommentSend] = [:]
    var shortShareExpiry: Task<Void, Never>?
    var shortShareDeadline: ContinuousClock.Instant?
    var isForegroundPortrait = false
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
enum CommentRoute: Equatable {{ case composer, viewImage, fixture(String) }}
enum DYShortLandscapePresentation: Equatable {{ case share, comment(CommentRoute) }}
enum ScenePhase {{ case active, background }}
typealias DouyinBridge = Bridge
typealias DYAweme = Item
enum DYShortLandscapeHostState {{
    struct PendingPresentation {{{swift_block(host, "struct PendingPresentation")}}}
    struct Presented: Identifiable {{{swift_block(host, "struct Presented:")}}}
}}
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
    {method(controller,
            "func exitShortForPresentation(_ owner: Owner, in session: DYLandscapeSession, from drawer: DYShortLandscapeDrawer?, onAccepted: (DYShortLandscapePresentationIntent) -> Void)",
            "func exitShortForPresentation(")}
    func apply(_ effect: Coordinator.Effect, in session: DYLandscapeSession, reason: String) {{}}
    func refreshForeground() {{}}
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
        var pendingPresentation: DYShortLandscapeHostState.PendingPresentation?
        var presented: DYShortLandscapeHostState.Presented?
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
    var shortScenePhase = ScenePhase.active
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
        source = fixtures + HARNESS + review_fixtures(playback, controller, method)
        main.write_text(source)
        policy = SOURCES / "DYLandscapePolicy.swift"
        subprocess.run(["swiftc", str(policy), str(SOURCES / "DYVideoFit.swift"), str(main), "-o", str(binary)], check=True)
        subprocess.run([str(binary)], check=True, cwd=folder, timeout=15)
        if mutation_check:
            verify_policy_mutations(folder, policy.read_text(), source)
    print("PASS short-landscape policy, P2a regressions, drawer lifecycle, draft persistence and portrait intents")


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
        ("func updateInteractionMode()", "func updateInteractionMode()"),
        ("func updateFullscreenTransformMode()", "func updateFullscreenTransformMode()"),
        ("func restoreAfterPinch()", "private func restoreAfterPinch()"),
        ("func handlePan(_ g: UIPanGestureRecognizer)", "@objc func handlePan("),
        ("func handleFullscreenTransform(_ gesture: FullscreenTransformRecognizer)", "@objc func handleFullscreenTransform("),
    )
    return f'''
class UIView {{
    var bounds = CGRect(x: 0, y: 0, width: 400, height: 200)
    var superview: UIView?
    var window: UIView?
    var isUserInteractionEnabled = true
    var gestureRecognizers: [UIGestureRecognizer]?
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
final class UIPanGestureRecognizer: UIGestureRecognizer {{
    func translation(in view: UIView?) -> CGPoint {{ .zero }}
    func velocity(in view: UIView?) -> CGPoint {{ .zero }}
}}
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
    var isScrollEnabled = true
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
    var effects: [Coordinator.Effect] = []
    private weak var session: DYLandscapeSession?
    func presentedController(in session: DYLandscapeSession) -> UUID? {{ presenter }}
    func presentationChain(startingAt first: UUID?) -> [UUID] {{ first.map {{ [$0] }} ?? [] }}
    func apply(_ effect: Coordinator.Effect, in session: DYLandscapeSession, reason: String) {{
        effects.append(effect)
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
    var gesturesEnabled = true
    var allowsGesture: () -> Bool = {{ true }}
    var onBandSeekChanged: ((CGFloat) -> Void)?
    var onBandSeekEnded: () -> Void = {{}}
    var onBandSeekCancelled: () -> Void = {{}}
    var onHorizontalDrag: ((CGFloat, CGFloat) -> Void)?
    var onHorizontalDragEnd: ((CGFloat, CGFloat, CGFloat, Bool) -> Void)?
    var onHorizontalSwipe: ((Bool) -> Void)?
    var onSeekBegan: () -> Void = {{}}
    var onSeekChanged: (CGFloat, CGFloat) -> Void = {{ _, _ in }}
    var onSeekEnded: () -> Void = {{}}
}}
final class GestureCoordinatorProbe {{
    var parent: GestureActionsProbe
    let view: UIView? = UIView()
    var long: UILongPressGestureRecognizer?
    var pan: UIPanGestureRecognizer?
    var pinch: UIGestureRecognizer?
    var fullscreenTransform: FullscreenTransformRecognizer?
    var interactionEnabled = true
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
    assert "|| rotatesAwayFromDrawer" in session_update
    zoom_reset = swift_block(playback, ".onReceive(DYLandscapeSession.shortExitRequested)")
    assert "transaction.disablesAnimations = true" in zoom_reset
    exit_transaction = swift_block(zoom_reset, "withTransaction(transaction)")
    assert "landscapeZoom = .identity" in exit_transaction and "fitsShortDrawer = false" in exit_transaction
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
    actual = swift_block(controller, "func presentationStatus(")
    assert "effectiveGeometry.interfaceOrientation == .portrait" in swift_block(controller, "var isForegroundPortrait:")
    assert "actualPortrait: isForegroundPortrait" in actual and "presenterIdle: isPresenterIdle" in actual
    share = swift_block(controller, "func exitShortForPresentation(")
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
    assert "shortShareScreen(for:" in swift_block(host, "func withShortLandscape<")
    share_screen = swift_block(host, "private func shortShareScreen(")
    assert "DYForwardScreen(item: item, fromOfflineLibrary: playback.inLibrary," in share_screen
    assert "onlineActionsAllowed: playback.onlineActionsAllowed" in share_screen
    resolve = swift_block(host, "private func resolveShortPresentation")
    assert resolve.index("invalidateShortPresentation()") < resolve.index("shortLandscape.presented =")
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
    assert "PlayerSurface(" not in overlay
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


def verify_drawer_wiring(overrides=None):
    def source(name):
        return overrides[name] if overrides and name in overrides else read(name)

    overlay = source("DYShortLandscapeOverlay")
    controls = swift_block(overlay, "struct DYShortLandscapeOverlay: View")
    assert controls.index('button(video.collected') < controls.index('button("评论"') < controls.index('button("分享"')
    assert "DYFormat.count(video.item.stats.comment)" in controls
    assert "width: drawerWidth" in controls and ".opacity(drawer == nil ? 1 : 0)" in controls
    assert "if drawer == nil, zoomed" in controls
    assert ".ignoresSafeArea(.keyboard)" in controls
    assert "drawer == nil" in swift_block(controls, "private var autoHideRevision:")
    assert ".allowsHitTesting(drawer == nil)" in controls and ".onChange(of: drawer) { controls.show() }" in controls

    drawer = swift_block(overlay, "private struct DYShortCommentDrawer:")
    assert "DYCommentPanel(bridge: video.actions.bridge, aweme: video.item" in drawer
    assert "drawerWidth: width, drawerSafeInsets: safeInsets" in drawer
    assert "douyin.landscape.commentDrawer" in drawer
    assert "presentFromDrawer: { video.actions.present(.comment($0), drawer) }" in drawer
    for forbidden in ("showComments", "dyCommentVideoFrame", "DYCommentStage", "fullScreenCover", ".sheet(",
                      "PlayerSurface", "landscapeZoom", ".scrollDisabled"):
        assert forbidden not in drawer

    player = swift_block(source("ShortVideoPlayer"), "struct PlayerPage:")
    assert "drawerWidth: DYShortCommentLayout.width(for: viewport.size.width)" in player
    layout = swift_block(overlay, "enum DYShortCommentLayout")
    assert layout.count("* 0.4") == 1 and "* 0.4" not in player + controls
    assert "fillWidth: false" in layout and "DYVideoFit.commentPlacement(" in layout
    drawer_placement = swift_block(player, "private func shortDrawerPlacement(")
    assert "guard fitsShortDrawer else { return (1, .zero) }" in drawer_placement
    assert "drawerOnLeft: layoutDirection == .rightToLeft" in drawer_placement
    assert "landscapeInsets(" not in drawer_placement
    offsets = player.split(".offset(x: landscapeZoom.x, y: landscapeZoom.y)")[1:]
    drawer_offset = ".offset(x: drawerPlacement.offset.width, y: drawerPlacement.offset.height)"
    assert len(offsets) == 2 and all(after.index(".scaleEffect(drawerPlacement.scale)") < after.index(drawer_offset)
                                     for after in offsets)
    assert player.count(drawer_offset) == 2
    assert player.count(".scaleEffect(drawerPlacement.scale)") == 2
    assert "drawerKeyboard" not in player
    assert "shortDrawer" not in swift_block(player, "private var videoPlane")
    assert "pressBack(shortLandscape.actions.owner, in: landscapeSession)" in player
    assert "gesturesEnabled: !shortDrawerOpen" in player and "allowsGesture: { !shortDrawerOpen }" in player
    opened = swift_block(player, ".onChange(of: shortDrawerOpen, initial: true)")
    assert "if open { cancelGesturesForShortDrawer() }" in opened
    opening_animation = swift_block(opened, "withAnimation(previous == open || commentReduceMotion ? nil : .snappy)")
    assert "fitsShortDrawer = open" in opening_animation and "if open { landscapeZoom = .identity }" in opening_animation
    gesture_cancel = swift_block(player, "private func cancelGesturesForShortDrawer(")
    assert all(cleanup in gesture_cancel for cleanup in ("resetBandSeek()", "unlockBoost()", "landscapeZoom = start.zoom"))
    assert "commentDrawer" not in player and "shortDrawer" not in swift_block(player, "private var fillsVideoPlane")

    host_source = source("DYRecommendFeedHost")
    host = swift_block(host_source, "func withShortLandscape<")
    assert "shortPagingLocked ? .keyboard : []" in host and ".ignoresSafeArea(keyboardRegion, edges: .bottom)" in host
    assert "DYRelatedSearchScreen(bridge: bridge, word: word)" in host and "DYPhotoViewer(target: target)" in host
    assert ".dyLandscapeSheet(item: composer)" in host and "DYPortraitCommentContinuation(" in host
    assert "fullscreen.wrappedValue?.isImageViewer == true { $0.disablesAnimations = true }" in host
    composer_status = swift_block(host_source, "private func shortComposerStatus(")
    assert "currentID == presentation.item.id" in composer_status and "sceneIdentity == presentation.intent.scene" in composer_status
    assert "return landscapeSession.isForegroundPortrait ? .ready : .waiting" in composer_status
    assert "landscapeSession.shortEntryGeneration == presentation.entryGeneration" in composer_status

    feed = source("DouyinFeedView")
    panel = swift_block(feed, "struct DYCommentPanel: View")
    drawer_branch = swift_block(panel, "if isLandscapeDrawer")
    assert "DYShortCommentKeyboardReader(keyboard: drawerKeyboard)" in drawer_branch
    assert all(presenter not in drawer_branch for presenter in (".fullScreenCover", ".alert", ".photosPicker", ".dyReloginSheet"))
    assert ".onDisappear { endPanelSession() }" in panel
    assert "isLandscapeDrawer ? nil : onClose" in panel and "onClose: swipeToClose" in panel
    deliver = swift_block(panel, "private func deliver(")
    defer = swift_block(deliver, "defer")
    assert defer.index("delivery.finish()") < defer.index("presentComposerAction(.login)")
    assert deliver.index("let c = try await bridge.publishComment") < deliver.index("onDelivered?(c, localID, job.top)")
    unbind = swift_block(source("DYLandscapeFullscreen"), "private func unbind(")
    assert "session.abandonShortCommentSends()" in unbind
    assert '.unknown("发送结果未确认' in swift_block(deliver, "onAbandoned:")
    rejection = deliver.split("catch let e as DYCommentUnconfirmed", 1)[1]
    assert "onRejected" not in rejection.split("} catch {", 1)[0]
    assert "onRejected?(job)" in rejection.split("} catch {", 1)[1]
    input_bar = swift_block(panel, "private func inputBar(")
    assert "presentComposerAction(.pickImage)" in input_bar
    submit = swift_block(input_bar, "Button {\n                    // Official account verification")
    assert "let merge = mergeCacheAfterDrawerSend()" in submit and "onDelivered: merge" in submit
    assert "presentComposerAction(.resend(id))" in swift_block(panel, "private func pendingStatus(")
    assert "Self.appendCommentPage(r.items, to: &items)" in swift_block(panel, "private func load() async")
    assert "presentComposerAction(.delete(c, parent:" in swift_block(panel, "private func deleteCommentAction(")
    assert "requestPortrait(.relatedSearch(word))" in swift_block(panel, "private func searchRelated(")
    assert "requestPortrait(.viewImage($0))" in swift_block(panel, "private func commentContent(")
    media = swift_block(feed, "struct DYCommentMedia:")
    assert "if presentViewer == nil" in media and "if let presentViewer { presentViewer(" in media
    route = swift_block(panel, "private func requestPortrait(")
    assert "guard !drawerChildBlocked" in route and "inputFocused = false" in route
    handoff = swift_block(panel, "func afterPortraitAppearance(")
    assert all(check in handoff for check in ("!didStartPortraitAction", "waitForDecision", "didStartPortraitAction = true",
                                               "portraitActionTimedOut = true", "dismiss()"))
    retry = swift_block(handoff, 'Button("未能打开操作，点此重试")')
    assert "portraitActionAttempt += 1" in retry and ".task(id: portraitActionAttempt)" in handoff
    presenter = swift_block(overlay, "struct DYPortraitCommentPresenterReady:")
    assert "override func viewDidAppear" in presenter
    assert "host.presentedViewController == nil" in swift_block(overlay, "final class DYPortraitCommentPresenter")
    reader = swift_block(overlay, "struct DYShortCommentKeyboardReader:")
    assert all(check in reader for check in ("keyboardFrameEndUserInfoKey", "didMoveToWindow", "keyboardWillHideNotification",
                                             "keyboardAnimationCurveUserInfoKey", "keyboardAnimationDurationUserInfoKey",
                                             "keyboard.update(overlap: overlap, animation: pendingFrame.animation)"))
    update_overlap = swift_block(reader, "private func updateOverlap(")
    conversion = "let frame = pendingFrame.frame.isNull ? CGRect.null : convert(pendingFrame.frame, from: screen.coordinateSpace)"
    assert conversion in {line.strip() for line in update_overlap.splitlines()}
    assert "keyboard.update(overlap: 0, animation: nil)" in update_overlap
    detach = swift_block(reader, "override func didMoveToWindow(")
    assert "pendingFrame = nil" in detach and "observe(\\.effectiveGeometry" in detach
    assert "UIScene.willDeactivateNotification" in reader
    assert "pendingFrame = nil" in swift_block(reader, "private func sceneWillDeactivate(")
    active_screen = swift_block(reader, "private func activeScreen(")
    assert "scene.activationState == .foregroundActive" in active_screen
    assert "pendingFrame = nil" in swift_block(active_screen, "if orientation != current")
    verify_drawer_layout_wiring(panel, overlay)
    print("PASS drawer hosting, close wiring, keyboard isolation and child presentation routes")


def verify_drawer_layout_wiring(panel, overlay):
    panel_body = swift_block(panel, "private var panelBody:")
    assert "if isLandscapeDrawer { landscapeDrawerBody }" in panel_body
    assert "if usesClassicComments { classicBody }" in panel_body and "else { upstreamBody }" in panel_body
    assert swift_block(panel, "private var composer:").strip() == "inputBar()"
    assert "docked: Bool = false" in panel and "availableHeight: CGFloat = .infinity" in panel
    assert "classicComposer" in swift_block(panel, "private var classicComments:")
    assert "composer" in swift_block(panel, "private var upstreamComments:")

    sent = swift_block(panel, "private func sentRow(")
    assert "if canDelete(c) { drawerDeleteMenuButton(c) }" in sent
    assert "if canDelete(c), expandedActionsID == c.id" in sent
    drawer_row = swift_block(sent, "if isLandscapeDrawer")
    assert "deleteCommentAction(c, parent: parent)" in drawer_row and "commentActions(" not in drawer_row
    assert "tapDrawerComment(c, parent: parent)" in drawer_row
    assert ".contextMenu { commentActions(c, parent: parent) }" in sent
    row = swift_block(panel, "private func rowBody(")
    assert "if isLandscapeDrawer, !DYPendingSend.isLocal(c.id) { drawerRowActions(c) }" in row
    portrait_row = swift_block(row, "if !isLandscapeDrawer")
    assert "if !DYPendingSend.isLocal(c.id) { commentDigg(c) }" in portrait_row
    assert row.rindex("commentContent(c)") < row.index("drawerRowActions(c)")
    assert 'isLandscapeDrawer ? "已翻译" : "已翻译 · 长按查看原文"' in panel
    actions = swift_block(panel, "private func drawerRowActions(")
    assert "commentDigg(c, inline: true)" in actions and "toggleCommentTranslation(c)" in actions
    assert "douyin.comment.translate" in actions and "UIPasteboard.general.string = c.text" in actions
    digg = swift_block(panel, "private func commentDigg(")
    assert "await toggleDigg(c)" in digg and "diggShown[c.id] ?? c.digg" in digg and "douyin.comment.digg" in digg
    assert 'Image(systemName: "ellipsis")' in swift_block(panel, "private func drawerDeleteMenuButton(")

    drawer_panel = swift_block(panel, "private var landscapeDrawerBody:")
    drawer_pages = swift_block(panel, "private var drawerPages:")
    assert "let overlap = drawerKeyboard.dock.dockedOverlap" in drawer_panel
    assert "let docked = overlap > 0\n" in drawer_panel
    assert "drawerPages" in drawer_panel
    assert "drawerSafeInsets.top + commentHeaderInset + max(DYCommentHeaderInset.closeTarget, headingHeight)" in drawer_panel
    assert "drawerKeyboard.dock.focusChanged(focused)" in drawer_panel
    assert drawer_panel.count(".ignoresSafeArea(.keyboard)") == panel.count(".ignoresSafeArea(.keyboard)") == 1
    assert "Button(action: tapDrawerBackdrop)" in drawer_panel and "dy > 44 && dy > dx { onClose?() }" in drawer_panel
    assert ".accessibilityAction(.escape) { onClose?() }" in drawer_panel
    assert "if !dismissDrawerKeyboard() { onClose?() }" in swift_block(panel, "private func tapDrawerBackdrop(")
    assert "trailing: drawerSafeInsets.trailing" in drawer_panel
    children = swift_block(drawer_panel, "DYShortCommentDrawerLayout(")
    assert children.count("inputBar(") == 1 and "inputBar(docked: docked" in children
    assert "viewport.size.height - overlap - headerBottom" in children
    assert "composerWidth: docked ? viewport.size.width : drawerWidth" in drawer_panel
    assert ".padding(.leading, docked ? drawerSafeInsets.leading : 0)" in children
    assert ".padding(.trailing, drawerSafeInsets.trailing)" in children
    assert children.index(".padding(.bottom, docked ? 0 : drawerSafeInsets.bottom)") < children.index(
        ".background(docked ? Color(uiColor: .secondarySystemBackground) : Color.ddBackground)")
    assert ".animation(drawerKeyboard.animation, value: overlap)" in drawer_panel
    assert "drawerReplyPage" not in children and ".clipped()" not in drawer_panel
    drawer_layout = swift_block(overlay, "struct DYShortCommentDrawerLayout:")
    placement = swift_block(drawer_layout, "func placeSubviews(")
    assert "if !docked || cache.drawerHomeComposerHeight == nil" in placement
    assert placement.index("cache.drawerHomeComposerHeight = composer.sizeThatFits(homeProposal).height") < placement.index(
        "bounds.height - (cache.drawerHomeComposerHeight ?? 0)")
    assert "proposal: ProposedViewSize(width: drawerWidth, height: pageHeight)" in placement
    assert "DYShortCommentLayout.composerTop(" in placement and "y: bounds.minY + top" in placement
    assert "headerBottom: overlap > 0 ? headerBottom : 0)" in placement
    assert "var animatableData:" in drawer_layout and "get { .init(composerWidth, overlap) }" in drawer_layout
    assert panel.count("@FocusState") == panel.count("TextField(") == 1
    input_bar = swift_block(panel, "private func inputBar(")
    assert not re.search(r"\.id\s*\(", drawer_panel + input_bar)
    assert ".focused($inputFocused)" in input_bar and "editDraftText($0)" in input_bar
    assert "selectDrawerReply(nil, parent: nil)" in input_bar
    assert "if drawerReplyPage?.parent.id != r.id {" in input_bar
    assert "selectDrawerReply(page.parent, parent: nil)" in input_bar and "returnToDrawerComments()" not in input_bar
    assert ".lineLimit(1...lineLimit)" in input_bar and ") : 4" in input_bar
    assert "if docked, let img = imageDraft, !imageLoading" in input_bar and "commentImagePreview(img, size: 32)" in input_bar
    assert 'Text("回复 @' in input_bar and ".accessibilityIdentifier(\"douyin.comment.send\")" in input_bar
    assert all(f"douyin.comment.{name}" in input_bar for name in ("emoji", "at", "image"))
    assert "classicCommentList" in drawer_pages and ".opacity(drawerReplyPage == nil ? 1 : 0)" in drawer_pages
    dismiss_tap = ".highPriorityGesture(drawerKeyboardDismissTap, isEnabled: inputFocused)"
    assert dismiss_tap in drawer_pages and "inputBar(" not in drawer_pages
    assert ".allowsHitTesting(drawerReplyPage == nil)" in drawer_pages
    assert ".accessibilityHidden(drawerReplyPage != nil)" in drawer_pages
    assert ".frame(height: drawerReplyPage == nil ? height : (drawerCommentPageHeight ?? height))" in drawer_pages
    assert "if drawerReplyPage == nil { drawerCommentPageHeight = measured }" in drawer_pages
    assert all(token not in drawer_panel + drawer_pages
               for token in ("NavigationStack", "sheet(", "fullScreenCover", ".id(drawerReplyPage"))
    list_body = swift_block(panel, "private var classicCommentList:")
    assert "if isLandscapeDrawer { drawerRepliesButton(c) } else { replyBlock(c) }" in list_body
    assert "replyBlock(c)" in swift_block(panel, "private var upstreamComments:")
    expand = swift_block(panel, "private func drawerRepliesButton(")
    assert "openDrawerReplies(comment, focusComposer: false)" in expand
    assert '.accessibilityIdentifier("douyin.replies")' in expand
    header = swift_block(panel, "private var drawerRepliesHeading:")
    assert "Button(action: returnToDrawerComments)" in header and "closeButton" in header
    thread = swift_block(panel, "private func drawerReplies(for")
    assert dismiss_tap in thread and "inputBar(" not in thread
    assert thread.index("row(parent, parent: nil)") < thread.index("row(reply, parent: parent.id)")
    assert "ForEach(replies[parent.id] ?? [])" in thread
    assert all(check in thread for check in ("replyErr[parent.id]", "replyMore[parent.id]",
                                             "replyCursor[parent.id]", ".onScrollVisibilityChange", ".id(expectedCursor)"))
    assert "await loadDrawerReplies(page, expectedCursor: expectedCursor, retry: true)" in thread
    assert "await loadDrawerReplies(page, expectedCursor: expectedCursor)" in thread
    send = swift_block(panel, "private func send(")
    assert "if let page = drawerReplyPage { selectDrawerReply(page.parent, parent: nil) }" in send


def verify_wiring_mutations():
    mutations = [
        ("retry button never starts a new attempt", "DouyinFeedView", "portraitActionAttempt += 1", ""),
        ("send button drops merge callback", "DouyinFeedView",
         "await send(onRejected: recover, onDelivered: merge)", "await send(onRejected: recover)"),
        ("drawer no longer resets player gestures", "ShortVideoPlayer", "if open { cancelGesturesForShortDrawer() }", ""),
        ("opening drawer keeps committed zoom", "ShortVideoPlayer", "if open { landscapeZoom = .identity }", ""),
        ("pending rows gain drawer actions", "DouyinFeedView",
         "if isLandscapeDrawer, !DYPendingSend.isLocal(c.id) { drawerRowActions(c) }",
         "if isLandscapeDrawer { drawerRowActions(c) }"),
        ("deletion menu appears on ineligible rows", "DouyinFeedView",
         "if canDelete(c) { drawerDeleteMenuButton(c) }", "drawerDeleteMenuButton(c)"),
        ("classic player loses drawer offset", "ShortVideoPlayer",
         ".offset(x: drawerPlacement.offset.width, y: drawerPlacement.offset.height)\n                    .allowsHitTesting(false)",
         ".allowsHitTesting(false)"),
        ("upstream player loses drawer offset", "ShortVideoPlayer",
         ".offset(x: drawerPlacement.offset.width, y: drawerPlacement.offset.height)\n                }",
         "\n                }"),
        ("drawer expand button loses accessibility identity", "DouyinFeedView",
         '.accessibilityIdentifier("douyin.replies")\n    }\n\n    private func openDrawerReplies',
         '\n    }\n\n    private func openDrawerReplies'),
        ("rebuilt player doesn't sync drawer", "ShortVideoPlayer",
         ".onChange(of: shortDrawerOpen, initial: true)", ".onChange(of: shortDrawerOpen)"),
        ("VoiceOver cannot close drawer with escape", "DouyinFeedView", ".accessibilityAction(.escape) { onClose?() }", ""),
        ("keyboard changes list layout", "DYShortLandscapeOverlay",
         "proposal: ProposedViewSize(width: drawerWidth, height: pageHeight)",
         "proposal: ProposedViewSize(width: drawerWidth, height: pageHeight - overlap)"),
        ("composer stays drawer-width above keyboard", "DouyinFeedView",
         "composerWidth: docked ? viewport.size.width : drawerWidth", "composerWidth: drawerWidth"),
        ("portrait composer uses docked styling", "DouyinFeedView", "inputBar(docked: Bool = false", "inputBar(docked: Bool = true"),
        ("composer duplicates its focused field", "DouyinFeedView",
         '.accessibilityIdentifier("douyin.comment.input")',
         '.accessibilityIdentifier("douyin.comment.input")\n                TextField("Extra", text: $draft).focused($inputFocused)'),
        ("Replies page does not dock", "DouyinFeedView", "let docked = overlap > 0", "let docked = overlap > 0 && drawerReplyPage == nil"),
        ("Replies taps do not dismiss the keyboard", "DouyinFeedView",
         '.highPriorityGesture(drawerKeyboardDismissTap, isEnabled: inputFocused)\n        .accessibilityIdentifier("douyin.comments.repliesList")',
         '.accessibilityIdentifier("douyin.comments.repliesList")'),
        ("keyboard conversion adds a constant vertical offset", "DYShortLandscapeOverlay",
         "convert(pendingFrame.frame, from: screen.coordinateSpace)",
         "convert(pendingFrame.frame, from: screen.coordinateSpace).offsetBy(dx: 0, dy: 60)"),
        ("composer loses identity when docked changes", "DouyinFeedView",
         '.accessibilityIdentifier("douyin.comments.composer")',
         '.accessibilityIdentifier("douyin.comments.composer")\n        .id(docked)'),
        ("clamp ignores the header", "DYShortLandscapeOverlay",
         "headerBottom: overlap > 0 ? headerBottom : 0)", "headerBottom: 0)"),
        ("first layout skips measuring the composer when docked", "DYShortLandscapeOverlay",
         "if !docked || cache.drawerHomeComposerHeight == nil", "if !docked"),
        ("returning home retains old list padding", "DYShortLandscapeOverlay",
         "if !docked || cache.drawerHomeComposerHeight == nil", "if cache.drawerHomeComposerHeight == nil"),
        ("home background misses the bottom safe area", "DouyinFeedView",
         ".padding(.bottom, docked ? 0 : drawerSafeInsets.bottom)\n                .background(docked ? Color(uiColor: .secondarySystemBackground) : Color.ddBackground)",
         ".background(docked ? Color(uiColor: .secondarySystemBackground) : Color.ddBackground)\n                .padding(.bottom, docked ? 0 : drawerSafeInsets.bottom)"),
        ("drawer is resized by the keyboard", "DouyinFeedView",
         ".ignoresSafeArea(.keyboard)\n        .onChange(of: inputFocused, initial: true)",
         ".onChange(of: inputFocused, initial: true)"),
        ("short landscape overlay is resized by the keyboard", "DYShortLandscapeOverlay", ".ignoresSafeArea(.keyboard)", ""),
        ("portrait comments ignore the keyboard", "DouyinFeedView",
         "panelBody\n                .dyReloginSheet", "panelBody\n                .ignoresSafeArea(.keyboard)\n                .dyReloginSheet"),
        ("docked parent target can be cleared", "DouyinFeedView",
         "if drawerReplyPage?.parent.id != r.id {", "if docked || drawerReplyPage?.parent.id != r.id {"),
        ("keyboard frame survives scene deactivation", "DYShortLandscapeOverlay",
         "note.object as? UIScene === scene else { return }\n            pendingFrame = nil",
         "note.object as? UIScene === scene else { return }"),
        ("keyboard frame survives window detachment", "DYShortLandscapeOverlay",
         "super.didMoveToWindow()\n            pendingFrame = nil", "super.didMoveToWindow()"),
        ("keyboard frame survives rotation", "DYShortLandscapeOverlay",
         "if orientation != current {\n                pendingFrame = nil", "if orientation != current {"),
    ]
    for name, file, old, new in mutations:
        original = read(file)
        assert original.count(old) == 1, name
        try:
            verify_drawer_wiring({file: original.replace(old, new)})
        except (AssertionError, ValueError):
            print(f"PASS mutation caught — {name}")
        else:
            raise AssertionError(name)


def verify_policy_mutations(folder, policy_source, harness):
    mutations = [
        ("Back skips drawer", "policy", "        if closeShortDrawer(for: owner) { return .none }\n", ""),
        ("exit leaves drawer", "policy", "        if side == nil || side != rotation.orientation { shortDrawer = nil }\n", ""),
        ("reply Back loses the list draft slot", "harness",
         "selectDrawerReply(page.listReplyTo, parent: page.listReplyParent)", "_ = page"),
        ("receipt duplicates an already visible server reply", "harness",
         "if rows.contains(where: { $0.id == comment.id }) {", "if false {"),
        ("comment pagination duplicates repeated IDs", "harness", "seen.insert($0.id).inserted", "!seen.contains($0.id)"),
        ("editing a rejected send overwrites a newer draft", "harness", "return !text.isEmpty && text != job.text", "return false"),
        ("stale reply page can send a request", "harness", "drawerReplyPage?.id == page.id, ", ""),
        ("stale reply cursor can send a request", "harness", "(replyCursor[id] ?? 0) == expectedCursor,\n              ", ""),
        ("repeated reply cursor remains a spinner", "harness",
         "r.hasMore, drawerRequestedReplyCursors[c.id]?.contains(r.cursor) == true", "r.hasMore, false"),
        ("cyclic reply cursor is accepted", "harness",
         "drawerRequestedReplyCursors[c.id]?.contains(r.cursor) == true", "r.cursor == requestedCursor"),
        ("stale drawer can request", "policy", "drawer.owner == owner, shortDrawer == drawer", "drawer.owner == owner"),
        ("present before portrait", "policy", "settled == true, actualPortrait, presenterIdle", "settled == true, presenterIdle"),
        ("present while busy", "policy", "settled == true, actualPortrait, presenterIdle", "settled == true, actualPortrait"),
        ("different item can present", "policy", "currentOwner == owner, exit?.intent", "exit?.intent"),
        ("draft discarded", "harness", "if isLandscapeDrawer { DYCommentDraftStore.save(currentDraftKey, text: text) }", ""),
        ("untouched reopen clobbers restored draft", "harness",
         "guard isLandscapeDrawer else { return }\n        drawerDraftRecovery.close()",
         "guard isLandscapeDrawer else { return }\n        if let draftKey { DYCommentDraftStore.save(draftKey, text: draft) }\n        drawerDraftRecovery.close()"),
        ("keyboard uses the untrimmed frame height", "harness",
         "return viewport.maxY - intersection.minY", "return frame.height"),
        ("floating keyboard docks the composer", "harness",
         "frame.maxY >= viewport.maxY - 1,", ""),
        ("narrow keyboard docks the composer", "harness",
         "intersection.width >= viewport.width * 0.85", "true"),
        ("very high keyboard can cover the header", "harness",
         "max(headerBottom, viewportHeight - overlap - height)", "viewportHeight - overlap - height"),
        ("very high keyboard skips reducing text lines", "harness",
         "return availableHeight >= 100 ? 2 : 1", "return 3"),
        ("keyboard alone starts docking", "harness", "if focused || dockedOverlap > 0", "if true"),
        ("resigning focus snaps composer home", "harness",
         "if focused { dockedOverlap = overlap }", "dockedOverlap = focused ? overlap : 0"),
        ("video retains a gap at the non-drawer screen edge", "harness",
         "let width = viewport.width - drawerWidth\n", "let width = viewport.width - drawerWidth - 44\n"),
        ("video tap while typing closes the drawer", "harness",
         "if !dismissDrawerKeyboard() { onClose?() }", "onClose?()"),
        ("verification leaves queued route", "policy",
         "if shortPresentationExit?.intent.fromDrawer == true { shortPresentationExit = nil }", ""),
        ("verification cover stops polling in portrait", "harness", "|| coordinator.tracksShortPresentationCover", ""),
        ("rejected send loses draft", "harness", "DYCommentDraftStore.save(key, text: text)", "_ = text"),
        ("native cover discards share", "policy",
         "let covered = presentations.update(chain, liveDialog: liveDialog)",
         "let covered = presentations.update(chain, liveDialog: liveDialog)\n        if covered { shortPresentationExit = nil }"),
        ("portrait action never retries", "policy", "return timedOut ? .offerRetry : .retry", "return .offerRetry"),
        ("stale portrait snapshot drops a late confirmed row", "harness",
         "for receipt in revision.receipts { receipt.merge(into: &entry) }", ""),
        ("cached merge duplicates the server id", "harness", "let confirmed = rows.contains { $0.id == comment.id }",
         "let confirmed = false"),
        ("cached merge erases unrelated rows", "harness",
         "if var entry = store[id] {\n            receipt.merge(into: &entry)",
         "if var entry = store[id] {\n            entry.items = [comment]"),
        ("stalled send never expires", "harness",
         "self?.endShortCommentSend(for: owner, generation: generation, abandoned: true)", "_ = self"),
        ("item change leaves send locked", "harness",
         "if previous != owner {\n                landscapeSession.abandonShortCommentSend(for: previous)",
         "if previous != owner {"),
        ("late receipt commits after a new send", "harness",
         "guard delivery.isCurrent() else { return }\n            replaceLocal", "replaceLocal"),
        ("stuck presenter keeps share waiting", "harness",
         "guard let self, shortPresentationExit?.intent == intent else { return }\n            clearShortPresentation(intent)",
         "guard let self, shortPresentationExit?.intent == intent else { return }"),
        ("expired share keeps polling", "harness",
         "if !needsPresentationPolling {\n                presentationCheck?.cancel()\n                presentationCheck = nil\n            }",
         ""),
        ("child route starts during send", "harness", "guard !drawerChildBlocked else { return }", ""),
        ("pan can commit after drawer opens", "harness",
         "guard parent.allowsGesture(), !ownsFullscreenTransform, let v = view else { return }",
         "guard !ownsFullscreenTransform, let v = view else { return }"),
    ]
    policy = Path(folder) / "DYLandscapePolicy.swift"
    main = Path(folder) / "main.swift"
    binary = Path(folder) / "short-landscape-mutant"
    sources = {"policy": policy_source, "harness": harness}
    for name, target, old, new in mutations:
        original = sources[target]
        # The draft edit method is extracted into both the drawer and the replies probes.
        assert original.count(old) == (2 if name == "draft discarded" else 1), name
        changed = {**sources, target: original.replace(old, new)}
        policy.write_text(changed["policy"])
        main.write_text(changed["harness"])
        subprocess.run(["swiftc", str(policy), str(SOURCES / "DYVideoFit.swift"), str(main), "-o", str(binary)],
                       check=True, capture_output=True)
        result = subprocess.run([str(binary)], cwd=folder, capture_output=True, timeout=15)
        assert result.returncode != 0 and b"Precondition failed" in result.stderr, name
        print(f"PASS mutation caught — {name}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--mutation-check", action="store_true")
    mutation_check = parser.parse_args().mutation_check
    run_policy(mutation_check)
    verify_wiring()
    verify_drawer_wiring()
    if mutation_check:
        verify_wiring_mutations()
