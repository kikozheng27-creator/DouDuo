import AVFoundation
import ObjectiveC
import UIKit

/// 根治「直播卡后面那条视频开播后被停住卡一下」。
///
/// 根因：推荐里的直播卡用 VLC 播放，VLC 停播时会自己调 `AVAudioSession setActive:NO`，
/// 把整个 App 的音频会话关掉——这时下一条短视频已经开播，系统直接把它暂停。
///
/// 做法：拦截 AVAudioSession 的关闭调用。App 在前台时，只有我们自己明确要关（切后台 / 来电）
/// 才放行（`allowDeactivate {}` 包起来）；VLC 等第三方库在前台的关闭请求一律忽略，会话保持打开，
/// 下一条短视频根本不会被停。后台播放开启或旧 VLC 实例正在释放时，后台也继续拦截。
enum DDAudioSessionGuard {
    nonisolated(unsafe) private static var foreground = true
    nonisolated(unsafe) private static var allowDepth = 0
    nonisolated(unsafe) private static var retiredReleases = 0
    nonisolated(unsafe) private static var blockedCount = 0
    nonisolated(unsafe) private static var installed = false
    private static let lock = NSLock()

    static func install() {
        lock.lock(); defer { lock.unlock() }
        guard !installed else { return }
        installed = true
        swap(NSSelectorFromString("setActive:withOptions:error:"), NSSelectorFromString("dd_setActive:withOptions:error:"))
        swap(NSSelectorFromString("setActive:error:"), NSSelectorFromString("dd_setActive:error:"))
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in setForeground(false) }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in setForeground(true) }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in setForeground(true) }
    }

    private static func swap(_ a: Selector, _ b: Selector) {
        guard let m1 = class_getInstanceMethod(AVAudioSession.self, a),
              let m2 = class_getInstanceMethod(AVAudioSession.self, b) else { return }
        method_exchangeImplementations(m1, m2)
    }

    private static func setForeground(_ v: Bool) { lock.lock(); foreground = v; lock.unlock() }

    /// 我们自己要关会话（切后台停声、来电让出）时用它包起来
    static func allowDeactivate(_ body: () -> Void) {
        lock.lock(); allowDepth += 1; lock.unlock()
        body()
        lock.lock(); allowDepth -= 1; lock.unlock()
    }

    static func beginRetiredRelease() {
        lock.lock(); defer { lock.unlock() }
        retiredReleases += 1
    }

    static func endRetiredRelease() {
        lock.lock(); defer { lock.unlock() }
        retiredReleases -= 1
    }

    /// Both limits run independently of the main queue and the VLC release worker.
    final class RetiredRelease: @unchecked Sendable {
        private final class Hold {
            init() { DDAudioSessionGuard.beginRetiredRelease() }
            deinit { DDAudioSessionGuard.endRetiredRelease() }
        }

        private static let expiryQueue = DispatchQueue(label: "douduo.audio.retired-release")
        private let lock = NSLock()
        private var hold: Hold? = Hold()
        private var stopHasRun = false

        func stopStarted() {
            let firstStop = lock.withLock {
                guard !stopHasRun else { return false }
                stopHasRun = true
                return true
            }
            guard firstStop else { return }
            // A retained controller may never hand its player to the release worker.
            Self.expiryQueue.asyncAfter(deadline: .now() + 60) { [weak self] in
                self?.finish()
            }
        }

        func releaseStarted() {
            Self.expiryQueue.asyncAfter(deadline: .now() + 10) { [weak self] in
                self?.finish()
            }
        }

        func finish() {
            lock.withLock { hold = nil }
        }
    }

    /// App 的显式关闭一律放行。第三方仅可在后台、后台播放关闭且没有旧实例释放时关闭会话。
    static func permitsDeactivate() -> Bool {
        lock.lock()
        let backgroundPlayback = UserDefaults.standard.bool(forKey: "douyin_bg_play_v1")
        let permits = allowDepth > 0 || (!foreground && retiredReleases == 0 && !backgroundPlayback)
        let reason = foreground ? "foreground" : (retiredReleases > 0 ? "retired-release" : "background-playback")
        if !permits { blockedCount += 1 }
        let count = blockedCount
        lock.unlock()
        if !permits {
            DYLiveModel.log("DDAUDIOGUARD 拦下关闭音频会话 reason=\(reason) n=\(count)")
        }
        return permits
    }

    static var blocked: Int {
        lock.lock(); defer { lock.unlock() }
        return blockedCount
    }

    static func isOwn() -> Bool { lock.lock(); defer { lock.unlock() }; return allowDepth > 0 }
    /// 第三方关闭请求放行后才触发上游的播放补救。
    nonisolated(unsafe) static var passedForeign = 0
}

extension AVAudioSession {
    @objc(dd_setActive:withOptions:error:) dynamic func dd_setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        if !active, !DDAudioSessionGuard.permitsDeactivate() {
            return
        }
        if !active, !DDAudioSessionGuard.isOwn() {
            DDAudioSessionGuard.passedForeign += 1
            DYLiveModel.log("DDAUDIOGUARD 放行第三方关闭（后台、未开后台播放） n=\(DDAudioSessionGuard.passedForeign)")
        }
        try dd_setActive(active, options: options)   // 已交换：这里调的是系统原实现
    }

    @objc(dd_setActive:error:) dynamic func dd_setActive(_ active: Bool) throws {
        if !active, !DDAudioSessionGuard.permitsDeactivate() {
            return
        }
        if !active, !DDAudioSessionGuard.isOwn() { DDAudioSessionGuard.passedForeign += 1 }
        try dd_setActive(active)
    }
}
