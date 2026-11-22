#if DEBUG
import Combine
import Darwin
import Dispatch
import Foundation
import Network
import UIKit
import VLCKitSPM

// Keep the full libvlc_media_stats_t layout, including the counters we do not log.
private struct DYLibVLCMediaStats {
    var i_read_bytes: Int32 = 0
    var f_input_bitrate: Float = 0
    var i_demux_read_bytes: Int32 = 0
    var f_demux_bitrate: Float = 0
    var i_demux_corrupted: Int32 = 0
    var i_demux_discontinuity: Int32 = 0
    var i_decoded_video: Int32 = 0
    var i_decoded_audio: Int32 = 0
    var i_displayed_pictures: Int32 = 0
    var i_lost_pictures: Int32 = 0
    var i_played_abuffers: Int32 = 0
    var i_lost_abuffers: Int32 = 0
    var i_sent_packets: Int32 = 0
    var i_sent_bytes: Int32 = 0
    var f_send_bitrate: Float = 0

    static var matchesCLayout: Bool {
        let fields: [PartialKeyPath<Self>] = [
            \.i_read_bytes, \.f_input_bitrate, \.i_demux_read_bytes, \.f_demux_bitrate,
            \.i_demux_corrupted, \.i_demux_discontinuity, \.i_decoded_video, \.i_decoded_audio,
            \.i_displayed_pictures, \.i_lost_pictures, \.i_played_abuffers, \.i_lost_abuffers,
            \.i_sent_packets, \.i_sent_bytes, \.f_send_bitrate,
        ]
        return MemoryLayout<Self>.size == 60 && MemoryLayout<Self>.stride == 60
            && MemoryLayout<Self>.alignment == 4
            && fields.enumerated().allSatisfy { index, field in
                MemoryLayout<Self>.offset(of: field) == index * 4
            }
    }
}

private enum DYLiveStallStats {
    private typealias Descriptor = @convention(c) (AnyObject, Selector) -> UnsafeMutableRawPointer?
    // Swift requires a raw pointer in the C function type for a Swift-defined struct.
    private typealias GetStats = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32
    private static let descriptorSelector = NSSelectorFromString("libVLCMediaDescriptor")
    private static let getStats: GetStats? = {
        guard DYLibVLCMediaStats.matchesCLayout,
              let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "libvlc_media_get_stats") else { return nil }
        return unsafeBitCast(symbol, to: GetStats.self)
    }()
    private static let unavailable = "readBytes=- demuxReadBytes=- inputBitrate=- demuxBitrate=- "
        + "decodedVideo=- displayedPictures=- lostPictures=- lostAudioBuffers=-"

    static func missing(_ status: String = "unknown", cost: UInt64 = 0) -> String {
        "stats=\(status) \(unavailable) cost=\(cost)"
    }

    static func fields(for media: VLCMedia?) -> String {
        guard let media, let getStats, media.responds(to: descriptorSelector) else { return missing() }
        let implementation: IMP? = media.method(for: descriptorSelector)
        guard let implementation else { return missing() }
        let descriptor = unsafeBitCast(implementation, to: Descriptor.self)
        return withExtendedLifetime(media) {
            guard let handle = descriptor(media, descriptorSelector) else { return missing() }
            var counters = DYLibVLCMediaStats()
            let start = DispatchTime.now().uptimeNanoseconds
            let result = withUnsafeMutablePointer(to: &counters) { getStats(handle, UnsafeMutableRawPointer($0)) }
            let cost = (DispatchTime.now().uptimeNanoseconds - start) / 1000
            guard result != 0 else { return missing(cost: cost) }
            return "stats=ok readBytes=\(counters.i_read_bytes) demuxReadBytes=\(counters.i_demux_read_bytes) "
                + "inputBitrate=\(counters.f_input_bitrate) demuxBitrate=\(counters.f_demux_bitrate) "
                + "decodedVideo=\(counters.i_decoded_video) displayedPictures=\(counters.i_displayed_pictures) "
                + "lostPictures=\(counters.i_lost_pictures) lostAudioBuffers=\(counters.i_lost_abuffers) cost=\(cost)"
        }
    }
}

// The worker owns the media wrapper for the entire native call. It never touches the player.
private struct DYLiveStallMediaHold: @unchecked Sendable {
    let media: VLCMedia
}

private final class DYLiveStallLog: @unchecked Sendable {
    static let shared = DYLiveStallLog()
    private let runID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private let queue = DispatchQueue(label: "DouDuo.liveStall.log", qos: .utility)
    private let limit: UInt64 = 20 * 1024 * 1024
    // File state is confined to queue.
    private var handle: FileHandle?
    private var size: UInt64 = 0
    private var closed = false

    private init() {
        let wall = Date()
        let uptime = Self.uptime
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        queue.async {
            let stamp = ISO8601DateFormatter().string(from: wall)
            self.write(t: uptime, fields: "ev=run wall=\(stamp) app=\(version) build=\(build) exp=\(Self.experimentTag)")
        }
    }

    static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Active DEBUG playback experiment switches, so each run file records what it measured.
    private static var experimentTag: String {
        let env = ProcessInfo.processInfo.environment
        let keys = ["DOUDUO_LIVE_HLS_CACHE": "cache", "DOUDUO_LIVE_HLS_LIVEDELAY": "livedelay",
                    "DOUDUO_LIVE_HLS_MAXBUFFER": "maxbuffer", "DOUDUO_LIVE_REPLACE_LEGACY": "legacy",
                    "DOUDUO_LIVE_NO_PIP_PREP": "nopip", "DOUDUO_LIVE_CLOCK_JITTER": "jitter"]
        let parts = keys.sorted { $0.value < $1.value }.compactMap { key, name in env[key].map { "\(name):\($0)" } }
        return parts.isEmpty ? "none" : parts.joined(separator: ",")
    }

    static func event(_ fields: String) { shared.append(fields) }

    func append(t: TimeInterval = uptime, _ fields: String) {
        queue.async { self.write(t: t, fields: fields) }
    }

    private func write(t: TimeInterval, fields: String) {
        guard !closed else { return }
        let prefix = "LS1 run=\(runID) t=\(Int64(t * 1000)) "
        let record = Data("\(prefix)\(fields)\n".utf8)
        let cap = Data("\(prefix)ev=cap\n".utf8)
        do {
            if handle == nil {
                try open()
            }
            guard let handle else { return }
            if size + UInt64(record.count + cap.count) > limit {
                try handle.write(contentsOf: cap)
                close()
            } else {
                try handle.write(contentsOf: record)
                size += UInt64(record.count)
            }
        } catch {
            close()
        }
    }

    private func open() throws {
        let files = FileManager.default
        let folder = try files.url(for: .documentDirectory, in: .userDomainMask,
                                   appropriateFor: nil, create: true)
        let url = folder.appendingPathComponent("ddlivestat.txt")
        if files.fileExists(atPath: url.path) {
            let file = try FileHandle(forUpdating: url)
            handle = file
            size = try file.seekToEnd()
            let marker = Data(" ev=cap\n".utf8)
            var capped = size >= limit
            if !capped, size >= UInt64(marker.count) {
                try file.seek(toOffset: size - UInt64(marker.count))
                capped = try file.read(upToCount: marker.count) == marker
            }
            if !capped {
                try file.seek(toOffset: size)
                return
            }
            try file.close()
            handle = nil
            let previous = folder.appendingPathComponent("ddlivestat.prev.txt")
            if files.fileExists(atPath: previous.path) { try files.removeItem(at: previous) }
            try files.moveItem(at: url, to: previous)
        }
        try Data().write(to: url)
        handle = try FileHandle(forWritingTo: url)
        size = 0
    }

    private func close() {
        closed = true
        try? handle?.close()
        handle = nil
        Task { @MainActor in DYLiveStallProbe.logDidStop() }
    }
}

struct DYLiveStallEligibility {
    let active: Bool
    let visible: Bool
    let sameRoom: Bool
    let cover: Bool
    let pip: DYLivePiPPhase
    let pipStarting: Bool
    let paused: Bool
    let interrupted: Bool
    let suspended: Bool
    let browsing: Bool
    let entered: Bool

    var permitsRetry: Bool {
        active && visible && sameRoom && !cover && pip != .takenOver && !pipStarting
            && !paused && !interrupted && !suspended && !browsing
    }

    var fields: String {
        "active=\(active.bit) visible=\(visible.bit) sameRoom=\(sameRoom.bit) cover=\(cover.bit) "
            + "pip=\(pip) pipStarting=\(pipStarting.bit) paused=\(paused.bit) interrupted=\(interrupted.bit) "
            + "suspended=\(suspended.bit) browsing=\(browsing.bit) entered=\(entered.bit)"
    }
}

private extension Bool {
    var bit: Int { self ? 1 : 0 }
}

@MainActor
final class DYLiveStallProbe {
    nonisolated static let settingsKey = "debug_live_stall_autotest_v1"
    static let launchAutotest = ProcessInfo.processInfo.environment["DOUDUO_LIVE_STALL_AUTOTEST"] == "1"
    private static let launchRoomIndexSetting = ProcessInfo.processInfo.environment["DOUDUO_LIVE_STALL_ROOM_INDEX"]
    private static let launchRoomIndex = launchRoomIndexSetting.map { Int($0) ?? -1 } ?? 0
    private static let launchNavigationDeadline = DYLiveStallLog.uptime + 60
    private static var launchNavigationFinished = false
    private static var launchTarget: (owner: ObjectIdentifier, room: String)?
    private static var launchStarted = false
    private static var launchFirstFrameTask: Task<Void, Never>?
    private static var launchObservers: Set<AnyCancellable> = []
    private static let launchDisabled = PassthroughSubject<Void, Never>()
    static let launchSwitchEnded = PassthroughSubject<Void, Never>()
    static var launchSwitchOn: Bool { launchAutotest && (!launchNavigationFinished || launchTarget != nil) }
    private static let stepTimeout: TimeInterval = 40
    private static let qualities = ["SD1", "HD1", "FULL_HD1"]
    private static let knownQualities = Set(qualities + ["ORIGION", "SD2"])
    private static var attemptedRooms: Set<String> = []
    private static var nextAttempt = 0
    private static var batteryUsers = 0
    private static var previousBatteryMonitoring = false
    private static let statsQueue = DispatchQueue(label: "DouDuo.liveStall.stats", qos: .utility)
    private static var statsInFlight = false
    private static var logAvailable = true
    private static let logStopped = PassthroughSubject<Void, Never>()
    private static var idleTimerOwners: Set<UUID> = []
    private static var previousIdleTimerDisabled = false
    private static var network = "unknown"
    /// Cumulative bytes received on cellular (pdp_ip*) interfaces, device-wide; compare per-second deltas with
    /// demuxReadBytes to tell "radio delivers less than the stream needs" from "VLC is not requesting data".
    private static var cellularRxBytes: String {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return "-" }
        defer { freeifaddrs(head) }
        var total: UInt64 = 0
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                  String(cString: entry.pointee.ifa_name).hasPrefix("pdp_ip"),
                  let data = entry.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) else { continue }
            total += UInt64(data.pointee.ifi_ibytes)
        }
        return String(total)
    }
    private static let monitor: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let label: String
            if path.status != .satisfied { label = "none" }
            else if path.usesInterfaceType(.wifi) { label = "wifi" }
            else if path.usesInterfaceType(.cellular) { label = "cell" }
            else if path.usesInterfaceType(.wiredEthernet) { label = "wired" }
            else { label = "other" }
            Task { @MainActor in network = label }
        }
        monitor.start(queue: DispatchQueue(label: "DouDuo.liveStall.network", qos: .utility))
        return monitor
    }()

    private weak var model: DYLiveModel?
    private var task: Task<Void, Never>?
    private var samplingEpoch = UUID()
    private var attempt = 0
    private weak var lastPlayer: VLCMediaPlayer?
    private weak var lastMedia: VLCMedia?
    private var playerID: ObjectIdentifier?
    private var mediaID: ObjectIdentifier?
    private var lastLoadID = 0
    private var quality = "unknown"
    private var sourceProtocol = "unknown"
    private let idleTimerOwner = UUID()
    private var lastFrameAttempt: Int?
    private var assignedGeneration: UUID?
    private var assignedAttempt: Int?
    private var logObserver: AnyCancellable?
    private var deferredRestore: (room: String, generation: UUID)?
    private var observers: Set<AnyCancellable> = []
    private let playlistProbe = DYLiveHLSPlaylistProbe()

    private struct Test {
        let room: String
        var remaining: ArraySlice<String>
        var target = ""
        var assignmentDeadline: TimeInterval = 0
        var mediaDeadline: TimeInterval?
        var deadline: TimeInterval { mediaDeadline ?? assignmentDeadline }
        var firstFrame: (attempt: Int, generation: UUID, at: TimeInterval)?
        var failed = false
    }
    private var test: Test?

    static func startRun() { _ = DYLiveStallLog.shared }

    static func logDidStop() {
        logAvailable = false
        if launchSwitchOn && !launchStarted { finishLaunch() }
        logStopped.send()
    }

    static func disableLaunchAutotest() {
        guard launchSwitchOn else { return }
        let started = launchStarted
        finishLaunch()
        launchDisabled.send()
        if !started { DYLiveStallLog.shared.append("ev=autotest-abort reason=disabled") }
    }

    private static func finishLaunch() {
        launchNavigationFinished = true
        launchTarget = nil
        clearLaunchFirstFrameDeadline()
        launchObservers.removeAll()
        launchSwitchEnded.send()
    }

    static func navigateToTestRoom(model: DYLiveModel, showLive: () -> Void) async {
        guard launchAutotest else { return }
        let deadline = launchNavigationDeadline
        var showedLive = false
        while !Task.isCancelled, logAvailable, !launchNavigationFinished, DYLiveStallLog.uptime < deadline {
            let eligibility = model.stallEligibility
            if eligibility.active {
                if !showedLive {
                    showLive()
                    showedLive = true
                }
                if !model.loading, eligibility.visible, !eligibility.cover, DDPlayback.shared.appIsActive {
                    switch launchRoom(in: model.rooms) {
                    case .waiting:
                        break
                    case .outOfRange(let available):
                        finishLaunch()
                        DYLiveStallLog.shared.append("ev=autotest-abort reason=index-out-of-range available=\(available)")
                        return
                    case .selected(let room, let tiers):
                        launchNavigationFinished = true
                        model.noteVisibleRoom(room.id)
                        model.enterRoom()
                        bindLaunchTarget(model, room: room.id)
                        DYLiveStallLog.shared.append(
                            "ev=autotest-room index=\(launchRoomIndex) tiers=\(tiers.joined(separator: ","))")
                        return
                    }
                }
            }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        guard !Task.isCancelled, logAvailable, !launchNavigationFinished else { return }
        finishLaunch()
        DYLiveStallLog.shared.append("ev=autotest-abort reason=no-room")
    }

    private enum LaunchRoom {
        case waiting, outOfRange(Int), selected(DYLiveRoom, [String])
    }

    private static func launchRoom(in rooms: [DYLiveRoom]) -> LaunchRoom {
        guard !rooms.isEmpty else { return .waiting }
        let candidates = rooms.map { room in
            let available = Set(room.liveStreams.map(\.quality))
            return (room: room, tiers: qualities.filter(available.contains))
        }
        let complete = candidates.filter { $0.tiers.count == qualities.count }
        if complete.indices.contains(launchRoomIndex) {
            let selected = complete[launchRoomIndex]
            return .selected(selected.room, selected.tiers)
        }
        guard launchRoomIndexSetting == nil, complete.isEmpty else { return .outOfRange(complete.count) }
        let mostTiers = candidates.map { $0.tiers.count }.max() ?? 0
        guard mostTiers > 0, let best = candidates.first(where: { $0.tiers.count == mostTiers }) else { return .waiting }
        return .selected(best.room, best.tiers)
    }

    private static func bindLaunchTarget(_ model: DYLiveModel, room: String) {
        let owner = ObjectIdentifier(model)
        launchTarget = (owner, room)
        model.$currentID.dropFirst().sink { current in
            if current != room { cancelPendingLaunch(owner, reason: "room-changed") }
        }.store(in: &launchObservers)
        model.$entered.dropFirst().sink { entered in
            if !entered { cancelPendingLaunch(owner, reason: "left-room") }
        }.store(in: &launchObservers)
        guard !model.ready || !model.stallEligibility.sameRoom else { return }
        launchFirstFrameTask = Task { @MainActor [weak model] in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            if let model { abortLaunchWithoutFirstFrame(model) }
        }
    }

    private static func clearLaunchFirstFrameDeadline() {
        launchFirstFrameTask?.cancel()
        launchFirstFrameTask = nil
    }

    private static func abortLaunchWithoutFirstFrame(_ model: DYLiveModel) {
        let owner = ObjectIdentifier(model)
        guard launchFirstFrameTask != nil, !launchStarted,
              launchTarget?.owner == owner, launchTarget?.room == model.currentID else { return }
        model.quality = model.stallSavedQuality
        cancelPendingLaunch(owner, reason: "no-first-frame")
    }

    private static func cancelPendingLaunch(_ owner: ObjectIdentifier, reason: String) {
        guard !launchStarted, launchTarget?.owner == owner else { return }
        finishLaunch()
        DYLiveStallLog.shared.append("ev=autotest-abort reason=\(reason)")
    }

    init(model: DYLiveModel) {
        self.model = model
        logObserver = Self.logStopped.sink { [weak self] in
            self?.abort("log-closed", deferReload: true)
            self?.stopSampling()
            self?.restoreIfPossible()
        }
    }

    deinit {
        task?.cancel()
        if test != nil {
            let owner = idleTimerOwner
            Task { @MainActor in Self.releaseIdleTimer(owner) }
        }
    }

    private func holdIdleTimer() {
        if Self.idleTimerOwners.isEmpty {
            Self.previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        }
        Self.idleTimerOwners.insert(idleTimerOwner)
    }

    private static func releaseIdleTimer(_ owner: UUID) {
        guard idleTimerOwners.remove(owner) != nil, idleTimerOwners.isEmpty else { return }
        UIApplication.shared.isIdleTimerDisabled = previousIdleTimerDisabled
    }

    func startSampling() {
        guard task == nil, Self.logAvailable else { return }
        _ = Self.monitor
        task = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            if Self.batteryUsers == 0 {
                Self.previousBatteryMonitoring = UIDevice.current.isBatteryMonitoringEnabled
                UIDevice.current.isBatteryMonitoringEnabled = true
            }
            Self.batteryUsers += 1
            defer {
                Self.batteryUsers -= 1
                if Self.batteryUsers == 0 {
                    UIDevice.current.isBatteryMonitoringEnabled = Self.previousBatteryMonitoring
                }
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled, self?.tick() == true else { return }
            }
        }
    }

    func stopSampling() {
        task?.cancel()
        task = nil
        samplingEpoch = UUID()
    }

    func mediaAssigned(generation: UUID, quality: String, isFLV: Bool) {
        // Reset a deferred restore if the normal playback path already opened the saved quality.
        if deferredRestore?.generation != generation { deferredRestore = nil }
        self.quality = Self.knownQualities.contains(quality) ? quality : "unknown"
        sourceProtocol = isFLV ? "FLV" : "HLS"
        updateAttempt()
        assignedGeneration = generation
        assignedAttempt = attempt
        resetObsoleteFrame(generation: generation)
        let now = DYLiveStallLog.uptime
        if var test, !test.failed, test.target == quality, test.mediaDeadline == nil,
           now < test.assignmentDeadline {
            test.mediaDeadline = now + Self.stepTimeout
            self.test = test
        }
        startSampling()
    }

    func firstFrame() {
        guard let model, !model.vlc.stallSwitching, assignedGeneration == model.streamGeneration else { return }
        updateAttempt()
        // 模型的首帧已按代次校验过；同一代次里 VLC 真正装上媒体可能晚于 onMediaAssigned，
        // 那时 attempt 已经 +1。以首帧时的媒体为准，不能因此把首帧丢掉（真机 2026-11-21：测档一直不开始）。
        assignedAttempt = attempt
        startSampling()
        if Self.launchTarget?.owner == ObjectIdentifier(model),
           Self.launchTarget?.room == model.currentID, model.stallEligibility.sameRoom {
            Self.clearLaunchFirstFrameDeadline()
        }
        let now = DYLiveStallLog.uptime
        lastFrameAttempt = attempt
        if var test, !test.failed, test.target == quality, test.firstFrame == nil,
           let deadline = test.mediaDeadline, now <= deadline {
            test.firstFrame = (attempt, model.streamGeneration, now)
            self.test = test
            DYLiveStallLog.shared.append(t: now, "ev=autotest-first-frame q=\(quality)")
        }
    }

    func event(_ name: String, detail: String? = nil) {
        updateAttempt()
        let suffix = detail.map { " \($0)" } ?? ""
        DYLiveStallLog.shared.append("attempt=\(attempt) load=\(lastLoadID) ev=\(name)\(suffix)")
    }

    func sourceEnded() {
        guard let model, !model.vlc.stallSwitching, assignedGeneration == model.streamGeneration else { return }
        updateAttempt()
        guard assignedAttempt == attempt else { return }
        event("ended")
        // The VLC notification identifies the player, so it can arrive from a retired media.
        // Keep the assignment and step frame intact for the current media's progress and tick.
        if test == nil, !canStartAfterInitialFailure(model) { stopSampling() }
    }

    func sourceStopped(reason: String? = nil) {
        let awaitsAutotest = model.map(canStartAfterInitialFailure) == true
        if reason == "exhausted", let model, model.stallEligibility.sameRoom, !awaitsAutotest {
            Self.abortLaunchWithoutFirstFrame(model)
        }
        assignedGeneration = nil
        assignedAttempt = nil
        lastFrameAttempt = nil
        guard test != nil else {
            if !awaitsAutotest { stopSampling() }
            return
        }
        if let reason { failStep(reason: reason) }
    }

    private func failStep(reason: String) {
        guard var test, !test.failed else { return }
        test.failed = true
        self.test = test
        DYLiveStallLog.shared.append("ev=autotest-step-failed q=\(test.target) reason=\(reason)")
    }

    func playbackStopped() {
        if let model { Self.cancelPendingLaunch(ObjectIdentifier(model), reason: "left-room") }
        abort("left-room")
        deferredRestore = nil
        assignedGeneration = nil
        assignedAttempt = nil
        lastFrameAttempt = nil
        stopSampling()
    }

    func leftRoom() {
        abort("left-room", deferReload: true)
        // The existing preview can keep its source when exiting the full-screen room.
        // Restore it on the next main turn, after the model finishes its exit path.
        if deferredRestore != nil {
            Task { @MainActor [weak self] in self?.restoreIfPossible() }
        }
        stopSampling()
    }

    func enteringBackground(mediaStopped: Bool = false) {
        if let model { Self.cancelPendingLaunch(ObjectIdentifier(model), reason: "background") }
        abort("background", deferReload: true)
        if mediaStopped { stopSampling() }
    }

    func startingPiP() {
        if let model { Self.cancelPendingLaunch(ObjectIdentifier(model), reason: "pip") }
        abort("pip", deferReload: true)
    }

    func manualQuality() {
        if let model { Self.cancelPendingLaunch(ObjectIdentifier(model), reason: "manual-quality") }
        abort("manual-quality")
        deferredRestore = nil
    }

    private func updateAttempt() {
        let player = model?.vlc.mediaPlayer
        let media = player?.media
        let nextPlayer = player.map(ObjectIdentifier.init)
        let nextMedia = media.map(ObjectIdentifier.init)
        let nextLoad = model?.vlc.loadID ?? 0
        if lastLoadID != nextLoad || playerID != nextPlayer || mediaID != nextMedia
            || lastPlayer !== player || lastMedia !== media {
            Self.nextAttempt += 1
            attempt = Self.nextAttempt
            playerID = nextPlayer
            mediaID = nextMedia
            lastLoadID = nextLoad
            lastPlayer = player
            lastMedia = media
        }
    }

    private func tick() -> Bool {
        guard let model, Self.logAvailable else { return false }
        let now = DYLiveStallLog.uptime
        let eligibility = model.stallEligibility
        let switching = model.vlc.stallSwitching
        updateAttempt()
        let player = model.vlc.mediaPlayer
        let media = player?.media
        let state = player.map { Self.stateName($0.state) } ?? "unknown"
        let time = media == nil || switching ? nil : player?.time.value?.int64Value
        let mt = time.flatMap { $0 >= 0 ? String($0) : nil } ?? "-"
        let vout = !switching && player?.hasVideoOut == true
        let size = model.playbackVideoSize
        let battery = UIDevice.current.batteryLevel
        let bat = battery >= 0 ? String(battery) : "-"
        let fields = "attempt=\(attempt) load=\(lastLoadID) q=\(quality) proto=\(sourceProtocol) state=\(state) mt=\(mt) "
            + "vout=\(vout.bit) width=\(size.width) height=\(size.height) switching=\(switching.bit) "
            + "\(eligibility.fields) th=\(ProcessInfo.processInfo.thermalState.rawValue) bat=\(bat) net=\(Self.network) "
            + "retiring=\(model.vlc.retiringPlayers) layers=\(model.vlc.boundSurface?.subviews.count ?? -1) "
            + "cellRx=\(Self.cellularRxBytes) \(DYVLCLogCounter.fields) \(playlistProbe.fields)"
        if sourceProtocol == "HLS", !switching { playlistProbe.poll(url: media?.url, now: now) }
        sampleStats(media: switching ? nil : media, generation: model.streamGeneration, at: now, fields: fields)
        if !restoreIfPossible() {
            advanceTest(model: model, eligibility: eligibility, switching: switching, now: now)
        }
        return true
    }

    private func sampleStats(media: VLCMedia?, generation: UUID, at time: TimeInterval, fields: String) {
        guard let media else {
            DYLiveStallLog.shared.append(t: time, "\(fields) \(DYLiveStallStats.missing())")
            return
        }
        guard !Self.statsInFlight else {
            DYLiveStallLog.shared.append(t: time, "\(fields) \(DYLiveStallStats.missing("busy"))")
            return
        }
        Self.statsInFlight = true
        let heldMedia = DYLiveStallMediaHold(media: media)
        let sampledAttempt = attempt
        let epoch = samplingEpoch
        Self.statsQueue.async { [weak self] in
            let stats = DYLiveStallStats.fields(for: heldMedia.media)
            Task { @MainActor [weak self] in
                Self.statsInFlight = false
                guard let self, let model = self.model, Self.logAvailable, self.samplingEpoch == epoch,
                      model.streamGeneration == generation, !model.vlc.stallSwitching else { return }
                self.updateAttempt()
                guard self.attempt == sampledAttempt else { return }
                DYLiveStallLog.shared.append(t: time, "\(fields) \(stats)")
            }
        }
    }

    private static func stateName(_ state: VLCMediaPlayerState) -> String {
        switch state {
        case .stopped: return "stopped"
        case .opening: return "opening"
        case .buffering: return "buffering"
        case .ended: return "ended"
        case .error: return "error"
        case .playing: return "playing"
        case .paused: return "paused"
        case .esAdded: return "esAdded"
        @unknown default: return "unknown"
        }
    }

    private func advanceTest(model: DYLiveModel, eligibility: DYLiveStallEligibility,
                             switching: Bool, now: TimeInterval) {
        resetObsoleteFrame(generation: model.streamGeneration)
        if let test {
            if let reason = abortReason(model: model, eligibility: eligibility, room: test.room) {
                abort(reason, deferReload: reason != "room-changed")
                restoreIfPossible()
            } else if test.failed {
                if eligibility.permitsRetry { nextStep() }
            } else if let firstFrame = test.firstFrame {
                if now - firstFrame.at >= 120 && eligibility.permitsRetry && !switching {
                    if let state = model.vlc.mediaPlayer?.state, [.ended, .error, .stopped].contains(state) {
                        failStep(reason: Self.stateName(state))
                    }
                    nextStep()
                }
            } else if now >= test.deadline && eligibility.permitsRetry {
                DYLiveStallLog.shared.append("ev=autotest-step-timeout q=\(test.target)")
                nextStep()
            }
            return
        }
        guard deferredRestore == nil, eligibility.entered, eligibility.permitsRetry,
              !switching, (model.ready && lastFrameAttempt == attempt) || model.playbackError != nil,
              let room = model.currentID,
              !Self.attemptedRooms.contains(room), autotestEnabled(model, room: room) else { return }
        let available = Set(model.qualityOptions)
        let steps = Self.qualities.filter(available.contains)
        guard !steps.isEmpty else { return }
        Self.attemptedRooms.insert(room)
        if Self.launchAutotest {
            Self.launchStarted = true
            Self.clearLaunchFirstFrameDeadline()
        }
        test = Test(room: room, remaining: steps[...])
        holdIdleTimer()
        observeAbortSignals(model)
        DYLiveStallLog.shared.append("ev=autotest-begin")
        nextStep()
    }

    private func resetObsoleteFrame(generation: UUID) {
        guard var test, let frame = test.firstFrame,
              frame.generation != generation || frame.attempt != attempt else { return }
        test.firstFrame = nil
        // A tier that already started can establish a fresh frame after switching media.
        test.assignmentDeadline = DYLiveStallLog.uptime + Self.stepTimeout
        test.mediaDeadline = nil
        self.test = test
    }

    private func canStartAfterInitialFailure(_ model: DYLiveModel) -> Bool {
        let eligibility = model.stallEligibility
        guard eligibility.sameRoom, eligibility.entered, let room = model.currentID,
              !Self.attemptedRooms.contains(room), autotestEnabled(model, room: room) else { return false }
        return model.qualityOptions.contains(where: Self.qualities.contains)
    }

    private func autotestEnabled(_ model: DYLiveModel, room: String) -> Bool {
        if Self.launchAutotest {
            return Self.launchTarget?.owner == ObjectIdentifier(model) && Self.launchTarget?.room == room
        }
        return UserDefaults.standard.bool(forKey: Self.settingsKey)
    }

    private func observeAbortSignals(_ model: DYLiveModel) {
        model.$currentID.dropFirst().sink { [weak self] room in
            guard let self, let test = self.test, room != test.room else { return }
            self.abort("room-changed")
        }.store(in: &observers)
        model.$entered.dropFirst().sink { [weak self] entered in
            if !entered { self?.leftRoom() }
        }.store(in: &observers)
        var wasEnabledInSettings = UserDefaults.standard.bool(forKey: Self.settingsKey)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                let enabled = UserDefaults.standard.bool(forKey: Self.settingsKey)
                defer { wasEnabledInSettings = enabled }
                guard !enabled, !Self.launchAutotest || wasEnabledInSettings else { return }
                self?.abort("disabled", deferReload: true)
                self?.restoreIfPossible()
            }.store(in: &observers)
        if Self.launchAutotest {
            Self.launchDisabled.sink { [weak self] in
                self?.abort("disabled", deferReload: true)
                self?.restoreIfPossible()
            }.store(in: &observers)
        }
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.enteringBackground() }
            .store(in: &observers)
    }

    private func abortReason(model: DYLiveModel, eligibility: DYLiveStallEligibility, room: String) -> String? {
        if model.currentID != room { return "room-changed" }
        if !eligibility.entered || !eligibility.visible || eligibility.browsing { return "left-room" }
        if UIApplication.shared.applicationState == .background { return "background" }
        if eligibility.pipStarting || eligibility.pip == .takenOver { return "pip" }
        if !autotestEnabled(model, room: room) { return "disabled" }
        return nil
    }

    private func nextStep() {
        guard var test, let model else { return }
        guard let quality = test.remaining.popFirst() else {
            clearTest()
            DYLiveStallLog.shared.append("ev=autotest-end")
            model.quality = model.stallSavedQuality
            model.retry()
            return
        }
        test.target = quality
        test.assignmentDeadline = DYLiveStallLog.uptime + Self.stepTimeout
        test.mediaDeadline = nil
        test.firstFrame = nil
        test.failed = false
        self.test = test
        DYLiveStallLog.shared.append("ev=autotest-step q=\(quality)")
        model.quality = quality
        model.retry()
    }

    private func clearTest() {
        test = nil
        observers.removeAll()
        Self.releaseIdleTimer(idleTimerOwner)
        if Self.launchAutotest { Self.finishLaunch() }
    }

    private func abort(_ reason: String, deferReload: Bool = false) {
        guard let test, let model else { return }
        clearTest()
        DYLiveStallLog.shared.append("ev=autotest-abort reason=\(reason)")
        model.quality = model.stallSavedQuality
        if deferReload {
            deferredRestore = (test.room, model.streamGeneration)
        }
    }

    @discardableResult
    func restoreIfPossible() -> Bool {
        guard let pending = deferredRestore, let model else { return false }
        guard model.currentID == pending.room, model.streamGeneration == pending.generation else {
            deferredRestore = nil
            return false
        }
        guard model.stallEligibility.permitsRetry else { return false }
        model.retry()
        deferredRestore = nil
        return true
    }
}

/// Polls the live HLS media playlist (URL and segment names stay in memory, never logged) so stall samples show
/// whether the CDN playlist itself stopped advancing or VLC stopped reading while the playlist kept moving.
@MainActor
final class DYLiveHLSPlaylistProbe {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 8
        config.httpCookieStorage = nil
        return URLSession(configuration: config)
    }()
    private var url: URL?
    /// Media playlist actually polled: the source itself, or the first variant when the source is a master playlist.
    private var fetchURL: URL?
    private var master = ""
    private var inFlight = false
    private var lastFetch: TimeInterval = 0
    private var lastAdvance: TimeInterval?
    private var lastKey = ""
    private var generation = 0
    /// Uptime of the first media-playlist parse for this URL, and how many one-off segment timings were taken.
    private var mediaSince: TimeInterval?
    private var segmentTests = 0
    private(set) var fields = "pl=-"

    func poll(url: URL?, now: TimeInterval) {
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        if url != self.url {
            self.url = url
            fetchURL = url
            master = ""
            mediaSince = nil
            segmentTests = 0
            generation += 1
            inFlight = false
            lastFetch = 0
            lastAdvance = nil
            lastKey = ""
            fields = "pl=-"
        }
        guard !inFlight, now - lastFetch >= 2, let target = fetchURL else { return }
        inFlight = true
        lastFetch = now
        let gen = generation
        var request = URLRequest(url: target)
        for (key, value) in DYMedia.liveHeaders { request.setValue(value, forHTTPHeaderField: key) }
        Self.session.dataTask(with: request) { data, response, _ in
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let base = response?.url ?? target
            let text = data.flatMap { String(data: $0, encoding: .utf8) }
            let done = DYLiveStallLog.uptime
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                self.inFlight = false
                self.update(code: code, text: text, base: base, ms: Int((done - now) * 1000), at: done)
            }
        }.resume()
    }

    /// One timed download of the newest listed segment: separates "one connection is paced near the bitrate"
    /// from "the network can deliver a whole segment much faster than real time". Logs sizes and times only.
    private func timeSegment(_ segment: URL, listedDuration: Double) {
        var request = URLRequest(url: segment)
        for (key, value) in DYMedia.liveHeaders { request.setValue(value, forHTTPHeaderField: key) }
        let start = DYLiveStallLog.uptime
        let index = segmentTests
        Self.session.dataTask(with: request) { data, response, error in
            let ms = Int((DYLiveStallLog.uptime - start) * 1000)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let bytes = data?.count ?? 0
            let kbps = ms > 0 ? bytes * 8 / ms : 0
            let failed = error == nil ? "" : " error=\((error as NSError?)?.code ?? 0)"
            DYLiveStallLog.event("ev=segtest n=\(index) code=\(code) bytes=\(bytes) ms=\(ms) kbps=\(kbps) "
                + "segDur=\(String(format: "%.2f", listedDuration))\(failed)")
        }.resume()
    }

    private func update(code: Int, text: String?, base: URL, ms: Int, at time: TimeInterval) {
        guard let text, code == 200 else {
            fields = "pl=\(code)/\(ms) plAdv=\(lastAdvance.map { String(format: "%.1f", time - $0) } ?? "-")\(master)"
            return
        }
        if text.contains("#EXT-X-STREAM-INF") {
            // Master playlist: record the variant ladder VLC can choose from, then follow the first variant.
            var variants: [(bw: Int, res: String, uri: String)] = []
            var pending: (bw: Int, res: String)?
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("#EXT-X-STREAM-INF:") {
                    let attrs = line.dropFirst(18).split(separator: ",")
                    let bw = attrs.first { $0.hasPrefix("BANDWIDTH=") }.flatMap { Int($0.dropFirst(10)) } ?? 0
                    let res = attrs.first { $0.hasPrefix("RESOLUTION=") }.map { String($0.dropFirst(11)) } ?? "-"
                    pending = (bw, res)
                } else if let info = pending, !line.isEmpty, !line.hasPrefix("#") {
                    variants.append((info.bw, info.res, line))
                    pending = nil
                }
            }
            let ladder = variants.map { "\($0.bw / 1000)k@\($0.res)" }.joined(separator: "/")
            master = " master=\(variants.count):\(ladder.isEmpty ? "-" : ladder)"
            if let first = variants.first, let next = URL(string: first.uri, relativeTo: base)?.absoluteURL, next != fetchURL {
                fetchURL = next
                lastFetch = 0
            }
            fields = "pl=master/\(ms)\(master)"
            return
        }
        var target = "-", sequence = "-", count = 0, total = 0.0, lastDuration = 0.0, lastSegment = ""
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-TARGETDURATION:") { target = String(line.dropFirst(22)) }
            else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") { sequence = String(line.dropFirst(22)) }
            else if line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst(8).split(separator: ",").first.flatMap { Double($0) } ?? 0
                count += 1; total += value; lastDuration = value
            } else if !line.isEmpty, !line.hasPrefix("#") { lastSegment = line }
        }
        if mediaSince == nil { mediaSince = time }
        if let since = mediaSince, segmentTests < 2, time - since >= (segmentTests == 0 ? 25 : 85),
           !lastSegment.isEmpty, let segment = URL(string: lastSegment, relativeTo: base)?.absoluteURL {
            segmentTests += 1
            timeSegment(segment, listedDuration: lastDuration)
        }
        let key = "\(sequence)|\(count)|\(lastSegment)"
        if key != lastKey { lastKey = key; lastAdvance = time }
        let advanced = lastAdvance.map { String(format: "%.1f", time - $0) } ?? "-"
        fields = "pl=200/\(ms) td=\(target) seq=\(sequence) n=\(count) win=\(String(format: "%.1f", total)) "
            + "seg=\(String(format: "%.2f", lastDuration)) plAdv=\(advanced)\(master)"
    }
}

/// Counts libVLC warnings/errors that tell whether late data is dropped or absorbed. Message text is never stored
/// verbatim: only fixed categories, plus each new template once with URLs removed and digits masked.
final class DYVLCLogCounter: NSObject, VLCLogging {
    var level: VLCLogLevel = .warning
    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]
    private static var lastPtsDelay = -1
    private static var templates: Set<String> = []
    private static let enabled = ProcessInfo.processInfo.environment["DOUDUO_LIVE_STALL_AUTOTEST"] == "1"

    static func attach(to player: VLCMediaPlayer) {
        guard enabled else { return }
        player.libraryInstance.loggers = [DYVLCLogCounter()]
    }

    static var fields: String {
        lock.lock(); defer { lock.unlock() }
        let c = counts
        return "vPcrIgn=\(c["pcrIgnored", default: 0]) vPtsUp=\(c["ptsIncreased", default: 0]) vPts=\(lastPtsDelay) "
            + "vLate=\(c["pictureLate", default: 0]) vWarn=\(c["other", default: 0])"
    }

    func handleMessage(_ message: String, logLevel: VLCLogLevel, context: VLCLogContext?) {
        let category: String
        var ptsDelay: Int?
        if message.contains("is called too late (jitter") { category = "pcrIgnored" }
        else if message.contains("pts_delay increased to") {
            category = "ptsIncreased"
            ptsDelay = message.split(separator: " ").compactMap { Int($0) }.last
        } else if message.contains("too late to be displayed") { category = "pictureLate" }
        else { category = "other" }
        var newTemplate: String?
        Self.lock.lock()
        Self.counts[category, default: 0] += 1
        if let ptsDelay { Self.lastPtsDelay = ptsDelay }
        if category == "other" {
            let module = context?.module ?? "-"
            let masked = message.replacingOccurrences(of: #"[a-z]+://\S+"#, with: "<url>", options: .regularExpression)
                .replacingOccurrences(of: #"[0-9]+"#, with: "#", options: .regularExpression)
                .replacingOccurrences(of: " ", with: "_")
            let template = "\(module):\(masked.prefix(90))"
            if Self.templates.count < 200, Self.templates.insert(template).inserted { newTemplate = template }
        }
        Self.lock.unlock()
        if let newTemplate { DYLiveStallLog.event("ev=vlcmsg lvl=\(logLevel.rawValue) tpl=\(newTemplate)") }
    }
}

/// Writes each listed live room's stream ladder (codecs, bitrates, formats; no URLs) into the stall log.
enum DYLiveStreamMetaLog {
    static func record(_ rooms: [DYLiveRoom]) {
        guard ProcessInfo.processInfo.environment["DOUDUO_LIVE_STALL_AUTOTEST"] == "1" else { return }
        for (index, room) in rooms.enumerated() {
            let meta = (room.meta ?? "-").replacingOccurrences(of: #"[a-z]+://\S+"#, with: "<url>", options: .regularExpression)
            DYLiveStallLog.event("ev=streammeta idx=\(index) room#=\(DYLiveModel.roomTraceTag(room.id)) def=\(room.def ?? "-") \(meta)")
        }
    }
}
#endif
