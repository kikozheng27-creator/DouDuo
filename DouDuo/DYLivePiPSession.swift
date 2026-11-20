import AVFoundation
import AVKit
import Combine
import SwiftUI
import UIKit

#if DEBUG
/// 直播画中画时间线只记录事件、代次和经过筛选的状态字段。
enum DYLiveTrace {
    nonisolated static func mark(_ event: String, gen: UUID?, _ state: String = "") {
        #if DEBUG
        let time = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
        let tag = gen.map { String($0.uuidString.prefix(4)) } ?? "----"
        DYLiveModel.log("DDLPT t=\(time) gen=\(tag) \(event)\(state.isEmpty ? "" : " " + state)")
        #endif
    }
}
#endif

@MainActor
final class DYLivePiPSession: ObservableObject {
    private enum ManualRequest: Equatable { case awaitingPlayback, issued }
    private var manualRequest: ManualRequest?
    @Published private(set) var manualRequestInProgress = false
    private var possibleObserver: AnyCancellable?

    /// 这一代流里 AVPlayer 走到哪一步；预备、试播、接管都只看它。
    @Published private(set) var phase: DYLivePiPPhase = .idle
    @Published private(set) var audibleOwner: DYLiveAudioOwner = .none
    let playerLayer = AVPlayerLayer()
    private let player = AVPlayer()
    private let pictureInPicture = DYPictureInPicture()
    private var generation = UUID()
    private var roomID: String?
    private weak var vlc: VLCPlayerController?
    private var userMuted = false
    private var statusObservation: NSKeyValueObservation?
    private var readyObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var onReady: (() -> Void)?
    private var onPlaying: (() -> Void)?
    private var onPrepFailed: ((DYLivePiPPrepFailure) -> Void)?
    private var onBackgroundClose: (() -> Void)?
    private var onReturned: (() -> Void)?
    private var canUsePreparedItem: (() -> Bool)?
    private var canStartPreparedPlayback: (() -> Bool)?
    private var activeObserver: AnyCancellable?
    private weak var inlineView: UIView?
    private var startupTask: Task<Void, Never>?
    private var startup = DYLivePiPStartup()
    var startupPending: Bool { startup.pending }
    private weak var validatedItem: AVPlayerItem?
    private(set) var playAfterReturn = true
    private var onUnavailable: (() -> Void)?
    private var pipWantsAttach = false
    private var rateObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?
    private var pictureInPictureChange: AnyCancellable?
    private var liveWindowObservation: NSKeyValueObservation?
    private var recoveredUnexplainedPause = false
    private var settleTask: Task<Void, Never>?
    private var warmsOnItemReady = false

    #if DEBUG
    private var traceAppObservers: [NSObjectProtocol] = []
    private var tracePrepareStartedAt: TimeInterval = 0
    #endif

    /// VLC 仍在出画出声；HLS 在下面预备或静音试播。
    var preparing: Bool { phase == .preparing || phase == .warming }
    var prepared: Bool { phase == .prepared }
    var preparedForSystemPiP: Bool {
        prepared && playerLayer.isReadyForDisplay && itemReady && pictureInPicturePossible && inlineView?.window != nil
    }
    /// AVPlayer 已从 VLC 接管画面和声音；VLC 已停。
    var hasTakenOver: Bool { phase == .takenOver }
    var isAudibleOwner: Bool { audibleOwner == .avPlayer }
    var pipActive: Bool { pictureInPicture.active }
    var pictureInPicturePossible: Bool { pictureInPicture.canStart }
    var itemReady: Bool { player.currentItem?.status == .readyToPlay }
    var pictureInPictureController: DYPictureInPicture { pictureInPicture }

    init() {
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        player.automaticallyWaitsToMinimizeStalling = true
        rateObserver = NotificationCenter.default.addObserver(
            forName: AVPlayer.rateDidChangeNotification, object: player, queue: .main) { [weak self] note in
            let hasReason = note.userInfo?[AVPlayer.rateDidChangeReasonKey] != nil
            #if DEBUG
            let reason = (note.userInfo?[AVPlayer.rateDidChangeReasonKey] as? AVPlayer.RateDidChangeReason)?.rawValue ?? "-"
            MainActor.assumeIsolated {
                guard let self, self.player.currentItem != nil else { return }
                DYLiveTrace.mark("av-rate", gen: self.generation,
                                 "rate=\(self.player.rate) reason=\(reason) owner=\(self.audibleOwner) \(self.traceItem)")
            }
            #endif
            MainActor.assumeIsolated { self?.recoverUnexplainedPause(hasReason: hasReason) }
        }
        pictureInPictureChange = pictureInPicture.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        // Preserve playback state only for an already requested or active live PiP session.
        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.notePlayingOnExit() }
        }
        activeObserver = NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.cancelPendingStart() }
        #if DEBUG
        pictureInPicture.traceKind = "live"
        #endif
    }

    deinit {
        if let rateObserver { NotificationCenter.default.removeObserver(rateObserver) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        #if DEBUG
        for observer in traceAppObservers { NotificationCenter.default.removeObserver(observer) }
        #endif
    }

    #if DEBUG
    private func observeTraceNotifications(item: AVPlayerItem, generation: UUID, roomID: String) {
        removeTraceObservers()
        let appEvents: [(Notification.Name, String)] = [
            (UIApplication.willResignActiveNotification, "app-will-resign"),
            (UIApplication.didEnterBackgroundNotification, "app-did-background"),
            (UIApplication.willEnterForegroundNotification, "app-will-foreground"),
            (UIApplication.didBecomeActiveNotification, "app-did-active"),
        ]
        traceAppObservers += appEvents.map { name, event in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self, weak item] _ in
                MainActor.assumeIsolated {
                    guard let self, let item, self.acceptsItemEvent(item, generation: generation, roomID: roomID) else { return }
                    self.traceSnapshot(event)
                }
            }
        }
        let audioEvents: [(Notification.Name, String, String)] = [
            (AVAudioSession.routeChangeNotification, "audio-route", AVAudioSessionRouteChangeReasonKey),
            (AVAudioSession.interruptionNotification, "audio-interruption", AVAudioSessionInterruptionTypeKey),
        ]
        traceAppObservers += audioEvents.map { name, event, key in
            NotificationCenter.default.addObserver(forName: name, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self, weak item] note in
                let reason = (note.userInfo?[key] as? UInt) ?? 99
                MainActor.assumeIsolated {
                    guard let self, let item, self.acceptsItemEvent(item, generation: generation, roomID: roomID) else { return }
                    DYLiveTrace.mark(event, gen: generation, "reason=\(reason) phase=\(self.phase) owner=\(self.audibleOwner)")
                }
            }
        }
        let itemEvents: [(Notification.Name, String)] = [
            (AVPlayerItem.playbackStalledNotification, "av-item-stalled"),
            (AVPlayerItem.didPlayToEndTimeNotification, "av-item-end"),
            (AVPlayerItem.failedToPlayToEndTimeNotification, "av-item-failed-to-end"),
        ]
        traceAppObservers += itemEvents.map { name, event in
            NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self, weak item] note in
                let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
                MainActor.assumeIsolated {
                    guard let self, let item, self.acceptsItemEvent(item, generation: generation, roomID: roomID) else { return }
                    DYLiveTrace.mark(event, gen: generation,
                                     "domain=\(error?.domain ?? "-") code=\(error?.code ?? 0) owner=\(self.audibleOwner) \(self.traceItem)")
                }
            }
        }
    }

    private func removeTraceObservers() {
        for observer in traceAppObservers { NotificationCenter.default.removeObserver(observer) }
        traceAppObservers.removeAll()
    }

    func traceSnapshot(_ event: String, _ state: String = "") {
        guard phase != .idle else { return }
        DYLiveTrace.mark(event, gen: generation,
                         "owner=\(audibleOwner) phase=\(phase) rate=\(player.rate) tcs=\(player.timeControlStatus.rawValue) layerReady=\(playerLayer.isReadyForDisplay) inWindow=\(inlineView?.window != nil) \(pictureInPicture.traceState) \(state)")
    }

    private var traceSincePrepare: String {
        "sincePrepare=" + String(format: "%.3f", ProcessInfo.processInfo.systemUptime - tracePrepareStartedAt)
    }

    var traceItem: String {
        guard let item = player.currentItem else { return "item=none" }
        let loaded = item.loadedTimeRanges.last?.timeRangeValue
        let seekable = item.seekableTimeRanges.last?.timeRangeValue
        func span(_ range: CMTimeRange?) -> String {
            guard let range else { return "-" }
            return String(format: "%.2f..%.2f", range.start.seconds, range.end.seconds)
        }
        return String(format: "cur=%.2f ", item.currentTime().seconds)
            + "loaded=\(span(loaded)) seekable=\(span(seekable)) keepUp=\(item.isPlaybackLikelyToKeepUp) empty=\(item.isPlaybackBufferEmpty) itemStatus=\(item.status.rawValue)"
    }
    #endif

    private func prepare(asset: AVURLAsset, generation: UUID, roomID: String) {
        self.generation = generation
        self.roomID = roomID
        audibleOwner = DYLivePiPPolicy.ownerAfterPrepare
        let item = AVPlayerItem(asset: asset)
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        #if DEBUG
        tracePrepareStartedAt = ProcessInfo.processInfo.systemUptime
        pictureInPicture.traceGeneration = generation
        DYLiveTrace.mark("hls-prep-start", gen: generation, "warmsOnItemReady=\(warmsOnItemReady)")
        observeTraceNotifications(item: item, generation: generation, roomID: roomID)
        #endif
        observeItem(item, generation: generation, roomID: roomID)
        player.replaceCurrentItem(with: item)
        player.pause()
        player.rate = 0
    }

    /// VLC 继续出画出声。HLS 只装上、静音、rate 0：首帧可显示回调 `onReady`，试播真正出画回调 `onPlaying`，
    /// 接管前失败回调 `onPrepFailed`。是否试播、是否接管都由房间决定。
    func prepareHandoff(asset: AVURLAsset, generation: UUID, roomID: String, warmsOnItemReady: Bool,
                        onReady: @escaping () -> Void,
                        onPlaying: @escaping () -> Void,
                        onPrepFailed: @escaping (DYLivePiPPrepFailure) -> Void,
                        onBackgroundClose: @escaping () -> Void,
                        onUnavailable: @escaping () -> Void,
                        onReturned: (() -> Void)? = nil,
                        canUsePreparedItem: (() -> Bool)? = nil,
                        canStartPreparedPlayback: (() -> Bool)? = nil) {
        self.onReady = onReady
        self.onPlaying = onPlaying
        self.onPrepFailed = onPrepFailed
        self.onBackgroundClose = onBackgroundClose
        self.onUnavailable = onUnavailable
        self.onReturned = onReturned
        self.canUsePreparedItem = canUsePreparedItem
        self.canStartPreparedPlayback = canStartPreparedPlayback
        self.warmsOnItemReady = warmsOnItemReady
        recoveredUnexplainedPause = false
        playAfterReturn = true
        validatedItem = nil
        startup.cancel()
        transition(to: .preparing)
        player.isMuted = true
        prepare(asset: asset, generation: generation, roomID: roomID)
    }

    /// HLS 有画面后静音试播。VLC 不动，仍是唯一出声者；真正出画才回调 `onPlaying`，没出画前不停 VLC。
    func warmUp(generation: UUID, roomID: String) {
        guard phase == .preparing,
              DYLivePiPPolicy.acceptsCallback(current: self.generation, event: generation,
                                        ownerRoom: self.roomID, eventRoom: roomID) else { return }
        recoveredUnexplainedPause = false
        transition(to: .warming)
        #if DEBUG
        DYLiveTrace.mark("pip-warm-start", gen: generation, "\(traceSincePrepare) \(traceItem)")
        #endif
        player.isMuted = true
        if let item = player.currentItem,
           let loaded = item.loadedTimeRanges.last?.timeRangeValue, loaded.duration.seconds > 0 {
            playInsideLiveWindow(item: item, loaded: loaded, generation: generation, phase: .warming)
        } else {
            player.play()
        }
        warmupReachedPlayback()
    }

    /// 真正播放且画面层有可显示帧才算试播成功；只有声音没有画面的流不会接管。
    private func warmupReachedPlayback() {
        guard phase == .warming, player.timeControlStatus == .playing else { return }
        guard playerLayer.isReadyForDisplay else {
            let types = player.currentItem?.tracks.compactMap { $0.assetTrack?.mediaType } ?? []
            if DYLivePiPPolicy.playsWithoutVideoTrack(playing: true, layerReady: false,
                                                      audioTracks: types.filter { $0 == .audio }.count,
                                                      videoTracks: types.filter { $0 == .video }.count) {
                #if DEBUG
                DYLiveTrace.mark("pip-warm-no-video", gen: generation, "\(traceSincePrepare) \(traceItem)")
                #endif
                onPrepFailed?(.noPicture)
            }
            return
        }
        #if DEBUG
        DYLiveTrace.mark("pip-warm-playing", gen: generation, "\(traceSincePrepare) \(traceItem)")
        #endif
        onPlaying?()
    }

    func finishPreparation() {
        guard phase == .warming, let item = player.currentItem else { return }
        guard isCompatibleVideo(item) else {
            #if DEBUG
            DYLiveTrace.mark("pip-codec-rejected", gen: generation)
            #endif
            onPrepFailed?(.media)
            return
        }
        guard itemReady, playerLayer.isReadyForDisplay else { return }
        validatedItem = item
        player.pause()
        transition(to: .prepared)
        #if DEBUG
        DYLiveTrace.mark("pip-prepared", gen: generation, "codec=avc1 \(traceSincePrepare)")
        #endif
        syncPictureInPictureAttachment()
        let generation = self.generation
        startupTask = Task { [weak self] in
            do { try await Task.sleep(for: DYLivePiPPolicy.warmupLimit) } catch { return }
            guard let self, self.generation == generation, self.prepared,
                  !self.preparedForSystemPiP, !self.startupPending else { return }
            self.onUnavailable?()
        }
    }

    private func isCompatibleVideo(_ item: AVPlayerItem) -> Bool {
        let videos = item.tracks.filter(\.isEnabled).compactMap { track -> [CMFormatDescription]? in
            guard let assetTrack = track.assetTrack, assetTrack.mediaType == .video else { return nil }
            return assetTrack.formatDescriptions as? [CMFormatDescription] ?? []
        }
        let formats = videos.count == 1 ? videos[0].map(CMFormatDescriptionGetMediaSubType) : []
        return DYLivePiPPolicy.permitsPreparedVideo(formats)
    }

    func noteInlineView(_ view: UIView) {
        inlineView = view
    }

    private func claimPiPIfPlaying() {
        guard prepared, startup.stage == .active, !pictureInPicture.ending else { return }
        let item = player.currentItem
        let validated = item != nil && item === validatedItem
        let compatible = item.map(isCompatibleVideo) ?? false
        let current = canUsePreparedItem?() == true
        #if DEBUG
        DYLiveTrace.mark("pip-claim-check", gen: generation,
                         "validated=\(validated) itemReady=\(itemReady) compatible=\(compatible) current=\(current) active=\(pipActive) \(traceItem)")
        #endif
        guard validated, itemReady, compatible, current else {
            onUnavailable?()
            return
        }
        guard DYLivePiPPolicy.canClaimPreparedPiP(
            systemActive: pipActive, playing: player.timeControlStatus == .playing,
            itemReady: itemReady, validatedItem: validated, compatibleVideo: compatible,
            sourceCurrent: current, ending: pictureInPicture.ending) else { return }
        onPlaying?()
    }

    private var hasActiveSourceWindow: Bool {
        guard UIApplication.shared.applicationState == .active,
              let view = inlineView, !view.isHidden, view.alpha > 0,
              let window = view.window, !window.isHidden, window.alpha > 0,
              window.windowScene?.activationState == .foregroundActive,
              playerLayer.superlayer === view.layer, !playerLayer.bounds.isEmpty else { return false }
        return true
    }

    /// Read-only eligibility shared by the READY indicator and the explicit user action.
    var manualPiPAvailable: Bool {
        guard preparedForSystemPiP,
              hasActiveSourceWindow, pictureInPicture.controllerPossible,
              manualRequest == nil, !startupPending, !pipActive,
              !pictureInPicture.starting, !pictureInPicture.ending,
              let item = player.currentItem, item === validatedItem, isCompatibleVideo(item),
              canUsePreparedItem?() == true, canStartPreparedPlayback?() == true else {
            return false
        }
        return true
    }

    /// Start only after an explicit foreground action for the current prepared live source.
    @discardableResult
    func requestManualPiP() -> Bool {
        guard manualPiPAvailable else { return false }
        #if DEBUG
        traceSnapshot("pip-manual-prime")
        #endif
        manualRequest = .awaitingPlayback
        manualRequestInProgress = true
        player.isMuted = true
        startPreparedPlayback()
        issueManualRequestIfReady()
        return true
    }

    private func issueManualRequestIfReady() {
        guard manualRequest == .awaitingPlayback, prepared,
              let item = player.currentItem, item === validatedItem, isCompatibleVideo(item),
              itemReady, playerLayer.isReadyForDisplay, hasActiveSourceWindow,
              !pictureInPicture.ending, pictureInPicture.controllerPossible,
              canUsePreparedItem?() == true, canStartPreparedPlayback?() == true,
              player.timeControlStatus == .playing else { return }
        manualRequest = .issued
        #if DEBUG
        traceSnapshot("pip-manual-issued")
        #endif
        if !pictureInPicture.requestManualStart() {
            onUnavailable?()
        }
    }

    private func startPreparedPlayback() {
        guard prepared, !startupPending, !pictureInPicture.ending, startup.stage != .restoring,
              canUsePreparedItem?() == true else { return }
        startup.begin(at: ProcessInfo.processInfo.systemUptime)
        player.play()
        armStartupDeadline()
    }

    private func armStartupDeadline() {
        startupTask?.cancel()
        guard let token = startup.token, let deadline = startup.deadline else { return }
        let generation = generation
        let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        startupTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            guard let self, self.generation == generation, self.prepared,
                  self.startup.expiration(for: token, at: ProcessInfo.processInfo.systemUptime) != nil,
                  !self.pictureInPicture.ending else { return }
            self.onUnavailable?()
        }
    }

    private func systemDidStart() {
        guard prepared, !pictureInPicture.ending, startup.stage != .restoring else { return }
        guard let item = player.currentItem, item === validatedItem, itemReady,
              isCompatibleVideo(item), canUsePreparedItem?() == true else {
            onUnavailable?()
            return
        }
        guard manualRequest == .issued, startupPending else {
            onUnavailable?()
            return
        }
        startupTask?.cancel()
        startupTask = nil
        startup.didStart()
        #if DEBUG
        traceSnapshot("pip-system-start")
        #endif
        claimPiPIfPlaying()
        // Only actual playback still pending may use the remainder of the same deadline.
        if prepared, startup.stage == .active { armStartupDeadline() }
    }

    private func systemWillReturn(wasPlaying: Bool) {
        #if DEBUG
        traceSnapshot("pip-system-return", "playing=\(wasPlaying)")
        #endif
        playAfterReturn = wasPlaying
        systemWillStop()
    }

    private func systemWillStop() {
        manualRequestInProgress = false
        startup.returning()
        startupTask?.cancel()
        startupTask = nil
    }

    func cancelPendingStart() {
        objectWillChange.send()
        guard manualRequest == nil else { return }
        guard prepared, startupPending, !pipActive, !pictureInPicture.starting else { return }
        startup.cancel()
        startupTask?.cancel()
        startupTask = nil
        player.pause()
    }

    private func transition(to next: DYLivePiPPhase) {
        guard phase != next else { return }
        #if DEBUG
        if next != .preparing {
            DYLiveTrace.mark("pip-phase", gen: generation, "from=\(phase) to=\(next)")
        }
        #endif
        phase = next
    }

    /// 接管：AVPlayer 已经静音在播，先停 VLC（停掉后它排队的回调全部作废），同一刻打开 AVPlayer 的声音。
    func claimAudibleOwner(generation: UUID, roomID: String,
                           vlc: VLCPlayerController,
                           userMuted: Bool) {
        guard prepared, pipActive,
              DYLivePiPPolicy.acceptsCallback(current: self.generation, event: generation,
                                        ownerRoom: self.roomID, eventRoom: roomID) else { return }
        startupTask?.cancel()
        startupTask = nil
        startup.claimed()
        manualRequestInProgress = false
        self.vlc = vlc
        self.userMuted = userMuted
        recoveredUnexplainedPause = false
        #if DEBUG
        DYLiveTrace.mark("handoff-start", gen: generation, "\(traceSincePrepare) \(traceItem)")
        #endif
        vlc.outputMuted = true
        vlc.mediaPlayer.audio?.isMuted = true
        vlc.stop()
        player.isMuted = userMuted
        if player.rate == 0 { player.play() }
        audibleOwner = DYLivePiPPolicy.owner(after: .claim, from: audibleOwner)
        transition(to: .takenOver)
        #if DEBUG
        traceSnapshot("handoff-done", "avMuted=\(player.isMuted) vlcMuted=\(vlc.mediaPlayer.audio?.isMuted ?? true)")
        #endif
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            do { try await Task.sleep(for: DYLivePiPPolicy.handoffSettleLimit) } catch { return }
            self?.settleHandoff(generation: generation)
        }
    }

    private func settleHandoff(generation: UUID) {
        guard phase == .takenOver, !pipWantsAttach, self.generation == generation else { return }
        settleTask?.cancel()
        settleTask = nil
        pipWantsAttach = true
        #if DEBUG
        traceSnapshot("handoff-settled")
        #endif
        syncPictureInPictureAttachment()
    }

    func releaseAudibleOwner(generation: UUID, roomID: String,
                             userMuted: Bool,
                             foregroundOutputMuted: Bool) {
        guard DYLivePiPPolicy.acceptsCallback(current: self.generation, event: generation,
                                        ownerRoom: self.roomID, eventRoom: roomID) else { return }
        #if DEBUG
        DYLiveTrace.mark("owner-release", gen: generation, "from=\(audibleOwner)")
        removeTraceObservers()
        #endif
        settleTask?.cancel()
        settleTask = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        pictureInPicture.invalidate()
        pipWantsAttach = false
        audibleOwner = DYLivePiPPolicy.owner(after: .release, from: audibleOwner)
        if let vlc {
            vlc.outputMuted = foregroundOutputMuted
            vlc.mediaPlayer.audio?.isMuted = foregroundOutputMuted
            _ = userMuted
        }
        transition(to: .idle)
        statusObservation?.invalidate()
        statusObservation = nil
        readyObservation?.invalidate()
        readyObservation = nil
        liveWindowObservation?.invalidate()
        liveWindowObservation = nil
    }

    func setMuted(_ muted: Bool) {
        userMuted = muted
        guard isAudibleOwner else { return }
        player.isMuted = muted
    }

    func stopForBackgroundWithoutPiP() {
        guard hasTakenOver, !pipActive else { return }
        player.pause()
        player.rate = 0
    }

    func syncPictureInPictureAttachment() {
        guard prepared || (pipWantsAttach && isAudibleOwner && player.rate > 0) else { return }
        pictureInPicture.attach(to: playerLayer, enabled: true, automaticallyFromInline: false,
                                onBackgroundClose: { [weak self] in
                                    guard let self else { return }
                                    self.onBackgroundClose?()
                                },
                                onUnavailable: { [weak self] in
                                    guard let self else { return }
                                    self.onUnavailable?()
                                },
                                onResume: { [weak self] in
                                    self?.resumeAfterPictureInPictureStart()
                                },
                                onStarted: { [weak self] in
                                    self?.systemDidStart()
                                },
                                onWillReturn: { [weak self] wasPlaying in
                                    self?.systemWillReturn(wasPlaying: wasPlaying)
                                },
                                onWillStop: { [weak self] in
                                    self?.systemWillStop()
                                },
                                onReturned: onReturned,
                                canRestore: { [weak self] in
                                    guard let self else { return false }
                                    return self.canUsePreparedItem?() == true && self.player.currentItem != nil
                                        && self.inlineView?.window != nil
                                })
    }

    /// 离开时在播、系统画中画起来时却停着（接管后 VLC 停止带来的无原因暂停落在离开途中）：接着播。
    private func resumeAfterPictureInPictureStart() {
        guard phase == .takenOver, player.rate == 0, let item = player.currentItem else { return }
        #if DEBUG
        DYLiveTrace.mark("av-resume-pip-start", gen: generation, traceItem)
        #endif
        if let loaded = item.loadedTimeRanges.last?.timeRangeValue, loaded.duration.seconds > 0 {
            playInsideLiveWindow(item: item, loaded: loaded, generation: generation, phase: .takenOver)
        } else {
            player.play()
        }
    }

    /// AVPlayer 已接管时，和短视频一样记下离开前在播。
    private func notePlayingOnExit() {
        objectWillChange.send()
        guard hasTakenOver || startupPending else { return }
        pictureInPicture.notePlayingOnExit()
    }

    func invalidate() {
        #if DEBUG
        if phase != .idle {
            DYLiveTrace.mark("session-invalidate", gen: generation, "phase=\(phase) \(traceSincePrepare)")
        }
        removeTraceObservers()
        #endif
        statusObservation?.invalidate()
        statusObservation = nil
        readyObservation?.invalidate()
        readyObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        possibleObserver?.cancel()
        possibleObserver = nil
        liveWindowObservation?.invalidate()
        liveWindowObservation = nil
        settleTask?.cancel()
        settleTask = nil
        startupTask?.cancel()
        startupTask = nil
        startup.cancel()
        validatedItem = nil
        player.isMuted = true
        manualRequest = nil
        manualRequestInProgress = false
        pictureInPicture.invalidate()
        player.cancelPendingPrerolls()
        player.currentItem?.cancelPendingSeeks()
        player.pause()
        player.replaceCurrentItem(with: nil)
        transition(to: .idle)
        generation = UUID()
        roomID = nil
        vlc = nil
        audibleOwner = .none
        pipWantsAttach = false
        recoveredUnexplainedPause = false
        onReady = nil
        onPlaying = nil
        onPrepFailed = nil
        onBackgroundClose = nil
        onUnavailable = nil
        onReturned = nil
        canUsePreparedItem = nil
        canStartPreparedPlayback = nil
    }

    private func observeItem(_ item: AVPlayerItem, generation: UUID, roomID: String) {
        statusObservation?.invalidate()
        readyObservation?.invalidate()
        timeControlObservation?.invalidate()
        possibleObserver?.cancel()
        // Read the player, not `change.newValue`: Swift KVO cannot bridge this Objective-C enum, so
        // `newValue` is always nil and warm-up / manual start would never see `.playing`.
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self, weak item] player, _ in
            #if DEBUG
            if let item, player.currentItem === item {
                let status = player.timeControlStatus.rawValue
                let reason = player.reasonForWaitingToPlay?.rawValue ?? "-"
                Task { @MainActor [weak self] in
                    guard let self, self.acceptsItemEvent(item, generation: generation, roomID: roomID) else { return }
                    DYLiveTrace.mark("av-tcs", gen: generation,
                                     "status=\(status) wait=\(reason) owner=\(self.audibleOwner)")
                }
            }
            #endif
            guard let item, player.currentItem === item, player.timeControlStatus == .playing else { return }
            Task { @MainActor [weak self] in
                guard let self, self.acceptsItemEvent(item, generation: generation, roomID: roomID) else { return }
                self.warmupReachedPlayback()
                guard self.acceptsItemEvent(item, generation: generation, roomID: roomID) else { return }
                self.issueManualRequestIfReady()
                guard self.acceptsItemEvent(item, generation: generation, roomID: roomID) else { return }
                self.claimPiPIfPlaying()
            }
        }
        possibleObserver = pictureInPicture.$canStart.removeDuplicates().sink { [weak self, weak item] possible in
            guard possible, let item, self?.player.currentItem === item else { return }
            Task { @MainActor [weak self] in
                guard let self, self.acceptsItemEvent(item, generation: generation, roomID: roomID) else { return }
                self.issueManualRequestIfReady()
            }
        }
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, self.acceptsItemEvent(item, generation: generation, roomID: roomID) else { return }
                self.objectWillChange.send()
                if item.status == .failed {
                    let error = item.error as NSError?
                    #if DEBUG
                    DYLiveTrace.mark("hls-item-failed", gen: generation,
                                     "domain=\(error?.domain ?? "-") code=\(error?.code ?? 0) \(self.traceSincePrepare)")
                    #endif
                    if self.preparing {
                        self.onPrepFailed?(DYLivePiPPolicy.itemFailure(errorDomain: error?.domain))
                    } else {
                        self.onUnavailable?()
                    }
                } else if item.status == .readyToPlay {
                    #if DEBUG
                    DYLiveTrace.mark("hls-item-ready", gen: generation, "\(self.traceSincePrepare) \(self.traceItem)")
                    #endif
                    if self.phase == .preparing, self.warmsOnItemReady, self.player.currentItem === item {
                        self.onReady?()
                    } else {
                        self.prerollIfPreparing(item)
                    }
                }
            }
        }
        readyObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            Task { @MainActor [weak self] in
                guard let self, self.acceptsItemEvent(item, generation: generation, roomID: roomID) else { return }
                self.objectWillChange.send()
                guard layer.isReadyForDisplay else { return }
                #if DEBUG
                DYLiveTrace.mark("hls-layer-ready", gen: generation, "\(self.traceSincePrepare) \(self.traceItem)")
                #endif
                if self.phase == .preparing {
                    self.onReady?()
                } else if self.phase == .warming {
                    self.warmupReachedPlayback()
                } else if self.prepared {
                    self.issueManualRequestIfReady()
                    self.claimPiPIfPlaying()
                }
                self.syncPictureInPictureAttachment()
            }
        }
    }

    private func acceptsItemEvent(_ item: AVPlayerItem, generation: UUID, roomID: String) -> Bool {
        player.currentItem === item
            && DYLivePiPPolicy.acceptsCallback(current: self.generation, event: generation,
                                              ownerRoom: self.roomID, eventRoom: roomID)
    }

    /// 暂停的 AVPlayer 不会自己解第一帧（短视频预热同样如此）；preroll 让首帧进到画面层，rate 仍为 0。
    private func prerollIfPreparing(_ item: AVPlayerItem) {
        guard phase == .preparing, player.currentItem === item, player.rate == 0,
              player.status == .readyToPlay else {
            #if DEBUG
            DYLiveTrace.mark("hls-preroll-skip", gen: generation,
                             "phase=\(phase) current=\(player.currentItem === item) rate=\(player.rate) playerStatus=\(player.status.rawValue)")
            #endif
            return
        }
        #if DEBUG
        DYLiveTrace.mark("hls-preroll-start", gen: generation, traceSincePrepare)
        let generation = self.generation
        let roomID = self.roomID
        player.preroll(atRate: 1) { [weak self, weak item] completed in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, let roomID,
                      self.acceptsItemEvent(item, generation: generation, roomID: roomID) else { return }
                DYLiveTrace.mark("hls-preroll-done", gen: generation, "completed=\(completed) \(self.traceSincePrepare)")
            }
        }
        #else
        player.preroll(atRate: 1, completionHandler: nil)
        #endif
    }

    /// AVPlayer 在试播或接管后被系统不带原因地停下（暂停预备的播放头停在 0，不在直播窗口里时会这样）。
    /// 每次试播、每次接管各补救一次：等直播窗口加载出来，播放头在窗口里就原地继续，否则跳到系统给的直播位置。
    /// 我们自己、后台和音频打断造成的暂停都带原因，不碰。
    private func recoverUnexplainedPause(hasReason: Bool) {
        let visible = UIApplication.shared.applicationState == .active
            || pictureInPicture.active || pictureInPicture.starting
        guard DYLivePiPPolicy.recoversUnexplainedPause(hasReason: hasReason, rate: player.rate, phase: phase,
                                                       visible: visible,
                                                       alreadyRecovered: recoveredUnexplainedPause),
              let item = player.currentItem else { return }
        recoveredUnexplainedPause = true
        let generation = self.generation
        let recoveringPhase = phase
        #if DEBUG
        DYLiveTrace.mark("av-resume-armed", gen: generation, "phase=\(phase) \(traceItem)")
        #endif
        liveWindowObservation = item.observe(\.loadedTimeRanges, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation, self.phase == recoveringPhase,
                      self.player.currentItem === item, self.liveWindowObservation != nil,
                      let loaded = item.loadedTimeRanges.last?.timeRangeValue, loaded.duration.seconds > 0 else { return }
                self.liveWindowObservation?.invalidate()
                self.liveWindowObservation = nil
                self.playInsideLiveWindow(item: item, loaded: loaded, generation: generation, phase: recoveringPhase)
            }
        }
    }

    /// 播放头在已加载窗口里就原地 play；否则先跳到系统的直播位置再 play。跳转回来时代或阶段变了就不播。
    private func playInsideLiveWindow(item: AVPlayerItem, loaded: CMTimeRange, generation: UUID, phase expected: DYLivePiPPhase) {
        let position = DYLivePiPPolicy.resumePosition(
            current: item.currentTime().seconds,
            loadedStart: loaded.start.seconds, loadedEnd: loaded.end.seconds,
            livePoint: item.seekableTimeRanges.last?.timeRangeValue.end.seconds)
        guard case .seek(let seconds) = position else {
            player.play()
            #if DEBUG
            DYLiveTrace.mark("av-play", gen: generation, "phase=\(expected) inPlace=true \(traceItem)")
            #endif
            if expected == .takenOver { settleHandoff(generation: generation) }
            return
        }
        #if DEBUG
        DYLiveTrace.mark("av-seek", gen: generation, "phase=\(expected) target=\(seconds) \(traceItem)")
        #endif
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .positiveInfinity) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation, self.phase == expected,
                      self.player.currentItem === item else { return }
                self.player.play()
                #if DEBUG
                DYLiveTrace.mark("av-play", gen: generation, "phase=\(expected) inPlace=false \(self.traceItem)")
                #endif
                if expected == .takenOver { self.settleHandoff(generation: generation) }
            }
        }
    }

}

struct DYLivePiPVideoSurface: UIViewRepresentable {
    @ObservedObject var session: DYLivePiPSession

    func makeUIView(context: Context) -> DYLivePiPPlayerUIView {
        let view = DYLivePiPPlayerUIView(playerLayer: session.playerLayer)
        session.noteInlineView(view)
        return view
    }

    func updateUIView(_ uiView: DYLivePiPPlayerUIView, context: Context) {
        session.syncPictureInPictureAttachment()
    }
}

final class DYLivePiPPlayerUIView: UIView {
    private let embeddedLayer: AVPlayerLayer

    init(playerLayer: AVPlayerLayer) {
        embeddedLayer = playerLayer
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(playerLayer)
        playerLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        embeddedLayer.frame = bounds
    }
}
