import SwiftUI
import UIKit
import Combine
import AVFoundation
import VLCKitSPM

struct DYLiveStream: Hashable {
    let url: URL
    let quality: String
    let isFLV: Bool
    var cacheMS: Int32 {
        #if DEBUG
        // Experiment switch for cellular HLS stalls; Release keeps the fixed values.
        if !isFLV, let value = ProcessInfo.processInfo.environment["DOUDUO_LIVE_HLS_CACHE"].flatMap(Int32.init), value > 0 {
            return value
        }
        #endif
        return isFLV ? 800 : 1500
    }
}

extension DYLiveRoom {
    func hlsURL(for quality: String) -> URL? {
        guard let value = hls[quality], !value.isEmpty,
              let url = URL(string: value),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    /// 优先连续 HTTP-FLV，避免 HLS 播放列表/分片等待；同画质 HLS 保留为兜底。
    var liveStreams: [DYLiveStream] { liveStreams(excluding: []) }

    private var liveQualityKeys: [String] {
        let flv = flv ?? [:]
        let keys = ["HD1", def ?? "", "FULL_HD1", "SD2", "SD1"]
        return keys + Array(Set(hls.keys).union(flv.keys)).sorted()
    }

    fileprivate func liveStreams(excluding excludedURLs: Set<URL>) -> [DYLiveStream] {
        liveStreams(for: liveQualityKeys, excluding: excludedURLs)
    }

    fileprivate func playableQualityKeys(excluding excludedURLs: Set<URL> = []) -> [String] {
        var seen = Set<String>()
        return liveQualityKeys.filter {
            seen.insert($0).inserted && !liveStreams(for: [$0], excluding: excludedURLs).isEmpty
        }
    }

    fileprivate func automaticStreams(network: DYLiveAdaptiveQuality.NetworkClass,
                                     excluding excludedURLs: Set<URL> = []) -> [DYLiveStream] {
        let tail = playableQualityKeys(excluding: excludedURLs)
        let order = DYLiveAdaptiveQuality.startOrder(available: Set(tail), network: network, tail: tail)
        return liveStreams(for: order, excluding: excludedURLs)
    }

    fileprivate func rememberedAutomaticStreams(from tier: String, excluding excludedURLs: Set<URL>,
                                                current: DYLiveStream? = nil) -> [DYLiveStream] {
        let tiers = Array(DYLiveAdaptiveQuality.tiers(from: tier))
        guard let current else { return liveStreams(for: tiers, excluding: excludedURLs) }
        return [current] + liveStreams(for: tiers, excluding: excludedURLs.union([current.url]))
    }

    /// 手动档单独解析，不能让另一档先占用同一个 URL。
    func liveStreams(for quality: String) -> [DYLiveStream] {
        liveStreams(for: [quality])
    }

    fileprivate func liveStreams(for keys: [String], excluding excludedURLs: Set<URL> = []) -> [DYLiveStream] {
        let flv = flv ?? [:]
        var seen = excludedURLs
        var result: [DYLiveStream] = []
        #if DEBUG
        let hlsOnly = ProcessInfo.processInfo.environment["DOUDUO_LIVE_HLS"] == "1"
        #else
        let hlsOnly = false
        #endif
        for key in keys where !key.isEmpty {
            for isFLV in [true, false] where !(hlsOnly && isFLV) {
                guard let value = (isFLV ? flv : hls)[key], let url = URL(string: value),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? ""), seen.insert(url).inserted else { continue }
                result.append(DYLiveStream(url: url, quality: key, isFLV: isFLV))
            }
        }
        return result
    }
}

/// 进房接口（webcast/room/web/enter）只用来换 H.264 播放线路：匿名直连，不经过隐藏网页、不带登录 cookie。
/// 2026-11-28 实测：经隐藏网页（带登录 + 页面签名）发出去回 200 空包；只带一个匿名 ttwid 直连则稳定返回，约 0.4 秒。
/// 只拿流地址，不碰账号，所以就算被风控也牵连不到登录。
@MainActor
enum DYLiveEnterClient {
    private static var ttwid: String?
    private static var ttwidTask: Task<String?, Never>?

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.timeoutIntervalForRequest = 6
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    private static var statsCache: [String: (like: Int?, viewers: String?, total: String?)] = [:]
    static func cachedStats(webRid: String) -> (like: Int?, viewers: String?, total: String?)? { statsCache[webRid] }
    static func stats(webRid: String) async -> (like: Int?, viewers: String?, total: String?)? {
        if let c = statsCache[webRid] { return c }
        guard let s = await streams(webRid: webRid) else { return nil }
        let v = (like: s.likeCount, viewers: s.viewers, total: s.totalViewers)
        statsCache[webRid] = v
        if statsCache.count > 60 { statsCache.removeAll() ; statsCache[webRid] = v }
        return v
    }

    static func streams(webRid: String) async -> DYLiveEnterStreams? {
        guard !webRid.isEmpty else { return nil }
        for attempt in 0..<2 {
            guard let tt = await anonymousTTWID(fresh: attempt > 0) else { return nil }
            var q = URLComponents(string: "https://live.douyin.com/webcast/room/web/enter/")!
            q.queryItems = [("aid", "6383"), ("app_name", "douyin_web"), ("live_id", "1"), ("device_platform", "web"),
                            ("language", "zh-CN"), ("enter_from", "web_live"), ("cookie_enabled", "true"),
                            ("screen_width", "1440"), ("screen_height", "900"), ("browser_language", "zh-CN"),
                            ("browser_platform", "MacIntel"), ("browser_name", "Safari"), ("browser_version", "26.0"),
                            ("channel", "channel_pc_web"), ("enter_source", ""), ("web_rid", webRid)]
                .map { URLQueryItem(name: $0.0, value: $0.1) }
            guard let url = q.url else { return nil }
            var r = URLRequest(url: url)
            r.setValue(DouyinWeb.userAgent, forHTTPHeaderField: "User-Agent")
            r.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            r.setValue("https://live.douyin.com/\(webRid)", forHTTPHeaderField: "Referer")
            r.setValue("ttwid=\(tt)", forHTTPHeaderField: "Cookie")
            guard let (data, resp) = try? await session.data(for: r) else { return nil }
            let http = (resp as? HTTPURLResponse)?.statusCode ?? -1
            if let s = DYLiveEnterStreams.parse(data) { return s }
            DYLiveModel.log("DDLIVE_H264 why=enter-miss http=\(http) bytes=\(data.count) attempt=\(attempt)")
            // 空包多半是这个 ttwid 被限了：换一个再试一次；有内容但不是在播的房间就不用再试
            if !data.isEmpty { return nil }
        }
        return nil
    }

    /// 匿名 ttwid：对直播首页发一次 HEAD 就会下发，进程内复用
    private static func anonymousTTWID(fresh: Bool) async -> String? {
        if fresh { ttwid = nil; ttwidTask = nil }
        if let ttwid { return ttwid }
        if let ttwidTask { return await ttwidTask.value }
        let task = Task<String?, Never> {
            var r = URLRequest(url: URL(string: "https://live.douyin.com/")!)
            r.httpMethod = "HEAD"
            r.setValue(DouyinWeb.userAgent, forHTTPHeaderField: "User-Agent")
            guard let (_, resp) = try? await session.data(for: r), let h = resp as? HTTPURLResponse, let url = h.url else { return nil }
            var fields: [String: String] = [:]
            for (k, v) in h.allHeaderFields { fields["\(k)"] = "\(v)" }
            return HTTPCookie.cookies(withResponseHeaderFields: fields, for: url).first { $0.name == "ttwid" }?.value
        }
        ttwidTask = task
        let value = await task.value
        ttwidTask = nil
        ttwid = value
        if value == nil { DYLiveModel.log("DDLIVE_H264 why=no-ttwid") }
        return value
    }
}

/// 内存中的输入标识同时约束房间、档位和播放代际；其中的地址不写入日志或缓存。
struct DYFeaturedPiPInput: Equatable {
    let generation: UUID
    let roomID: String
    let webRid: String
    let quality: String
    let listedHLS: URL

    func replacement(_ room: DYLiveRoom) -> URL? {
        guard room.id == roomID, room.webRid == webRid,
              let url = room.hlsURL(for: quality), url != listedHLS else { return nil }
        return url
    }
}

/// 只在本次原源尝试期间持有的元数据，不持有播放器或媒体。
struct DYFeaturedPiPMetadata {
    let url: URL
    let receivedAt: TimeInterval

    func isFresh(at now: TimeInterval) -> Bool {
        now >= receivedAt && now - receivedAt < 15
    }
}

struct DYFeaturedPiPDetail {
    let input: DYFeaturedPiPInput
    let url: URL?
    let session: Int
    let resolvedAt: TimeInterval
    let originalFailure: DYLivePiPPrepFailure?
    let reused: Bool

    /// 同一网页会话内，仅复用近期已出画的详情与完全相同的原地址。不续期。
    func reuse(for current: DYFeaturedPiPInput, session: Int?, now: TimeInterval) -> Self? {
        guard let url, originalFailure == .noPicture, session == self.session,
              now >= resolvedAt, now - resolvedAt < 15,
              current.roomID == input.roomID, current.webRid == input.webRid,
              current.quality == input.quality, current.listedHLS == input.listedHLS else { return nil }
        return Self(input: current, url: url, session: self.session, resolvedAt: resolvedAt,
                    originalFailure: originalFailure, reused: true)
    }
}

enum DDLogWriter {
    static let queue = DispatchQueue(label: "douduo.log", qos: .utility)
    /// 带月-日：问题反馈附带日志时能和提交时间对上（以前只有时分秒，跨天分不清）
    nonisolated(unsafe) static let formatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss"; return f }()
    nonisolated(unsafe) private static var handle: FileHandle?
    /// 储存空间页「清理缓存」：删掉诊断日志 ddlog.txt，下次写日志时重建
    static func clear() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                try? handle?.close()
                handle = nil
                let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ddlog.txt")
                continuation.resume(returning: DYStorageFiles.removeIfPresent(url))
            }
        }
    }

    static func append(_ line: String) {
        if handle == nil, let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let url = dir.appendingPathComponent("ddlog.txt")
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            handle = try? FileHandle(forWritingTo: url)
            handle?.seekToEndOfFile()
        }
        handle?.write(Data(line.utf8))
    }
}

extension DYLiveStream {
    func transportAttempt(fallbackMemo: DYLiveTransportPolicy.FallbackMemo = .init()) -> DYLiveTransportPolicy.Attempt {
        .init(url: url, isFLV: isFLV, preferHTTPS: DYLiveHTTPSPreference.enabled, fallbackMemo: fallbackMemo)
    }
}

@MainActor
final class DYLiveModel: ObservableObject {
    @Published var rooms: [DYLiveRoom] = []
    @Published var currentID: String? {
        didSet {
            if currentID != oldValue {
                fallbackMemo = .init()
                pipDeferral = DYLivePiPDeferral()
                clearQualityNoticeForVisit()
                clearAutomaticSourceHistory()
            }
        }
    }
    @Published var error: String?
    @Published var playbackError: String?
    @Published var loading = false
    private(set) var fetchedAt = Date.distantPast
    @Published var ready = false {
        didSet {
            if ready {
                pipDeferral.noteReady(at: ProcessInfo.processInfo.systemUptime)
            } else {
                suspendPictureWatchdog()
                resetAdaptiveEvidence()
            }
        }
    }
    @Published private var pausedPiPReturn = DYLivePausedReturn()
    var isPausedAfterPiPReturn: Bool {
        pausedPiPReturn.holds(currentRoom: currentID, sourceRoom: roomRef?.id, generation: streamGeneration)
    }
    var playbackOverlay: DYLivePlaybackOverlay {
        .resolve(ready: ready, hasError: playbackError != nil, paused: isPausedAfterPiPReturn)
    }
    /// 当前这一路解码出的画面尺寸。只在尺寸变化时更新，用来重新判断横屏分屏。
    @Published var playbackVideoSize: CGSize = .zero
    @Published private var landscapeSizeLoad: DYLiveLandscapeContext.Load?

    var canChooseLandscapeQuality: Bool {
        loadedRoom != nil && loadedRoom == currentID && roomRef?.id == currentID && !qualityDialogOptions.isEmpty
    }

    func landscapeContext(selected: Bool, active: Bool, covered: Bool, liveDialog: DYLiveLandscapeDialog?) -> DYLiveLandscapeContext {
        let load: DYLiveLandscapeContext.Load? = loadedRoom != nil && loadedRoom == currentID && roomRef?.id == currentID
            ? .init(generation: streamGeneration, id: vlc.loadID) : nil
        return DYLiveLandscapeContext(
            roomID: currentID, selected: selected, entered: entered, visible: active && visible && !browsing,
            covered: covered, pipOwnsPlayback: usesAVPlayerSurface,
            ready: ready && playbackError == nil, currentLoad: load, measuredLoad: landscapeSizeLoad,
            videoSize: .init(width: vlc.videoSize.width, height: vlc.videoSize.height), liveDialog: liveDialog)
    }
    @Published var zone: DYLiveZone?
    /// 关注的主播里正在开播的（网页版直播首页顶上那排头像，复用同一个接口）
    @Published var followLive: [DYLiveRoom] = []
    /// 最近一次关注列表的分类。空数组本身不能当成未登录。
    @Published var followLiveKind: DYFollowLiveKind?
    private var followLiveFetchedAt = Date.distantPast
    private var loadedFollowSession = -1
    private var followedOnly = false
    @Published var clean = false
    /// 「铺满」：开着时画面和屏幕同方向就裁剪铺满（横对横、竖对竖），关掉一律完整显示。
    /// 默认开（跟以前竖屏直播在竖屏上默认铺满一致）；记住偏好，预览、进房、换直播间都沿用
    @Published var fillScreen: Bool = DYVideoFit.storedFillWidth(in: .standard) {
        didSet { if DYVideoFit.storedFillWidth(in: .standard) != fillScreen { DYVideoFit.setFillWidth(fillScreen, in: .standard) } }
    }
    @Published var entered = false {
        didSet { if !entered { resetAdaptiveEvidence() } }
    }
    /// 「发现更多」面板展开（在挑直播间）：不播任何直播，免得后台挂着一个还在出声
    var browsing = false {
        didSet {
            if browsing {
                suspendPictureWatchdog()
                resetAdaptiveEvidence()
            }
        }
    }
    /// 手动选的清晰度（nil = 自动，按网络类型选择起播档）；全局记住，换直播间也沿用
    @Published var quality: String? = DYLiveModel.loadSavedQuality() {
        didSet {
            #if DEBUG
            if changingStallObservationQuality { return }
            #endif
            if quality != oldValue { resetAdaptivePreference() }
        }
    }

    private static func loadSavedQuality(from defaults: UserDefaults = .standard) -> String? {
        let qualityKey = "douyin_live_quality_v1"
        let migrationKey = "douyin_live_quality_sd_names_v2"
        let saved = defaults.string(forKey: qualityKey)
        guard !defaults.bool(forKey: migrationKey) else { return saved }

        let migrated = qualityPreservingLegacyLabel(saved)
        if migrated != saved { defaults.set(migrated, forKey: qualityKey) }
        defaults.set(true, forKey: migrationKey)
        return migrated
    }

    private static func qualityPreservingLegacyLabel(_ saved: String?) -> String? {
        switch saved {
        case "SD1": return "SD2"
        case "SD2": return "SD1"
        default: return saved
        }
    }

    /// 这个直播间有的清晰度，高到低
    var qualityOptions: [String] {
        orderedQualityOptions(from: availableQualities)
    }
    var qualityDialogOptions: [String] {
        let available = availableQualities
        let known = orderedQualityOptions(from: available)
        return known + available.subtracting(known).sorted()
    }
    private var availableQualities: Set<String> {
        guard let room = roomRef else { return [] }
        let listedHLS = listedHLSBeforeH264Upgrade(for: room)
        let listedTiers = listedHLS.keys.filter { quality in
            !roomWithListedHLS(room, quality: quality, listedHLS: listedHLS).liveStreams(for: quality).isEmpty
        }
        return Set(room.playableQualityKeys()).union(listedTiers)
    }
    private func orderedQualityOptions(from available: Set<String>) -> [String] {
        ["ORIGION", "FULL_HD1", "HD1", "SD2", "SD1"].filter(available.contains)
    }
    static func qualityName(_ q: String) -> String {
        ["ORIGION": "原画", "FULL_HD1": "蓝光", "HD1": "超清", "SD2": "高清", "SD1": "标清"][q] ?? q
    }
    var playingQuality: String? {
        guard let loadedRoom, loadedRoom == currentID, loadedRoom == roomRef?.id,
              ready || pipSession.hasTakenOver else { return nil }
        return sources.first?.quality
    }
    var automaticQualityTitle: String {
        guard quality == nil, loadedRoom == currentID,
              let tier = adaptiveTrial?.previous.quality ?? playingQuality else { return "自动" }
        return "自动（\(Self.qualityName(tier))）"
    }
    var canChangeFailedQuality: Bool {
        loadedRoom == currentID && roomRef?.id == currentID
            && requiredQuality != nil && sources.isEmpty && playbackError != nil
    }
    @Published private(set) var qualityNotice: String?
    private var didShowQualityNotice = false
    private var qualityNoticeTask: Task<Void, Never>?

    private func showQualityNoticeIfNeeded() {
        guard entered, !didShowQualityNotice, let unavailableQuality, let playingQuality,
              ready, loadedRoom == currentID, visible, !browsing, !suspended, !audioInterrupted,
              !pipSession.hasTakenOver, UIApplication.shared.applicationState == .active,
              !DDPlayback.shared.coverHold, vlc.mediaPlayer.hasVideoOut else { return }
        didShowQualityNotice = true
        showQualityNotice("这个直播间没有\(Self.qualityName(unavailableQuality))，正在播放\(Self.qualityName(playingQuality))")
    }

    private func showQualityNotice(_ message: String) {
        dismissQualityNotice()
        qualityNotice = message
        qualityNoticeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.qualityNotice = nil
        }
    }

    private func dismissQualityNotice() {
        qualityNoticeTask?.cancel()
        if qualityNotice != nil { qualityNotice = nil }
    }

    private func clearQualityNoticeForVisit() {
        dismissQualityNotice()
        didShowQualityNotice = false
    }

    @Published var manualPiPNotice: String?

    func requestLivePiP() {
        guard !pipSession.manualRequestInProgress, !pipSession.pipActive else { return }
        if let notice = DYLivePiPPolicy.manualUnavailableMessage(readiness: pipReadiness) {
            manualPiPNotice = notice
            preparePiPHandoffIfNeeded(manual: true)
            return
        }
        releaseWarm(reason: "pip-start")
        if !pipSession.requestManualPiP() {
            manualPiPNotice = "暂时无法开启画中画，请稍后重试。"
            updateWarmNext()
        }
        if pipSession.manualRequestInProgress || pipSession.pipActive {
            suspendPictureWatchdog()
            resetAdaptiveEvidence()
        }
        #if DEBUG
        if pipSession.manualRequestInProgress || pipSession.pipActive { stallProbe.startingPiP() }
        #endif
    }
    func setQuality(_ q: String?) {
        #if DEBUG
        stallProbe.manualQuality()
        #endif
        if quality == q { resetAdaptivePreference() }
        quality = q
        UserDefaults.standard.set(q, forKey: "douyin_live_quality_v1")
        retry()
    }
    @Published var muted: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.environment["DOUDUO_TEST_MUTE"] == "1"
        #else
        false
        #endif
    }() {
        didSet {
            pipSession.setMuted(muted)
            guard !pipSession.isAudibleOwner else { return }
            vlc.outputMuted = muted
            if !muted, sessionReleased {
                if activatePlaybackSession() {
                    vlc.reopenAudioOutput()
                    sessionReleased = false
                }
            } else {
                vlc.mediaPlayer.audio?.isMuted = muted
            }
        }
    }
    /// 当前这一路。切到预加载好的下一间时会换成那一路（见「预加载下一间」），所以不是常量。
    @Published private(set) var vlc = VLCPlayerController()
    /// 当前这一路自己的画面视图：界面只负责把它挂上去，换台时连视图一起换，已经在出画的画面不用重连
    private(set) var videoView = VLCPlayerUIView()
    let pipSession = DYLivePiPSession()
    private var returnToVLCObserver: AnyCancellable?
    /// 后台关窗后，App 处在 inactive 的窗口里：等 UIKit 真正 active 再消费一次重连。
    private var closedPiPResumeObserver: AnyCancellable?
    private var pipSessionChange: AnyCancellable?
    private var adaptivePiPPhaseChange: AnyCancellable?
    private var pipDeferral = DYLivePiPDeferral()
    /// 预备时限、试播时限和失败后的那一次重试共用这一个任务；取消预备时一起取消。
    private var pipPrepareTask: Task<Void, Never>?
    /// 这一代流里 HLS 预备的失败记账；换源、换房、重连从零开始。
    @Published private var pipAttempts = DYLivePiPAttempts()
    @Published private var pipRetryPending = false
    private var lastPreparedHLS: URL?
    @Published private var featuredPiPDetail: DYFeaturedPiPDetail?
    private var verifiedFeaturedPiPDetail: DYFeaturedPiPDetail?
    private weak var featuredPiPBridge: DouyinBridge?
    private var prefetchGeneration: UUID?
    private var featuredPrefetch: (input: DYFeaturedPiPInput, session: Int, bridge: DouyinBridge,
                                    task: Task<DYFeaturedPiPMetadata?, Never>)?
    private var pipActiveObserver: NSObjectProtocol?
    #if DEBUG
    private lazy var stallProbe = DYLiveStallProbe(model: self)
    var stallSavedQuality: String? { UserDefaults.standard.string(forKey: "douyin_live_quality_v1") }
    private var changingStallObservationQuality = false
    private var stallAutoSnapshot: (room: String, quality: String?, history: DYLiveAutomaticSources)?

    func beginStallAutoObservation(in room: DYLiveRoom) {
        guard stallAutoSnapshot == nil else { return }
        stallAutoSnapshot = (room.id, quality, automaticSources)
        clearAutomaticSourceHistory()
        changingStallObservationQuality = true
        quality = nil
        changingStallObservationQuality = false
        stallProbe.beginAutoObservation(room: room.id)
        loadedRoom = nil
        play(room)
    }

    func restoreStallAutoObservation() {
        guard let snapshot = stallAutoSnapshot else { return }
        stallAutoSnapshot = nil
        clearAutomaticSourceHistory()
        if snapshot.room == currentID { automaticSources = snapshot.history }
        changingStallObservationQuality = true
        quality = snapshot.quality
        changingStallObservationQuality = false
    }

    var stallEligibility: DYLiveStallEligibility {
        DYLiveStallEligibility(
            active: UIApplication.shared.applicationState == .active, visible: visible,
            sameRoom: loadedRoom != nil && loadedRoom == currentID && roomRef?.id == currentID,
            cover: DDPlayback.shared.coverHold, pip: pipSession.phase,
            pipStarting: pipSession.manualRequestInProgress || pipSession.startupPending || pipSession.pipActive,
            paused: isPausedAfterPiPReturn, interrupted: audioInterrupted,
            suspended: suspended, browsing: browsing, entered: entered)
    }
    private var traceFirstProgress: UUID?
    private var traceVLCPlaying: AnyCancellable?
    private var traceGap: (generation: UUID, start: TimeInterval, last: TimeInterval, longest: TimeInterval, ticks: Int)?
    #endif
    var usesAVPlayerSurface: Bool { pipSession.hasTakenOver }
    /// 预备中的 HLS 画面层也要挂进窗口（压在 VLC 下面），首帧才会就绪。
    var mountsPiPLayer: Bool { pipSession.preparing || pipSession.prepared || pipSession.hasTakenOver }

    private var pipHLSQualities: Set<String> {
        Set((roomRef?.hls ?? [:]).compactMap { $0.value.isEmpty ? nil : $0.key })
            .union(sources.filter { !$0.isFLV }.map(\.quality))
    }

    private func playbackHLSURL(for quality: String) -> URL? {
        roomRef?.hlsURL(for: quality) ?? sources.first { !$0.isFLV && $0.quality == quality }?.url
    }

    private func pipHandoffDecision(vlcShowsPicture: Bool, handoffInProgress: Bool,
                                    appActive: Bool, coverHold: Bool) -> DYLiveHandoffDecision {
        DYLivePiPPolicy.handoffDecision(
            vlcPlaysFLV: sources.first?.isFLV == true, vlcQuality: sources.first?.quality,
            hlsQualities: pipHLSQualities, vlcShowsPicture: vlcShowsPicture, handoffInProgress: handoffInProgress,
            appActive: appActive, coverHold: coverHold)
    }

    var pipReadiness: DYLivePiPReadiness {
        let sourceExclusion: DYLiveHandoffExclusion?
        switch pipHandoffDecision(vlcShowsPicture: true, handoffInProgress: false, appActive: true, coverHold: false) {
        case .skip(let reason) where reason == .noHLS || reason == .hlsMissingAtQuality: sourceExclusion = reason
        default: sourceExclusion = nil
        }
        return DYLivePiPPolicy.readiness(
            sourceExclusion: sourceExclusion,
            vlcShowsPicture: ready && vlc.mediaPlayer.hasVideoOut,
            phase: pipSession.phase,
            possible: loadedRoom == currentID && ready && pipSession.manualPiPAvailable,
            attempts: pipAttempts, retryPending: pipRetryPending,
            resolvingDetail: pendingFeaturedPiPInput != nil)
    }

    var manualPiPIndicator: DYLivePiPIndicator? {
        let current = visible && !browsing && !suspended && !audioInterrupted && ready
            && loadedRoom == currentID && roomRef?.id == currentID && !DDPlayback.shared.coverHold
            && UIApplication.shared.applicationState == .active
        return DYLivePiPPolicy.indicator(readiness: pipReadiness, current: current,
            active: pipSession.pipActive, pending: pipSession.manualRequestInProgress)
    }

    private var requestGeneration = UUID()
    private var loadedRoom: String? {
        didSet { if loadedRoom != oldValue { adaptiveTrial = nil } }
    }
    private var roomRef: DYLiveRoom?
    private var sources: [DYLiveStream] = []
    private var fallbackMemo = DYLiveTransportPolicy.FallbackMemo()
    private struct SourceLoad: Equatable {
        let attemptID: UUID
        let loadID: Int
    }
    private var sourceAttempt: DYLiveTransportPolicy.Attempt?
    /// Nil until the accepted replacement actually assigns its media (including legacy replacement).
    private var sourceLoad: SourceLoad?
    private var awaitingSourceAssignment: Bool { sourceAttempt != nil && sourceLoad == nil }
    private var automaticSources = DYLiveAutomaticSources()
    private var adaptiveNotice: (generation: UUID, load: Int, tier: String)?
    private struct AdaptiveTrial {
        let room: DYLiveRoom
        let previous: DYLiveStream
        let generation: UUID
        var mediaOwner: (load: Int, player: ObjectIdentifier, media: ObjectIdentifier)?
        var outcome: DYLiveAdaptiveTrialOutcome
        var tier: String { outcome.tier }
    }
    private var adaptiveTrial: AdaptiveTrial?
    private var networkCap: (room: String, generation: UUID, load: Int, from: String)?
    private var upgradeGate = DYLiveUpgradeGate()
    private var cellularObservation: (first: TimeInterval, last: TimeInterval)?
    private var adaptiveNetwork: DYLiveAdaptiveQuality.NetworkClass {
        .init(cellular: DYNetPath.shared.knownCellular)
    }
    private var adaptivePolicy = DYLiveAdaptiveQuality()
    private var adaptiveEpoch = UUID()
    private var adaptiveLoadID: Int?
    private var playbackSamplingTask: Task<Void, Never>?
    private var pictureWatchdog: (load: Int, policy: DYLivePictureWatchdog)?
    private var pictureEpoch = UUID()
    #if DEBUG
    private var lastAdaptiveBlock: String?
    private static let adaptiveUpgradeSeconds: TimeInterval = {
        let value = ProcessInfo.processInfo.environment["DOUDUO_LIVE_ADAPTIVE_UPGRADE_SECS"].flatMap(Double.init)
        return value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 180
    }()
    private static let adaptiveDryRun = ProcessInfo.processInfo.environment["DOUDUO_LIVE_ADAPTIVE_DRYRUN"] == "1"
    #endif
    private var requiredQuality: String?
    private var unavailableQuality: String?
    private var retryTask: Task<Void, Never>?
    private var startedAt = ProcessInfo.processInfo.systemUptime
    private var startupAnchor: TimeInterval?
    private var didExtendStartup = false
    private(set) var streamGeneration = UUID() {
        didSet {
            if streamGeneration != oldValue {
                adaptiveTrial = nil
                sourceAttempt = nil
                sourceLoad = nil
                pipDeferral = DYLivePiPDeferral()
            }
        }
    }
    private let lifecycleID = UUID()
    private var visible = false
    /// 前后台过渡已经开始。重复回调不能再改策略，也不能再重连一次。
    private var suspended = false
    /// 后台声音关闭时，这次进后台已经停掉媒体。回前台必须重开，不能复用。
    private var stoppedForBackground = false
    /// 这次离开前台的墙钟时间。不用会在睡眠中停住的 systemUptime。
    private var suspendedAt: Date?
    /// 系统打断了音频。恢复时不能把打断前的缓冲接着播。
    private var audioInterrupted = false
    /// 音频会话被交还过。视频可能还在，但 VLC 的音频输出已经拆掉。
    private var sessionReleased = false
    private var interruptionObserver: NSObjectProtocol?
    /// 进入后台时输入模块已读字节。demux 计数会消化旧缓冲，不能当作新数据。
    private var inputReadAtBackground: Int64 = 0
    private var visit = DYLiveVisit()
    private var savedFeed: SavedLiveFeed?
    var isFollowedVisit: Bool { visit.followed }
    var isFollowedCatalog: Bool { followedOnly }
    /// 关注分类里的当前房间还没有播放地址时，界面用它重新解析这一间。
    @Published private(set) var catalogResolveNonce = 0

    private struct SavedLiveFeed {
        var rooms: [DYLiveRoom]
        var currentID: String?
        var zone: DYLiveZone?
        var error: String?
        var fetchedAt: Date
        var automaticSources: DYLiveAutomaticSources
    }

    func activate() {
        visible = true
        if interruptionObserver == nil {
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] note in
                Task { @MainActor in
                    self?.handleAudioInterruption(note)
                }
            }
        }
        DDPlayback.shared.register(lifecycleID, stop: { [weak self] in self?.suspendForBackground() }, start: { [weak self] in
            self?.resumeFromBackground()
        }, retainsAudioSession: { [weak self] in
            self?.wantsBackgroundAudioSession ?? false
        })
        play(roomRef)
    }
    func deactivate() {
        visible = false
        // 房内打开网页等也会失活：只收起提示，本次进房的去重保留，回来不再重复提示。
        dismissQualityNotice()
        verifiedFeaturedPiPDetail = nil
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        DDPlayback.shared.unregister(lifecycleID)
        stop()
    }

    #if DEBUG
    nonisolated static func roomTraceTag(_ id: String?) -> String {
        guard let id else { return "-" }
        var hasher = Hasher()
        hasher.combine(id)
        return String(UInt(bitPattern: hasher.finalize()), radix: 16)
    }

    /// 记录首帧后 15 秒内 VLC 时钟推进的最大间隔。
    private func traceProgress(_ time: Double) {
        guard time > 0, let roomID = loadedRoom, roomID == currentID, roomID == roomRef?.id else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if traceFirstProgress != streamGeneration {
            traceFirstProgress = streamGeneration
            DYLiveTrace.mark("vlc-first-progress", gen: streamGeneration,
                             "videoOut=\(vlc.mediaPlayer.hasVideoOut) sinceSource=\(now - startedAt)")
        }
        guard var gap = traceGap, gap.generation == streamGeneration else { return }
        gap.longest = max(gap.longest, now - gap.last)
        gap.last = now
        gap.ticks += 1
        if now - gap.start >= 15 {
            DYLiveTrace.mark("vlc-gap", gen: gap.generation,
                             "window=\(now - gap.start) max=\(gap.longest) ticks=\(gap.ticks) preparing=\(pipSession.preparing) takenOver=\(pipSession.hasTakenOver)")
            traceGap = nil
        } else {
            traceGap = gap
        }
    }

    private func traceFirstFrame(warm: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        traceGap = (streamGeneration, now, now, 0, 0)
        DYLiveTrace.mark("vlc-first-frame", gen: streamGeneration,
                         "room#=\(Self.roomTraceTag(loadedRoom)) sinceSource=\(now - startedAt) warm=\(warm)")
    }
    #endif

    /// 写日志不占主线程：时间戳在调用处取，落盘在后台串行队列（滑动起播那一帧不能做磁盘 IO）
    nonisolated static func log(_ s: String) {
        let now = Date()
        DDLogWriter.queue.async {
            let line = DDLogWriter.formatter.string(from: now) + " " + s + "\n"
            DDLogWriter.append(line)
        }
    }

    init() {
        // 画面层随 PiP 接管和释放切换，向观察房间 model 的界面转发变化。
        pipSessionChange = pipSession.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        adaptivePiPPhaseChange = pipSession.$phase.dropFirst().sink { [weak self] phase in
            if phase == .takenOver {
                self?.suspendPictureWatchdog()
                self?.resetAdaptiveEvidence()
            }
        }
        #if DEBUG
        DYLiveStallProbe.startRun()
        #endif
        bind(vlc)
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let v = DYVideoFit.storedFillWidth(in: .standard)
                if self.fillScreen != v { self.fillScreen = v }
            }
        }
        // 低电量模式 / 发热状态变了：马上按新方式重新安排下一间（两路同时播 ↔ 只截一帧）
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateWarmNext() }
            }
        }
    }

    /// 回调只认当前这一路：换台后旧的那一路还要 0.6 秒才停，它的就绪 / 出错不能算到新的这一间头上
    private func bind(_ c: VLCPlayerController) {
        #if DEBUG
        traceVLCPlaying = c.$isPlaying.removeDuplicates().dropFirst().sink { [weak self, weak c] playing in
            guard let self, let c, c === self.vlc, let roomID = self.loadedRoom,
                  roomID == self.currentID, roomID == self.roomRef?.id else { return }
            DYLiveTrace.mark("vlc-playing", gen: self.streamGeneration, "playing=\(playing)")
        }
        #endif
        c.onProgress = { [weak self, weak c] time in
            guard let self, let c, c === self.vlc,
                  self.sourceLoad?.loadID == c.loadID,
                  !self.isPausedAfterPiPReturn, !self.pipSession.isAudibleOwner else { return }
            #if DEBUG
            self.traceProgress(time)
            #endif
            if self.suspended {
                self.reapplyBackgroundMuteIfNeeded()
            } else if self.vlc.mediaPlayer.audio?.isMuted != DYLivePlaybackGate.foregroundOutputMuted(userMuted: self.muted) {
                self.vlc.mediaPlayer.audio?.isMuted = DYLivePlaybackGate.foregroundOutputMuted(userMuted: self.muted)
            }
            guard let roomID = self.loadedRoom, roomID == self.currentID,
                  roomID == self.roomRef?.id, time > 0 else { return }
            if self.ready {
                self.showQualityNoticeIfNeeded()
                return
            }
            guard self.liveCanProgress,
                  self.vlc.mediaPlayer.hasVideoOut else { return }
            if self.pictureWatchdog?.load == self.vlc.loadID {
                self.pictureWatchdog?.policy.noteVideoOutput()
            }
            self.ready = true
            self.retryTask?.cancel()
            let elapsed = String(format: "%.3f", ProcessInfo.processInfo.systemUptime - self.startedAt)
            Self.log("DDLIVE_READY elapsed=\(elapsed) videoOut=true")
            if self.didExtendStartup, let startupAnchor = self.startupAnchor {
                Self.logStartupExtension("DDLIVE_STARTUP_EXTEND_OK", anchor: startupAnchor)
            }
            self.showQualityNoticeIfNeeded()
            #if DEBUG
            self.stallProbe.firstFrame()
            self.traceFirstFrame(warm: false)
            #endif
            self.preparePiPHandoffWhenActive()
        }
        c.onVideoSize = { [weak self, weak c] size in
            guard let self, let c, c === self.vlc, let room = self.loadedRoom,
                  self.sourceLoad?.loadID == c.loadID,
                  room == self.currentID, room == self.roomRef?.id else { return }
            let load = DYLiveLandscapeContext.Load(generation: self.streamGeneration, id: c.loadID)
            if self.landscapeSizeLoad != load { self.landscapeSizeLoad = load }
            if self.playbackVideoSize != size { self.playbackVideoSize = size }
        }
        c.onError = { [weak self, weak c] in
            // The bridge checks the emitting player's callback epoch before invoking this closure.
            guard let self, let c, c === self.vlc, let roomID = self.loadedRoom,
                  let load = self.sourceLoad, load.loadID == c.loadID,
                  roomID == self.currentID, roomID == self.roomRef?.id, self.liveCanProgress else { return }
            if self.retryHTTP(after: .error, from: load) { return }
            self.tryNextSource(reason: .playback, generation: self.streamGeneration)
        }
        c.onEnd = { [weak self, weak c] in
            guard let self, let c, self.sourceLoad?.loadID == c.loadID else { return }
            #if DEBUG
            if c === self.vlc, let roomID = self.loadedRoom,
               roomID == self.currentID, roomID == self.roomRef?.id {
                self.stallProbe.sourceEnded()
            }
            #endif
            guard c === self.vlc, let roomID = self.loadedRoom,
                  roomID == self.currentID, roomID == self.roomRef?.id, self.liveCanProgress else { return }
            if self.ownedAdaptiveTrial != nil {
                self.tryNextSource(reason: .playback, generation: self.streamGeneration)
                return
            }
            self.sourceAttempt = nil
            self.recordNetworkCapFailure()
            self.cancelPiPHandoffPreparation()
            self.playbackError = "直播已结束或连接中断，可重试或上滑换台"
            self.ready = false
        }
    }

    private func unbind(_ c: VLCPlayerController) {
        #if DEBUG
        traceVLCPlaying?.cancel()
        traceVLCPlaying = nil
        c.onReplaceMode = nil
        #endif
        c.onProgress = nil; c.onVideoSize = nil; c.onError = nil; c.onEnd = nil; c.onMediaAssigned = nil
    }

    func load(_ bridge: DouyinBridge, reset: Bool = false) async {
        guard visit.acceptsRecommendation else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_LIVEMOCK"] == "1" {
            guard reset || rooms.isEmpty else { return }
            let seeded = DYLiveRoom.debugFeed()
            rooms = seeded
            currentID = seeded.first?.id
            error = nil
            fetchedAt = .distantFuture
            visit.replaceFeed(ids: rooms.map(\.id), currentID: currentID, zoneID: zone?.id)
            return
        }
        #endif
        guard !loading, !followedOnly else { return }
        let generation = requestGeneration, requestedZone = zone
        let start = ProcessInfo.processInfo.systemUptime
        loading = true
        defer { if requestGeneration == generation { loading = false } }
        do {
            let r = try await bridge.fetchLive(reset: reset, zone: requestedZone)
            guard requestGeneration == generation, zone == requestedZone else { return }
            if reset { rooms = [] }
            var seen = Set(rooms.map(\.id))
            rooms.append(contentsOf: r.filter { seen.insert($0.id).inserted })
            if !rooms.contains(where: { $0.id == currentID }) { noteVisibleRoom(rooms.first?.id) }
            fetchedAt = Date()
            error = rooms.isEmpty ? (zone == nil ? "暂时没有直播" : "这个分类暂时没有直播") : nil
            visit.replaceFeed(ids: rooms.map(\.id), currentID: currentID, zoneID: zone?.id)
            Self.log("DDLIVE_FEED count=\(r.count) elapsed=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime - start))")
        } catch {
            guard requestGeneration == generation else { return }
            if rooms.isEmpty { self.error = error.localizedDescription }
        }
    }

    func play(_ room: DYLiveRoom?) {
        guard var room else { return }
        // 列表里同一间可能还是 H.265 的旧数据（重新拉列表、从推荐卡片进来）：用换好的 H.264 版本
        let upgraded = h264.upgraded(room.id, now: Date())
        if !room.hasFLV, let upgraded { room = upgraded.room }
        if isPausedAfterPiPReturn {
            // 同房元数据刷新可保留；自动播放或迟到的旧房回调不能解除用户暂停。
            if room.id == currentID { roomRef = room }
            return
        }
        if activeH264Room?.matches(room) == false { activeH264Room = nil }
        if let upgraded, upgraded.matches(room) { activeH264Room = upgraded }
        roomRef = room
        // AVPlayer 接管后 VLC 是停着的，那不是要重开同一间的信号。
        let restart = loadedRoom != room.id || (!pipSession.hasTakenOver && !awaitingSourceAssignment
            && !vlc.hasPendingStart && DYLivePlaybackGate.shouldRestartSameRoom(
            state: playbackState(), ready: ready, hasMedia: vlc.mediaPlayer.media != nil))
        let applicationActive = UIApplication.shared.applicationState == .active
        let canStart = DYLivePlaybackGate.acceptsRoomChange(
            playbackRegisteredActive: DDPlayback.shared.appIsActive, applicationActive: applicationActive, visible: visible)
        if canStart, restart {
            // Leave the room start and reconnect marker untouched until the bridge can accept playback.
            if !browsing, deferInterruptionStart(roomID: room.id, start: { model, room in model.play(room) }) { return }
            suspended = false
            suspendedAt = nil
            // 前台正常起播已经重开了流，之前留下的「回前台再重连一次」作废。
            stoppedForBackground = false
            closedPiPResumeObserver = nil
            audioInterrupted = false
        }
        guard !browsing, canStart, !suspended else {
            if loadedRoom != room.id {
                ready = false
                playbackError = nil
            }
            return
        }
        guard restart else {
            // 同房刷新只更新 PiP 的 HLS，无需重开 VLC。
            prepareRefreshedFeaturedHLSIfNeeded()
            return
        }
        let policy = qualityPolicy(for: room)
        // 下一间已经预加载好：直接接过那一路（画面已经在出），跟刷视频一样一划就有
        if warm?.roomID == room.id, adoptWarm(room, policy: policy) { return }
        // 只有 H.265 线路：先问进房接口要 H.264 FLV（约 0.3 秒），比直接起 H.265 HLS（4–7 秒）快得多
        switch h264.next(room.id, wanted: needsH264(room), now: Date()) {
        case .play: break
        case .request:
            requestH264(room)
            holdForH264(room)
            return
        case .wait:
            holdForH264(room)
            return
        }
        holdingH264 = nil
        loadedRoom = room.id
        applyQualityPolicy(policy)
        startCurrentSource()
        #if DEBUG
        DYLiveTrace.mark("room-selected", gen: streamGeneration,
                         "room#=\(Self.roomTraceTag(room.id)) flvCount=\(sources.filter(\.isFLV).count) sourceCount=\(sources.count)")
        #endif
    }

    private func qualityPolicy(for room: DYLiveRoom) -> DYLiveQualityPolicy<DYLiveStream> {
        let preferredSources = quality.map { quality in
            let room = roomWithListedHLS(room, quality: quality, listedHLS: listedHLSBeforeH264Upgrade(for: room))
            return room.liveStreams(for: quality)
        }
        let roomSources: [DYLiveStream]
        if quality == nil, room.id == currentID {
            if let tier = automaticSources.tier {
                let remembered = room.rememberedAutomaticStreams(from: tier, excluding: automaticSources.excludedURLs)
                let cappedTiers = DYLiveAdaptiveQuality.tiers(from: adaptiveNetwork.ceiling)
                let withinCeiling = remembered.filter { cappedTiers.contains($0.quality) }
                roomSources = withinCeiling.isEmpty ? remembered : withinCeiling
            } else {
                roomSources = room.automaticStreams(network: adaptiveNetwork, excluding: automaticSources.excludedURLs)
            }
        } else {
            roomSources = quality == nil ? room.automaticStreams(network: adaptiveNetwork) : room.liveStreams
        }
        return DYLiveQualityPolicy(sources: roomSources, preferredSources: preferredSources)
    }

    private func applyQualityPolicy(_ policy: DYLiveQualityPolicy<DYLiveStream>) {
        sources = policy.candidates
        requiredQuality = policy.allowsCrossQualityFallback ? nil : quality
        unavailableQuality = policy.isMissingPreference ? quality : nil
    }

    // MARK: 预加载下一间（同推荐流里的 DYFeedLiveWarm）

    /// 官方直播划过去几乎零延迟：下一间早就连上、解码好了。这里也一样——当前这间出画后，
    /// 用第二个播放器把下一间静音（音量 0）播在窗口最底层看不见的地方；划过去时把那一路连同画面视图一起接过来。
    /// 以前只有一个播放器，每划一次都要停掉重连（H.264 FLV 也要 0.4–1.8 秒）。
    private struct WarmSlot {
        let roomID: String
        let source: DYLiveStream
        let transport: DYLiveTransportPolicy.Attempt
        let controller: VLCPlayerController
        let view: VLCPlayerUIView
        let assignedAt: TimeInterval
        /// preview 模式：只播到第一帧截图就停，不留着给划过去接手
        let preview: Bool
    }
    private var warm: WarmSlot?
    private var warmKeeper: Task<Void, Never>?
    private var warmCap: Task<Void, Never>?
    /// 现在用哪种预加载（见 DYLivePreloadPolicy）：低电量 / 用流量 / 发热时只截一帧，其余两路同时播
    var preloadMode: DYLivePreloadMode {
        #if DEBUG
        if let m = ProcessInfo.processInfo.environment["DOUDUO_LIVE_PRELOAD"].flatMap(DYLivePreloadMode.init(rawValue:)) { return m }
        #endif
        return DYLivePreloadPolicy.mode(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                        cellular: DYNetPath.shared.cellular,
                                        thermal: ProcessInfo.processInfo.thermalState.rawValue)
    }

    /// preview 模式截到的各间画面：划过去（以及划的过程中）先显示它，出画后由真画面盖过
    @Published private(set) var previewFrames: [String: UIImage] = [:]
    private var previewAt: [String: Date] = [:]

    func previewFrame(for id: String) -> UIImage? {
        guard let at = previewAt[id], Date().timeIntervalSince(at) < DYLivePreloadPolicy.previewShowSeconds else { return nil }
        return previewFrames[id]
    }

    private func previewFresh(_ id: String) -> Bool {
        previewAt[id].map { Date().timeIntervalSince($0) < DYLivePreloadPolicy.previewFreshSeconds } ?? false
    }

    /// 省流量用流量时、VLC 停播积压、线程吃紧时都不预加载（同推荐流）
    private var warmAllowed: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_LIVE_NOWARM"] == "1" { return false }
        #endif
        return !DYStream.saving && VLCPlayerCensus.releaseBacklog < 2 && !DYThreadGuard.pressured
    }

    /// 下一间（往上滑看到的那间）。还在等进房接口换 H.264 的先不预加载，换好后 warmNeighbors 会再叫一次。
    private func warmTarget() -> (DYLiveRoom, DYLiveStream)? {
        guard visible, !suspended, !browsing, ready, warmAllowed,
              !pipSession.preparing, !pipRetryPending,
              !pipSession.manualRequestInProgress, !pipSession.hasTakenOver,
              UIApplication.shared.applicationState == .active,
              let id = currentID, loadedRoom == id,
              let i = rooms.firstIndex(where: { $0.id == id }), rooms.indices.contains(i + 1) else { return nil }
        var next = rooms[i + 1]
        if !next.hasFLV, let up = h264.upgraded(next.id, now: Date()) { next = up.room }
        if needsH264(next) { return nil }
        guard let source = qualityPolicy(for: next).candidates.first else { return nil }
        return (next, source)
    }

    func updateWarmNext() {
        guard let (room, source) = warmTarget() else {
            // 当前这间还在起播时别丢掉已经预加载好的（可能马上就划过去）；其余情况才放掉
            if !ready || !visible || suspended || browsing { return }
            releaseWarm(reason: "no-target")
            return
        }
        let mode = preloadMode
        if let w = warm, w.roomID == room.id, w.source == source, w.preview == (mode == .preview) { return }
        if mode == .preview, previewFresh(room.id) {
            if warm != nil { releaseWarm(reason: "preview-fresh") }
            return
        }
        releaseWarm(reason: "switch")
        guard let window = Self.keyWindow else { return }
        let c = VLCPlayerController()
        c.outputMuted = false
        let v = VLCPlayerUIView(frame: window.bounds)
        v.controller = c
        v.fillWidth = fillScreen   // 跟当前这一路同一个铺满设置，接手时画面不跳
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // 窗口最底层：被整个界面盖住看不见，但在视图树里、有尺寸，VLC 照常解码出画
        window.insertSubview(v, at: 0)
        c.boundSurface = v
        c.mediaPlayer.drawable = v
        let transport = source.transportAttempt()
        c.play(url: transport.url, headers: DYMedia.liveHeaders, cachingMs: source.cacheMS)
        let assignedAt = ProcessInfo.processInfo.systemUptime
        c.mediaPlayer.audio?.volume = 0
        warm = WarmSlot(roomID: room.id, source: source, transport: transport, controller: c, view: v,
                        assignedAt: assignedAt, preview: mode == .preview)
        Self.log("DDLIVEWARM2 start room=\(room.id.suffix(6)) q=\(source.quality) flv=\(source.isFLV) mode=\(mode.rawValue)")
        // 音量 0 而不是静音：静音会停掉音频输出，接过来时要重开、声音晚一截（同 DYFeedLiveWarm）。
        // 音频输出建好前设音量无效，前 3 秒每 30ms 盯一次
        warmKeeper?.cancel()
        warmKeeper = Task { @MainActor [weak c] in
            let t0 = CACurrentMediaTime()
            while !Task.isCancelled {
                guard let audio = c?.mediaPlayer.audio else { break }
                if audio.volume != 0 { audio.volume = 0 }
                if audio.isMuted { audio.isMuted = false }
                try? await Task.sleep(for: .milliseconds(CACurrentMediaTime() - t0 < 3 ? 30 : 200))
            }
        }
        warmCap?.cancel()
        let roomID = room.id
        if mode == .preview {
            warmCap = Task { @MainActor [weak self] in await self?.capturePreview(roomID: roomID, controller: c) }
        } else {
            warmCap = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(DYLivePreloadPolicy.fullMaxSeconds))
                guard !Task.isCancelled else { return }
                self?.releaseWarm(reason: "cap")
            }
        }
    }

    /// preview：等到第一帧，截一张就停（每间只播约 1 秒，不再持续下载、解码）。
    /// 停在这间久了画面会变旧，过一阵再叫一次 updateWarmNext，旧了就重截。
    private func capturePreview(roomID: String, controller c: VLCPlayerController) async {
        let t0 = CACurrentMediaTime()
        while !Task.isCancelled, warm?.controller === c, CACurrentMediaTime() - t0 < DYLivePreloadPolicy.previewProbeSeconds {
            if c.mediaPlayer.hasVideoOut, c.videoSize.width > 0, c.current > 0 { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !Task.isCancelled, warm?.controller === c else { return }
        guard c.mediaPlayer.hasVideoOut, c.videoSize.width > 0 else {
            releaseWarm(reason: "preview-timeout")
            return
        }
        let image = await Self.snapshot(c)
        guard warm?.controller === c else { return }
        let ms = Int((CACurrentMediaTime() - t0) * 1000)
        if let image {
            previewFrames[roomID] = image
            previewAt[roomID] = Date()
            // 只留最近几间
            while previewAt.count > 8, let oldest = previewAt.min(by: { $0.value < $1.value })?.key {
                previewAt[oldest] = nil
                previewFrames[oldest] = nil
            }
        }
        Self.log("DDLIVEWARM2 preview room=\(roomID.suffix(6)) ok=\(image != nil ? 1 : 0) after=\(ms)ms")
        releaseWarm(reason: image == nil ? "preview-miss" : "preview-done")
        guard image != nil else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(DYLivePreloadPolicy.previewFreshSeconds + 1))
            self?.updateWarmNext()
        }
    }

    private static let snapshotQueue = DispatchQueue(label: "douduo.live.preview", qos: .userInitiated)

    /// 截当前画面。VLCKit 截不到图时会直接 @throw NSException（见 DYLiveAmbient），交给 DDTryObjC 接住当没截到。
    private static func snapshot(_ c: VLCPlayerController) async -> UIImage? {
        guard let mp = c.mediaPlayer else { return nil }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("dd-live-preview-\(UUID().uuidString).png").path
        return await withCheckedContinuation { (cont: CheckedContinuation<UIImage?, Never>) in
            snapshotQueue.async {
                var reason: NSString?
                let ok = DDTryObjC({ mp.saveVideoSnapshot(at: path, withWidth: 720, andHeight: 0) }, &reason)
                // 先整份读进内存再删文件（UIImage(contentsOfFile:) 是延迟读的）；解码也放在后台
                let image = ok ? (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap(UIImage.init(data:)).map { $0.preparingForDisplay() ?? $0 } : nil
                try? FileManager.default.removeItem(atPath: path)
                cont.resume(returning: image)
            }
        }
    }

    func releaseWarm(reason: String) {
        warmKeeper?.cancel(); warmKeeper = nil
        warmCap?.cancel(); warmCap = nil
        guard let w = warm else { return }
        warm = nil
        Self.log("DDLIVEWARM2 drop room=\(w.roomID.suffix(6)) reason=\(reason) after=\(Int((ProcessInfo.processInfo.systemUptime - w.assignedAt) * 1000))ms")
        DYFeedLiveWarm.dispose(controller: w.controller, view: w.view)
    }

    /// 划到预加载好的那间：接过那一路当当前播放器。那一路坏了（出错 / 已结束）返回 false，照常现连。
    private func adoptWarm(_ room: DYLiveRoom, policy: DYLiveQualityPolicy<DYLiveStream>) -> Bool {
        guard let w = warm, w.roomID == room.id else { return false }
        // 接手时按当前网络和画质重新校验，避免切网前的预热跳过自动起档。
        let matchesPolicy = quality == nil ? policy.candidates.first == w.source : policy.candidates.contains(w.source)
        guard !DYStream.saving, matchesPolicy else {
            releaseWarm(reason: "quality-changed")
            return false
        }
        warm = nil
        warmKeeper?.cancel(); warmKeeper = nil
        warmCap?.cancel(); warmCap = nil
        let state = w.controller.mediaPlayer.state
        let warmHasFrame = w.controller.mediaPlayer.hasVideoOut && w.controller.current > 0
        // preview 那一路本来马上就要停，还没出画就不接，照常现连（屏幕上先垫着截到的画面）
        guard state != .error, state != .ended, state != .stopped, !(w.preview && !warmHasFrame) else {
            Self.log("DDLIVEWARM2 drop room=\(w.roomID.suffix(6)) reason=broken state=\(state.rawValue)")
            DYFeedLiveWarm.dispose(controller: w.controller, view: w.view)
            return false
        }
        beginLiveStream()
        holdingH264 = nil
        // 旧的那一路：立刻无声，0.6 秒后再停、停完再留 10 秒才放（防主线程析构卡死，见 DYFeedLiveWarm）
        let old = vlc
        unbind(old)
        old.cancelInterruptionRebuild()
        DYFeedLiveWarm.stopLater(old, retiring: true)
        w.view.removeFromSuperview()
        vlc = w.controller
        videoView = w.view
        bind(vlc)
        loadedRoom = room.id
        // Keep the already-running transport even if the preference changed while it was warm.
        sourceAttempt = w.transport
        fallbackMemo.record(w.transport)
        sourceLoad = SourceLoad(attemptID: w.transport.id, loadID: w.controller.loadID)
        applyQualityPolicy(policy)
        sources = [w.source] + sources.filter { $0.url != w.source.url }
        if quality == nil, loadedRoom == currentID { automaticSources.accept(tier: w.source.quality) }
        startPlaybackSampling()
        startedAt = ProcessInfo.processInfo.systemUptime
        playbackError = nil
        playbackVideoSize = w.controller.videoSize
        if playbackVideoSize.width > 1, playbackVideoSize.height > 1 {
            landscapeSizeLoad = .init(generation: streamGeneration, id: w.controller.loadID)
        }
        if activatePlaybackSession() { sessionReleased = false }
        let mute = DYLivePlaybackGate.foregroundOutputMuted(userMuted: muted)
        vlc.outputMuted = mute
        vlc.mediaPlayer.audio?.isMuted = mute
        vlc.mediaPlayer.audio?.volume = mute ? 0 : 100
        let hasFrame = vlc.mediaPlayer.hasVideoOut && vlc.current > 0
        pictureWatchdog = (w.controller.loadID, DYLivePictureWatchdog(assignedAt: w.assignedAt))
        if hasFrame { pictureWatchdog?.policy.noteVideoOutput() }
        sourceAttempt?.noteDisplayedPictures(vlc.mediaPlayer.media?.statistics.displayedPictures)
        ready = hasFrame
        #if DEBUG
        if stallEligibility.sameRoom {
            stallProbe.mediaAssigned(generation: streamGeneration, quality: w.source.quality, isFLV: w.source.isFLV,
                                     transport: w.transport)
        }
        DYLiveTrace.mark("room-selected", gen: streamGeneration,
                         "room#=\(Self.roomTraceTag(room.id)) flvCount=\(sources.filter(\.isFLV).count) sourceCount=\(sources.count) warm=true")
        DYLiveTrace.mark("vlc-source", gen: streamGeneration, "flv=\(w.source.isFLV) cache=\(w.source.cacheMS) warm=true")
        DYLiveTrace.mark("vlc-playing", gen: streamGeneration, "playing=\(vlc.isPlaying) warm=true")
        #endif
        if !hasFrame {
            armSourceTimeout(generation: streamGeneration, room: room.id, startedAt: startedAt,
                             assignedAt: w.assignedAt, flv: w.source.isFLV, controller: w.controller)
        }
        Self.log("DDLIVEPLAY protocol=\(w.source.isFLV ? "FLV" : "HLS") q=\(w.source.quality) warm=1 warmed=\(Int((ProcessInfo.processInfo.systemUptime - w.assignedAt) * 1000))ms frame=\(hasFrame)")
        if hasFrame {
            Self.log("DDLIVE_READY elapsed=0.000 videoOut=true warm=1")
            showQualityNoticeIfNeeded()
            #if DEBUG
            if stallEligibility.sameRoom { stallProbe.firstFrame() }
            traceProgress(vlc.current)
            traceFirstFrame(warm: true)
            #endif
            preparePiPHandoffWhenActive()
        }
        return true
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
    }

    // MARK: H.265 → H.264（见 DYLiveH264Upgrade）

    private struct H264Room {
        let room: DYLiveRoom
        let listedHLS: [String: String]

        func matches(_ candidate: DYLiveRoom) -> Bool {
            room.id == candidate.id && room.webRid == candidate.webRid && room.flv == candidate.flv
        }
    }

    private var h264 = DYLiveH264Upgrade<H264Room>()
    // 当前房间可能播过补源缓存的有效期；重试仍须看见同次进房的手动档。
    private var activeH264Room: H264Room?
    /// 正在等进房接口的那一间：期间不起任何线路
    private var holdingH264: String?

    private func listedHLSBeforeH264Upgrade(for room: DYLiveRoom) -> [String: String] {
        if let upgraded = h264.upgraded(room.id, now: Date()), upgraded.matches(room) { return upgraded.listedHLS }
        if let activeH264Room, activeH264Room.matches(room) { return activeH264Room.listedHLS }
        return [:]
    }

    private func roomWithListedHLS(_ room: DYLiveRoom, quality: String, listedHLS: [String: String]) -> DYLiveRoom {
        guard room.hlsURL(for: quality) == nil, let fallback = listedHLS[quality] else { return room }
        var room = room
        room.hls[quality] = fallback
        return room
    }

    private func needsH264(_ room: DYLiveRoom) -> Bool {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["DOUDUO_LIVEMOCK"] == "1" || env["DOUDUO_LIVE_HLS"] == "1" { return false }
        #endif
        return DYLiveH264Upgrade<H264Room>.wanted(hasFLV: room.hasFLV, hasHLS: !room.hls.isEmpty, webRid: room.webRid)
    }

    private func requestH264(_ room: DYLiveRoom) {
        let id = room.id, rid = room.webRid
        h264.begin(id)
        let start = ProcessInfo.processInfo.systemUptime
        Task { [weak self] in
            let streams = await DYLiveEnterClient.streams(webRid: rid)
            guard let self else { return }
            // 只认同一间、确实给了 H.264 FLV 的结果；其余照原线路播
            let merged = streams.flatMap { s -> DYLiveRoom? in
                guard s.id == id, !s.flv.isEmpty else { return nil }
                var r = room
                r.flv = s.flv
                r.hls = s.hls.isEmpty ? room.hls : s.hls
                r.def = s.def ?? room.def
                return r
            }
            // 匿名补源不一定给全档位。原列表 HLS 只补手动档，自动档沿用上游补源顺序。
            self.h264.finish(id, room: merged.map { H264Room(room: $0, listedHLS: room.hls) }, now: Date())
            Self.log("DDLIVE_H264 room=\(id) ok=\(merged != nil ? 1 : 0) elapsed=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime - start))")
            let wasHolding = self.holdingH264 == id
            if wasHolding { self.holdingH264 = nil }
            guard let merged else {
                // 换不到：照原来的 H.265 线路播
                if wasHolding, self.currentID == id, self.roomRef?.id == id { self.play(self.roomRef) }
                return
            }
            if let i = self.rooms.firstIndex(where: { $0.id == id }), !self.rooms[i].hasFLV { self.rooms[i] = merged }
            if self.currentID == id, self.roomRef?.id == id {
                // 还在等，或等超时先起了 HLS 但还没出画：换成 FLV。已经出画就不打断。
                guard wasHolding || (!self.ready && !self.pipSession.hasTakenOver && !self.isPausedAfterPiPReturn) else { return }
                if !wasHolding, self.quality != nil {
                    let policy = self.qualityPolicy(for: merged)
                    guard self.requiredQuality == nil || !policy.allowsCrossQualityFallback,
                          let candidate = policy.candidates.first, candidate != self.sources.first else { return }
                }
                self.loadedRoom = nil
                self.play(merged)
            } else {
                self.warmNeighbors()
            }
        }
    }

    /// 停掉上一间、先不起这一间，等进房接口；最多等 `waitLimit`，超时照原线路播。
    private func holdForH264(_ room: DYLiveRoom) {
        guard holdingH264 != room.id else { return }
        beginLiveStream()
        loadedRoom = nil
        #if DEBUG
        stallProbe.sourceStopped()
        #endif
        vlc.stop()
        ready = false
        playbackError = nil
        holdingH264 = room.id
        let id = room.id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(DYLiveH264Upgrade<H264Room>.waitLimit))
            guard let self, self.holdingH264 == id, self.h264.giveUp(id) else { return }
            self.holdingH264 = nil
            Self.log("DDLIVE_H264 room=\(id) wait-timeout")
            if self.currentID == id, self.roomRef?.id == id { self.play(self.roomRef) }
        }
    }

    /// 滑到另一间时先撤掉上一间的就绪状态，避免旧画面被当成这一间已经播出。
    func noteVisibleRoom(_ id: String?) {
        guard id != currentID else { return }
        manualPiPNotice = nil
        pausedPiPReturn.clear()
        if pipSession.manualRequestInProgress, pipSession.prepared { pipSession.invalidate() }
        currentID = id
        if loadedRoom != id {
            ready = false
            playbackError = nil
        }
    }

    /// 人已经在前台时，清掉过期的后台锁，让超时和换源还能继续。
    private var liveCanProgress: Bool {
        let applicationActive = UIApplication.shared.applicationState == .active
        let allowed = DYLivePlaybackGate.acceptsRoomChange(
            playbackRegisteredActive: DDPlayback.shared.appIsActive,
            applicationActive: applicationActive,
            visible: visible)
        if allowed, applicationActive { suspended = false }
        return allowed && !suspended
    }

    private var backgroundSoundEnabled: Bool {
        UserDefaults.standard.bool(forKey: DYLiveBackgroundSound.storageKey)
    }

    /// 只有真正要播出直播声音时才占着播放会话。静音或被打断时不拿它保活。
    private var wantsBackgroundAudioSession: Bool {
        guard DDPlayback.shared.pauseReason == .background, !audioInterrupted else { return false }
        if visible, loadedRoom == currentID,
           suspended, !audioInterrupted, !DDPlayback.shared.coverHold,
           pipSession.startupPending || pipSession.pictureInPictureController.starting || pipSession.pipActive {
            return true
        }
        if pipSession.hasTakenOver {
            let pip = pipSession.pictureInPictureController
            if pipSession.pipActive || pip.starting || pip.keepsVideoLayer {
                return visible && !muted
            }
        }
        return DYLivePlaybackGate.retainsAudioSession(
            visible: visible,
            hasMedia: vlc.mediaPlayer.media != nil,
            userMuted: muted,
            backgroundSound: backgroundSoundEnabled,
            interrupted: audioInterrupted)
    }

    private var featuredPiPInput: DYFeaturedPiPInput? {
        guard zone == nil, !isFollowedVisit, !followedOnly,
              let room = roomRef, room.id == currentID, room.id == loadedRoom,
              !room.webRid.isEmpty, let quality = sources.first?.quality,
              let url = playbackHLSURL(for: quality) else { return nil }
        return DYFeaturedPiPInput(generation: streamGeneration, roomID: room.id,
                                  webRid: room.webRid, quality: quality, listedHLS: url)
    }

    private func prepareRefreshedFeaturedHLSIfNeeded() {
        guard !pipAttempts.mayPrepare, let input = featuredPiPInput,
              input.listedHLS != lastPreparedHLS, featuredPiPDetail?.input != input else { return }
        preparePiPHandoffIfNeeded()
    }

    private var currentListedPiPInput: DYFeaturedPiPInput? {
        guard entered, visible, !browsing, !suspended, !isPausedAfterPiPReturn, !audioInterrupted, ready,
              vlc.mediaPlayer.hasVideoOut, UIApplication.shared.applicationState == .active,
              !DDPlayback.shared.coverHold, let input = featuredPiPInput, input.listedHLS == lastPreparedHLS,
              featuredPiPDetail?.input != input else { return nil }
        return input
    }

    /// 仅在原候选已按既有规则失败后才允许使用详情。
    var pendingFeaturedPiPInput: DYFeaturedPiPInput? {
        guard pipSession.phase == .idle, !pipRetryPending, !pipAttempts.mayPrepare,
              pipAttempts.lastFailure == .noPicture || pipAttempts.lastFailure == .notLoaded else { return nil }
        return currentListedPiPInput
    }

    var featuredPrefetchInput: DYFeaturedPiPInput? {
        guard let input = currentListedPiPInput, let source = sources.first,
              !source.isFLV, source.url == input.listedHLS,
              pipSession.preparing || pipRetryPending || pendingFeaturedPiPInput == input else { return nil }
        return input
    }

    func updateFeaturedPrefetch(_ input: DYFeaturedPiPInput?, using bridge: DouyinBridge) {
        if let existing = featuredPrefetch, existing.input == input, existing.bridge === bridge,
           existing.session == bridge.followSession { return }
        cancelFeaturedPrefetch()
        guard let input, input == featuredPrefetchInput, pipSession.preparing,
              prefetchGeneration != input.generation, let task = bridge.prefetchFeaturedPiP(input) else { return }
        prefetchGeneration = input.generation
        featuredPrefetch = (input, bridge.followSession, bridge, task)
    }

    private func cancelFeaturedPrefetch() {
        featuredPrefetch?.task.cancel()
        featuredPrefetch = nil
    }

    func resolveFeaturedPiP(_ input: DYFeaturedPiPInput, using bridge: DouyinBridge) async {
        let session = bridge.followSession
        func isCurrent() -> Bool {
            !Task.isCancelled && session == bridge.followSession && pendingFeaturedPiPInput == input
        }
        guard isCurrent() else { return }
        #if DEBUG
        let traceStartedAt = ProcessInfo.processInfo.systemUptime
        DYLiveTrace.mark("pip-detail-start", gen: input.generation)
        #endif
        var metadata: DYFeaturedPiPMetadata?
        if let early = featuredPrefetch, early.input == input, early.session == session, early.bridge === bridge {
            let result = await early.task.value
            guard isCurrent() else { return }
            if let result, result.isFresh(at: ProcessInfo.processInfo.systemUptime) { metadata = result }
        }
        #if DEBUG
        let usedPrefetch = metadata != nil
        #endif
        if metadata == nil {
            let room = await bridge.resolveLivePlaybackRoom(webRid: input.webRid)
            guard isCurrent() else { return }
            metadata = room.flatMap(input.replacement).map {
                DYFeaturedPiPMetadata(url: $0, receivedAt: ProcessInfo.processInfo.systemUptime)
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        featuredPiPBridge = bridge
        featuredPiPDetail = DYFeaturedPiPDetail(input: input, url: metadata?.url, session: session,
                                                resolvedAt: metadata?.receivedAt ?? now,
                                                originalFailure: pipAttempts.lastFailure, reused: false)
        #if DEBUG
        DYLiveTrace.mark("pip-detail-result", gen: input.generation,
                         "prefetched=\(usedPrefetch) hasCandidate=\(metadata != nil) elapsed=\(now - traceStartedAt)")
        #endif
        guard metadata != nil else { return }
        preparePiPHandoffIfNeeded()
    }

    private func suspendForBackground() {
        releaseWarm(reason: "background")
        adaptiveNotice = nil
        suspendPictureWatchdog()
        resetAdaptiveEvidence()
        let reason = DDPlayback.shared.pauseReason
        dismissQualityNotice()
        if reason == .inactive || !visible { return }
        #if DEBUG
        if reason == .background { stallProbe.enteringBackground() }
        pipSession.traceSnapshot("live-suspend", "reason=\(reason) visible=\(visible) retainsAudio=\(wantsBackgroundAudioSession)")
        #endif
        cancelFeaturedPrefetch()
        if reason == .background,
           loadedRoom == currentID,
           pipSession.startupPending || pipSession.pipActive || pipSession.pictureInPictureController.starting {
            suspended = true
            suspendedAt = Date()
            retryTask?.cancel()
            if !pipSession.hasTakenOver, !backgroundSoundEnabled {
                vlc.outputMuted = true
                vlc.mediaPlayer.audio?.isMuted = true
            }
            pipSession.pictureInPictureController.didEnterBackground()
            return
        }
        cancelPiPHandoffPreparation()
        if reason == .cover {
            guard !suspended else { return }
            suspended = true
            suspendedAt = Date()
            retryTask?.cancel()
            sessionReleased = true
            // 设置等覆盖层下不让 AVPlayer 继续出声；关掉后走原来的重连，按当时的偏好重新决定。
            if pipSession.hasTakenOver { pipSession.invalidate() }
            if loadedRoom != nil, vlc.mediaPlayer.media != nil { vlc.pause() }
            return
        }
        let first = !suspended
        if first {
            suspended = true
            suspendedAt = Date()
            retryTask?.cancel()
        }
        let pip = pipSession.pictureInPictureController
        if pipSession.hasTakenOver, pipSession.pipActive || pip.starting || pip.keepsVideoLayer {
            pip.didEnterBackground()
            return
        }
        if pipSession.hasTakenOver {
            pipSession.stopForBackgroundWithoutPiP()
            if !backgroundSoundEnabled {
                pipSession.releaseAudibleOwner(generation: streamGeneration, roomID: loadedRoom ?? "",
                                               userMuted: muted,
                                               foregroundOutputMuted: DYLivePlaybackGate.foregroundOutputMuted(userMuted: muted))
            }
        }
        // 只有「后台直播声音」关闭、并且已经进了真正的 background，才停媒体。
        if DYLivePlaybackGate.stopsMediaOnBackground(backgroundSound: backgroundSoundEnabled) {
            guard loadedRoom != nil, !stoppedForBackground else {
                if loadedRoom == nil, first {
                    suspended = false
                    suspendedAt = nil
                }
                return
            }
            stoppedForBackground = true
            sessionReleased = true
            let releaseGeneration = streamGeneration
            streamGeneration = UUID()
            if pipSession.isAudibleOwner {
                pipSession.releaseAudibleOwner(generation: releaseGeneration, roomID: loadedRoom ?? "",
                                               userMuted: muted,
                                               foregroundOutputMuted: DYLivePlaybackGate.foregroundOutputMuted(userMuted: muted))
            }
            #if DEBUG
            stallProbe.enteringBackground(mediaStopped: true)
            #endif
            vlc.stop()
            return
        }
        if pipSession.hasTakenOver, !pipSession.pipActive, backgroundSoundEnabled, loadedRoom != nil,
           vlc.mediaPlayer.media == nil, let source = sources.first {
            startVLCSources(generation: streamGeneration, source: source)
        }
        guard first else { return }
        captureBackgroundInput()
        let outputMuted = audioInterrupted || DYLivePlaybackGate.backgroundOutputMuted(
            userMuted: muted, backgroundSound: backgroundSoundEnabled)
        vlc.outputMuted = outputMuted
        vlc.mediaPlayer.audio?.isMuted = outputMuted
        if wantsBackgroundAudioSession {
            if activatePlaybackSession() { sessionReleased = false }
        } else {
            sessionReleased = true
        }
    }

    private func resumeFromBackground() {
        #if DEBUG
        defer { stallProbe.restoreIfPossible() }
        pipSession.traceSnapshot("live-resume", "cover=\(DDPlayback.shared.coverHold)")
        #endif
        if isPausedAfterPiPReturn {
            #if DEBUG
            DYLiveTrace.mark("pip-return-held", gen: streamGeneration, "ready=\(ready)")
            #endif
            return
        }
        if DDPlayback.shared.coverHold { return }
        let pip = pipSession.pictureInPictureController
        if pip.active || pip.starting {
            pip.returnToInline()
            return
        }
        pipSession.cancelPendingStart()
        if pip.awaitingClose { return }
        // A system restoration may finish before the app becomes active.
        if pipSession.hasTakenOver {
            restoreVLCFromPiP()
            return
        }
        if stoppedForBackground {
            let action = DYLivePlaybackGate.silenceResume(
                // 待重连期间已换到别的房间：不重开旧房，新房由页面自己 play。
                visible: visible, hasRoom: roomRef != nil && roomRef?.id == currentID, coverHold: false, pending: true)
            if action == .reconnect, let roomID = currentID,
               deferInterruptionStart(roomID: roomID, start: { model, _ in
                   if model.stoppedForBackground { model.resumeFromBackground() }
               }) { return }
            stoppedForBackground = false
            suspended = false
            suspendedAt = nil
            audioInterrupted = false
            guard action == .reconnect else { return }
            let room = roomRef
            loadedRoom = nil
            play(room)
            return
        }
        let away = suspendedAt.map { Date().timeIntervalSince($0) }
        let age = vlc.lastAdvanceAge
        let inputAdvanced = inputAdvancedSinceBackground()
        let decision = DYLivePlaybackGate.recovery(
            suspended: suspended,
            visible: visible,
            sameRoom: loadedRoom != nil && loadedRoom == roomRef?.id,
            hasMedia: vlc.mediaPlayer.media != nil,
            state: playbackState(),
            backgroundDuration: away,
            lastAdvanceAge: age,
            inputAdvanced: inputAdvanced,
            interrupted: audioInterrupted)
        let interrupted = audioInterrupted
        let awayText = String(format: "%.0f", away ?? -1)
        let ageText = age.map { String(format: "%.1f", $0) } ?? "-"
        Self.log("DDLIVE_RESUME action=\(decision.action == .continueExisting ? "reuse" : decision.action == .reconnect ? "reconnect" : "ignore") reason=\(decision.reason) away=\(awayText) age=\(ageText) input=\(inputAdvanced ? 1 : 0) gen=\(streamGeneration.uuidString.prefix(4))")
        guard decision.action != .ignore else { return }
        audioInterrupted = false
        suspendedAt = nil
        suspended = false
        switch decision.action {
        case .ignore:
            break
        case .continueExisting:
            suspendPictureWatchdog()
            let reopen = sessionReleased
            _ = activatePlaybackSession()
            applyForegroundAudio(reopenTrack: reopen)
            let age = vlc.lastAdvanceAge ?? .infinity
            let pictureReady = DYLivePlaybackGate.canShowExistingPicture(state: playbackState(), hasVideoOut: vlc.mediaPlayer.hasVideoOut)
            if pictureReady || age <= DYLivePlaybackGate.continuityWindow {
                ready = true
                playbackError = nil
                retryTask?.cancel()
            }
            armResumeWatch()
            // 进后台取消的预备只在 VLC 首帧时才会开始；沿用同一路 VLC 回来没有新的首帧，在这里接着预备。
            if ready { preparePiPHandoffWhenActive() }
        case .reconnect:
            if DYLivePlaybackGate.shouldRebuildPlayer(
                backgroundSound: backgroundSoundEnabled,
                interrupted: interrupted,
                action: decision.action,
                coverHold: DDPlayback.shared.coverHold,
                visible: visible,
                hasRoom: roomRef != nil) {
                ready = false
                retryTask?.cancel()
                vlc.onInterruptionPlayerReady = { [weak self] in
                    guard let self, self.visible, self.roomRef != nil, !DDPlayback.shared.coverHold else { return }
                    let room = self.roomRef
                    self.loadedRoom = nil
                    self.play(room)
                }
                vlc.onInterruptionRebuildFailed = { [weak self] in
                    guard let self, self.visible, self.roomRef != nil else { return }
                    self.ready = false
                    self.playbackError = "直播连接失败，请重试或上滑换台"
                }
                vlc.rebuildPlayerAfterInterruption()
                return
            }
            let room = roomRef
            loadedRoom = nil
            play(room)
        }
    }

    private func deferInterruptionStart(roomID: String, start: @escaping (DYLiveModel, DYLiveRoom) -> Void) -> Bool {
        let controller = vlc
        let handoffInFlight = controller.blocksSurfaceAttachment
        // The rebuild's own ready callback will use the latest roomRef.
        if !handoffInFlight, !controller.acceptsReplacement { return true }
        guard handoffInFlight else { return false }
        let generation = streamGeneration
        controller.onDrawableHandoffComplete = { [weak self, weak controller] in
            guard let self, let controller, self.vlc === controller,
                  self.streamGeneration == generation, self.visible, !self.browsing,
                  self.currentID == roomID, let room = self.roomRef, room.id == roomID,
                  !DDPlayback.shared.coverHold,
                  DDPlayback.shared.appIsActive || UIApplication.shared.applicationState == .active else { return }
            start(self, room)
        }
        return true
    }

    /// 回到前台时只恢复进房静音。会话被释放过且用户没静音时，重开音轨，不换媒体。
    private func applyForegroundAudio(reopenTrack: Bool) {
        let output = DYLivePlaybackGate.foregroundAudio(userMuted: muted, sessionReleased: reopenTrack)
        vlc.outputMuted = output.muted
        if output.reopenTrack {
            vlc.reopenAudioOutput()
            sessionReleased = false
        } else if sessionReleased {
            vlc.mediaPlayer.audio?.isMuted = true
        } else {
            vlc.mediaPlayer.audio?.isMuted = output.muted
            if !output.muted { vlc.mediaPlayer.audio?.volume = 100 }
        }
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            guard visible, loadedRoom != nil else { return }
            objectWillChange.send()
            audioInterrupted = true
            adaptiveNotice = nil
            suspendPictureWatchdog()
            resetAdaptiveEvidence()
            sessionReleased = true
            // 系统已经拿走音频。只静音的话，VLC 仍可能把播放会话抢回来。
            vlc.pause()
            vlc.outputMuted = true
            vlc.mediaPlayer.audio?.isMuted = true
            DDAudioSessionGuard.allowDeactivate {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        case .ended:
            let applicationActive = UIApplication.shared.applicationState == .active
            guard audioInterrupted, DDPlayback.shared.appIsActive || applicationActive else { return }
            resumeFromBackground()
        default:
            break
        }
    }

    private func captureBackgroundInput() {
        inputReadAtBackground = Int64(vlc.mediaPlayer.media?.statistics.readBytes ?? 0)
    }

    /// 只看输入模块的 readBytes。demux 字节增加只表示在消化已经读入的缓冲。
    private func inputAdvancedSinceBackground() -> Bool {
        guard let media = vlc.mediaPlayer.media else { return false }
        return Int64(media.statistics.readBytes) > inputReadAtBackground
    }

    /// 音轨对象可能晚于进后台才出现。进度回调上把后台静音再写一次。
    private func reapplyBackgroundMuteIfNeeded() {
        guard suspended, DDPlayback.shared.pauseReason == .background else { return }
        let shouldMute = audioInterrupted || DYLivePlaybackGate.backgroundOutputMuted(
            userMuted: muted, backgroundSound: backgroundSoundEnabled)
        guard vlc.mediaPlayer.audio?.isMuted != shouldMute else { return }
        vlc.mediaPlayer.audio?.isMuted = shouldMute
    }

    private func playbackState() -> DYLivePlaybackGate.PlayerState {
        guard vlc.mediaPlayer.media != nil else { return .empty }
        switch vlc.mediaPlayer.state {
        case .opening, .esAdded: return .opening
        case .buffering: return .buffering
        case .playing: return .playing
        case .paused: return .paused
        case .stopped: return .stopped
        case .ended, .error: return .failed
        @unknown default: return .failed
        }
    }


    private func resetAdaptiveEvidence() {
        adaptivePolicy = DYLiveAdaptiveQuality()
        adaptiveEpoch = UUID()
        adaptiveLoadID = nil
        upgradeGate.breakContinuity()
    }

    private func clearAutomaticSourceHistory() {
        automaticSources = DYLiveAutomaticSources()
        adaptiveTrial = nil
        networkCap = nil
        upgradeGate = DYLiveUpgradeGate()
        cellularObservation = nil
        adaptiveNotice = nil
        resetAdaptiveEvidence()
    }

    private func resetAdaptivePreference() {
        clearAutomaticSourceHistory()
        savedFeed?.automaticSources = DYLiveAutomaticSources()
    }

    private var canObserveVLCPicture: Bool {
        ready && playbackError == nil && visible && !browsing
            && loadedRoom != nil && loadedRoom == currentID && roomRef?.id == currentID
            && UIApplication.shared.applicationState == .active && !DDPlayback.shared.coverHold
            && !suspended && !audioInterrupted && !isPausedAfterPiPReturn
            && !vlc.stallSwitching && !vlc.hasPendingStart && vlc.acceptsReplacement
    }

    private var canObserveAdaptivePicture: Bool {
        quality == nil && entered && canObserveVLCPicture && !pipSession.hasTakenOver && !pipSession.isAudibleOwner
            && vlc.mediaPlayer?.hasVideoOut == true
    }

    private var pipIdleForVLCPicture: Bool {
        !pipSession.hasTakenOver && !pipSession.isAudibleOwner && !pipSession.manualRequestInProgress
            && !pipSession.startupPending && !pipSession.pipActive && !pipSession.pictureInPictureController.starting
            && !pipSession.pictureInPictureController.ending
    }

    private var adaptiveBlock: String? {
        guard quality == nil else { return "manual" }
        #if DEBUG
        if stallProbe.blocksAdaptation { return "autotest" }
        #endif
        // Preparation and its retry are cancelled by the normal source-start path.
        guard pipIdleForVLCPicture else { return "pip" }
        guard returnToVLCObserver == nil, closedPiPResumeObserver == nil,
              retryTask == nil || retryTask?.isCancelled == true else { return "recovery" }
        guard canObserveAdaptivePicture, vlc.isPlaying, sources.first != nil else { return "playback" }
        return vlc.canReplaceWithFreshPlayer ? nil : "replacement-busy"
    }

    private var canWatchVLCPicture: Bool {
        #if DEBUG
        if stallProbe.blocksPictureWatchdog { return false }
        #endif
        return canObserveVLCPicture && pipIdleForVLCPicture && !pipSession.preparing
            && returnToVLCObserver == nil && closedPiPResumeObserver == nil
            && vlc.isPlaying && vlc.mediaPlayer?.state != .paused && !sources.isEmpty
    }

    private func suspendPictureWatchdog() {
        pictureEpoch = UUID()
        pictureWatchdog?.policy.suspend()
    }

    private func startPlaybackSampling() {
        guard playbackSamplingTask == nil else { return }
        playbackSamplingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(DYLivePictureWatchdog.samplingInterval)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                #if DEBUG
                // A running probe delivers this same tick's native result.
                if self.stallProbe.isSampling { continue }
                #endif
                let now = ProcessInfo.processInfo.systemUptime
                guard let apply = self.playbackStatsHandler(at: now),
                      let media = self.vlc.mediaPlayer?.media else { continue }
                if !DYLiveMediaStatsSampler.sample(media, apply: { apply($0) }) {
                    apply(nil)
                }
            }
        }
    }

    #if DEBUG
    // Share the probe's native read when DEBUG diagnostics are running.
    func adaptiveStatsHandler(at time: TimeInterval) -> (@MainActor (DYLiveMediaStatsRead?) -> Void)? {
        playbackStatsHandler(at: time)
    }
    #endif

    private func playbackStatsHandler(at time: TimeInterval) -> (@MainActor (DYLiveMediaStatsRead?) -> Void)? {
        let controller = vlc
        let load = controller.loadID
        guard let eventLoad = sourceLoad, eventLoad.loadID == load else { return nil }
        let watchPicture = pictureWatchdog?.load == load && canWatchVLCPicture
        if !watchPicture, pictureWatchdog != nil { suspendPictureWatchdog() }
        let applyAdaptive = adaptiveQualityStatsHandler(at: time)
        guard watchPicture || applyAdaptive != nil else {
            checkDeferredPiPPreparation()
            return nil
        }
        guard let room = loadedRoom, let player = controller.mediaPlayer, let media = player.media else { return nil }
        let generation = streamGeneration
        let epoch = pictureEpoch
        let wasBuffering = player.state == .buffering
        let playerID = ObjectIdentifier(player)
        let mediaID = ObjectIdentifier(media)
        return { [weak self, weak controller] read in
            guard let self, let controller, controller === self.vlc,
                  self.loadedRoom == room, self.currentID == room, self.roomRef?.id == room,
                  self.streamGeneration == generation, self.sourceLoad == eventLoad, controller.loadID == load,
                  let currentPlayer = controller.mediaPlayer, ObjectIdentifier(currentPlayer) == playerID,
                  let currentMedia = currentPlayer.media, ObjectIdentifier(currentMedia) == mediaID else { return }
            self.sourceAttempt?.noteDisplayedPictures(read?.stats?.displayedPictures)
            if let read, watchPicture, self.pictureEpoch == epoch, self.pictureWatchdog?.load == load {
                let eligible = self.canWatchVLCPicture
                if self.pictureWatchdog?.policy.sample(at: read.completedAt, displayedPictures: read.stats?.displayedPictures,
                    hasVideoOut: currentPlayer.hasVideoOut,
                    buffering: wasBuffering || currentPlayer.state == .buffering, eligible: eligible) == true {
                    #if DEBUG
                    self.stallProbe.event("picture-stall")
                    #endif
                    if self.retryHTTP(after: .watchdog, from: eventLoad) { return }
                    self.tryNextSource(reason: .playback, generation: generation, noPicture: true)
                    if self.streamGeneration == generation, self.vlc.loadID == load,
                       self.pictureWatchdog?.load == load {
                        self.pictureWatchdog?.policy.rearm(at: ProcessInfo.processInfo.systemUptime)
                    }
                    return
                }
            }
            // Picture recovery owns this tick if both policies could switch sources.
            applyAdaptive?(read)
            if controller === self.vlc, self.streamGeneration == generation,
               controller.loadID == load, self.currentID == room {
                self.checkDeferredPiPPreparation()
            }
        }
    }

    private func adaptiveQualityStatsHandler(at time: TimeInterval) -> (@MainActor (DYLiveMediaStatsRead?) -> Void)? {
        if adaptiveTrial?.mediaOwner != nil, ownedAdaptiveTrial == nil { adaptiveTrial = nil }
        guard quality == nil else { return nil }
        observeCellular(at: time)
        let trialActive = ownedAdaptiveTrial != nil
        if adaptiveTrial != nil, !trialActive || !ready { return nil }
        let block = adaptiveBlock
        #if DEBUG
        logAdaptiveBlock(block)
        #endif
        if block == "replacement-busy" {
            adaptivePolicy.pauseForReplacement()
            upgradeGate.breakContinuity()
        } else if block != nil {
            resetAdaptiveEvidence()
        }
        let generation = streamGeneration
        let load = vlc.loadID
        if let notice = adaptiveNotice, notice.generation != generation || notice.load != load {
            adaptiveNotice = nil
        }
        let needsNotice = adaptiveNotice != nil && canObserveAdaptivePicture
        guard block == nil || needsNotice || trialActive else { return nil }
        if adaptiveLoadID != load {
            resetAdaptiveEvidence()
            adaptiveLoadID = load
        }
        let epoch = adaptiveEpoch
        return { [weak self] read in
            guard let self else { return }
            let stats = read?.stats
            if !trialActive, self.canObserveAdaptivePicture, (stats?.displayedPictures ?? 0) > 0 {
                self.networkCap = nil
            }
            if needsNotice, let read, let notice = self.adaptiveNotice, self.canObserveAdaptivePicture {
                if let pictures = read.stats?.displayedPictures, pictures > 0, self.playingQuality == notice.tier {
                    self.adaptiveNotice = nil
                    self.showQualityNotice("网络较慢，已切到\(Self.qualityName(notice.tier))")
                } else if block != nil {
                    // When blocked, this load gets just one confirmation read.
                    self.adaptiveNotice = nil
                }
            }
            let currentBlock = self.adaptiveBlock
            let sameEpoch = self.adaptiveEpoch == epoch
            var stallDecision: DYLiveAdaptiveQuality.Decision?
            if sameEpoch, block == nil {
                if currentBlock == "replacement-busy" {
                    self.adaptivePolicy.pauseForReplacement()
                    self.upgradeGate.breakContinuity()
                } else {
                    stallDecision = self.adaptivePolicy.sample(at: time, displayedPictures: stats?.displayedPictures,
                                                               eligible: currentBlock == nil)
                }
            }
            if trialActive {
                self.observeAdaptiveTrialPicture(displayedPictures: stats?.displayedPictures)
                guard self.adaptiveTrial == nil, self.streamGeneration == generation else { return }
            }
            guard let decision = stallDecision, currentBlock == nil,
                  let source = self.sources.first, let roomRef = self.roomRef else { return }
            if case .downgrade(let reason) = decision,
               self.downgradeAdaptiveQuality(reason: reason, at: time) { return }
            if self.downgradeAdaptiveQuality(reason: .network, at: time) { return }
            #if DEBUG
            let threshold = Self.adaptiveUpgradeSeconds
            #else
            let threshold: TimeInterval = 180
            #endif
            let upgrade = self.upgradeGate.sample(at: time, load: load, displayedPictures: stats?.displayedPictures,
                eligible: true, current: source.quality, ceiling: self.adaptiveNetwork.ceiling,
                available: Set(self.adaptiveUpgradeCandidates(in: roomRef, from: source).map(\.quality)),
                history: self.automaticSources, threshold: threshold)
            if case .upgrade(let tier) = upgrade,
               let candidate = self.adaptiveUpgradeCandidates(in: roomRef, from: source).first(where: { $0.quality == tier }) {
                self.beginAdaptiveTrial(candidate: candidate, from: source, room: roomRef)
            }
        }
    }

    private func observeCellular(at time: TimeInterval) {
        guard adaptiveNetwork == .cellular else {
            cellularObservation = nil
            return
        }
        if let observation = cellularObservation, time >= observation.last, time - observation.last <= 2.5 {
            cellularObservation = (observation.first, time)
        } else {
            cellularObservation = (time, time)
        }
    }

    private func adaptiveUpgradeCandidates(in room: DYLiveRoom, from source: DYLiveStream) -> [DYLiveStream] {
        let available = Set(room.hls.keys).union((room.flv ?? [:]).keys)
        let higher = DYLiveAdaptiveQuality.higherTiers(than: source.quality, available: available)
        return room.liveStreams(for: higher).filter {
            automaticSources.permitsUpgradeCandidate(url: $0.url, previousURL: source.url)
        }
    }

    @discardableResult
    private func downgradeAdaptiveQuality(reason: DYLiveAdaptiveQuality.Reason, at time: TimeInterval) -> Bool {
        guard quality == nil, requiredQuality == nil, adaptiveBlock == nil,
              let room = roomRef, let source = sources.first else { return false }
        var available = Set(room.hls.keys)
        if let flv = room.flv { available.formUnion(flv.keys) }
        let lowerTiers = DYLiveAdaptiveQuality.lowerTiers(after: source.quality, available: available)
        let tiers: [String]
        if reason == .network {
            guard let cellularObservation, time - cellularObservation.first >= 5,
                  automaticSources.permitsNetworkCap(from: source.quality) else { return false }
            tiers = DYLiveAdaptiveQuality.networkCapTiers(from: source.quality, network: adaptiveNetwork)
        } else {
            tiers = lowerTiers
        }
        guard !tiers.isEmpty else { return false }
        var excludedURLs = automaticSources.excludedURLs
        excludedURLs.insert(source.url)
        let candidates = room.liveStreams(for: tiers, excluding: excludedURLs)
        guard !candidates.isEmpty else {
            if reason != .network {
                resetAdaptiveEvidence()
                #if DEBUG
                logAdaptiveBlock("no-lower-tier")
                #endif
            }
            return false
        }
        #if DEBUG
        let from = ["FULL_HD1", "HD1", "SD2", "SD1", "ORIGION"].contains(source.quality) ? source.quality : "other"
        stallProbe.event("autoq", detail: "from=\(from) to=\(candidates[0].quality) reason=\(reason.rawValue) dryrun=\(Self.adaptiveDryRun ? 1 : 0)")
        if Self.adaptiveDryRun {
            resetAdaptiveEvidence()
            upgradeGate = DYLiveUpgradeGate()
            cellularObservation = nil
            return true
        }
        #endif
        startCurrentSource(adaptiveReplacement: (candidates, source, reason))
        return true
    }

    #if DEBUG
    private func logAdaptiveBlock(_ reason: String?) {
        guard lastAdaptiveBlock != reason else { return }
        lastAdaptiveBlock = reason
        stallProbe.event("autoq-block", detail: "reason=\(reason ?? "eligible")")
    }
    #endif

    private var ownedAdaptiveTrial: AdaptiveTrial? {
        guard let trial = adaptiveTrial, trial.room.id == loadedRoom, trial.room.id == currentID,
              trial.generation == streamGeneration, let owner = trial.mediaOwner, owner.load == vlc.loadID,
              let player = vlc.mediaPlayer, let media = player.media,
              owner.player == ObjectIdentifier(player), owner.media == ObjectIdentifier(media) else { return nil }
        return trial
    }

    private func beginAdaptiveTrial(candidate: DYLiveStream, from source: DYLiveStream, room: DYLiveRoom) {
        guard requiredQuality == nil, adaptiveBlock == nil,
              DYLiveAdaptiveQuality.tiers(from: adaptiveNetwork.ceiling).contains(candidate.quality) else { return }
        #if DEBUG
        stallProbe.event("autoq", detail: "from=\(source.quality) to=\(candidate.quality) reason=upgrade dryrun=\(Self.adaptiveDryRun ? 1 : 0)")
        if Self.adaptiveDryRun {
            resetAdaptiveEvidence()
            upgradeGate = DYLiveUpgradeGate()
            return
        }
        #endif
        let committedTiers = DYLiveAdaptiveQuality.tiers(from: source.quality)
        let committed = sources.filter { committedTiers.contains($0.quality) }
        let generation = UUID()
        let trial = AdaptiveTrial(room: room, previous: source, generation: generation,
                                  outcome: DYLiveAdaptiveTrialOutcome(tier: candidate.quality))
        startVLCSources(generation: generation, source: candidate, requireFreshPlayer: true, trial: trial,
            onAccepted: { [self] in
                automaticSources.setRecoveryCeilingIfNeeded(source.quality)
                prepareSourceStart(generation: generation)
                sources = [candidate] + committed
            })
    }

    private func observeAdaptiveTrialPicture(displayedPictures: Int32?) {
        guard let trial = ownedAdaptiveTrial, let source = sources.first, source.quality == trial.tier, ready else { return }
        guard DYLiveAdaptiveTrialOutcome.canConfirm(ready: ready, displayedPictures: displayedPictures) else { return }
        let room = roomRef.flatMap { $0.id == trial.room.id ? $0 : nil } ?? trial.room
        let sameTierURLs = room.liveStreams(for: trial.tier).map(\.url)
        automaticSources.confirmUpgrade(to: trial.tier, urls: [source.url] + sameTierURLs)
        sources = room.rememberedAutomaticStreams(from: trial.tier, excluding: automaticSources.excludedURLs,
                                                 current: source)
        adaptiveTrial = nil
        #if DEBUG
        logAdaptiveTrial(trial, result: "confirmed", reason: "picture")
        #endif
        showQualityNotice("已切到\(Self.qualityName(trial.tier))")
        preparePiPHandoffIfNeeded()
    }

    #if DEBUG
    private func logAdaptiveTrial(_ trial: AdaptiveTrial, result: String, reason: String) {
        stallProbe.event("autoq-trial", detail: "result=\(result) to=\(trial.tier) reason=\(reason)")
    }
    #endif

    private func recordNetworkCapFailure() {
        guard let cap = networkCap, cap.room == loadedRoom, cap.room == currentID,
              cap.generation == streamGeneration, cap.load == vlc.loadID else { return }
        networkCap = nil
        automaticSources.recordFailedNetworkCap(from: cap.from)
    }

    private func filterAutomaticQueue() {
        guard quality == nil, loadedRoom == currentID else { return }
        sources.removeAll { !automaticSources.permits(tier: $0.quality, url: $0.url) }
    }

    private func beginLiveStream(generation: UUID = UUID()) {
        pictureWatchdog = nil
        adaptiveNotice = nil
        networkCap = nil
        resetAdaptiveEvidence()
        dismissQualityNotice()
        startupAnchor = nil
        didExtendStartup = false
        manualPiPNotice = nil
        pausedPiPReturn.clear()
        returnToVLCObserver = nil
        retryTask?.cancel()
        streamGeneration = generation
        #if DEBUG
        traceGap = nil
        #endif
        cancelFeaturedPrefetch()
        lastPreparedHLS = nil
        featuredPiPDetail = nil
        cancelPiPHandoffPreparation()
        pipSession.invalidate()
        if pipAttempts != DYLivePiPAttempts() { pipAttempts = DYLivePiPAttempts() }
    }

    private func startCurrentSource(adaptiveReplacement: (candidates: [DYLiveStream], previous: DYLiveStream,
                                                           reason: DYLiveAdaptiveQuality.Reason)? = nil) {
        guard vlc.acceptsReplacement else { return }
        if adaptiveReplacement != nil, !vlc.canReplaceWithFreshPlayer { return }
        if adaptiveReplacement == nil { filterAutomaticQueue() }
        let generation = UUID()
        prepareSourceStart(generation: generation)
        guard let source = (adaptiveReplacement?.candidates ?? sources).first else {
            playbackError = "没有可用直播线路，请重试或换一个直播间"
            #if DEBUG
            stallProbe.sourceStopped()
            #endif
            vlc.stop()
            return
        }
        if let adaptiveReplacement {
            guard startVLCSources(generation: generation, source: source, requireFreshPlayer: true) else { return }
            sources = adaptiveReplacement.candidates
            adaptiveNotice = (generation, vlc.loadID, source.quality)
            if quality == nil, loadedRoom == currentID {
                let previous = adaptiveReplacement.previous
                automaticSources.recordDowngrade(from: previous.quality, url: previous.url, to: source.quality,
                                                 reason: adaptiveReplacement.reason, at: ProcessInfo.processInfo.systemUptime)
                if adaptiveReplacement.reason == .network, let room = loadedRoom {
                    networkCap = (room, generation, vlc.loadID, previous.quality)
                }
            }
        } else {
            guard startVLCSources(generation: generation, source: source) else { return }
            if quality == nil, loadedRoom == currentID {
                automaticSources.accept(tier: source.quality)
            }
        }
    }

    private func prepareSourceStart(generation: UUID) {
        beginLiveStream(generation: generation)
        ready = false; playbackError = nil; playbackVideoSize = .zero
    }

    // 在采样和进房时复查蜂窝延迟。
    private func checkDeferredPiPPreparation() {
        guard pipDeferral.deferredThisGeneration, entered, visible, ready,
              !pipRetryPending, pipAttempts.mayPrepare, pipSession.phase == .idle,
              UIApplication.shared.applicationState == .active, !DDPlayback.shared.coverHold else { return }
        preparePiPHandoffIfNeeded()
    }

    private func preparePiPHandoffIfNeeded() {
        preparePiPHandoffIfNeeded(manual: false)
    }

    /// 冷启动和预热接手出画后静音预备同档 HLS，回前台或暂时失败后也可重试。
    /// 蜂窝延迟只影响预备时机，启动仍由手动画中画入口负责。
    private func preparePiPHandoffIfNeeded(manual: Bool) {
        guard ownedAdaptiveTrial == nil else { return }
        #if DEBUG
        // Experiment switch: the muted AVPlayer HLS prep shares the cellular link with VLC.
        if ProcessInfo.processInfo.environment["DOUDUO_LIVE_NO_PIP_PREP"] == "1" {
            DYLiveTrace.mark("pip-prep-skip", gen: streamGeneration, "experiment=no-pip-prep")
            return
        }
        #endif
        guard pipSession.pictureInPictureController.supported,
              let roomID = loadedRoom, roomID == currentID, roomID == roomRef?.id,
              roomRef?.isAudioOnly != true, !audioInterrupted, !browsing else {
            #if DEBUG
            let sameRoom = loadedRoom != nil && loadedRoom == currentID && loadedRoom == roomRef?.id
            DYLiveTrace.mark("pip-prep-skip", gen: streamGeneration,
                             "supported=\(pipSession.pictureInPictureController.supported) sameRoom=\(sameRoom) audioOnly=\(roomRef?.isAudioOnly == true) interrupted=\(audioInterrupted) browsing=\(browsing)")
            #endif
            return
        }
        let decision = pipHandoffDecision(
            vlcShowsPicture: ready && vlc.mediaPlayer.hasVideoOut,
            handoffInProgress: pipSession.phase != .idle,
            appActive: UIApplication.shared.applicationState == .active,
            coverHold: DDPlayback.shared.coverHold)
        guard !pipRetryPending,
              case .prepare(let quality, let warmsOnItemReady) = decision,
              liveCanProgress,
              let listedHLS = playbackHLSURL(for: quality) else {
            #if DEBUG
            DYLiveTrace.mark("hls-prep-skip", gen: streamGeneration,
                             "phase=\(pipSession.phase) failures=\(pipAttempts.failures) retryPending=\(pipRetryPending) app=\(UIApplication.shared.applicationState.rawValue) cover=\(DDPlayback.shared.coverHold)")
            #endif
            return
        }
        let input = featuredPiPInput
        if featuredPiPDetail == nil, lastPreparedHLS == nil, let input,
           let reuse = verifiedFeaturedPiPDetail?.reuse(for: input, session: featuredPiPBridge?.followSession,
                                                        now: ProcessInfo.processInfo.systemUptime) {
            featuredPiPDetail = reuse
        }
        let detail = featuredPiPDetail.flatMap {
            $0.input == input && $0.session == featuredPiPBridge?.followSession ? $0 : nil
        }
        let url = detail?.url ?? listedHLS
        if input != nil, let lastPreparedHLS, lastPreparedHLS != url, pipAttempts.failures > 0 {
            pipAttempts = DYLivePiPAttempts()
        }
        guard pipAttempts.mayPrepare,
              pipDeferral.permitsPreparation(isCellular: DYNetPath.shared.knownCellular == true,
                                              roomEntered: entered && visible, manual: manual,
                                              at: ProcessInfo.processInfo.systemUptime) else { return }
        lastPreparedHLS = url
        let generation = streamGeneration
        let preparedSource = sources.first
        let controller = vlc
        releaseWarm(reason: "pip-prepare")
        pipSession.prepareHandoff(asset: DYMedia.liveAsset(url), generation: generation, roomID: roomID,
                                  warmsOnItemReady: warmsOnItemReady,
                                  onReady: { [weak self, weak controller] in
            guard let self, let controller, self.ownsPiPSource(generation, roomID, controller) else { return }
            self.startPiPWarmup(generation: generation, roomID: roomID)
        },
                                  onPlaying: { [weak self, weak controller] in
            guard let self, let controller, self.ownsPiPSource(generation, roomID, controller) else { return }
            self.claimPiPHandoff(generation: generation, roomID: roomID)
        },
                                  onPrepFailed: { [weak self, weak controller] failure in
            guard let self, let controller, self.ownsPiPSource(generation, roomID, controller) else { return }
            self.handlePiPPrepFailure(failure, generation: generation)
        },
                                  onBackgroundClose: { [weak self, weak controller] in
            guard let self, let controller, self.ownsPiPSource(generation, roomID, controller) else { return }
            self.stopAfterPiPClosedInBackground()
            DDPlayback.shared.releaseAudioSessionIfIdleInBackground()
        },
                                  onUnavailable: { [weak self, weak controller] in
            guard let self, let controller, self.ownsPiPSource(generation, roomID, controller) else { return }
            self.handlePiPUnavailable(generation: generation)
        },
                                  onReturned: { [weak self, weak controller] in
            guard let self, let controller, self.ownsPiPSource(generation, roomID, controller) else { return }
            self.restoreVLCFromPiP()
        },
                                  canUsePreparedItem: { [weak self, weak controller] in
            guard let self, let controller, self.ownsPiPSource(generation, roomID, controller) else { return false }
            return self.sources.first == preparedSource
                && (detail?.url == nil || detail?.session == self.featuredPiPBridge?.followSession)
                && self.visible && !self.browsing
                && !self.audioInterrupted && !DDPlayback.shared.coverHold
        },
                                  canStartPreparedPlayback: { [weak self, weak controller] in
            guard let self, let controller, self.ownsPiPSource(generation, roomID, controller) else { return false }
            return self.ready && controller.mediaPlayer.isPlaying && controller.mediaPlayer.hasVideoOut
        })
        #if DEBUG
        let candidate = detail?.url == nil ? "listed" : (detail?.reused == true ? "reused-detail" : "detail")
        DYLiveTrace.mark("pip-candidate", gen: generation, "kind=\(candidate)")
        #endif
        armPiPLimit(generation: generation, roomID: roomID, limit: DYLivePiPPolicy.liveHandoffPrepareLimit)
    }

    private func ownsPiPSource(_ generation: UUID, _ roomID: String, _ controller: VLCPlayerController) -> Bool {
        controller === vlc && currentID == roomID && roomRef?.id == roomID
            && DYLivePiPPolicy.acceptsCallback(current: streamGeneration, event: generation,
                                             ownerRoom: loadedRoom, eventRoom: roomID)
    }

    /// 预备或试播超时：按当时的阶段和 item 状态归类，交给失败记账决定这一代还试不试。
    private func armPiPLimit(generation: UUID, roomID: String, limit: Duration) {
        pipPrepareTask?.cancel()
        let controller = vlc
        pipPrepareTask = Task { [weak self, weak controller] in
            do { try await Task.sleep(for: limit) } catch { return }
            guard let self, let controller, self.ownsPiPSource(generation, roomID, controller),
                  self.pipSession.preparing else { return }
            let inferred = DYLivePiPPolicy.timeoutFailure(
                phase: self.pipSession.phase, itemReady: self.pipSession.itemReady,
                layerReady: self.pipSession.playerLayer.isReadyForDisplay)
            let failure = inferred ?? .stalled
            #if DEBUG
            DYLiveTrace.mark("hls-prep-timeout", gen: generation,
                             "phase=\(self.pipSession.phase) layerReady=\(self.pipSession.playerLayer.isReadyForDisplay) \(self.pipSession.traceItem)")
            #endif
            self.handlePiPPrepFailure(failure, generation: generation)
        }
    }

    /// VLC 一直在播，丢掉这次 HLS。暂时性失败在同一代里隔一会儿再试一次；不兼容或已试满就不再预备。
    private func handlePiPPrepFailure(_ failure: DYLivePiPPrepFailure, generation: UUID) {
        guard let roomID = loadedRoom, ownsPiPSource(generation, roomID, vlc) else { return }
        defer { updateWarmNext() }
        cancelPiPHandoffPreparation()
        if let detail = featuredPiPDetail, detail.reused, detail.url == lastPreparedHLS {
            verifiedFeaturedPiPDetail = nil
            featuredPiPDetail = nil
            pipAttempts = DYLivePiPAttempts()
            #if DEBUG
            DYLiveTrace.mark("pip-reused-detail-failed", gen: generation)
            #endif
            preparePiPHandoffIfNeeded()
            return
        }
        let delay = pipAttempts.record(failure)
        #if DEBUG
        DYLiveTrace.mark("pip-prep-failed", gen: generation,
                         "failure=\(failure) failures=\(pipAttempts.failures) retry=\(delay != nil)")
        #endif
        guard let delay else {
            // 列表可能在旧 item 准备期间已刷新；终态到达后再检查一次当前地址。
            prepareRefreshedFeaturedHLSIfNeeded()
            return
        }
        pipRetryPending = true
        let controller = vlc
        pipPrepareTask = Task { [weak self, weak controller] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, let controller, self.ownsPiPSource(generation, roomID, controller),
                  self.pipRetryPending else { return }
            self.pipRetryPending = false
            #if DEBUG
            DYLiveTrace.mark("pip-prep-retry", gen: generation, "attempt=\(self.pipAttempts.attempt)")
            #endif
            self.preparePiPHandoffIfNeeded()
            self.updateWarmNext()
        }
    }

    /// HLS 有了可显示帧：静音试播，VLC 不动。只有真正播起来（`onPlaying`）才接管。
    private func startPiPWarmup(generation: UUID, roomID: String) {
        guard DYLivePiPPolicy.acceptsCallback(current: streamGeneration, event: generation,
                                        ownerRoom: loadedRoom, eventRoom: roomID) else { return }
        guard liveCanProgress, UIApplication.shared.applicationState == .active, !DDPlayback.shared.coverHold else {
            #if DEBUG
            DYLiveTrace.mark("handoff-skip", gen: generation,
                             "stage=warm app=\(UIApplication.shared.applicationState.rawValue) cover=\(DDPlayback.shared.coverHold)")
            #endif
            cancelPiPHandoffPreparation()
            return
        }
        armPiPLimit(generation: generation, roomID: roomID, limit: DYLivePiPPolicy.warmupLimit)
        pipSession.warmUp(generation: generation, roomID: roomID)
    }

    private func claimPiPHandoff(generation: UUID, roomID: String) {
        guard DYLivePiPPolicy.acceptsCallback(current: streamGeneration, event: generation,
                                        ownerRoom: loadedRoom, eventRoom: roomID) else { return }
        guard currentID == roomID, visible, !DDPlayback.shared.coverHold else {
            pipSession.invalidate()
            return
        }
        if !pipSession.prepared {
            guard pipSession.playerLayer.isReadyForDisplay, liveCanProgress,
                  UIApplication.shared.applicationState == .active else {
                #if DEBUG
                DYLiveTrace.mark("handoff-skip", gen: generation,
                                 "stage=claim layerReady=\(pipSession.playerLayer.isReadyForDisplay) app=\(UIApplication.shared.applicationState.rawValue)")
                #endif
                cancelPiPHandoffPreparation()
                return
            }
            pipPrepareTask?.cancel()
            pipPrepareTask = nil
            pipSession.finishPreparation()
            if pipSession.prepared, let detail = featuredPiPDetail, detail.input == featuredPiPInput,
               detail.url == lastPreparedHLS,
               detail.url != nil, detail.originalFailure == .noPicture, !detail.reused,
               detail.session == featuredPiPBridge?.followSession {
                verifiedFeaturedPiPDetail = detail
            }
            if pipSession.prepared { updateWarmNext() }
            return
        }
        guard pipSession.pipActive else { return }
        pipPrepareTask?.cancel()
        pipPrepareTask = nil
        pipSession.claimAudibleOwner(generation: generation, roomID: roomID, vlc: vlc, userMuted: muted)
        ready = true
        retryTask?.cancel()
        if let item = pipSession.playerLayer.player?.currentItem {
            let size = item.presentationSize
            if size.width > 0, size.height > 0 { playbackVideoSize = size }
        }
    }

    private func restoreVLCFromPiP() {
        guard visible, !DDPlayback.shared.coverHold, let loadedRoom, loadedRoom == currentID else { return }
        guard UIApplication.shared.applicationState == .active else {
            guard returnToVLCObserver == nil else { return }
            let generation = streamGeneration
            returnToVLCObserver = NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
                .sink { [weak self] _ in
                    guard let self, self.streamGeneration == generation else { return }
                    self.returnToVLCObserver = nil
                    self.restoreVLCFromPiP()
                }
            return
        }
        returnToVLCObserver = nil
        suspendPictureWatchdog()
        let hadTakenOver = pipSession.hasTakenOver
        let returnAction = DYLivePiPPolicy.returnAction(
            hadTakenOver: hadTakenOver, wasPlaying: pipSession.playAfterReturn)
        pipSession.invalidate()
        suspended = false
        suspendedAt = nil
        stoppedForBackground = false
        audioInterrupted = false
        #if DEBUG
        DYLiveTrace.mark("pip-return-vlc", gen: streamGeneration, "reconnect=\(returnAction == .reconnectVLC) paused=\(returnAction == .stayPaused)")
        #endif
        if returnAction == .reconnectVLC {
            #if DEBUG
            if stallProbe.restoreIfPossible() { return }
            #endif
            startCurrentSource()
        } else if returnAction == .stayPaused {
            // 先停止并递增代次，再记录暂停，避免旧回调或前台恢复重新接入视频。
            stop()
            guard currentID == loadedRoom, roomRef?.id == loadedRoom else { return }
            playbackError = nil
            pausedPiPReturn.hold(roomID: loadedRoom, generation: streamGeneration)
            #if DEBUG
            DYLiveTrace.mark("pip-return-paused", gen: streamGeneration, "ready=\(ready)")
            #endif
        } else {
            applyForegroundAudio(reopenTrack: sessionReleased)
            #if DEBUG
            if stallProbe.restoreIfPossible() { return }
            #endif
            updateWarmNext()
        }
    }

    private func handlePiPUnavailable(generation: UUID) {
        let hadTakenOver = pipSession.hasTakenOver
        let manualStartFailed = pipSession.manualRequestInProgress
        if manualStartFailed {
            manualPiPNotice = "画中画未能启动，请稍后重试；直播继续播放。"
        }
        pipSession.invalidate()
        // A cancelled manual request does not prove this rendition is unsupported.
        if !manualStartFailed { _ = pipAttempts.record(.media) }
        #if DEBUG
        DYLiveTrace.mark("pip-unavailable", gen: generation, "takenOver=\(hadTakenOver) manual=\(manualStartFailed)")
        #endif
        if hadTakenOver {
            fallbackFromHLSToVLC(generation: generation)
        } else if UIApplication.shared.applicationState == .background {
            suspendForBackground()
            DDPlayback.shared.releaseAudioSessionIfIdleInBackground()
        } else {
            applyForegroundAudio(reopenTrack: sessionReleased)
            updateWarmNext()
        }
    }

    /// 回前台时 scenePhase 先变 active，UIApplication 仍是 inactive，预备会被前台条件挡掉；等它真正 active 再预备一次。
    private func preparePiPHandoffWhenActive() {
        guard UIApplication.shared.applicationState != .active else {
            preparePiPHandoffIfNeeded()
            updateWarmNext()
            return
        }
        guard pipActiveObserver == nil else { return }
        let generation = streamGeneration
        pipActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.clearPiPActiveObserver()
                guard self.streamGeneration == generation, self.ready else { return }
                self.preparePiPHandoffIfNeeded()
                self.updateWarmNext()
            }
        }
    }

    private func clearPiPActiveObserver() {
        guard let pipActiveObserver else { return }
        NotificationCenter.default.removeObserver(pipActiveObserver)
        self.pipActiveObserver = nil
    }

    private func cancelPiPHandoffPreparation() {
        clearPiPActiveObserver()
        pipPrepareTask?.cancel()
        pipPrepareTask = nil
        if pipRetryPending { pipRetryPending = false }
        if pipSession.preparing || pipSession.prepared { pipSession.invalidate() }
    }


    @discardableResult
    private func startVLCSources(generation: UUID, source: DYLiveStream, requireFreshPlayer: Bool = false,
                                 trial: AdaptiveTrial? = nil, onAccepted: (() -> Void)? = nil,
                                 retry: (transport: DYLiveTransportPolicy.Attempt, load: SourceLoad)? = nil) -> Bool {
        let transport = retry?.transport ?? source.transportAttempt(fallbackMemo: fallbackMemo)
        var sessionOK = false
        func configureSourceStart() {
            onAccepted?()
            if retry != nil {
                fallbackMemo.record(transport)
                retryTask?.cancel()
                cancelPiPHandoffPreparation()
                ready = false; playbackError = nil; playbackVideoSize = .zero
            } else {
                adaptiveNotice = nil
            }
            adaptiveTrial = trial
            adaptiveTrial?.mediaOwner = nil
            sourceAttempt = transport
            sourceLoad = nil
            resetAdaptiveEvidence()
            upgradeGate = DYLiveUpgradeGate()
            pictureWatchdog = nil
            startedAt = ProcessInfo.processInfo.systemUptime
            startupAnchor = nil
            didExtendStartup = false
            let attemptStartedAt = startedAt
            let roomID = loadedRoom
            sessionOK = activatePlaybackSession()
            if sessionOK { sessionReleased = false }
            vlc.outputMuted = DYLivePlaybackGate.foregroundOutputMuted(userMuted: muted)
            let flv = source.isFLV
            let controller = vlc
            #if DEBUG
            let stallQuality = source.quality
            stallProbe.startSampling()
            controller.onReplaceMode = { [weak self, weak controller] mode in
                guard let self, let controller, controller === self.vlc,
                      self.streamGeneration == generation, self.sourceAttempt?.id == transport.id,
                      self.loadedRoom == roomID, self.currentID == roomID, self.roomRef?.id == roomID else { return }
                self.stallProbe.event("replace", detail: "mode=\(mode)")
            }
            #endif
            controller.onMediaAssigned = { [weak self, weak controller] in
                guard let self, let controller, controller === self.vlc,
                      self.streamGeneration == generation, self.sourceAttempt?.id == transport.id else { return }
                let previousLoad = self.sourceLoad ?? retry?.load
                self.sourceLoad = SourceLoad(attemptID: transport.id, loadID: controller.loadID)
                guard self.loadedRoom == roomID, self.currentID == roomID, self.roomRef?.id == roomID else { return }
                let assignedAt = ProcessInfo.processInfo.systemUptime
                self.rebindAdaptiveLoad(from: previousLoad?.loadID, generation: generation, to: controller.loadID)
                #if DEBUG
                self.stallProbe.mediaAssigned(generation: generation, quality: stallQuality, isFLV: flv, transport: transport)
                DYLiveTrace.mark("vlc-media-assigned", gen: generation)
                #endif
                if let player = controller.mediaPlayer, let media = player.media {
                    self.pictureWatchdog = (controller.loadID, DYLivePictureWatchdog(assignedAt: assignedAt))
                    if self.adaptiveTrial?.generation == generation {
                        self.adaptiveTrial?.mediaOwner = (controller.loadID, ObjectIdentifier(player), ObjectIdentifier(media))
                    }
                }
                self.armSourceTimeout(generation: generation, room: roomID, startedAt: attemptStartedAt,
                                      assignedAt: assignedAt, flv: flv, controller: controller)
            }
            #if DEBUG
            traceGap = nil
            DYLiveTrace.mark("vlc-source", gen: generation, "flv=\(flv) cache=\(source.cacheMS)")
            #endif
            // 两个 VLC 并用时先回收未接手的预热，给可能的新换流实例腾出解码资源。
            if vlc.canReplaceWithFreshPlayer { releaseWarm(reason: "replace") }
        }
        guard vlc.replace(url: transport.url, headers: DYMedia.liveHeaders, cachingMs: source.cacheMS,
                          requireFreshPlayer: requireFreshPlayer, onAccepted: configureSourceStart) else {
            if onAccepted == nil { adaptiveTrial = nil }
            return false
        }
        startPlaybackSampling()
        Self.log("DDLIVEPLAY protocol=\(source.isFLV ? "FLV" : "HLS") q=\(source.quality) cache=\(source.cacheMS) drawable=\(vlc.mediaPlayer.drawable != nil) session=\(sessionOK ? 1 : 0)")
        return true
    }

    /// Startup errors may retry the same VLC FLV candidate before normal recovery.
    private func retryHTTP(after reason: DYLiveTransportPolicy.Failure, from load: SourceLoad) -> Bool {
        guard sourceLoad == load, load.loadID == vlc.loadID, vlc.acceptsReplacement, liveCanProgress,
              !audioInterrupted, !browsing, !DDPlayback.shared.coverHold,
              !isPausedAfterPiPReturn, pipIdleForVLCPicture, vlc.mediaPlayer?.state != .ended,
              let room = loadedRoom, room == currentID, room == roomRef?.id,
              let source = sources.first, var transport = sourceAttempt, transport.originalURL == source.url else { return false }
        transport.noteDisplayedPictures(vlc.mediaPlayer.media?.statistics.displayedPictures)
        guard transport.consumeFallback(for: load.attemptID, reason: reason) != nil else { return false }
        let trial = ownedAdaptiveTrial
        return startVLCSources(generation: streamGeneration, source: source, trial: trial, retry: (transport, load))
    }

    private func rebindAdaptiveLoad(from previousLoad: Int?, generation: UUID, to load: Int) {
        guard let previousLoad else { return }
        if let notice = adaptiveNotice, notice.generation == generation, notice.load == previousLoad {
            adaptiveNotice = (generation, load, notice.tier)
        }
        if let cap = networkCap, cap.room == loadedRoom, cap.generation == generation, cap.load == previousLoad {
            networkCap = (cap.room, generation, load, cap.from)
        }
    }

    private func fallbackFromHLSToVLC(generation: UUID) {
        guard DYLivePlaybackGate.acceptEvent(currentGeneration: streamGeneration, eventGeneration: generation,
                                             ownerRoomID: loadedRoom, eventRoomID: loadedRoom) else { return }
        let appInBackground = UIApplication.shared.applicationState != .active
        guard DYLivePiPPolicy.permitsHLSToVLCFallback(liveCanProgress: liveCanProgress,
                                                backgroundSound: backgroundSoundEnabled,
                                                appInBackground: appInBackground) else { return }
        pipSession.invalidate()
        #if DEBUG
        if !appInBackground, stallProbe.restoreIfPossible() { return }
        #endif
        filterAutomaticQueue()
        guard let source = sources.first else {
            playbackError = "直播连接失败，请重试或上滑换台"
            ready = false
            #if DEBUG
            stallProbe.sourceStopped()
            #endif
            vlc.stop()
            return
        }
        ready = false
        if startVLCSources(generation: streamGeneration, source: source), quality == nil, loadedRoom == currentID {
            automaticSources.accept(tier: source.quality)
        }
    }

    @discardableResult
    private func activatePlaybackSession() -> Bool {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: DYLaunchMute.sessionOptions)
            try AVAudioSession.sharedInstance().setActive(true)
            return true
        } catch {
            return false
        }
    }

    private func armSourceTimeout(generation: UUID, room: String?, startedAt: TimeInterval,
                                  assignedAt: TimeInterval, flv: Bool, controller: VLCPlayerController) {
        // 不在入口看 ready：换流时旧流的进度回调可能先把 ready 置真，入口拦掉就没有计时推进候选了。
        // 与原实现一致，到点时才检查 ready（见 canHandleStartupTimeout）。
        guard controller === vlc, let room, room == currentID, room == loadedRoom, room == roomRef?.id,
              generation == streamGeneration, startedAt == self.startedAt, let eventLoad = sourceLoad else { return }
        if !flv {
            // VLC can replay the same candidate. Keep its original timer and anchor.
            guard startupAnchor == nil else { return }
            startupAnchor = assignedAt
        }
        retryTask?.cancel()
        let deadline = assignedAt + (flv ? 6 : 10)
        let finalDeadline = assignedAt + 20
        retryTask = Task { [weak self, weak controller] in
            do { try await Task.sleep(for: .seconds(max(0, deadline - ProcessInfo.processInfo.systemUptime))) }
            catch { return }
            guard let self, let controller,
                  self.canHandleStartupTimeout(generation: generation, room: room, startedAt: startedAt, controller: controller),
                  !flv || (self.sourceLoad == eventLoad && controller.loadID == eventLoad.loadID) else { return }

            if !flv, let player = controller.mediaPlayer, player.hasVideoOut,
               ![.ended, .error].contains(player.state),
               ProcessInfo.processInfo.systemUptime < finalDeadline {
                self.didExtendStartup = true
                Self.logStartupExtension("DDLIVE_STARTUP_EXTEND", anchor: assignedAt)
                do { try await Task.sleep(for: .seconds(max(0, finalDeadline - ProcessInfo.processInfo.systemUptime))) }
                catch { return }
                guard self.canHandleStartupTimeout(generation: generation, room: room, startedAt: startedAt, controller: controller) else { return }
            }
            if self.didExtendStartup {
                Self.logStartupExtension("DDLIVE_STARTUP_EXTEND_FAILED", anchor: assignedAt)
            }
            if self.retryHTTP(after: .timeout, from: eventLoad) { return }
            self.tryNextSource(reason: .timeout, generation: generation)
        }
    }

    private static func logStartupExtension(_ event: String, anchor: TimeInterval) {
        let elapsed = String(format: "%.3f", ProcessInfo.processInfo.systemUptime - anchor)
        log("\(event) elapsed=\(elapsed)")
    }

    private func canHandleStartupTimeout(generation: UUID, room: String, startedAt: TimeInterval,
                                         controller: VLCPlayerController) -> Bool {
        !Task.isCancelled && controller === vlc && currentID == loadedRoom && roomRef?.id == room
            && self.startedAt == startedAt && !ready
            && DYLivePlaybackGate.acceptEvent(currentGeneration: streamGeneration, eventGeneration: generation,
                                              ownerRoomID: loadedRoom, eventRoomID: room)
            && liveCanProgress
    }

    /// 沿用当前会话之后，时钟停住才整段重连。这只发现卡死，不证明还在直播前沿。
    private func armResumeWatch() {
        retryTask?.cancel()
        let generation = streamGeneration
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard let self, !Task.isCancelled,
                  DYLivePlaybackGate.acceptEvent(currentGeneration: self.streamGeneration, eventGeneration: generation, ownerRoomID: self.loadedRoom, eventRoomID: self.loadedRoom) else { return }
            self.retryTask = nil
            guard self.liveCanProgress else { return }
            let age = self.vlc.lastAdvanceAge ?? .infinity
            if age <= DYLivePlaybackGate.continuityWindow { return }
            self.loadedRoom = nil
            self.play(self.roomRef)
        }
    }

    private func tryNextSource(reason: DYLiveSourceFailure, generation: UUID, noPicture: Bool = false) {
        guard DYLivePlaybackGate.acceptEvent(currentGeneration: streamGeneration, eventGeneration: generation, ownerRoomID: loadedRoom, eventRoomID: loadedRoom),
              liveCanProgress else { return }
        recordNetworkCapFailure()
        retryTask?.cancel()
        Self.log("DDLIVE_FALLBACK reason=\(reason.rawValue) remaining=\(sources.count)")
        adaptiveNotice = nil
        let trial = ownedAdaptiveTrial.flatMap { sources.first?.quality == $0.tier ? $0 : nil }
        if !sources.isEmpty {
            let failed = sources.removeFirst()
            if quality == nil, loadedRoom == currentID { automaticSources.recordFailure(failed.url) }
        }
        filterAutomaticQueue()
        if var trial, trial.outcome.finishFailure(at: ProcessInfo.processInfo.systemUptime, history: &automaticSources) {
            #if DEBUG
            let failure: String
            if noPicture { failure = "no-picture" }
            else if reason == .timeout { failure = "timeout" }
            else { failure = vlc.mediaPlayer?.state == .ended ? "ended" : "error" }
            logAdaptiveTrial(trial, result: "failed", reason: failure)
            #endif
            adaptiveTrial = nil
        }
        guard !sources.isEmpty else {
            #if DEBUG
            stallProbe.event("exhausted")
            stallProbe.sourceStopped(reason: "exhausted")
            #endif
            cancelPiPHandoffPreparation()
            dismissQualityNotice()
            playbackError = reason.message(requiredQualityName: requiredQuality.map(Self.qualityName))
            ready = false
            sourceAttempt = nil
            sourceLoad = nil
            vlc.stop()
            return
        }
        #if DEBUG
        if reason == .playback { stallProbe.event("fallback") }
        #endif
        startCurrentSource()
    }

    func reconnect() {
        retry(userInitiated: true)
    }

    func resumePausedPiP() {
        guard isPausedAfterPiPReturn else { return }
        retry(userInitiated: true)
    }

    func retry(userInitiated: Bool = false) {
        if pausedPiPReturn.roomID != nil {
            guard isPausedAfterPiPReturn else { return }
            pausedPiPReturn.clear()
            #if DEBUG
            DYLiveTrace.mark("pip-return-resume", gen: streamGeneration, "reason=user")
            #endif
        }
        if isFollowedCatalog, let room = rooms.first(where: { $0.id == currentID }), room.liveStreams.isEmpty {
            playbackError = nil
            catalogResolveNonce += 1
            return
        }
        guard let room = roomRef else { return }
        if userInitiated, room.id == currentID { automaticSources.retryFailedSources() }
        loadedRoom = nil; play(room)
    }
    func enterRoom() {
        clearQualityNoticeForVisit()
        entered = true; clean = false
        checkDeferredPiPPreparation()
        #if DEBUG
        if loadedRoom != nil, loadedRoom == currentID, vlc.mediaPlayer.media != nil || playbackError != nil {
            stallProbe.startSampling()
        }
        DYLiveTrace.mark("pip-room-enter", gen: streamGeneration, "via=feed room#=\(Self.roomTraceTag(currentID))")
        #endif
        Self.log("DDLIVE_ENTER reused=true")
    }
    func leaveRoom() {
        fallbackMemo = .init()
        adaptiveNotice = nil
        dismissQualityNotice()
        #if DEBUG
        stallProbe.leftRoom()
        DYLiveTrace.mark("pip-room-leave", gen: streamGeneration, "room#=\(Self.roomTraceTag(currentID))")
        #endif
        cancelFeaturedPrefetch()
        guard visit.followed, let saved = savedFeed else {
            entered = false; clean = false
            Self.log("DDLIVE_LEAVE reused=true")
            return
        }
        visit.leave()
        savedFeed = nil
        requestGeneration = UUID()
        loading = false
        let restoredSources = currentID == saved.currentID ? automaticSources : saved.automaticSources
        stop()
        rooms = saved.rooms
        currentID = visit.currentID
        if currentID == nil || !rooms.contains(where: { $0.id == currentID }) { currentID = rooms.first?.id }
        if currentID == saved.currentID, quality == nil { automaticSources = restoredSources }
        zone = saved.zone
        error = saved.error
        fetchedAt = saved.fetchedAt
        entered = false
        clean = false
        playbackError = nil
        visit.replaceFeed(ids: rooms.map(\.id), currentID: currentID, zoneID: zone?.id)
        Self.log("DDLIVE_LEAVE followed=1 restored=\(rooms.count)")
        let restored = rooms.first { $0.id == currentID }
        if followedOnly, restored?.liveStreams.isEmpty != false {
            playbackError = nil
        } else {
            play(restored)
        }
    }
    /// 小窗在后台被关掉：停流，但记下「这次后台停过媒体」，回前台走一次性重连。
    /// 只调 `stop()` 会把 `suspended` 清掉，回前台的 `recovery` 判为 already-foreground，房间一直不重连。
    private func stopAfterPiPClosedInBackground() {
        stop()
        guard let room = roomRef, room.id == currentID else { return }
        suspended = true
        suspendedAt = Date()
        stoppedForBackground = true
        sessionReleased = true
        #if DEBUG
        DYLiveTrace.mark("pip-closed-background", gen: streamGeneration,
                         "app=\(UIApplication.shared.applicationState.rawValue)")
        #endif
        // 关窗后 400ms 内已回到前台：那次 didBecomeActive 因 awaitingClose 早退，这里补一次。
        switch UIApplication.shared.applicationState {
        case .active:
            resumeFromBackground()
        case .inactive:
            // scenePhase 可能已先报 active 并被全局去重；等 UIKit 的 didBecomeActive 再消费。
            let generation = streamGeneration
            closedPiPResumeObserver = NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
                .first()
                .sink { [weak self] _ in
                    guard let self, self.streamGeneration == generation else { return }
                    self.closedPiPResumeObserver = nil
                    self.resumeFromBackground()
                }
        default:
            break
        }
    }

    func stop() {
        playbackSamplingTask?.cancel()
        playbackSamplingTask = nil
        pictureWatchdog = nil
        adaptiveNotice = nil
        resetAdaptiveEvidence()
        dismissQualityNotice()
        #if DEBUG
        stallProbe.playbackStopped()
        #endif
        manualPiPNotice = nil
        pausedPiPReturn.clear()
        returnToVLCObserver = nil
        closedPiPResumeObserver = nil
        suspended = false
        suspendedAt = nil
        stoppedForBackground = false
        audioInterrupted = false
        sessionReleased = false
        retryTask?.cancel(); streamGeneration = UUID()
        holdingH264 = nil
        releaseWarm(reason: "stop")
        cancelFeaturedPrefetch()
        lastPreparedHLS = nil
        featuredPiPDetail = nil
        vlc.cancelInterruptionRebuild()
        cancelPiPHandoffPreparation()
        pipSession.invalidate()
        loadedRoom = nil; vlc.stop(); ready = false
    }
    func reset() {
        followedOnly = false
        requestGeneration = UUID(); loading = false
        stop(); rooms = []; currentID = nil; error = nil; playbackError = nil
        roomRef = nil
        activeH264Room = nil
        sources = []
        entered = false; clean = false
        visit.clear(); savedFeed = nil
    }
    func select(_ z: DYLiveZone?, _ bridge: DouyinBridge) {
        guard z != zone || rooms.isEmpty else { return }
        zone = z; reset()
        Task { await load(bridge, reset: true) }
    }
    func open(_ room: DYLiveRoom) {
        if !visit.followed {
            #if DEBUG
            let history = stallAutoSnapshot.flatMap { $0.room == currentID ? $0.history : nil } ?? automaticSources
            #else
            let history = automaticSources
            #endif
            savedFeed = SavedLiveFeed(rooms: rooms, currentID: currentID, zone: zone, error: error,
                                      fetchedAt: fetchedAt, automaticSources: history)
            visit.replaceFeed(ids: rooms.map(\.id), currentID: currentID, zoneID: zone?.id)
        }
        visit.open(room.id)
        requestGeneration = UUID()
        loading = false
        stop()
        playbackError = nil
        error = nil
        rooms = [room]
        currentID = room.id
        clearQualityNoticeForVisit()
        entered = true
        clean = false
        fetchedAt = Date()
        if let h = DYFeedLiveWarm.shared.takeEntering(room.id) {
            warm = WarmSlot(roomID: room.id, source: h.source, transport: h.transport, controller: h.controller,
                            view: h.view, assignedAt: h.assignedAt, preview: false)
            Self.log("DDLIVE_ENTER handoff room=\(room.id.suffix(6))")
        }
        play(room)
        #if DEBUG
        DYLiveTrace.mark("pip-room-enter", gen: streamGeneration, "via=follow room#=\(Self.roomTraceTag(currentID))")
        #endif
    }

    /// 关注分类里只补当前这一间的播放地址，不换掉整条列表。
    func adoptFollowPlayback(_ room: DYLiveRoom) {
        guard followedOnly else { return }
        guard let index = rooms.firstIndex(where: {
            $0.id == room.id || (!room.webRid.isEmpty && $0.webRid == room.webRid)
        }) else { return }
        let previous = rooms[index].id
        let keepsPause = isPausedAfterPiPReturn && currentID == previous
        rooms[index] = room
        if currentID == previous { currentID = room.id }
        guard currentID == room.id else { return }
        if keepsPause {
            // 同一 webRid 的解析结果可能补全房间 ID；资料更新不是用户继续播放。
            roomRef = room
            pausedPiPReturn.hold(roomID: room.id, generation: streamGeneration)
            return
        }
        loadedRoom = nil
        play(room)
    }

    /// 提前暖一下下一两间（和上一间）的直播线路：触发 DNS 解析、CDN 回源和边缘缓存。
    /// 只读前 1KB 就取消，不占带宽；VLC 自己的连接不能复用，收益在 DNS 与 CDN 首包。
    private var warmed = Set<URL>()
    func warmNeighbors() {
        guard let id = currentID, let i = rooms.firstIndex(where: { $0.id == id }) else { return }
        let ids = [i + 1, i + 2, i - 1].filter { rooms.indices.contains($0) }
        // 相邻几间提前换好 H.264 FLV：滑过去时不用再等进房接口
        let now = Date()
        for idx in [i] + ids where h264.next(rooms[idx].id, wanted: needsH264(rooms[idx]), now: now) == .request {
            requestH264(rooms[idx])
        }
        for idx in ids {
            guard let source = qualityPolicy(for: rooms[idx]).candidates.first else { continue }
            let requestURL = source.transportAttempt().url
            guard warmed.insert(requestURL).inserted else { continue }
            if warmed.count > 40 { warmed.removeAll() }
            var req = URLRequest(url: requestURL, timeoutInterval: 6)
            for (k, v) in DYMedia.liveHeaders { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
            let start = ProcessInfo.processInfo.systemUptime
            let task = Self.warmSession.dataTask(with: req) { data, resp, _ in
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                Self.log("DDLIVE_WARM idx=\(idx) proto=\(source.isFLV ? "FLV" : "HLS") code=\(code) bytes=\(data?.count ?? 0) elapsed=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime - start))")
            }
            task.resume()
            // FLV 是无尽流：拿到首包就够，最多 3 秒后取消，别一直占着 CDN 连接。
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { task.cancel() }
        }
        updateWarmNext()
    }
    private static let warmSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 6
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    func sessionDidExpire(_ bridge: DouyinBridge, reload: Bool) {
        bridge.invalidateFollowSession()
        invalidateFollowLive()
        reset()
        if reload { Task { await load(bridge, reset: true) } }
    }

    func invalidateFollowLive() {
        cancelFeaturedPrefetch()
        verifiedFeaturedPiPDetail = nil
        followLive = []
        followLiveKind = nil
        followLiveFetchedAt = .distantPast
        loadedFollowSession = -1
    }

    /// 关注列表按账号代际隔离。同一账号 2 分钟内不重复请求；换账号立刻丢掉上一份。
    /// `refresh` 只在用户点重试时绕过这两分钟，仍走原来的关注列表请求。
    func loadFollowLive(_ bridge: DouyinBridge, refresh: Bool = false) async {
        let session = bridge.followSession
        let sessionChanged = session != loadedFollowSession
        guard refresh || sessionChanged || Date().timeIntervalSince(followLiveFetchedAt) > 120 else { return }
        if sessionChanged {
            followLive = []
            followLiveKind = nil
        }
        followLiveFetchedAt = Date()
        loadedFollowSession = session
        let result = await bridge.followLiveResult(ignoreCache: refresh)
        guard session == bridge.followSession else { return }
        followLiveKind = result.kind
        switch result.kind {
        case .rooms:
            followLive = result.items
        case .nobodyLive, .filtered:
            followLive = []
        case .notLoggedIn, .requestFailed, .decodeFailed, .unexpectedShape:
            break
        }
    }

    /// 一级分类「关注」：把整条流换成关注主播的开播列表，仍可上下滑换台
    func openFollowed(_ bridge: DouyinBridge) {
        guard !followLive.isEmpty else { return }
        zone = nil; reset()
        rooms = followLive; currentID = followLive.first?.id
        followedOnly = true // 关注列表到末尾不能混入推荐直播。
        fetchedAt = Date()
        Self.log("DDLIVE_FOLLOWED count=\(followLive.count)")
    }

    /// 一级分类「精选」：不论之前是关注列表还是游戏专区，都回到推荐直播流
    func backToFeatured(_ bridge: DouyinBridge) {
        zone = nil; reset()
        Task { await load(bridge, reset: true) }
    }
}

// MARK: - live-playback-gate
enum DYLiveSceneSignal: Equatable {
    case active, inactive, background
}

enum DYLiveSceneCommand: Equatable {
    case none, pause, resume
}

enum DYLiveSurfaceMask: Equatable {
    case showVideo, coverPrevious
}

enum DYLiveResumeAction: Equatable {
    case ignore, continueExisting, reconnect
}

enum DYLiveMediaReplacement: Equatable {
    case assignNow, waitUntilStopped
}

/// 「后台直播声音」。默认关闭。和直播间里的静音开关不是同一个偏好。
enum DYLiveBackgroundSound {
    static let storageKey = "douyin_live_background_sound_v1"
}

/// Accumulates eligible time without picture progress on the current ready VLC load.
private struct DYLivePictureWatchdog {
    static let samplingInterval: TimeInterval = 1
    static let maximumSampleGap: TimeInterval = 2.5

    private var graceEnds: TimeInterval
    private var needsResumeGrace = false
    private var hasSeenVideoOutput = false
    private var lastSampleTime: TimeInterval?
    private var lastEligibleTime: TimeInterval?
    private var previousPictures: Int32?
    private var noProgressTime: TimeInterval = 0
    private var sawBuffering = false
    private var recovered = false

    init(assignedAt: TimeInterval) {
        graceEnds = assignedAt + 10
    }

    mutating func noteVideoOutput() {
        hasSeenVideoOutput = true
    }

    mutating func suspend() {
        needsResumeGrace = true
        lastEligibleTime = nil
    }

    mutating func rearm(at time: TimeInterval) {
        recovered = false
        graceEnds = time + DYLivePlaybackGate.continuityWindow
        lastEligibleTime = nil
        noProgressTime = 0
        sawBuffering = false
    }

    mutating func sample(at time: TimeInterval, displayedPictures: Int32?, hasVideoOut: Bool,
                         buffering: Bool, eligible: Bool) -> Bool {
        guard !recovered, lastSampleTime.map({ time > $0 }) ?? true else { return false }
        lastSampleTime = time
        guard eligible else {
            suspend()
            return false
        }
        if needsResumeGrace {
            graceEnds = max(graceEnds, time + DYLivePlaybackGate.continuityWindow)
            needsResumeGrace = false
        }
        let priorTime = lastEligibleTime
        lastEligibleTime = time
        hasSeenVideoOutput = hasSeenVideoOutput || hasVideoOut

        let priorPictures = previousPictures
        if let pictures = displayedPictures, pictures >= 0 {
            previousPictures = pictures
            if let priorPictures, pictures > priorPictures {
                noProgressTime = 0
                sawBuffering = false
                return false
            }
        }

        guard hasSeenVideoOutput, priorPictures != nil else { return false }
        sawBuffering = sawBuffering || buffering
        if let priorTime, time - priorTime <= Self.maximumSampleGap {
            let eligibleTime = max(0, time - max(priorTime, graceEnds))
            noProgressTime += min(eligibleTime, Self.samplingInterval)
        }
        recovered = noProgressTime >= (sawBuffering ? 20 : 10)
        return recovered
    }
}

/// 直播前后台和房间遮挡的纯判断。播放器实例仍只有一个。
/// 后台声音开或关共用 `resume`。设置只决定出声，不另起一套重连。
struct DYLivePlaybackGate {
    enum PlayerState: Equatable {
        case empty, opening, buffering, playing, paused, stopped, failed
    }

    static func sceneCommand(_ signal: DYLiveSceneSignal) -> DYLiveSceneCommand {
        switch signal {
        case .active: .resume
        case .background: .pause
        case .inactive: .none
        }
    }

    /// 已经在前台或后台时，重复回调不再停流、也不再重连。
    static func apply(appIsActive: Bool, command: DYLiveSceneCommand) -> Bool {
        switch command {
        case .none: false
        case .pause: appIsActive
        case .resume: !appIsActive
        }
    }

    static func mask(isCurrent: Bool, ready: Bool, failed: Bool, usesAVPlayerSurface: Bool = false) -> DYLiveSurfaceMask {
        isCurrent && (usesAVPlayerSurface || (ready && !failed)) ? .showVideo : .coverPrevious
    }

    /// 播放线程上的时钟比这个更旧，就说明进程已经停过，不能把离开前的缓冲接着播。
    /// 这个时间不是直播前沿距离。VLCKit 3.6 没有那项测量。readBytes 也不证明还在前沿。
    static let continuityWindow: TimeInterval = 3

    /// 后台只改出声。用户本来就静音，或者关掉了后台声音，输出都保持静音。
    static func backgroundOutputMuted(userMuted: Bool, backgroundSound: Bool) -> Bool {
        userMuted || !backgroundSound
    }

    /// 回到前台时恢复进房静音偏好，不把后台策略留下来。
    static func foregroundOutputMuted(userMuted: Bool) -> Bool { userMuted }

    /// 只有确实要播出声音时才保留播放会话。静音会话不拿来保活。
    static func retainsAudioSession(visible: Bool, hasMedia: Bool, userMuted: Bool, backgroundSound: Bool, interrupted: Bool) -> Bool {
        visible && hasMedia && backgroundSound && !userMuted && !interrupted
    }

    /// 开/关后台声音都走这里。播放线程的时钟还新鲜才沿用；否则换新的 VLCMedia。
    /// `inputAdvanced` 只留给诊断。计数停在 0 不能否定一条还在出声的流，增加了也不能证明就在直播前沿。
    static func resume(suspended: Bool, visible: Bool, sameRoom: Bool, hasMedia: Bool, state: PlayerState, backgroundDuration: TimeInterval? = nil, lastAdvanceAge: TimeInterval? = nil, inputAdvanced: Bool = false, interrupted: Bool = false) -> DYLiveResumeAction {
        recovery(suspended: suspended, visible: visible, sameRoom: sameRoom, hasMedia: hasMedia, state: state, backgroundDuration: backgroundDuration, lastAdvanceAge: lastAdvanceAge, inputAdvanced: inputAdvanced, interrupted: interrupted).action
    }

    /// 前台一次已确认的打断重连要换掉已经无法再 opening 的那只 VLC。后台声音开或关都换。
    /// 真正进入后台时，关闭后台声音仍由 `stopsMediaOnBackground` 停媒体，不经过这里。
    /// 没有打断标志的回前台、健康复用、遮罩和已经离房都不换。
    static func shouldRebuildPlayer(backgroundSound: Bool, interrupted: Bool, action: DYLiveResumeAction, coverHold: Bool, visible: Bool, hasRoom: Bool) -> Bool {
        _ = backgroundSound
        return interrupted && action == .reconnect && !coverHold && visible && hasRoom
    }

    static func recovery(suspended: Bool, visible: Bool, sameRoom: Bool, hasMedia: Bool, state: PlayerState, backgroundDuration: TimeInterval? = nil, lastAdvanceAge: TimeInterval? = nil, inputAdvanced: Bool = false, interrupted: Bool = false) -> (action: DYLiveResumeAction, reason: String) {
        guard visible else { return (.ignore, "hidden") }
        guard suspended || interrupted else { return (.ignore, "already-foreground") }
        if interrupted { return (.reconnect, "interrupted") }
        if !sameRoom { return (.reconnect, "different-room") }
        if !hasMedia { return (.reconnect, "no-media") }
        let alive = state == .playing || state == .buffering
        if !alive { return (.reconnect, "not-playing") }
        guard let age = lastAdvanceAge, age <= continuityWindow else { return (.reconnect, "stale-callback") }
        _ = backgroundDuration
        _ = inputAdvanced
        return (.continueExisting, "callbacks-fresh")
    }

    /// 后台声音关闭时，真正的 background 要停掉当前媒体。打开时继续原来的出声路径。
    static func stopsMediaOnBackground(backgroundSound: Bool) -> Bool { !backgroundSound }

    enum DYLiveSilenceResume: Equatable {
        case ignore, reconnect
    }

    /// OFF 回前台只重连一次。离开房间、覆盖层还在、或这次并没有因静音而停止，都不再打开。
    static func silenceResume(visible: Bool, hasRoom: Bool, coverHold: Bool, pending: Bool) -> DYLiveSilenceResume {
        guard pending, visible, hasRoom, !coverHold else { return .ignore }
        return .reconnect
    }

    /// 正在拆掉的流不能马上装新媒体。状态读数已经是 stopped 也不能证明异步 stop 已经返回。
    static func mediaReplacement(state: PlayerState, stopInFlight: Bool) -> DYLiveMediaReplacement {
        if stopInFlight { return .waitUntilStopped }
        switch state {
        case .empty, .stopped, .failed: return .assignNow
        case .opening, .buffering, .playing, .paused: return .waitUntilStopped
        }
    }

    enum LateStopKind: Equatable {
        case stopped, error, ended
    }

    /// 只重开仍属于当前这次换流的 stopped/error。换房、清晰度、手动重连和退房都会换掉 token。
    static func acceptsLateReplay(replayToken: Int?, currentToken: Int, kind: LateStopKind) -> Bool {
        guard let replayToken, replayToken == currentToken else { return false }
        switch kind {
        case .stopped, .error: return true
        case .ended: return false
        }
    }

    /// 渲染层重新挂上时，不能再发一次 play。已经排队的启动，或还没完成的 stop，由它们自己的所有权启动。
    static func surfaceMayStart(stopInFlight: Bool, ownedStartPending: Bool, waitingForSurface: Bool, playingIntent: Bool, state: PlayerState) -> Bool {
        if stopInFlight || ownedStartPending { return false }
        if waitingForSurface { return true }
        return playingIntent && (state == .stopped || state == .paused || state == .failed)
    }

    /// 同一房间还在打开或播放时，不要再 stop 一次。已经停住或失败则重新打开。
    static func shouldRestartSameRoom(state: PlayerState, ready: Bool, hasMedia: Bool) -> Bool {
        guard hasMedia else { return true }
        _ = ready
        switch state {
        case .opening, .buffering, .playing: return false
        case .empty, .paused, .stopped, .failed: return true
        }
    }

    /// 沿用的画面已经在输出时，加载指示可以拿掉。没有画面时不要假装已经播出来。
    static func canShowExistingPicture(state: PlayerState, hasVideoOut: Bool) -> Bool {
        hasVideoOut && (state == .playing || state == .buffering)
    }

    /// 后台或打断关掉音频会话之后，只把静音打开不够，音轨要重新接上。用户自己静音时不动音轨。
    static func foregroundAudio(userMuted: Bool, sessionReleased: Bool) -> (muted: Bool, reopenTrack: Bool) {
        (userMuted, sessionReleased && !userMuted)
    }

    /// 停止回调迟到时，只允许到点后强制装上已经排队的那一条新媒体。
    static let stopCompletionLimit: TimeInterval = 2

    static func shouldForceAssign(stopInFlight: Bool, hasPending: Bool, waited: TimeInterval) -> Bool {
        stopInFlight && hasPending && waited >= stopCompletionLimit
    }

    /// 用户已经回到前台时，登记表上的「仍在后台」不能挡住换房和重试。
    static func acceptsRoomChange(playbackRegisteredActive: Bool, applicationActive: Bool, visible: Bool) -> Bool {
        visible && (playbackRegisteredActive || applicationActive)
    }

    static func acceptEvent(currentGeneration: UUID, eventGeneration: UUID, ownerRoomID: String?, eventRoomID: String?) -> Bool {
        currentGeneration == eventGeneration && ownerRoomID != nil && ownerRoomID == eventRoomID
    }
}
// MARK: - live-playback-gate-end

private enum DYLiveCategoryKind {
    case featured, gameZones
    case partition(DYLiveZone)
}
private struct DYLiveCategory: Identifiable {
    let id: String, name: String
    let kind: DYLiveCategoryKind
}
private let ddLiveCategories: [DYLiveCategory] = [
    .init(id: "featured", name: "精选", kind: .featured),
    .init(id: "game", name: "游戏", kind: .gameZones),
    .init(id: "chat", name: "聊天", kind: .partition(.init(id: "101", type: "4", name: "聊天"))),
    .init(id: "music", name: "音乐", kind: .partition(.init(id: "102", type: "4", name: "音乐"))),
    .init(id: "anime", name: "二次元", kind: .partition(.init(id: "104", type: "4", name: "二次元"))),
    .init(id: "dance", name: "舞蹈", kind: .partition(.init(id: "105", type: "4", name: "舞蹈"))),
    .init(id: "culture", name: "文化", kind: .partition(.init(id: "106", type: "4", name: "文化"))),
    .init(id: "life", name: "生活", kind: .partition(.init(id: "107", type: "4", name: "生活"))),
    .init(id: "exercise", name: "运动", kind: .partition(.init(id: "108", type: "4", name: "运动"))),
]

@available(iOS 27.1, *)
private func dyLiveHingeStatus(_ hinge: DeviceHinge?) -> DYLiveHingeStatus {
    guard let hinge else { return .unsupported }
    if hinge.status == .closed { return .closed }
    if hinge.status == .partiallyOpen { return .partiallyOpen }
    if hinge.status == .fullyOpen { return .fullyOpen }
    return .unsupported
}

private extension View {
    @ViewBuilder
    func onLiveHingeChange(_ apply: @escaping (DYLiveHingeStatus) -> Void) -> some View {
        if #available(iOS 27.1, *) {
            onHingeChange { _, context in apply(dyLiveHingeStatus(context.hinge)) }
        } else {
            self
        }
    }

    func placed(in pane: CGRect) -> some View {
        frame(width: pane.width, height: pane.height)
            .position(x: pane.midX, y: pane.midY)
    }
}

private func livePane(_ requested: CGRect, fallback: CGSize) -> CGRect {
    let rect = requested.standardized
    guard rect.width > 1, rect.height > 1 else { return CGRect(origin: .zero, size: fallback) }
    return rect
}

/// 预览和直播间共用同一个 drawable / VLC，不用网页开第二套播放器。
/// 直播画面的挂载点：挂的是当前这一路自己的画面视图（不是每次新建）。
/// 换到预加载好的下一间时，那一路的视图已经在出画，直接搬进来，不用重新挂 drawable、不用重连。
/// 其余行为同 VLCPlayerSurface：drawable 丢了才补挂，页面拆掉时摘掉 drawable。
struct DYLiveVideoHost: UIViewRepresentable {
    let controller: VLCPlayerController
    let view: VLCPlayerUIView
    var fillWidth: Bool = true
    var letterbox: UIColor? = nil

    func makeUIView(context: Context) -> UIView {
        let box = UIView()
        box.clipsToBounds = true
        box.backgroundColor = .clear
        box.isUserInteractionEnabled = false
        mount(in: box)
        return box
    }

    func updateUIView(_ box: UIView, context: Context) { mount(in: box) }

    private func mount(in box: UIView) {
        if view.superview !== box {
            for old in box.subviews { old.removeFromSuperview() }
            view.removeFromSuperview()
            view.frame = box.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            box.addSubview(view)
        }
        view.controller = controller
        view.fillWidth = fillWidth
        view.backgroundColor = letterbox ?? .black
        view.isUserInteractionEnabled = false
        controller.boundSurface = view
        if !controller.blocksSurfaceAttachment, controller.mediaPlayer.drawable == nil {
            controller.mediaPlayer.drawable = view
            controller.drawableAttached()   // drawable 就绪后才真正 play，避免「有声无画」
        }
        view.applyFill()
    }

    static func dismantleUIView(_ box: UIView, coordinator: ()) {
        for case let v as VLCPlayerUIView in box.subviews {
            if let c = v.controller, c.mediaPlayer.drawable as? UIView === v { c.mediaPlayer.drawable = nil }
            if v.controller?.boundSurface === v { v.controller?.boundSurface = nil }
            v.removeFromSuperview()
        }
    }
}


/// 简洁 / 极简模块菜单发给直播页的一次性动作。token 变化才会再次触发。
struct DYLiveModuleRequest: Equatable {
    enum Action: Equatable {
        case followedLive
        case discover
    }
    var token: Int
    var action: Action
}

/// 布局 A 时，把下窗格从直播视图坐标换到 `douduo.feed`，供父级摆模块圆钮。
struct DYLiveModuleAnchor: Equatable {
    var active = false
    var pane = CGRect.zero
    var compact = false
    var safeBottom: CGFloat = 0
    var safeTrailing: CGFloat = 0
}

struct DYLiveModuleAnchorKey: PreferenceKey {
    static var defaultValue = DYLiveModuleAnchor()
    static func reduce(value: inout DYLiveModuleAnchor, nextValue: () -> DYLiveModuleAnchor) {
        let next = nextValue()
        if next.active || !value.active { value = next }
    }
}


struct DYLivePiPStatusBadge: View {
    let status: DYLivePiPIndicator?

    var body: some View {
        Group {
            if let status {
                HStack(spacing: 6) {
                    Circle()
                        .fill(status == .ready ? Color.green : status == .preparing ? Color.yellow : Color.red)
                        .frame(width: 8, height: 8)
                    Text(status.rawValue)
                        .font(.system(size: 12, weight: .semibold))
                        .tracking(0.5)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .frame(height: 24)
                .fixedSize()
                .background(Color(white: 0.10).opacity(0.88), in: Capsule())
                .overlay { Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 1) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Picture in Picture \(status.rawValue.lowercased())")
                .accessibilityAddTraits(.isStaticText)
            }
        }
        .allowsHitTesting(false)
        .accessibilityIdentifier("live.room.pipStatus")
    }
}

private struct DYLivePiPHeaderBoundsKey: PreferenceKey {
    static var defaultValue: CGRect { .null }
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isNull { value = next }
    }
}

struct DYLiveFeed: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var hSize
    let bridge: DouyinBridge
    @ObservedObject var model: DYLiveModel
    let onWeb: (URL) -> Void
    var active = true
    var landscapeSelected = true
    /// 顶栏在 `douduo.feed` 坐标里的框。位置仍由顶栏自己决定，这里只用来把按钮放到它下面。
    @State private var pipHeaderBounds: CGRect = .null
    var topChrome: CGRect = .zero
    var screenInsets: EdgeInsets = .init()
    var moduleRequest: DYLiveModuleRequest? = nil
    /// 默认模式保留左上角「发现更多 / 正在直播」。简洁和极简只从模块菜单进入。
    var classicPreviewChrome: Bool = true
    var onChannelDrag: ((CGFloat, CGFloat) -> Void)? = nil
    var onChannelDragEnd: ((CGFloat, CGFloat, CGFloat, Bool) -> Void)? = nil
    @StateObject private var chat = DYLiveChat()
    @State private var draft = ""
    @State private var sending = false
    /// 表情面板（跟官网直播间输入框的「小表情」一样：点一下把 [名称] 插进输入框）
    @State private var emojiOpen = false
    @State private var sendError: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var qualityDialog: QualityDialog?
    @State private var showCategories = false
    @State private var showFollowLive = false
    /// 直播间里点了主播：打开原生主播主页
    @State private var liveAuthor: DYAweme.Author?
    /// 「发现更多」只放分类。关注开播走旁边的「关注直播」。
    @State private var showDiscover = false
    /// 关注主播头像条：默认收起，只显示「N 位正在直播」胶囊；点胶囊展开，选了主播或离开直播页就收起。
    @State private var followStripExpanded = false
    @State private var appliedModuleToken = 0
    @State private var selectedCategory = "featured"
    @State private var categoryHint: String?
    @State private var followPick = DYFollowSelection()
    @State private var scrollID: String?
    @State private var userScrolling = false
    @State private var gestureStartID: String?
    @State private var scrollEndTask: Task<Void, Never>?
    @FocusState private var inputFocused: Bool
    /// 键盘盖住当前视口底部的高度。分页本身忽略键盘安全区，只用这个值把评论栏抬上去。
    @State private var keyboardOverlap: CGFloat = 0
    @State private var viewportMinY: CGFloat = 0
    @State private var viewportMaxY: CGFloat = 0
    @State private var keyboardScreenFrame: CGRect?
    @State private var landscapeKeyboardOverlap: CGFloat = 0
    @State private var viewportReader = DYLiveViewportReader.Reference()
    @State private var landscapeInsets: EdgeInsets?
    @State private var landscapeBars: [DYLandscapeRegistration.Owner: Bool] = [:]
    private var landscapeControlsVisible: Bool? {
        guard let owner = landscapeSession?.fullscreenOwner, owner == landscapeOwner else { return nil }
        return landscapeBars[owner]
    }
    @Environment(\.layoutDirection) private var layoutDirection
    @AppStorage("douyin_danmaku_v1") private var danmakuOn = true
    @AppStorage(DYVideoAmbient.key) private var ambientLevel = DYVideoAmbient.defaultLevel
    @Environment(\.dyHingeClosed) private var hingeClosedRoot
    /// 系统只通过 onHingeChange 给出开合。没收到回调前保持不支持，继续整屏。
    @State private var hingeStatus: DYLiveHingeStatus = .unsupported
    @State private var layoutMemory = DYLiveAdaptiveMemory.empty
    /// 半折叠时仍可手动回到原来的整屏。只在同一种分屏仍然成立时保留。
    @State private var forceImmersive = false
    /// 内屏完全展开时，用户在「更多」里手动分屏（不需要半折叠）。
    @State private var manualSplit = false
    @State private var immersiveAnchor: DYLiveAdaptiveLayout = .existing
    private struct QualityDialog {
        let roomID: String
        let options: [String]
    }

    private var foreground: Color { theme.media.onMedia.color(for: scheme) }
    private var currentRoom: DYLiveRoom? { model.rooms.first { $0.id == model.currentID } }
    private var chatRoom: String? {
        guard model.entered, danmakuOn, let rid = currentRoom?.webRid, !rid.isEmpty else { return nil }
        return rid
    }
    /// 评论网页要加载的房间。进房立刻加载；预览阶段视频出画后再预热当前这一间，进房时评论区已经连上。
    private var chatTarget: String? {
        guard active, danmakuOn, !model.browsing, let rid = currentRoom?.webRid, !rid.isEmpty else { return nil }
        if model.entered { return rid }
        return model.ready ? rid : nil
    }
    /// 键盘弹出期间锁住换台。收起后再接受竖滑。
    private var keyboardLocksPaging: Bool { landscapeFullscreen || inputFocused || keyboardOverlap > 1 }
    private var composerKeyboardOverlap: CGFloat { landscapeFullscreen ? landscapeKeyboardOverlap : keyboardOverlap }

    @Environment(\.dyLandscapeSession) private var landscapeSession
    @State private var landscapeOwner: DYLandscapeRegistration.Owner?
    @State private var landscapeHostVisible = false

    private var landscapeFullscreen: Bool {
        guard let landscapeOwner, let roomID = model.currentID else { return false }
        return landscapeSession?.displaysFullscreen(.init(token: landscapeOwner.token, id: roomID, kind: .live)) == true
    }

    private var liveLandscapeDialog: DYLiveLandscapeDialog? {
        return model.manualPiPNotice != nil && landscapeFullscreen ? .pictureInPicture : nil
    }

    private var landscapeContext: DYLiveLandscapeContext {
        model.landscapeContext(selected: landscapeSelected, active: active && landscapeHostVisible,
                               covered: landscapeSession?.hasExternalCover == true,
                               liveDialog: liveLandscapeDialog)
    }

    private func syncLandscapeContext() {
        guard let session = landscapeSession else { return }
        let controller = DYOrientationController.shared
        guard landscapeHostVisible, landscapeSelected else {
            if let landscapeOwner {
                self.landscapeOwner = nil
                controller.clear(landscapeOwner, in: session)
            }
            return
        }
        let snapshot = DYLandscapeRegistration.Snapshot.live(landscapeContext)
        if let landscapeOwner {
            self.landscapeOwner = snapshot.owner(token: landscapeOwner.token)
            controller.update(snapshot, replacing: landscapeOwner, in: session)
        } else {
            let token = UUID()
            landscapeOwner = snapshot.owner(token: token)
            controller.register(snapshot, token: token, in: session)
        }
    }

    private func exitLandscape(_ owner: DYLandscapeRegistration.Owner) {
        guard let session = landscapeSession else { return }
        DYOrientationController.shared.pressBack(owner, in: session)
    }

    var body: some View {
        let detailInput = active ? model.pendingFeaturedPiPInput : nil
        GeometryReader { geo in
            let viewport = geo.frame(in: .global)
            let layout = resolvedLayout(in: geo)
            let shown = layout.shown
            let placement = layoutTogglePlacement(stable: layout.stable.decision, in: geo)
            // 整屏仍按竖屏铺满。只有桌面模式把横屏画面放到状态栏下面，并贴住上窗格底边。
            let fillWidth = model.fillScreen && !landscapeFullscreen
            let videoFrame = shown.layout == .layoutA
                ? DYLiveLayoutAVideo.frame(
                    in: shown.video,
                    aspect: DYLiveLayoutAVideo.aspect(of: model.playbackVideoSize),
                    safeTop: inset(geo.safeAreaInsets.top, screenInsets.top))
                : shown.video
            let videoCenterX = videoFrame.midX + DYDuoMetrics.closedPortraitVideoOffset(
                viewport: videoFrame.size,
                videoAspect: model.playbackVideoSize.height > 1
                    ? model.playbackVideoSize.width / model.playbackVideoSize.height : 0,
                fills: fillWidth, isDuo: DYDuoMetrics.isDuoHardware, isClosed: hingeClosedRoot)
            let controlsInsets = landscapeInsets ?? screenInsets
            let pipBadgePane = shown.layout == .existing ? videoFrame : shown.interaction
            let pipBadgeTop = landscapeFullscreen ? nil : DYLivePiPBadgePlacement.topInset(
                video: pipBadgePane,
                header: pipHeaderBounds.offsetBy(dx: -viewport.minX, dy: -viewport.minY),
                preferredTop: shown.layout == .existing ? 110 : 12)
            ZStack {
                if model.usesAVPlayerSurface { Color.black }
                if model.mountsPiPLayer {
                    DYLivePiPVideoSurface(session: model.pipSession)
                        .frame(width: videoFrame.width, height: videoFrame.height)
                        .position(x: videoCenterX, y: videoFrame.midY)
                        .allowsHitTesting(false)
                }
                // 试播层留在窗口内，VLC 的透明留边仍显示上游环境光。
                if !model.usesAVPlayerSurface {
                    (!landscapeFullscreen && shown.layout == .existing && model.rooms.isEmpty ? Color.ddBackground : Color.black)
                    if !landscapeFullscreen, shown.layout == .existing, ambientLevel > 0 {
                        DYLiveAmbientBackdrop(controller: model.vlc, active: active && model.currentID != nil,
                                              dim: DYVideoAmbient.dim, fillWidth: fillWidth)
                            .frame(width: videoFrame.width, height: videoFrame.height)
                            .position(x: videoFrame.midX, y: videoFrame.midY)
                            .allowsHitTesting(false)
                            .accessibilityIdentifier("live.ambient")
                    }
                }
                DYLiveVideoHost(controller: model.vlc, view: model.videoView, fillWidth: fillWidth,
                                letterbox: !landscapeFullscreen && shown.layout == .existing && ambientLevel > 0 ? .clear : .black)
                    .frame(width: videoFrame.width, height: videoFrame.height)
                    .position(x: videoCenterX, y: videoFrame.midY)
                    .allowsHitTesting(false)
                    .opacity(model.usesAVPlayerSurface || currentRoom?.isAudioOnly == true ? 0 : 1)
                if !landscapeFullscreen {
                    Group {
                        if active && model.entered {
                            DYLivePiPStatusBadge(status: model.manualPiPIndicator)
                        }
                    }
                    .padding(.top, pipBadgeTop ?? 0).padding(.leading, 8)
                    .opacity(pipBadgeTop == nil ? 0 : 1)
                    .accessibilityHidden(pipBadgeTop == nil)
                    .frame(width: pipBadgePane.width, height: pipBadgePane.height, alignment: .topLeading)
                    .position(x: pipBadgePane.midX, y: pipBadgePane.midY)
                    .allowsHitTesting(false)
                    .zIndex(1)
                }
                if model.rooms.isEmpty { emptyState }
                else {
                    pages(video: shown.video, interaction: shown.interaction,
                          ambientAxis: DYLiveAmbientTreatment.axis(for: shown.layout),
                          showsCleanRestore: shown.layout != .existing,
                          paneWidth: geo.size.width, landscapeInsets: controlsInsets,
                          splitRole: menuSplitRole(placement.role),
                          splitAction: {
                              if canManualSplit { withAnimation(.easeInOut(duration: 0.2)) { manualSplit.toggle() } }
                              else { performSplitToggle(role: placement.role, eligible: layout.stable.decision.layout) }
                          })
                }
                previewOverlays(in: geo, pane: shown.interaction)
                if active, model.entered, scenePhase == .active, model.ready, !model.usesAVPlayerSurface,
                   !DDPlayback.shared.coverHold, let notice = model.qualityNotice {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.8), in: .capsule)
                        .frame(maxWidth: max(0, videoFrame.width - 24))
                        .position(x: videoFrame.midX, y: videoFrame.midY)
                        .allowsHitTesting(false)
                }
                if placement.role != .hidden, !landscapeFullscreen {
                    layoutToggle(placement, eligible: layout.stable.decision.layout)
                }
                if shown.layout != .existing, let request = qualityDialog {
                    qualityPanel(request, pane: shown.interaction)
                }
                #if DEBUG
                VStack {
                    Text(model.currentID ?? "-").accessibilityIdentifier("live.currentID")
                    Text(String(format: "%.1f", model.vlc.current)).accessibilityIdentifier("live.time")
                    Text(model.ready ? "1" : "0").accessibilityIdentifier("live.status")
                    Text("\(model.zone?.id ?? "featured")|\(model.rooms.count)|\(model.loading ? "loading" : "loaded")")
                        .accessibilityIdentifier("live.source")
                }.font(.caption2).opacity(0.01).allowsHitTesting(false)
                #endif
            }
            #if DEBUG
            .onChange(of: model.manualPiPIndicator, initial: true) { _, status in
                guard active, model.entered else { return }
                if landscapeFullscreen {
                    DYLiveTrace.mark("ready-indicator", gen: model.streamGeneration,
                                     "status=\(status?.rawValue ?? "hidden") layout=landscape-fullscreen placement=overlay")
                } else {
                    DYLiveTrace.mark("ready-indicator", gen: model.streamGeneration,
                                     "status=\(status?.rawValue ?? "hidden") layout=\(shown.layout) fits=\(pipBadgeTop != nil)")
                }
            }
            #endif
            .preference(key: DYLiveModuleAnchorKey.self, value: liveModuleAnchor(in: geo, shown: shown))
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            // 整屏才用系统弹窗；分屏时同一份选项放进功能区（qualityPanel），不盖住画面。
            // 弹窗开着时切到分屏，系统收起弹窗回写的 nil 不清掉请求，选项改由面板接着显示。
            .confirmationDialog("换清晰度", item: Binding(
                get: { shown.layout == .existing ? qualityDialog : nil },
                set: { if $0 != nil || shown.layout == .existing { qualityDialog = $0 } }),
                titleVisibility: .visible) { request in
                ForEach(request.options, id: \.self) { quality in
                    Button(DYLiveModel.qualityName(quality)) { applyQuality(quality, in: request.roomID) }
                }
                Button(model.automaticQualityTitle) { applyQuality(nil, in: request.roomID) }
                Button("取消", role: .cancel) {}
            }
            .onChange(of: model.canChangeFailedQuality) { _, can in
                if !can { qualityDialog = nil }
            }
            .background {
                if landscapeFullscreen {
                    DYLiveViewportReader(reference: viewportReader, onLayout: syncWindowViewport)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onAppear { syncViewport(minY: viewport.minY, maxY: viewport.maxY) }
            .onChange(of: viewport) { _, frame in syncViewport(minY: frame.minY, maxY: frame.maxY) }
            .onChange(of: layout.stable) { _, memory in layoutMemory = memory }
            .onChange(of: layout.stable.decision.layout) { _, kind in
                if !DYLiveLayoutToggle.manualApplies(active: forceImmersive, anchored: immersiveAnchor, eligible: kind) {
                    forceImmersive = false
                }
            }
        }
        // 根视图控制时间和信号。普通进房时隐藏，外屏横屏全屏时跟随控件。
        .onPreferenceChange(DYLandscapeSystemBarsKey.self) { landscapeBars = $0 }
        .onChange(of: active && model.entered && (!landscapeFullscreen || landscapeControlsVisible != true), initial: true) {
            _, hide in DDStatusBarPolicy.shared.liveRoom = hide
        }
        .onDisappear { DDStatusBarPolicy.shared.liveRoom = false }
        #if DEBUG
        .onReceive(DYLandscapeTrace.rotationEvents) { note in
            guard active, DYLandscapeTrace.isEnabled, let session = landscapeSession,
                  let phase = DYLandscapeTrace.phase(of: note, in: session) else { return }
            let vlc = model.vlc
            let drawableAttached = vlc.mediaPlayer?.drawable != nil
            let load = vlc.loadID
            ddWrite("DDLAND live scene=\(session.number) gen=\(session.requestGeneration) phase=\(phase) drawable=\(drawableAttached) load=\(load)")
        }
        #endif
        .onPreferenceChange(DYLivePiPHeaderBoundsKey.self) { frame in
            if pipHeaderBounds != frame { pipHeaderBounds = frame }
        }
        .onLiveHingeChange { status in
            hingeStatus = status
            if status == .closed || status == .partiallyOpen { manualSplit = false }
        }
        // 分页与 drawable 共用整屏视口。键盘安全区不能把这一屏缩短，否则上一间封面会从顶上露出来。
        .ignoresSafeArea(.container, edges: landscapeFullscreen ? .all : .bottom)
        .ignoresSafeArea(.keyboard)
        .background(DYLiveChatHost(chat: chat).frame(width: 1, height: 1).allowsHitTesting(false))
        .onAppear {
            landscapeHostVisible = true
            if active {
                model.activate()
                if model.isFollowedCatalog, currentRoom?.liveStreams.isEmpty == true { model.playbackError = nil }
            }
            syncLandscapeContext()
        }
        .onChange(of: landscapeContext) { syncLandscapeContext() }
        .onChange(of: landscapeFullscreen) { _, fullscreen in
            if fullscreen {
                scrollEndTask?.cancel()
                scrollEndTask = nil
                userScrolling = false
                gestureStartID = nil
                pinCurrentPage()
                landscapeKeyboardOverlap = keyboardOverlap
            } else {
                keyboardScreenFrame = nil
                landscapeKeyboardOverlap = 0
                landscapeInsets = nil
            }
        }
        .onChange(of: active) { _, value in
            if value {
                followStripExpanded = false
                model.activate()
                presentCurrentRoom()
            } else {
                dismissPreviewOverlays()
                model.deactivate()
            }
            syncLandscapeContext()
        }
        .task {
            // 列表旧了就刷新——但人还在直播间里（比如去官网送礼物回来）时不能刷，不然会被甩回第一间
            if model.rooms.isEmpty || (Date().timeIntervalSince(model.fetchedAt) > 60 && !model.entered) {
                await model.load(bridge, reset: true)
            }
            scrollID = model.currentID
            presentCurrentRoom()
            model.warmNeighbors()
            // 并发拉取关注主播，不占用首播带宽也不阻塞起播
            Task { await model.loadFollowLive(bridge) }
            // 弹幕里的 [表情] 要换成官方表情图（跟评论区同一套，已加载过不会重复拉）
            Task { await DYEmojiStore.shared.load(bridge: bridge) }
        }
        .onChange(of: model.currentID) { _, id in
            qualityDialog = nil
            if let id, scrollID != id { scrollID = id }
            draft = ""; sendError = nil; inputFocused = false
            presentCurrentRoom()
            model.warmNeighbors()
            if !model.isFollowedVisit, !model.isFollowedCatalog, let id, let i = model.rooms.firstIndex(where: { $0.id == id }), i >= model.rooms.count - 3 {
                Task { await model.load(bridge) }
            }
        }
        .onChange(of: active ? model.featuredPrefetchInput : nil, initial: true) { _, input in
            model.updateFeaturedPrefetch(input, using: bridge)
        }
        .task(id: detailInput) {
            if let detailInput { await model.resolveFeaturedPiP(detailInput, using: bridge) }
        }
        .task(id: chatTarget) {
            guard let id = chatTarget else {
                // 离开直播页或关闭弹幕才断开；退出房间回到预览时保留，下次进同一间不用重连。
                if !active || !danmakuOn { chat.close() }
                return
            }
            if chat.loadedRoom == id { return }
            // 预览预热：停留 1.5 秒才加载，快速上下翻台不会每间都开一次评论网页。
            if !model.entered {
                do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
                guard !Task.isCancelled, id == chatTarget else { return }
            }
            chat.open(id)
        }
        .onChange(of: model.entered) { _, entered in
            if entered { dismissPreviewOverlays() }
            else {
                inputFocused = false; draft = ""; sendError = nil
                if model.isFollowedCatalog, currentRoom?.liveStreams.isEmpty == true { presentCurrentRoom() }
            }
        }
        .onChange(of: model.catalogResolveNonce) { _, _ in presentCurrentRoom() }
        .onChange(of: model.isFollowedVisit) { _, followed in
            if !followed, model.rooms.isEmpty { Task { await model.load(bridge, reset: true) } }
        }
        .onChange(of: showFollowLive) { _, shown in
            if shown { cancelFollowPick() }
        }
        .onChange(of: moduleRequest) { _, request in
            guard let request, request.token != appliedModuleToken else { return }
            appliedModuleToken = request.token
            DYLiveModel.log("DDLIVEMODULE apply \(request.action) token=\(request.token)")
            switch request.action {
            case .followedLive:
                withAnimation(.easeInOut(duration: 0.2)) {
                    if followStripExpanded {
                        followStripExpanded = false
                    } else {
                        showDiscover = false
                        followStripExpanded = true
                    }
                }
            case .discover:
                withAnimation(.easeInOut(duration: 0.2)) {
                    followStripExpanded = false
                    showDiscover = true
                }
            }
        }
        .onChange(of: classicPreviewChrome) { _, _ in
            dismissPreviewOverlays()
        }
        .onChange(of: bridge.followSession) { _, _ in
            cancelFollowPick()
            model.invalidateFollowLive()
            Task { await model.loadFollowLive(bridge) }
        }
        .onDisappear {
            landscapeHostVisible = false
            syncLandscapeContext()
            dismissPreviewOverlays()
            scrollEndTask?.cancel()
            cancelFollowPick()
            model.deactivate()
            chat.close()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { applyKeyboard($0) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            if landscapeFullscreen {
                keyboardScreenFrame = nil
                landscapeKeyboardOverlap = 0
            }
            keyboardOverlap = 0
            userScrolling = false
            gestureStartID = nil
            pinCurrentPage()
        }
        .dyLandscapeSheet(isPresented: $showCategories) {
            DYLiveCategories(selection: model.zone) { z in
                showCategories = false
                cancelFollowPick()
                if let z {
                    model.select(z, bridge)
                    selectedCategory = "game"
                    categoryHint = "已切到「\(z.name)」专区"
                } else {
                    model.backToFeatured(bridge)
                    selectedCategory = "featured"; categoryHint = nil
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .dyLandscapeSheet(item: $liveAuthor, onDismiss: { DDPlayback.shared.releaseCover() }) { author in
            NavigationStack {
                DYAuthorScreen(bridge: bridge, author: author, onWeb: { url in
                    liveAuthor = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { onWeb(url) }
                })
            }
            // 主页里可能点开作品播放：先把直播停住，关掉主页再接上
            .onAppear { DDPlayback.shared.pauseAll(reason: .cover) }
        }
        .dyLandscapeSheet(isPresented: $showFollowLive) {
            DYFollowLiveSheet(bridge: bridge) { room in
                showFollowLive = false
                model.open(room)
            } onLogin: {
                showFollowLive = false
                onWeb(DouyinWeb.home)
            }
            .presentationDragIndicator(.visible)
        }
    }

    /// 按钮顶边取导航下沿加 8pt，若顶部安全区更靠下则改到安全区下沿。左右各自让开安全区。
    private func resolvedLayout(in geo: GeometryProxy) -> (shown: DYLiveAdaptiveDecision, stable: DYLiveAdaptiveMemory) {
        let bounds = CGRect(origin: .zero, size: geo.size)
        let allowsFold = DYDuoMetrics.canUseFoldLayout
        let divisions = allowsFold ? liveDivisions(in: geo) : []
        let status: DYLiveHingeStatus = allowsFold ? hingeStatus : .unsupported
        let proposed = DYLiveAdaptiveLayoutEngine.decide(
            bounds: bounds,
            status: status,
            divisions: divisions,
            videoSize: DYLiveAdaptiveLayoutEngine.presentationSize(ready: model.ready, videoSize: model.playbackVideoSize))
        let stable = DYLiveAdaptiveLayoutEngine.stabilize(
            previous: layoutMemory,
            proposed: proposed,
            status: status,
            bounds: bounds,
            divisions: divisions)
        let manual = DYLiveLayoutToggle.manualApplies(
            active: forceImmersive,
            anchored: immersiveAnchor,
            eligible: stable.decision.layout)
        var shown = manual
            ? DYLiveAdaptiveDecision(layout: .existing, video: bounds, interaction: bounds)
            : stable.decision
        if landscapeFullscreen {
            shown = DYLiveAdaptiveDecision(layout: .existing, video: bounds, interaction: bounds)
        } else if canManualSplit, manualSplit {
            shown = DYLiveAdaptiveLayoutEngine.manualSplit(
                bounds: bounds,
                videoSize: DYLiveAdaptiveLayoutEngine.presentationSize(ready: model.ready, videoSize: model.playbackVideoSize))
        }
        return (shown, stable)
    }

    /// `shown.interaction` 在直播 GeometryReader 里。换成 `douduo.feed` 后父级才能和自己的坐标相减。
    private func liveModuleAnchor(in geo: GeometryProxy, shown: DYLiveAdaptiveDecision) -> DYLiveModuleAnchor {
        let origin = geo.frame(in: .named("douduo.feed")).origin
        return DYLiveModuleAnchor(
            active: shown.layout == .layoutA,
            pane: shown.interaction.offsetBy(dx: origin.x, dy: origin.y),
            compact: hSize == .compact,
            safeBottom: inset(geo.safeAreaInsets.bottom, screenInsets.bottom),
            safeTrailing: inset(geo.safeAreaInsets.trailing, screenInsets.trailing))
    }

    private func layoutTogglePlacement(stable: DYLiveAdaptiveDecision, in geo: GeometryProxy) -> DYLiveLayoutTogglePlacement {
        DYLiveLayoutToggle.place(
            eligible: stable.layout,
            manual: DYLiveLayoutToggle.manualApplies(active: forceImmersive, anchored: immersiveAnchor, eligible: stable.layout),
            bounds: CGRect(origin: .zero, size: geo.size),
            interaction: stable.interaction,
            compact: hSize == .compact,
            safeBottom: geo.safeAreaInsets.bottom,
            safeTrailing: geo.safeAreaInsets.trailing,
            keyboardOverlap: keyboardOverlap,
            entered: model.entered)
    }

    private func liveDivisions(in geo: GeometryProxy) -> [DYLiveDivision] {
        guard #available(iOS 27.1, *) else { return [] }
        return geo.reservedRegions(kind: .division).map {
            DYLiveDivision(frame: $0.frame, isActive: $0.isActive)
        }
    }

    /// 「更多」里的分屏/整屏：内屏完全展开时随时可点；半折叠沿用原来的资格判断；其余（外屏/普通手机）灰掉。
    /// restoreSplit = 当前是整屏，点了去分屏；enterImmersive = 当前是分屏，点了去整屏。
    /// 内屏完全展开。系统若没回调铰链状态（unsupported），宽屏（regular）也按展开处理，免得按钮永远灰掉。
    private var canManualSplit: Bool {
        hingeStatus == .fullyOpen || (hingeStatus == .unsupported && hSize == .regular)
    }

    private func menuSplitRole(_ placed: DYLiveLayoutToggleRole) -> DYLiveLayoutToggleRole {
        if canManualSplit { return manualSplit ? .enterImmersive : .restoreSplit }
        return placed
    }

    private func performSplitToggle(role: DYLiveLayoutToggleRole, eligible: DYLiveAdaptiveLayout) {
        if role == .restoreSplit {
            forceImmersive = false
        } else if role == .enterImmersive, eligible != .existing {
            immersiveAnchor = eligible
            forceImmersive = true
        }
    }

    private func layoutToggle(_ placement: DYLiveLayoutTogglePlacement, eligible: DYLiveAdaptiveLayout) -> some View {
        let restoring = placement.role == .restoreSplit
        return Button {
            performSplitToggle(role: placement.role, eligible: eligible)
        } label: {
            Text(restoring ? "分屏" : "整屏")
                .font(.subheadline.weight(.semibold))
                .frame(width: placement.frame.width, height: placement.frame.height)
                .ddMediaGlassCapsule()
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(restoring ? "live.layout.adaptive" : "live.layout.immersive")
        .position(x: placement.frame.midX, y: placement.frame.midY)
    }

    @ViewBuilder
    private func previewOverlays(in geo: GeometryProxy, pane: CGRect) -> some View {
        if !model.entered, classicPreviewChrome || showDiscover || followStripExpanded {
            let chrome = previewChrome(in: geo, pane: pane)
            VStack(alignment: .leading, spacing: 0) {
                if classicPreviewChrome {
                    discoverBar
                        .padding(.trailing, chrome.trailing)
                } else if followStripExpanded {
                    // 关闭键只占发现按钮那一行的高度，头像条才和经典模式展开后对齐。
                    railFollowDismiss
                        .padding(.trailing, chrome.trailing)
                }
                if followStripExpanded, (!classicPreviewChrome || !model.followLive.isEmpty) {
                    Group {
                        if model.followLive.isEmpty {
                            railFollowNote
                        } else {
                            followStrip(scrollTail: chrome.stripTail)
                        }
                    }
                    .padding(.top, 10)
                    .padding(.trailing, chrome.stripTrailing)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if showDiscover {
                    discoverPanel
                        .padding(.trailing, chrome.trailing)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.leading, chrome.leading)
            .padding(.top, chrome.top)
            .frame(width: pane.width, height: pane.height, alignment: .topLeading)
            .position(x: pane.midX, y: pane.midY)
            .animation(.easeInOut(duration: 0.2), value: showDiscover)
            .animation(.easeInOut(duration: 0.2), value: followStripExpanded)
        }
    }

    /// 按钮顶边取导航下沿加 8pt，若顶部安全区更靠下则改到安全区下沿。
    /// 遮挡区和折痕改成窗格内的内边距：整段平移会把左侧按钮和第一颗头像推出外屏。
    private func previewChrome(in geo: GeometryProxy, pane: CGRect) -> (top: CGFloat, leading: CGFloat, trailing: CGFloat, stripTrailing: CGFloat, stripTail: CGFloat) {
        let paneAtTop = pane.minY < 24
        let feedTop = geo.frame(in: .named("douduo.feed")).minY
        let top = paneAtTop
            ? DYLivePreviewChrome.buttonOriginY(
                feedMinY: feedTop,
                navMaxY: topChrome.maxY,
                safeTop: inset(geo.safeAreaInsets.top, screenInsets.top))
            : 12
        let leading = DYLivePreviewChrome.horizontalInset(inset(geo.safeAreaInsets.leading, screenInsets.leading))
        let trailing = DYLivePreviewChrome.horizontalInset(inset(geo.safeAreaInsets.trailing, screenInsets.trailing))
        let divisions = previewDivisions(in: geo)
        var regions = divisions
        if #available(iOS 27.1, *) {
            for region in geo.reservedRegions(kind: .occlusion) where region.isActive {
                regions.append(region.frame)
            }
        }
        let fitted = DYLivePreviewChrome.containedInsets(
            pane: pane, top: top, leading: leading, trailing: trailing, regions: regions)
        let strip = DYLivePreviewChrome.avatarStripInsets(
            conservativeTrailing: fitted.trailing, pane: pane, top: fitted.top,
            leading: fitted.leading, divisions: divisions)
        return (fitted.top, fitted.leading, fitted.trailing, strip.trailing, strip.scrollTail)
    }

    private func previewDivisions(in geo: GeometryProxy) -> [CGRect] {
        guard #available(iOS 27.1, *) else { return [] }
        var frames: [CGRect] = []
        for region in geo.reservedRegions(kind: .division) where region.isActive {
            frames.append(region.frame)
        }
        return frames
    }

    private func inset(_ local: CGFloat, _ passed: CGFloat) -> CGFloat {
        local > 0.5 ? local : passed
    }

    /// 顶部第一行：发现更多、关注直播选择器。位置由导航下沿和安全区决定。
    /// 关注在播 = 叠起来的红圈头像，不写字。
    private var discoverBar: some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showDiscover.toggle() }
            } label: {
                Image(systemName: showDiscover ? "xmark" : "square.grid.2x2")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .ddMediaGlassCircle()
                    .frame(width: DYLivePreviewChrome.minTapHeight, height: DYLivePreviewChrome.minTapHeight)
                    .contentShape(Rectangle())
            }
            .foregroundStyle(.primary).buttonStyle(.plain)
            .accessibilityLabel(showDiscover ? "收起" : "发现更多")
            .accessibilityIdentifier("live.discover")
            if !model.followLive.isEmpty { followLiveButton }
            Spacer(minLength: 0)
        }
    }

    private var discoverPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !classicPreviewChrome {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showDiscover = false }
                } label: {
                    Text("关闭")
                        .font(.subheadline.weight(.medium))
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(foreground)
                .accessibilityIdentifier("live.discover.close")
            }
            categoryStrip
            if let categoryHint {
                Text(categoryHint).font(.caption)
                    .foregroundStyle(theme.media.onMediaSecondary.color(for: scheme))
            }
        }
        .padding(.top, classicPreviewChrome ? 14 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 一级分类条：只显示有真实列表接口的入口，横向滚动容纳窄屏。
    private var categoryStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("全部分类").font(.subheadline.weight(.semibold))
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(ddLiveCategories) { c in
                        Button { pickCategory(c) } label: {
                            Text(c.name)
                                .font(.subheadline.weight(selectedCategory == c.id ? .semibold : .regular))
                                .foregroundStyle(foreground)
                                .padding(.horizontal, 14).frame(height: 34)
                                .background(Capsule().fill(selectedCategory == c.id
                                    ? foreground.opacity(0.22)
                                    : theme.media.chromeFill.color(for: scheme)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("live.category.\(c.id)")
                        .accessibilityValue(selectedCategory == c.id ? "已选择" : "未选择")
                    }
                }
            }
            .scrollIndicators(.hidden)
            .accessibilityIdentifier("live.categoryStrip")
        }
        .foregroundStyle(foreground)
    }

    private func pickCategory(_ c: DYLiveCategory) {
        cancelFollowPick()
        switch c.kind {
        case .featured:
            selectedCategory = c.id; categoryHint = nil
            model.backToFeatured(bridge)
        case .gameZones:
            selectedCategory = c.id
            model.select(DYLiveZone(id: "103", type: "4", name: "游戏"), bridge)
            categoryHint = "「游戏」下可选具体专区"
            showCategories = true
        case .partition(let zone):
            selectedCategory = c.id; categoryHint = nil
            model.select(zone, bridge)
        }
        if !classicPreviewChrome {
            withAnimation(.easeInOut(duration: 0.2)) { showDiscover = false }
        }
    }

    private func dismissPreviewOverlays() {
        showDiscover = false
        showFollowLive = false
        followStripExpanded = false
    }

    /// 有播放地址就直接播。关注分类里还没有地址的当前房间，只解析这一间。
    private func presentCurrentRoom() {
        if model.isFollowedCatalog, let room = currentRoom, room.liveStreams.isEmpty {
            model.playbackError = nil
            model.stop()
            resolveListedFollow(room, enter: false)
        } else {
            model.play(currentRoom)
        }
    }

    /// 列表里的关注直播只有展示信息。点某一间，或滑到分类里的一间时，才补这一间的播放地址。
    private func resolveListedFollow(_ room: DYLiveRoom, enter: Bool) {
        var pick = followPick
        let ticket = pick.begin(roomID: room.id, webRid: room.webRid, hasStream: !room.liveStreams.isEmpty)
        followPick = pick
        guard room.liveStreams.isEmpty else {
            if enter { model.open(room) } else { model.adoptFollowPlayback(room) }
            return
        }
        guard !room.webRid.isEmpty else {
            if !enter { model.playbackError = DYFollowSelectionFailure.unavailable.message }
            return
        }
        Task {
            let result = await bridge.resolveFollowRoom(webRid: room.webRid)
            guard followPick.isCurrent(roomID: room.id, token: ticket), !result.stale else { return }
            if result.kind == .notLoggedIn {
                model.followLive = []
                if !enter { model.playbackError = "抖音未登录" }
                return
            }
            if result.kind == .rooms, let resolved = result.items.first, !resolved.liveStreams.isEmpty {
                let ready = DYLiveRoom(playback: resolved, fallback: room)
                if enter { model.open(ready) } else { model.adoptFollowPlayback(ready) }
                return
            }
            if !enter {
                let failure = DYFollowSelectionFailure.from(kind: result.kind, hasPlayableRoom: false) ?? .unavailable
                model.playbackError = failure.message
            }
        }
    }

    private func cancelFollowPick() {
        var pick = followPick
        pick.cancel()
        followPick = pick
    }


    /// 替换原「我的关注」入口：有关注主播在播才出现。不再写「N 位正在直播」，只叠 3 个红圈头像 + 「+N」角标，
    /// 点开是一排头像，点头像直接进直播间。
    private var followLiveButton: some View {
        let count = model.followLive.count
        let shown = Array(model.followLive.prefix(3))
        return Button { followStripExpanded.toggle() } label: {
            HStack(spacing: 4) {
                HStack(spacing: -10) {
                    ForEach(shown) { r in
                        CachedAsyncImage(url: r.avatar.flatMap(URL.init(string:))) { $0.resizable().scaledToFill() }
                            placeholder: { theme.media.chromeFill.color(for: scheme) }
                            .frame(width: 26, height: 26).clipShape(Circle())
                            .overlay(Circle().stroke(theme.status.danger.color(for: scheme), lineWidth: 1.5))
                    }
                }
                if count > shown.count {
                    Text("+\(count - shown.count)").font(.caption2.weight(.semibold)).monospacedDigit()
                }
                Image(systemName: followStripExpanded ? "chevron.up" : "chevron.down").font(.caption2.weight(.semibold))
            }
            .padding(.leading, 5).padding(.trailing, 8)
            .frame(height: 36)
            .ddMediaGlassCapsule()
            .frame(minHeight: DYLivePreviewChrome.minTapHeight)
            .contentShape(Rectangle())
        }
        .foregroundStyle(.primary).buttonStyle(.plain)
        .accessibilityIdentifier("live.follow")
        .accessibilityLabel("\(count) 位正在直播（关注的主播）")
    }

    private func followStrip(scrollTail: CGFloat) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 14) {
                ForEach(model.followLive) { r in
                    Button {
                        followStripExpanded = false
                        resolveListedFollow(r, enter: true)
                    } label: {
                        VStack(spacing: 4) {
                            CachedAsyncImage(url: r.avatar.flatMap(URL.init(string:))) { img in img.resizable().scaledToFill() }
                                placeholder: { theme.media.chromeFill.color(for: scheme) }
                                .frame(width: 54, height: 54).clipShape(Circle())
                                .padding(3)
                                .overlay(Circle().stroke(theme.status.danger.color(for: scheme), lineWidth: 2.5))
                                .overlay(alignment: .bottom) {
                                    Text("直播中").font(.caption2.weight(.bold)).foregroundStyle(foreground)
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Capsule().fill(theme.status.danger.color(for: scheme)))
                                        .offset(y: 6)
                                }
                            Text(r.owner).font(.caption2).foregroundStyle(foreground).lineLimit(1).frame(width: 68)
                                .padding(.top, 4)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(r.owner)，直播中")
                    .accessibilityIdentifier("live.strip.\(r.id)")
                }
            }
            .padding(.leading, 2)
            .padding(.trailing, 2 + scrollTail)
        }
        .scrollIndicators(.hidden)
        .themeShadow(.mediaLabel)
        .accessibilityIdentifier("live.follow.strip")
    }

    /// 简洁 / 极简没有发现和人数按钮。关闭键单独占这一行，高度与那两个按钮相同。
    private var railFollowDismiss: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { followStripExpanded = false }
        } label: {
            Image(systemName: "xmark")
                .font(.subheadline.weight(.semibold))
                .frame(width: DYLivePreviewChrome.minTapHeight, height: DYLivePreviewChrome.minTapHeight)
        }
        .buttonStyle(.plain)
        .foregroundStyle(foreground)
        .accessibilityLabel("关闭我的关注")
        .accessibilityIdentifier("live.follow.strip.close")
    }

    /// 没有可展示的主播时，说明落在头像条同一条上，不开整页列表。
    private var railFollowNote: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(followStripNote)
                .font(.caption)
                .foregroundStyle(foreground)
                .accessibilityIdentifier("live.follow.strip.empty")
            if model.followLiveKind == .notLoggedIn {
                Button("登录") { onWeb(DouyinWeb.home) }
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("live.follow.strip.login")
            } else if model.followLiveKind == .requestFailed || model.followLiveKind == .decodeFailed || model.followLiveKind == .unexpectedShape {
                Button("重试") { Task { await model.loadFollowLive(bridge, refresh: true) } }
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("live.follow.strip.retry")
            }
        }
        .padding(.leading, 2)
    }

    private var followStripNote: String {
        switch model.followLiveKind {
        case .notLoggedIn: "登录后才能看到关注的直播"
        case .filtered: "暂时没有可播放的线路"
        case .requestFailed: "关注直播加载失败"
        case .decodeFailed, .unexpectedShape: "直播数据无法解析"
        case .nobodyLive, .rooms: "关注的人现在没有在直播"
        case nil: "正在查看关注的直播"
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            if let error = model.error {
                Text(error).font(.footnote)
                Button("重试") { Task { await model.load(bridge, reset: true) } }
                Button("网页版 / 登录") { onWeb(URL(string: "https://live.douyin.com/")!) }
            } else {
                ProgressView().tint(foreground)
                Text("连接直播…").font(.footnote)
            }
        }.foregroundStyle(foreground).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func pages(video: CGRect, interaction: CGRect, ambientAxis: DYLiveAmbientAxis?,
                       showsCleanRestore: Bool, paneWidth: CGFloat, landscapeInsets: EdgeInsets,
                       splitRole: DYLiveLayoutToggleRole, splitAction: @escaping () -> Void) -> some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(model.rooms) { room in
                    let owner = landscapeFullscreen && model.currentID == room.id ? landscapeOwner.map {
                        DYLandscapeRegistration.Owner(token: $0.token, id: room.id, kind: .live)
                    } : nil
                    DYLiveRoomPage(room: room, model: model, isCurrent: model.currentID == room.id,
                                   messages: model.currentID == room.id && chat.loadedRoom == room.webRid ? chat.messages : [],
                                   ticker: model.currentID == room.id && chat.loadedRoom == room.webRid ? chat.ticker : nil,
                                   stats: model.currentID == room.id && chat.loadedRoom == room.webRid ? chat.stats : DYLiveRoomStats(),
                                   keyboardOverlap: model.currentID == room.id ? composerKeyboardOverlap : 0,
                                   input: AnyView(commentInput()), onWeb: onWeb,
                                   videoPane: video, interactionPane: interaction,
                                   ambientAxis: model.currentID == room.id ? ambientAxis : nil,
                                   splitRole: splitRole, splitAction: splitAction,
                                   isolationID: "\(bridge.followSession):\(room.id)",
                                   bridge: bridge, onAuthor: { liveAuthor = $0 },
                                   showsPreviewFill: classicPreviewChrome,
                                   showsCleanRestore: showsCleanRestore,
                                   landscapeInsets: landscapeInsets,
                                   landscapeOwner: owner, exitLandscape: owner.map { owner in { exitLandscape(owner) } },
                                   landscapeInput: { onInteraction in AnyView(commentInput(compact: true, onInteraction: onInteraction)) },
                                   landscapePiPStatus: owner != nil && active && model.entered ? model.manualPiPIndicator : nil,
                                   inputFocused: inputFocused || emojiOpen,
                                   changeQuality: {
                                       guard model.currentID == room.id, model.canChangeFailedQuality else { return }
                                       qualityDialog = QualityDialog(roomID: room.id, options: model.qualityDialogOptions)
                                   },
                                   selectLandscapeQuality: { applyQuality($0, in: room.id, landscape: true) })
                        .containerRelativeFrame([.horizontal, .vertical])
                        .contentShape(Rectangle())
                        .accessibilityHidden(model.currentID != room.id)
                        .id(room.id)
                }
            }.scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollDisabled(landscapeFullscreen)
        .scrollPosition(id: $scrollID)
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .ignoresSafeArea(.container, edges: .bottom)
        .ignoresSafeArea(.keyboard)
        .background(DYLivePagingKeyboardLock(locked: keyboardLocksPaging))
        .simultaneousGesture(DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard !landscapeFullscreen else { return }
                let horizontal = abs(value.translation.width) > abs(value.translation.height) * 1.2
                if horizontal, !model.entered, !model.clean, onChannelDrag != nil {
                    onChannelDrag?(value.translation.width, paneWidth)
                    return
                }
                guard abs(value.translation.height) > abs(value.translation.width) else { return }
                if !userScrolling {
                    gestureStartID = model.currentID
                    #if DEBUG
                    DYLiveTrace.mark("vlc-scroll", gen: model.streamGeneration,
                                     "room#=\(DYLiveModel.roomTraceTag(model.currentID)) count=\(model.rooms.count)")
                    #endif
                }
                scrollEndTask?.cancel(); userScrolling = true
            }
            .onEnded { value in
                guard !landscapeFullscreen else { return }
                let horizontal = abs(value.translation.width) > abs(value.translation.height) * 1.2
                if horizontal, !model.entered, !model.clean, onChannelDragEnd != nil {
                    onChannelDragEnd?(value.translation.width, value.predictedEndTranslation.width, paneWidth, false)
                    return
                }
                // 进房后横滑（官方同款）：右滑一次把界面上的信息全划走（清屏），清屏后再右滑一次退出直播间；左滑恢复。
                // 刻意复用分页这一个手势，不再叠第二层 simultaneousGesture，避免影响上滑换台。
                if model.entered, DYLiveRoomSwipe.isHorizontal(width: value.translation.width, height: value.translation.height) {
                    switch DYLiveRoomSwipe.action(width: value.translation.width, clean: model.clean) {
                    case .clean: withAnimation(.easeInOut(duration: 0.2)) { model.clean = true }
                    case .leave: model.leaveRoom()
                    case .restore: withAnimation(.easeInOut(duration: 0.2)) { model.clean = false }
                    case .none: break
                    }
                    scrollEndTask?.cancel(); userScrolling = false; gestureStartID = nil
                    return
                }
                scrollEndTask = Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                    userScrolling = false; gestureStartID = nil
                }
            })
        .onChange(of: scrollID) { _, id in
            // 键盘把分页视口顶偏时，把位置钉回当前房间，不接受这次换台。
            if keyboardLocksPaging {
                if id != model.currentID { pinCurrentPage() }
                return
            }
            guard let id, id != model.currentID else { return }
            // 仅接受真实竖滑引起的相邻页变化，布局/追加列表不得偷偷切台。
            let start = gestureStartID ?? model.currentID
            if userScrolling, let a = model.rooms.firstIndex(where: { $0.id == id }),
               let b = model.rooms.firstIndex(where: { $0.id == start }), abs(a - b) <= 1 {
                model.noteVisibleRoom(id)
            } else { scrollID = model.currentID }
        }
    }

    /// 分屏（桌面 / 书本半折、内屏手动分屏）时「换清晰度」的选项面板，只占功能区，点空白处或「取消」收起。
    private func qualityPanel(_ request: QualityDialog, pane: CGRect) -> some View {
        let rows = VStack(spacing: 8) {
            ForEach(request.options, id: \.self) { quality in
                qualityRow(DYLiveModel.qualityName(quality), id: "live.quality.option.\(quality)") {
                    qualityDialog = nil
                    applyQuality(quality, in: request.roomID)
                }
            }
            qualityRow(model.automaticQualityTitle, id: "live.quality.option.auto") {
                qualityDialog = nil
                applyQuality(nil, in: request.roomID)
            }
        }
        return ZStack {
            Color.black.opacity(0.35)
                .contentShape(Rectangle())
                .onTapGesture { qualityDialog = nil }
                .accessibilityHidden(true)
            VStack(spacing: 10) {
                Text("换清晰度").font(.subheadline.weight(.semibold)).opacity(0.8)
                ViewThatFits(in: .vertical) {
                    rows
                    ScrollView { rows }.scrollIndicators(.hidden)
                }
                Button("取消") { qualityDialog = nil }
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("live.quality.cancel")
            }
            .foregroundStyle(foreground)
            .padding(14)
            .frame(maxWidth: 300)
            .glassEffect(.regular, in: .rect(cornerRadius: 24))
            .environment(\.colorScheme, .dark)
            .padding(16)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) { qualityDialog = nil }
            .accessibilityIdentifier("live.quality.panel")
        }
        .frame(width: pane.width, height: pane.height)
        .position(x: pane.midX, y: pane.midY)
        .zIndex(3)
    }

    private func qualityRow(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Capsule().fill(.white.opacity(0.12)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func applyQuality(_ quality: String?, in roomID: String, landscape: Bool = false) {
        guard active, model.currentID == roomID else { return }
        guard landscape ? (landscapeFullscreen && model.canChooseLandscapeQuality) : model.canChangeFailedQuality else { return }
        if let quality, !model.qualityDialogOptions.contains(quality) { return }
        model.setQuality(quality)
    }

    private func syncViewport(minY: CGFloat, maxY: CGFloat) {
        viewportMinY = minY
        viewportMaxY = maxY
    }

    private func applyKeyboard(_ note: Notification) {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        if landscapeFullscreen {
            applyLandscapeKeyboard(frame, notification: note)
            return
        }
        let overlap = DYLiveKeyboardLayout.overlap(
            viewportMinY: viewportMinY,
            viewportMaxY: viewportMaxY,
            keyboardMinY: frame.minY,
            keyboardMaxY: frame.maxY)
        if abs(keyboardOverlap - overlap) > 0.5 {
            let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
            withAnimation(.easeOut(duration: min(duration, 0.35))) { keyboardOverlap = overlap }
        }
        if overlap > 1 { pinCurrentPage() }
    }

    private func applyLandscapeKeyboard(_ frame: CGRect, notification note: Notification) {
        if let screen = note.object as? UIScreen,
           let viewportScreen = viewportReader.view?.window?.windowScene?.screen, screen !== viewportScreen { return }
        keyboardScreenFrame = frame
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        withAnimation(.easeOut(duration: min(duration, 0.35))) { refreshLandscapeKeyboardOverlap() }
    }

    private func syncWindowViewport() {
        guard landscapeFullscreen, let reader = viewportReader.view, let window = reader.window else { return }
        let safe = reader.convert(window.safeAreaLayoutGuide.layoutFrame, from: window)
        let left = max(0, safe.minX - reader.bounds.minX)
        let right = max(0, reader.bounds.maxX - safe.maxX)
        let rtl = layoutDirection == .rightToLeft
        let insets = EdgeInsets(top: max(0, safe.minY - reader.bounds.minY),
                                leading: rtl ? right : left,
                                bottom: max(0, reader.bounds.maxY - safe.maxY),
                                trailing: rtl ? left : right)
        if landscapeInsets != insets { landscapeInsets = insets }
        refreshLandscapeKeyboardOverlap()
    }

    private func refreshLandscapeKeyboardOverlap() {
        guard landscapeFullscreen, let frame = keyboardScreenFrame, let reader = viewportReader.view,
              let screen = reader.window?.windowScene?.screen, reader.bounds.height > 0 else { return }
        let localFrame = reader.convert(frame, from: screen.coordinateSpace)
        let overlap = DYLiveKeyboardLayout.overlap(
            viewportMinY: reader.bounds.minY, viewportMaxY: reader.bounds.maxY,
            keyboardMinY: localFrame.minY, keyboardMaxY: localFrame.maxY)
        if abs(landscapeKeyboardOverlap - overlap) > 0.5 { landscapeKeyboardOverlap = overlap }
        if overlap > 1 { pinCurrentPage() }
    }

    private func pinCurrentPage() {
        guard let id = model.currentID, scrollID != id else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { scrollID = id }
    }

    private func commentInput(compact: Bool = false, onInteraction: @escaping () -> Void = {}) -> some View {
        VStack(alignment: .leading, spacing: compact ? 2 : 4) {
            if let sendError {
                Text(sendError).font(compact ? .caption2 : .caption)
                    .foregroundStyle(theme.status.warning.color(for: scheme))
            }
            if emojiOpen { DYLiveEmojiPanel { draft += $0 } }
            HStack(spacing: compact ? 4 : 8) {
                let field = TextField(chat.composerReady ? "说点什么…" : "评论区连接中…", text: $draft)
                    .font(compact ? .footnote : .subheadline).foregroundStyle(.primary).focused($inputFocused)
                    .submitLabel(.send).onSubmit { sendComment(onInteraction: onInteraction) }
                    .accessibilityIdentifier("live.chat.input")
                    .onChange(of: inputFocused) { _, focused in if focused { emojiOpen = false } }
                let controls = HStack(spacing: 4) {
                    if compact {
                        field
                            .frame(height: 44)
                            .contentShape(Rectangle())
                            .simultaneousGesture(TapGesture().onEnded {
                                if !inputFocused { inputFocused = true }
                            })
                    } else {
                        field
                    }
                    Button {
                        onInteraction()
                        inputFocused = false
                        withAnimation(.easeOut(duration: 0.2)) { emojiOpen.toggle() }
                    } label: {
                        Image(systemName: emojiOpen ? "keyboard" : "face.smiling").font(.system(size: 20, weight: .regular))
                            .frame(width: 36, height: 40).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(emojiOpen ? "收起表情" : "表情")
                    .accessibilityIdentifier("live.chat.emoji")
                }
                .padding(.leading, compact ? 12 : 14)
                .padding(.trailing, 4)
                if compact {
                    controls.frame(height: 44)
                        .background {
                            Color.clear.frame(height: 36).ddMediaGlassCapsule()
                                .allowsHitTesting(false)
                        }
                        .environment(\.colorScheme, .dark)
                } else {
                    controls.frame(height: 44).ddMediaGlassCapsule()
                }
                if !draft.isEmpty {
                    Button { sendComment(onInteraction: onInteraction) } label: {
                        let label = Group {
                            if sending {
                                if compact { ProgressView().controlSize(.small) }
                                else { ProgressView() }
                            } else {
                                Text(chat.composerReady ? "发送" : "连接中")
                                    .font((compact ? Font.footnote : Font.subheadline).weight(.semibold))
                            }
                        }
                        if compact {
                            label.frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        } else {
                            label
                        }
                    }
                    .disabled(sending || !chat.composerReady)
                    .accessibilityIdentifier("live.chat.send")
                }
            }
        }
    }

    private func sendComment(onInteraction: () -> Void) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        onInteraction()
        guard chatRoom != nil, chat.composerReady else { sendError = "评论区连接中，稍后再试"; return }
        sending = true
        let target = chatRoom, submittedDraft = draft
        Task {
            let error = await chat.send(text)
            guard chatRoom == target else { sending = false; return }
            if let error { sendError = error }
            else if draft == submittedDraft { draft = ""; sendError = nil; inputFocused = false; emojiOpen = false }
            sending = false
        }
    }
}

/// 直播间「小表情」面板：官方表情（跟评论区同一套），点一下把 [名称] 插进输入框，发出去跟官网一样是表情代码
private struct DYLiveEmojiPanel: View {
    @ObservedObject private var store = DYEmojiStore.shared
    let insert: (String) -> Void
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 8)

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(store.names, id: \.self) { name in
                    Button { insert(name) } label: {
                        if let img = store.images[name] {
                            Image(uiImage: img).resizable().scaledToFit().frame(width: 28, height: 28)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(name)
                }
            }
            .padding(10)
        }
        .frame(height: 168)
        .overlay { if store.names.isEmpty { ProgressView() } }
        .background(RoundedRectangle(cornerRadius: 16).fill(.black.opacity(0.55)))
        .accessibilityIdentifier("live.chat.emojiPanel")
    }
}

private struct DYLiveRoomPage: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var hSize
    @AppStorage(DYLiveBackgroundSound.storageKey) private var backgroundSound = false
    @Environment(\.dyHingeClosed) private var hingeClosed
    let room: DYLiveRoom
    @ObservedObject var model: DYLiveModel
    let isCurrent: Bool
    let messages: [DYLiveIMEvent]
    var ticker: DYLiveIMEvent? = nil
    /// 头部：本场点赞、在线人数、前三名观众（来自弹幕数据）
    var stats = DYLiveRoomStats()
    let keyboardOverlap: CGFloat
    let input: AnyView
    let onWeb: (URL) -> Void
    var videoPane: CGRect
    var interactionPane: CGRect
    var ambientAxis: DYLiveAmbientAxis?
    /// 「更多」里的分屏/整屏入口。只有折叠屏处在可分屏姿态时才可点。
    var splitRole: DYLiveLayoutToggleRole = .hidden
    var splitAction: () -> Void = {}
    var isolationID: String
    /// 关注主播 / 读关注状态用
    @ObservedObject var bridge: DouyinBridge
    /// 点主播头像/昵称：打开原生主播主页
    var onAuthor: (DYAweme.Author) -> Void = { _ in }
    var showsPreviewFill = true
    let showsCleanRestore: Bool
    @State private var followBusy = false
    @State private var followMsg: String?
    var landscapeInsets: EdgeInsets
    var landscapeOwner: DYLandscapeRegistration.Owner?
    var exitLandscape: (() -> Void)?
    var landscapeInput: (_ onInteraction: @escaping () -> Void) -> AnyView
    var landscapePiPStatus: DYLivePiPIndicator?
    var inputFocused: Bool
    let changeQuality: () -> Void
    let selectLandscapeQuality: (String?) -> Void
    private var foreground: Color { theme.media.onMedia.color(for: scheme) }
    private var ownerFollowed: Bool {
        guard let author = room.ownerAuthor else { return false }
        return author.secUid.flatMap { bridge.authorFollowStates[$0] }
            ?? author.uid.flatMap { bridge.authorFollowStates[$0] }
            ?? ((author.follow ?? 0) > 0)
    }

    var body: some View {
        GeometryReader { geo in
            let video = livePane(videoPane, fallback: geo.size)
            let interaction = livePane(interactionPane, fallback: geo.size)
            let topInset = DYLiveLayoutToggle.returnTopInset(paneMinY: interaction.minY, compact: hSize == .compact,
                                                             statusHidden: model.entered)
            let fullscreen = isCurrent && exitLandscape != nil
            ZStack(alignment: .topLeading) {
                if !fullscreen, isCurrent, model.clean {
                    // 清屏时整页可点；放在播放失败按钮下面，使重试和换档仍可操作。
                    Button(action: restoreRoomChrome) {
                        Color.clear.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("恢复直播间界面")
                    .accessibilityIdentifier("live.room.restore")
                    .accessibilityHidden(showsCleanRestore)
                }
                ZStack {
                if DYLivePlaybackGate.mask(isCurrent: isCurrent, ready: model.ready, failed: model.playbackError != nil,
                                           usesAVPlayerSurface: model.usesAVPlayerSurface) == .coverPrevious {
                    ZStack {
                        // 视频画面区出画前保持纯黑，不随亮色外观变白
                        Color.black
                        // 省电预加载截到的真实画面优先（划的过程中、现连出画前都垫着它），没有才用封面
                        let frame = model.previewFrame(for: room.id)
                        let fills = model.fillScreen && room.portrait == (geo.size.height >= geo.size.width)
                        let aspect = frame.map { $0.size.width / max($0.size.height, 1) } ?? (room.portrait ? 9.0 / 16 : 16.0 / 9)
                        let box = fills ? geo.size
                            : DYVideoFit.contentSize(container: geo.size, videoAspect: aspect, fillWidth: false)
                        Group {
                            if let frame {
                                Image(uiImage: frame).resizable().aspectRatio(contentMode: .fill)
                            } else if let cover = room.cover, let url = URL(string: cover) {
                                CachedAsyncImage(url: url) { $0.resizable().aspectRatio(contentMode: .fill) }
                                    placeholder: { Color.black }
                            }
                        }
                        .frame(width: box.width, height: box.height).clipped()
                        .position(x: geo.size.width / 2 + DYDuoMetrics.closedPortraitVideoOffset(
                                      viewport: geo.size, videoAspect: aspect, fills: fills,
                                      isDuo: DYDuoMetrics.isDuoHardware, isClosed: hingeClosed),
                                  y: geo.size.height / 2)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .allowsHitTesting(false)
                }
                if isCurrent, room.isAudioOnly {
                    DYLiveAudioOnlyCover(room: room).placed(in: video)
                }
                if isCurrent && !model.entered {
                    Color.clear.contentShape(Rectangle()).onTapGesture { model.enterRoom() }
                }
                if !fullscreen, isCurrent, !model.usesAVPlayerSurface, model.playbackOverlay != .none {
                    playbackState(fullscreen: false)
                }
                }
                .placed(in: video)
                if isCurrent, let axis = ambientAxis {
                    let surface = DYLiveAdaptiveLayoutEngine.interactionSurface(
                        video: video, interaction: interaction, book: axis == .horizontal)
                    DouyinLiveAmbientBackground(
                        coverURL: room.cover.flatMap(URL.init(string:)), axis: axis, isolationID: isolationID)
                        .frame(width: surface.width, height: surface.height)
                        .padding(.leading, surface.minX)
                        .padding(.top, surface.minY)
                }
                Group {
                if fullscreen, let exitLandscape, let landscapeOwner {
                    DYLiveLandscapeOverlay(model: model, owner: room.owner, landscapeOwner: landscapeOwner, messages: messages,
                                           safeInsets: landscapeInsets, keyboardOverlap: keyboardOverlap,
                                           input: landscapeInput, inputFocused: inputFocused, pipStatus: landscapePiPStatus,
                                           playbackState: { onInteraction, openQuality in
                                               playbackState(fullscreen: true, onInteraction: onInteraction,
                                                             openLandscapeQuality: openQuality)
                                           },
                                           exit: exitLandscape, selectQuality: selectLandscapeQuality)
                } else if !isCurrent || (model.clean && !showsCleanRestore) {
                    Color.clear.allowsHitTesting(false)
                } else if model.clean {
                    VStack {
                        HStack {
                            cleanRestoreButton
                                .background { pipBadgeObstacle }
                                .modifier(DYRailReservedNudge(railEdge: .leading))
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(.leading, 18)
                    .padding(.trailing, hSize == .compact ? 82 : 18)
                    .padding(.top, topInset)
                } else if model.entered {
                    let closeOnBottom = DYLiveChromePlacement.closeOnBottomTrailing(
                        regularWidth: hSize == .regular,
                        foldActive: DYDuoMetrics.foldIsActive(geo))
                    VStack {
                        header(showsClose: !closeOnBottom)
                            .background { pipBadgeObstacle }
                        Spacer(minLength: 12)
                        HStack(alignment: .bottom, spacing: 12) {
                            VStack(alignment: .leading, spacing: 12) {
                                if !messages.isEmpty || ticker != nil {
                                    // 官方：横屏只露 5 行、竖屏多几行，上沿虚化淡出
                                    DYLiveChatOverlay(messages: messages, ticker: ticker,
                                                      rows: geo.size.width > geo.size.height ? 5 : 8)
                                }
                                // 底部一排（官方同款）：输入框（表情在框里）· 礼物 · 转发 · 更多。底对齐：表情面板展开时别的按钮不跟着飘上去
                                HStack(alignment: .bottom, spacing: 10) {
                                    input
                                    // 送礼物要花抖币：打开这一间的官网页面，用抖音自己的送礼和支付确认流程，App 不代发
                                    Button { onWeb(room.webURL) } label: {
                                        Image(systemName: "gift.fill").font(.system(size: 19, weight: .semibold))
                                            .foregroundStyle(Color(red: 1.0, green: 0.36, blue: 0.55))
                                            .frame(width: 44, height: 44).ddMediaGlassCircle()
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("送礼物（打开官网直播间）")
                                    .accessibilityIdentifier("live.room.gift")
                                    ShareLink(item: room.webURL, subject: Text(room.owner),
                                              message: Text(room.title.isEmpty ? "\(room.owner) 正在直播" : "\(room.owner) 正在直播：\(room.title)")) {
                                        Image(systemName: "arrowshape.turn.up.right.fill").font(.system(size: 18, weight: .semibold))
                                            .frame(width: 44, height: 44).ddMediaGlassCircle()
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("转发直播间")
                                    .accessibilityIdentifier("live.room.share")
                                    Menu {
                                    Button("清屏", systemImage: "rectangle") { model.clean = true }
                                    Toggle("静音", systemImage: "speaker.slash", isOn: $model.muted)
                                    Toggle("后台播放", systemImage: "speaker.wave.2", isOn: $backgroundSound)
                                        .accessibilityIdentifier("live.room.backgroundSound")
                                    Menu("清晰度", systemImage: "sparkles.tv") {
                                        if let playingQuality = model.playingQuality {
                                            Text("正在播放：\(DYLiveModel.qualityName(playingQuality))")
                                        }
                                        Picker("清晰度", selection: Binding(get: { model.quality ?? "" },
                                                                         set: { model.setQuality($0.isEmpty ? nil : $0) })) {
                                            Text(model.automaticQualityTitle).tag("")
                                            ForEach(model.qualityOptions, id: \.self) { Text(DYLiveModel.qualityName($0)).tag($0) }
                                        }
                                    }
                                    .menuOrder(.fixed)
                                    .accessibilityIdentifier("live.room.quality")
                                    Button(splitRole == .restoreSplit ? "分屏" : "整屏",
                                           systemImage: splitRole == .restoreSplit ? "rectangle.split.1x2" : "rectangle.expand.vertical",
                                           action: splitAction)
                                        .disabled(splitRole == .hidden)
                                        .accessibilityIdentifier("live.room.split")
                                    Button(model.pipSession.manualRequestInProgress ? "画中画启动中…" : "画中画", systemImage: "pip") {
                                        model.requestLivePiP()
                                    }
                                    .disabled(model.pipSession.manualRequestInProgress || model.pipSession.pipActive)
                                    .accessibilityLabel("画中画")
                                    .accessibilityIdentifier("live.room.pip")
                                    Button("重新连接", systemImage: "arrow.clockwise", action: model.reconnect)
                                    Button("官网互动（礼物）", systemImage: "safari") { onWeb(room.webURL) }
                                    } label: { Image(systemName: "ellipsis").font(.title2).frame(width: 44, height: 44).ddMediaGlassCircle() }
                                    .accessibilityIdentifier("live.room.more")
                                }
                            }
                            .frame(maxWidth: 420, alignment: .leading)
                            if closeOnBottom {
                                Spacer(minLength: 12)
                                HStack(spacing: 4) {
                                    fillButton
                                    closeX(action: model.leaveRoom, id: "live.room.close")
                                }
                                .modifier(DYRailReservedNudge())
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 18)
                    .padding(.trailing, hSize == .compact ? 82 : 18)
                    .padding(.top, topInset)
                    .padding(.bottom, DYLiveKeyboardLayout.bottomPadding(
                        safeBottom: geo.safeAreaInsets.bottom,
                        keyboardOverlap: isCurrent ? keyboardOverlap : 0))
                } else {
                    // 与推荐流里的直播卡同一套：下方居中「点击进入直播间」
                    // 左下「直播中」小标签 + @主播 + 标题；不挡画面中间。
                    VStack(spacing: 14) {
                        Spacer()
                        Button(action: model.enterRoom) {
                            HStack(spacing: 6) {
                                Image(systemName: "chart.bar.fill")
                                Text(room.viewers.isEmpty ? "点击进入直播间" : "点击进入直播间 · \(room.viewers)人在看")
                            }
                            .font(.subheadline)
                            .padding(.horizontal, 16).padding(.vertical, 8)
                            .background(Capsule().fill(.black.opacity(0.28)))
                            .overlay(Capsule().stroke(foreground.opacity(0.25), lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("live.room.enter")
                        VStack(alignment: .leading, spacing: 6) {
                            Text("直播中")
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 3).fill(theme.status.danger.color(for: scheme)))
                            Text("@" + room.owner).font(.headline.weight(.bold)).lineLimit(1)
                            Text(room.title.isEmpty ? "\(room.owner) 正在直播" : room.title)
                                .font(.subheadline).opacity(0.9)
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }
                        .themeShadow(.mediaLabel)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, hSize == .compact ? 62 : 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, max(geo.safeAreaInsets.bottom, 12) + 28)
                    .overlay(alignment: .topTrailing) {
                        // 预览也一直有铺满按钮；右边距让开外屏右侧的时间 / 信号和摄像头
                        if isCurrent, showsPreviewFill {
                            fillButton
                                .padding(.top, topInset)
                                .padding(.trailing, hSize == .compact ? 82 : 18)
                        }
                    }
                }
                }
                .frame(width: interaction.width, height: interaction.height)
                .padding(.leading, interaction.minX)
                .padding(.top, interaction.minY)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .foregroundStyle(foreground)
        }
        .alert("画中画", isPresented: Binding(
            get: { isCurrent && model.manualPiPNotice != nil },
            set: { if !$0 { model.manualPiPNotice = nil } })) {
            Button("好", role: .cancel) { model.manualPiPNotice = nil }
        } message: {
            Text(model.manualPiPNotice ?? "")
        }
        #if DEBUG
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live.page.\(room.id)")
        #endif
    }

    private func restoreRoomChrome() {
        withAnimation(.easeInOut(duration: 0.2)) { model.clean = false }
    }

    private var cleanRestoreButton: some View {
        Button(action: restoreRoomChrome) {
            Label("返回", systemImage: "chevron.backward")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .ddMediaGlassCapsule()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("恢复直播间界面")
        .accessibilityIdentifier("live.room.restore")
    }

    private func playbackState(fullscreen: Bool, onInteraction: @escaping () -> Void = {},
                               openLandscapeQuality: (() -> Void)? = nil) -> some View {
        VStack(spacing: 10) {
            if model.playbackOverlay == .paused {
                Image(systemName: "pause.circle").font(.title)
                Text("直播已暂停").font(.footnote)
                    .accessibilityIdentifier("live.pause.state")
                Button("继续播放", systemImage: "play.fill") {
                    onInteraction()
                    model.resumePausedPiP()
                }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("live.pause.resume")
            } else if let error = model.playbackError {
                Text(fullscreen ? landscapePlaybackError(error) : error)
                    .font(.footnote).multilineTextAlignment(.center)
                HStack {
                    Button("重试") {
                        onInteraction()
                        model.reconnect()
                    }
                    if fullscreen ? model.canChooseLandscapeQuality : model.canChangeFailedQuality {
                        Button("换清晰度") {
                            onInteraction()
                            if let openLandscapeQuality { openLandscapeQuality() }
                            else { changeQuality() }
                        }
                    }
                }
                .buttonStyle(.bordered)
            } else {
                ProgressView().tint(foreground)
                if model.previewFrame(for: room.id) == nil { Text("连接直播…").font(.caption) }
            }
        }
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func landscapePlaybackError(_ error: String) -> String {
        error.replacingOccurrences(of: "或上滑换台", with: "")
            .replacingOccurrences(of: "或换一个直播间", with: "")
    }

    /// READY 胶囊要避让的左上控件：进房后的头部，或清屏时的「返回」。两者不会同时出现。
    private var pipBadgeObstacle: some View {
        GeometryReader { obstacle in
            Color.clear.preference(key: DYLivePiPHeaderBoundsKey.self,
                value: isCurrent ? obstacle.frame(in: .global) : .null)
        }
    }

    private var avatar: some View {
        CachedAsyncImage(url: room.avatar.flatMap(URL.init(string:))) { $0.resizable().scaledToFill() }
            placeholder: { theme.media.chromeFill.color(for: scheme) }
            .frame(width: 36, height: 36).clipShape(Circle())
    }
    private func header(showsClose: Bool) -> some View {
        // 直播间唯一的返回键：与「我的 / 信息 / 网页版」页同款标题 + chevron.backward 符号。
        // 外屏和半折叠仍放左上，右上留给系统状态栏/前摄挖孔。
        // 完全展开的内屏改放右下，避免被内屏系统层盖住，并离开左下聊天和更多按钮。
        // 主视图不再挂 NavigationStack / toolbar，Duo 系统侧栏不会再多渲染一颗返回。
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Button {
                        if let author = room.ownerAuthor { onAuthor(author) }
                    } label: {
                        HStack(spacing: 8) {
                            avatar
                            VStack(alignment: .leading, spacing: 2) {
                                Text(room.owner).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                                // 官方：进房后名字下面写「本场点赞」；还没收到时先用列表里的在看人数
                                Text(stats.likeTotal.map { "\(DYLiveRoomStats.short($0))本场点赞" } ?? "\(room.viewers) 在看")
                                    .font(.caption2).monospacedDigit().lineLimit(1).fixedSize()
                                    .contentTransition(.numericText())
                                    .accessibilityIdentifier("live.room.likes")
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(room.ownerAuthor == nil)
                    .accessibilityLabel("主播 \(room.owner)，打开主页")
                    .accessibilityIdentifier("live.room.owner")
                    if room.ownerAuthor != nil, !ownerFollowed {
                        Button { Task { await followOwner() } } label: {
                            ZStack {
                                Text("关注").opacity(followBusy ? 0 : 1)
                                if followBusy { ProgressView().controlSize(.mini).tint(.white) }
                            }
                            .font(.caption.weight(.semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12).frame(height: 28)
                            .background(Capsule().fill(theme.status.danger.color(for: scheme)))
                        }
                        .buttonStyle(.plain)
                        .disabled(followBusy)
                        .accessibilityLabel("关注 \(room.owner)")
                        .accessibilityIdentifier("live.room.follow")
                    }
                }
                .padding(.trailing, room.ownerAuthor != nil && !ownerFollowed ? 4 : 12).padding(.leading, 4).padding(.vertical, 4)
                .foregroundStyle(.primary).ddMediaGlassCapsule()
                if let followMsg {
                    Text(followMsg).font(.caption2).foregroundStyle(theme.status.warning.color(for: scheme))
                        .themeShadow(.mediaLabel)
                }
            }
            .layoutPriority(1)   // 主播名 / 本场点赞先占位，右边的观众头像放不下就先去掉
            Spacer(minLength: 8)
            // 前三名观众头像 + 在线人数（官方同款）。窄屏放不下时先去掉头像，只留人数
            if stats.online != nil || stats.topViewers?.isEmpty == false {
                ViewThatFits(in: .horizontal) {
                    viewerStrip(avatars: true)
                    viewerStrip(avatars: false)
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            if showsClose {
                HStack(spacing: 0) {
                    fillButton
                    closeX(action: model.leaveRoom, id: "live.room.close")
                }
            }
        }
    }

    private func followOwner() async {
        guard let author = room.ownerAuthor, !followBusy, !ownerFollowed else { return }
        followBusy = true
        defer { followBusy = false }
        let failure: String?
        do { failure = try await bridge.followVideoAuthor(author) } catch { failure = "关注失败：" + error.localizedDescription }
        // Release log: no room id (knowledge-map invariant: logs never carry room numbers).
        DYLiveModel.log("DDLIVE_FOLLOW ok=\(failure == nil)")
        followMsg = failure
        guard failure != nil else { return }
        try? await Task.sleep(for: .seconds(3))
        if followMsg == failure { followMsg = nil }
    }
    private func viewerStrip(avatars: Bool) -> some View {
        HStack(spacing: 6) {
            if avatars, let tops = stats.topViewers, !tops.isEmpty {
                HStack(spacing: -8) {
                    ForEach(Array(tops.prefix(3).enumerated()), id: \.offset) { _, url in
                        CachedAsyncImage(url: URL(string: url)) { $0.resizable().scaledToFill() }
                            placeholder: { Color.white.opacity(0.18) }
                            .frame(width: 30, height: 30).clipShape(Circle())
                            .overlay(Circle().stroke(.white.opacity(0.55), lineWidth: 1))
                    }
                }
                .accessibilityHidden(true)
            }
            if let n = stats.online {
                Text(DYLiveRoomStats.short(n))
                    .font(.footnote.weight(.semibold)).monospacedDigit()
                    .contentTransition(.numericText())
                    .padding(.horizontal, 10).frame(height: 30)
                    .background(Capsule().fill(.black.opacity(0.28)))
                    .accessibilityLabel("\(n) 人在线")
                    .accessibilityIdentifier("live.room.online")
            }
        }
        .fixedSize()
    }

    /// 铺满 / 还原（预览和进房都一直显示）：画面和屏幕同方向时裁剪铺满（横对横、竖对竖）；方向不同点了画面不变
    private var fillButton: some View {
        Button { withAnimation(.easeInOut(duration: 0.2)) { model.fillScreen.toggle() } } label: {
            Image(systemName: model.fillScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(theme.media.onMedia.color(for: scheme))
                .frame(width: 34, height: 34)
                .background(Circle().fill(.black.opacity(0.28)))
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.fillScreen ? "还原画面" : "铺满全屏")
        .accessibilityIdentifier("live.room.fill")
    }

    /// 退出直播间：官方直播间同款的小 × 圆钮（不再是「返回」胶囊）
    private func closeX(action: @escaping () -> Void, id: String) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(theme.media.onMedia.color(for: scheme))
                .frame(width: 34, height: 34)
                .background(Circle().fill(.black.opacity(0.28)))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("退出直播间")
        .accessibilityIdentifier(id)
    }
}

// MARK: - live-close-placement
enum DYLiveChromePlacement {
    /// 只有完全展开的内屏（regular 且折痕未激活）把关闭按钮放到右下。
    /// 外屏是 compact；半折叠时折痕激活，两者都保持左上。
    static func closeOnBottomTrailing(regularWidth: Bool, foldActive: Bool) -> Bool {
        regularWidth && !foldActive
    }
}
/// 进房后的横滑（官方直播间同款）：右滑一次清屏，清屏后再右滑退出直播间，左滑恢复界面。
enum DYLiveRoomSwipe {
    enum Action: Equatable { case none, clean, leave, restore }
    /// 横向且够长才算（不跟上滑换台抢）
    static let minDistance: CGFloat = 70
    static func isHorizontal(width: CGFloat, height: CGFloat) -> Bool {
        abs(width) > minDistance && abs(width) > abs(height) * 1.2
    }
    static func action(width: CGFloat, clean: Bool) -> Action {
        if width > 0 { return clean ? .leave : .clean }
        return clean ? .restore : .none
    }
}
// MARK: - live-close-placement-end

// MARK: - live-layout-toggle
enum DYLiveLayoutToggleRole: Equatable {
    case hidden
    case enterImmersive
    case restoreSplit
}

struct DYLiveLayoutTogglePlacement: Equatable {
    var role: DYLiveLayoutToggleRole
    var frame: CGRect
}

enum DYLiveLayoutToggle {
    static let spacing: CGFloat = 12
    static let controlSize = CGSize(width: 72, height: 36)
    static let returnHeight: CGFloat = 40
    static let returnLeading: CGFloat = 18
    static let composerHeight: CGFloat = 44
    static let composerMaxWidth: CGFloat = 420

    /// statusHidden：进直播间后时间 / 信号已隐藏，头部贴到顶上（外屏右上的摄像头由右边距让开）
    static func returnTopInset(paneMinY: CGFloat, compact: Bool, statusHidden: Bool = false) -> CGFloat {
        if paneMinY > 24 { return 12 }
        if statusHidden { return 16 }
        return compact ? 64 : 70
    }

    /// 手动整屏只跟着当时那一种分屏。换成另一种分屏、竖屏或不支持时取消。
    static func manualApplies(active: Bool, anchored: DYLiveAdaptiveLayout, eligible: DYLiveAdaptiveLayout) -> Bool {
        active && anchored == eligible && eligible != .existing
    }

    static func place(
        eligible: DYLiveAdaptiveLayout,
        manual: Bool,
        bounds: CGRect,
        interaction: CGRect,
        compact: Bool,
        safeBottom: CGFloat,
        safeTrailing: CGFloat,
        keyboardOverlap: CGFloat,
        entered: Bool
    ) -> DYLiveLayoutTogglePlacement {
        guard eligible == .layoutA || eligible == .layoutB else {
            return DYLiveLayoutTogglePlacement(role: .hidden, frame: .zero)
        }
        if manual {
            return DYLiveLayoutTogglePlacement(
                role: .restoreSplit,
                frame: restoreFrame(bounds: bounds, compact: compact, safeBottom: safeBottom, safeTrailing: safeTrailing, keyboardOverlap: keyboardOverlap))
        }
        let frame = eligible == .layoutA
            ? layoutAFrame(interaction: interaction, compact: compact, safeTrailing: safeTrailing)
            : layoutBFrame(interaction: interaction, compact: compact, safeBottom: safeBottom, safeTrailing: safeTrailing, entered: entered)
        return DYLiveLayoutTogglePlacement(role: .enterImmersive, frame: frame)
    }

    private static func trailingInset(compact: Bool, safeTrailing: CGFloat) -> CGFloat {
        max(compact ? 82 : 18, safeTrailing)
    }

    private static func layoutAFrame(interaction: CGRect, compact: Bool, safeTrailing: CGFloat) -> CGRect {
        let trailing = trailingInset(compact: compact, safeTrailing: safeTrailing)
        return CGRect(
            x: interaction.maxX - trailing - controlSize.width,
            y: interaction.minY + spacing,
            width: controlSize.width,
            height: controlSize.height)
    }

    private static func layoutBFrame(
        interaction: CGRect,
        compact: Bool,
        safeBottom: CGFloat,
        safeTrailing: CGFloat,
        entered: Bool
    ) -> CGRect {
        guard entered else {
            return layoutBPreviewFrame(interaction: interaction, compact: compact, safeBottom: safeBottom, safeTrailing: safeTrailing)
        }
        let top = returnTopInset(paneMinY: interaction.minY, compact: compact)
        return CGRect(
            x: interaction.minX + returnLeading,
            y: interaction.minY + top + returnHeight + spacing,
            width: controlSize.width,
            height: controlSize.height)
    }

    /// 预览还没有进房「返回」。整屏改放右窗格右下，避开进入按钮。
    private static func layoutBPreviewFrame(
        interaction: CGRect,
        compact: Bool,
        safeBottom: CGFloat,
        safeTrailing: CGFloat
    ) -> CGRect {
        let trailing = trailingInset(compact: compact, safeTrailing: safeTrailing)
        let bottom = DYLiveKeyboardLayout.bottomPadding(safeBottom: safeBottom, keyboardOverlap: 0)
        var frame = CGRect(
            x: interaction.maxX - trailing - controlSize.width,
            y: interaction.maxY - bottom - controlSize.height,
            width: controlSize.width,
            height: controlSize.height)
        let entry = previewEntryFrame(interaction: interaction, safeBottom: safeBottom)
        if frame.intersects(entry) {
            frame.origin.y = entry.minY - spacing - controlSize.height
        }
        return frame
    }

    private static func previewEntryFrame(interaction: CGRect, safeBottom: CGFloat) -> CGRect {
        let bottom = max(safeBottom, 12) + 24
        let width = min(168, max(0, interaction.width - 40))
        return CGRect(
            x: interaction.minX + 20,
            y: interaction.maxY - bottom - 44,
            width: width,
            height: 44)
    }

    private static func restoreFrame(
        bounds: CGRect,
        compact: Bool,
        safeBottom: CGFloat,
        safeTrailing: CGFloat,
        keyboardOverlap: CGFloat
    ) -> CGRect {
        let trailing = trailingInset(compact: compact, safeTrailing: safeTrailing)
        let bottom = DYLiveKeyboardLayout.bottomPadding(safeBottom: safeBottom, keyboardOverlap: keyboardOverlap)
        var frame = CGRect(
            x: bounds.maxX - trailing - controlSize.width,
            y: bounds.maxY - bottom - controlSize.height,
            width: controlSize.width,
            height: controlSize.height)
        let composer = composerFrame(bounds: bounds, compact: compact, safeBottom: safeBottom, safeTrailing: safeTrailing, keyboardOverlap: keyboardOverlap)
        if frame.intersects(composer) {
            frame.origin.y = composer.minY - spacing - controlSize.height
        }
        return frame
    }

    private static func composerFrame(
        bounds: CGRect,
        compact: Bool,
        safeBottom: CGFloat,
        safeTrailing: CGFloat,
        keyboardOverlap: CGFloat
    ) -> CGRect {
        let leading = returnLeading
        let trailing = trailingInset(compact: compact, safeTrailing: safeTrailing)
        let bottom = DYLiveKeyboardLayout.bottomPadding(safeBottom: safeBottom, keyboardOverlap: keyboardOverlap)
        let available = max(0, bounds.width - leading - trailing)
        return CGRect(
            x: bounds.minX + leading,
            y: bounds.maxY - bottom - composerHeight,
            width: min(composerMaxWidth, available),
            height: composerHeight)
    }

    /// 布局 A 的模块圆钮放在下窗格右下。边距沿用分屏按钮的 12pt，再加安全区。
    /// 窗格太矮、右下角会压住「整屏」或「进入直播间」时，先上移，再改到「整屏」左侧。
    static func layoutAModuleFrame(
        interaction: CGRect,
        button: CGSize,
        compact: Bool,
        safeBottom: CGFloat,
        safeTrailing: CGFloat
    ) -> CGRect {
        let margin = spacing
        let width = max(0, button.width)
        let height = max(0, button.height)
        var frame = CGRect(
            x: interaction.maxX - max(0, safeTrailing) - margin - width,
            y: interaction.maxY - max(0, safeBottom) - margin - height,
            width: width,
            height: height)
        frame.origin.x = clamped(frame.origin.x, min: interaction.minX + margin, max: interaction.maxX - margin - width)
        frame.origin.y = clamped(frame.origin.y, min: interaction.minY + margin, max: interaction.maxY - margin - height)
        let entry = previewEntryFrame(interaction: interaction, safeBottom: safeBottom)
        if frame.intersects(entry) {
            let lifted = entry.minY - spacing - height
            if lifted >= interaction.minY + margin { frame.origin.y = lifted }
        }
        let toggle = layoutAFrame(interaction: interaction, compact: compact, safeTrailing: safeTrailing)
        if frame.intersects(toggle) {
            let lifted = toggle.minY - spacing - height
            if lifted >= interaction.minY + margin {
                frame.origin.y = lifted
            } else {
                let beside = toggle.minX - spacing - width
                if beside >= interaction.minX + margin { frame.origin.x = beside }
            }
        }
        frame.origin.x = clamped(frame.origin.x, min: interaction.minX + margin, max: interaction.maxX - margin - width)
        frame.origin.y = clamped(frame.origin.y, min: interaction.minY + margin, max: interaction.maxY - margin - height)
        return frame
    }

    private static func clamped(_ value: CGFloat, min lower: CGFloat, max upper: CGFloat) -> CGFloat {
        guard upper >= lower else { return lower }
        return min(max(value, lower), upper)
    }
}
// MARK: - live-layout-toggle-end

// MARK: - live-keyboard-layout
enum DYLiveKeyboardLayout {
    /// 只计算贴住视口底边的键盘。悬浮键盘不顶起分页。
    static func overlap(viewportMinY: CGFloat, viewportMaxY: CGFloat, keyboardMinY: CGFloat, keyboardMaxY: CGFloat) -> CGFloat {
        guard keyboardMaxY >= viewportMaxY - 1 else { return 0 }
        let covered = min(viewportMaxY, keyboardMaxY) - max(viewportMinY, keyboardMinY)
        guard covered > 0 else { return 0 }
        return min(covered, max(0, viewportMaxY - viewportMinY))
    }

    /// 键盘收起时保留原来的底部留白；弹出后评论栏贴在键盘上沿，不再叠加安全区。
    static func bottomPadding(safeBottom: CGFloat, keyboardOverlap: CGFloat) -> CGFloat {
        let resting = max(safeBottom, 12) + 12
        guard keyboardOverlap > 1 else { return resting }
        return keyboardOverlap + 12
    }
}

/// 只在键盘占用期间关掉分页 ScrollView 的自动 inset。收起后恢复系统 inset，避免平时把页面顶进状态栏。
private struct DYLivePagingKeyboardLock: UIViewRepresentable {
    var locked: Bool

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let locked = locked
        DispatchQueue.main.async { apply(locked, from: uiView) }
    }

    private func apply(_ locked: Bool, from view: UIView) {
        var ancestor = view.superview
        while let current = ancestor {
            if let scroll = current as? UIScrollView {
                let behavior: UIScrollView.ContentInsetAdjustmentBehavior = locked ? .never : .automatic
                if scroll.contentInsetAdjustmentBehavior != behavior {
                    scroll.contentInsetAdjustmentBehavior = behavior
                }
                scroll.automaticallyAdjustsScrollIndicatorInsets = !locked
                return
            }
            ancestor = current.superview
        }
    }
}
// MARK: - live-keyboard-layout-end

private struct DYLiveViewportReader: UIViewRepresentable {
    final class Reference {
        weak var view: Viewport?
    }

    let reference: Reference
    let onLayout: () -> Void

    func makeUIView(context: Context) -> Viewport {
        let view = Viewport()
        view.isUserInteractionEnabled = false
        reference.view = view
        return view
    }

    func updateUIView(_ view: Viewport, context: Context) {
        view.onLayout = onLayout
        view.reportLayout()
    }

    static func dismantleUIView(_ view: Viewport, coordinator: ()) {
        view.onLayout = nil
    }

    final class Viewport: UIView {
        var onLayout: (() -> Void)?
        private var reportPending = false

        override func layoutSubviews() {
            super.layoutSubviews()
            reportLayout()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            reportLayout()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportLayout()
        }

        func reportLayout() {
            guard !reportPending else { return }
            reportPending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reportPending = false
                self.onLayout?()
            }
        }
    }
}

private struct DYLiveCategories: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    let selection: DYLiveZone?
    let onSelect: (DYLiveZone?) -> Void
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130))], spacing: 14) {
                    ForEach([nil] + DYLiveZone.all.map(Optional.some), id: \.self) { zone in
                        Button { onSelect(zone) } label: {
                            HStack {
                                Text(zone?.name ?? "推荐直播").font(.subheadline)
                                if selection == zone { Image(systemName: "checkmark").font(.caption) }
                            }
                            .frame(maxWidth: .infinity).frame(height: 46)
                            .foregroundStyle(Color.primary)
                            .ddGlassCapsule()
                        }.buttonStyle(.plain)
                    }
                }.padding(20)
            }
            .navigationTitle("直播分类").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("live.categories.close")
                }
            }
        }
    }
}

@MainActor
private final class DYFollowLiveList: ObservableObject {
    enum Phase: Equatable {
        case idle, loading, ready, empty, notLoggedIn, failed, decodeFailed, filtered
    }

    @Published var rooms: [DYLiveRoom] = []
    @Published private(set) var phase: Phase = .idle
    @Published var resolvingID: String?
    @Published var selectionMessage: String?
    private var token = UUID()
    private var task: Task<Void, Never>?
    private var resolveTask: Task<Void, Never>?
    private var selection = DYFollowSelection()
    private var didRetryStale = false

    func reload(_ bridge: DouyinBridge, refresh: Bool = false) {
        task?.cancel()
        resolveTask?.cancel()
        selection.cancel()
        resolvingID = selection.resolvingID
        selectionMessage = nil
        let token = UUID()
        self.token = token
        #if DEBUG
        if let mocked = Self.mocked() {
            rooms = mocked.rooms
            phase = mocked.phase
            return
        }
        #endif
        phase = .loading
        let started = ProcessInfo.processInfo.systemUptime
        task = Task {
            let result = await bridge.followLiveResult(ignoreCache: refresh)
            guard !Task.isCancelled, token == self.token else { return }
            if result.stale {
                guard !didRetryStale else {
                    rooms = []
                    phase = .failed
                    return
                }
                didRetryStale = true
                reload(bridge)
                return
            }
            didRetryStale = false
            switch result.kind {
            case .rooms where !result.items.isEmpty:
                rooms = result.items
                phase = .ready
            case .nobodyLive:
                rooms = []
                phase = .empty
            case .notLoggedIn:
                rooms = []
                phase = .notLoggedIn
            case .filtered:
                rooms = []
                phase = .filtered
            case .requestFailed:
                rooms = []
                phase = .failed
            case .rooms, .decodeFailed, .unexpectedShape:
                rooms = []
                phase = .decodeFailed
            }
            let elapsed = String(format: "%.3f", ProcessInfo.processInfo.systemUptime - started)
            DYLiveModel.log("DDFOLLOWLIST phase=\(self.phase) n=\(self.rooms.count) elapsed=\(elapsed) cache=\(result.fromCache ? 1 : 0) listRequests=\(result.fromCache ? 0 : 1) detailRequests=0")
        }
    }

    func pick(_ room: DYLiveRoom, bridge: DouyinBridge, open: @escaping (DYLiveRoom) -> Void) {
        resolveTask?.cancel()
        selectionMessage = nil
        let ticket = selection.begin(roomID: room.id, webRid: room.webRid, hasStream: !room.liveStreams.isEmpty)
        resolvingID = selection.resolvingID
        guard room.liveStreams.isEmpty else {
            guard selection.isCurrent(roomID: room.id, token: ticket) else { return }
            DYLiveModel.log("DDFOLLOWPLAY outcome=ready reused=1 detailRequests=0 elapsed=0.000")
            open(room)
            return
        }
        guard !room.webRid.isEmpty else {
            selectionMessage = DYFollowSelectionFailure.unavailable.message
            return
        }
        selection.startResolving(roomID: room.id)
        resolvingID = selection.resolvingID
        let started = ProcessInfo.processInfo.systemUptime
        resolveTask = Task {
            let result = await bridge.resolveFollowRoom(webRid: room.webRid)
            guard selection.complete(roomID: room.id, token: ticket) else { return }
            resolvingID = selection.resolvingID
            guard !Task.isCancelled else { return }
            let elapsed = String(format: "%.3f", ProcessInfo.processInfo.systemUptime - started)
            if result.stale { return }
            if result.kind == .notLoggedIn {
                DYLiveModel.log("DDFOLLOWPLAY outcome=notLoggedIn reused=0 detailRequests=1 elapsed=\(elapsed)")
                rooms = []
                phase = .notLoggedIn
                return
            }
            if result.kind == .rooms, let resolved = result.items.first, !resolved.liveStreams.isEmpty {
                DYLiveModel.log("DDFOLLOWPLAY outcome=ready reused=0 detailRequests=1 elapsed=\(elapsed)")
                open(DYLiveRoom(playback: resolved, fallback: room))
                return
            }
            let failure = DYFollowSelectionFailure.from(kind: result.kind, hasPlayableRoom: false) ?? .unavailable
            DYLiveModel.log("DDFOLLOWPLAY outcome=\(failure) reused=0 detailRequests=1 elapsed=\(elapsed)")
            selectionMessage = failure.message
        }
    }

    func cancel() {
        task?.cancel()
        resolveTask?.cancel()
        selection.cancel()
        token = UUID()
        resolvingID = selection.resolvingID
    }

    #if DEBUG
    private static func mocked() -> (phase: Phase, rooms: [DYLiveRoom])? {
        switch ProcessInfo.processInfo.environment["DOUDUO_FOLLOWMOCK"] {
        case "rooms": return (.ready, DYLiveRoom.debugFollowed())
        case "empty": return (.empty, [])
        case "login": return (.notLoggedIn, [])
        case "failed": return (.failed, [])
        case "decode": return (.decodeFailed, [])
        case "filtered": return (.filtered, [])
        default: return nil
        }
    }
    #endif
}

// MARK: - follow-live-sheet-layout
enum DYFollowLiveSheetLayout {
    static let minimumTap: CGFloat = 44
    static let ringWidth: CGFloat = 2
    static let expandedContentWidth: CGFloat = 520
    static let navigationChrome: CGFloat = 64
    static let bottomAllowance: CGFloat = 36
    static let messageHeight: CGFloat = 44

    static func avatarSide(regularWidth: Bool) -> CGFloat { regularWidth ? 64 : 56 }
    static func rowSpacing(regularWidth: Bool) -> CGFloat { regularWidth ? 12 : 6 }
    static func rowVerticalPadding(regularWidth: Bool) -> CGFloat { regularWidth ? 8 : 6 }
    static let listVerticalPadding: CGFloat = 8
    static func maximumSheetHeight(regularWidth: Bool) -> CGFloat { regularWidth ? 640 : 520 }

    static func contentMaxWidth(regularWidth: Bool) -> CGFloat {
        regularWidth ? expandedContentWidth : .infinity
    }

    static func rowHeight(regularWidth: Bool) -> CGFloat {
        let avatar = avatarSide(regularWidth: regularWidth) + ringWidth * 2
        let padded = avatar + rowVerticalPadding(regularWidth: regularWidth) * 2
        return max(padded, minimumTap)
    }

    /// 按行数估算 sheet 高度，并限制在一屏可放下的上限内。人少时不拉高，人多时只让列表滚动。
    static func sheetHeight(rowCount: Int, regularWidth: Bool, showsMessage: Bool) -> CGFloat {
        let maximum = maximumSheetHeight(regularWidth: regularWidth)
        let message = showsMessage ? messageHeight : 0
        guard rowCount > 0 else {
            return min(navigationChrome + bottomAllowance + 168 + message, maximum)
        }
        let spacing = rowSpacing(regularWidth: regularWidth)
        let rows = CGFloat(rowCount) * rowHeight(regularWidth: regularWidth)
        let gaps = CGFloat(rowCount - 1) * spacing
        let raw = navigationChrome + bottomAllowance + message + rows + gaps + listVerticalPadding * 2
        return min(max(raw, navigationChrome + minimumTap), maximum)
    }
}
// MARK: - follow-live-sheet-layout-end

private struct DYFollowLiveSheet: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var hSize
    @ObservedObject var bridge: DouyinBridge
    let onPick: (DYLiveRoom) -> Void
    let onLogin: () -> Void
    @StateObject private var model = DYFollowLiveList()
    @State private var foldActive = false
    private var foreground: Color { Color.primary }
    private var secondary: Color { Color.secondary }
    private var regularWidth: Bool { hSize == .regular && !foldActive }
    private var sheetDetent: CGFloat {
        DYFollowLiveSheetLayout.sheetHeight(
            rowCount: model.phase == .ready ? model.rooms.count : 0,
            regularWidth: regularWidth,
            showsMessage: model.selectionMessage != nil)
    }

    var body: some View {
        NavigationStack {
            Group {
                switch model.phase {
                case .idle, .loading:
                    ProgressView("加载我的关注…").tint(foreground)
                case .ready:
                    VStack(alignment: .leading, spacing: 0) {
                        if let message = model.selectionMessage {
                            Text(message)
                                .font(.footnote)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                                .padding(.top, 8)
                                .accessibilityIdentifier("live.follow.selection")
                        }
                        list
                    }
                case .empty:
                    notice("关注的人现在没有在直播", id: "live.follow.empty", action: "刷新") { model.reload(bridge, refresh: true) }
                case .notLoggedIn:
                    notice("抖音未登录，登录后才能看到关注的直播", id: "live.follow.login", action: "网页版 / 登录", actionID: "live.follow.login.button", onLogin)
                case .failed:
                    notice("我的关注加载失败", id: "live.follow.failed", action: "重试") { model.reload(bridge, refresh: true) }
                case .decodeFailed:
                    notice("直播数据无法解析", id: "live.follow.decode", action: "重试") { model.reload(bridge, refresh: true) }
                case .filtered:
                    notice("关注的人正在直播，但暂时没有可播放的线路", id: "live.follow.filtered", action: "重试") { model.reload(bridge, refresh: true) }
                }
            }
            .frame(maxWidth: DYFollowLiveSheetLayout.contentMaxWidth(regularWidth: regularWidth), maxHeight: .infinity, alignment: .top)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .foregroundStyle(foreground)
            .navigationTitle("我的关注")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("刷新") { model.reload(bridge, refresh: true) }
                        .disabled(model.phase == .loading)
                        .accessibilityIdentifier("live.follow.refresh")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("live.follow.close")
                }
            }
        }
        .background {
            DYFollowFoldReader { foldActive = $0 }
        }
        .background(Color.ddBackground.ignoresSafeArea())
        .presentationDetents([.height(sheetDetent)])
        .presentationBackground(Color.ddBackground)
        .presentationDragIndicator(.visible)

        .task { model.reload(bridge) }
        .onChange(of: bridge.followSession) { _, _ in
            model.rooms = []
            model.reload(bridge)
        }
        .onDisappear { model.cancel() }
    }

    @Environment(\.dismiss) private var dismiss

    private var list: some View {
        let side = DYFollowLiveSheetLayout.avatarSide(regularWidth: regularWidth)
        return ScrollView {
            LazyVStack(spacing: DYFollowLiveSheetLayout.rowSpacing(regularWidth: regularWidth)) {
                ForEach(model.rooms) { room in
                    Button { model.pick(room, bridge: bridge, open: onPick) } label: {
                        HStack(spacing: 12) {
                            liveAvatar(room, side: side)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(room.owner.isEmpty ? "未命名主播" : room.owner)
                                    .font(.body.weight(.semibold))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                HStack(spacing: 8) {
                                    Text("直播中")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(Color.primary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(theme.status.danger.color(for: scheme)))
                                    if !room.viewers.isEmpty {
                                        Text("\(room.viewers) 在看")
                                            .font(.subheadline)
                                            .foregroundStyle(secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            Spacer(minLength: 8)
                            if model.resolvingID == room.id {
                                ProgressView().controlSize(.small).tint(foreground)
                            } else {
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(secondary.opacity(0.75))
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, DYFollowLiveSheetLayout.rowVerticalPadding(regularWidth: regularWidth))
                        .frame(maxWidth: .infinity, minHeight: DYFollowLiveSheetLayout.minimumTap, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("live.follow.room.\(room.id)")
                    .accessibilityLabel(rowLabel(room))
                }
            }
            .padding(.vertical, DYFollowLiveSheetLayout.listVerticalPadding)
        }
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityIdentifier("live.follow.list")
    }

    private func rowLabel(_ room: DYLiveRoom) -> String {
        let name = room.owner.isEmpty ? "未命名主播" : room.owner
        if room.viewers.isEmpty { return "\(name)，直播中" }
        return "\(name)，直播中，\(room.viewers) 在看"
    }

    private func liveAvatar(_ room: DYLiveRoom, side: CGFloat) -> some View {
        CachedAsyncImage(url: room.avatar.flatMap(URL.init(string:))) { $0.resizable().scaledToFill() }
            placeholder: { theme.media.chromeFill.color(for: scheme) }
            .frame(width: side, height: side)
            .clipShape(Circle())
            .padding(DYFollowLiveSheetLayout.ringWidth)
            .overlay(Circle().stroke(theme.status.danger.color(for: scheme), lineWidth: DYFollowLiveSheetLayout.ringWidth))
    }

    private func notice(_ text: String, id: String, action: String, actionID: String? = nil, _ run: @escaping () -> Void) -> some View {
        VStack(spacing: 16) {
            Text(text).font(.footnote).multilineTextAlignment(.center).accessibilityIdentifier(id)
            Button(action, action: run)
                .buttonStyle(.bordered)
                .accessibilityIdentifier(actionID ?? "\(id).action")
        }
        .padding(24)
    }
}

private struct DYFollowFoldReader: View {
    var onChange: (Bool) -> Void

    var body: some View {
        GeometryReader { geo in
            let active = DYDuoMetrics.foldIsActive(geo)
            Color.clear
                .onAppear { onChange(active) }
                .onChange(of: active) { _, value in onChange(value) }
        }
        .allowsHitTesting(false)
    }
}

#if DEBUG
extension DYLiveRoom {
    static func debugRoom(_ id: String, owner: String, title: String, viewers: String) -> DYLiveRoom {
        DYLiveRoom(id: id, webRid: id, title: title, owner: owner, avatar: nil, cover: nil, viewers: viewers,
                   hls: ["HD1": "https://example.com/\(id).m3u8"], portrait: true, def: "HD1")
    }

    static func debugFeed() -> [DYLiveRoom] {
        [debugRoom("rec-a", owner: "推荐甲", title: "推荐直播甲", viewers: "10"),
         debugRoom("rec-b", owner: "推荐乙", title: "推荐直播乙", viewers: "20")]
    }

    static func debugFollowed() -> [DYLiveRoom] {
        [debugRoom("fol-a", owner: "关注甲", title: "关注直播甲", viewers: "30"),
         debugRoom("fol-b", owner: "关注乙", title: "关注直播乙", viewers: "")]
    }
}
#endif
