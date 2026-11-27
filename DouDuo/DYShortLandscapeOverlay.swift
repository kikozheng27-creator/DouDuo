import SwiftUI

struct DYShortLandscapeActions {
    let owner: DYLandscapeRegistration.Owner
    let enter: () -> Void
    let share: () -> Void
    let pendingAdvance: () -> DYRecommendationAdvance?
}

struct DYShortLandscapeVideo {
    let actions: DYShortLandscapeActions
    let liked: Bool
    let collected: Bool
    let hasInput: Bool
    let toggleLike: () -> Void
    let toggleCollect: () -> Void
}

@MainActor @Observable
final class DYShortLandscapeControlsState {
    private(set) var shown = true
    private(set) var revision = 0

    func show() {
        shown = true
        revision += 1
    }

    func hide() { shown = false }

    func toggle() {
        if shown { hide() } else { show() }
    }
}

struct DYShortLandscapeOverlay: View {
    let video: DYShortLandscapeVideo
    let safeInsets: EdgeInsets
    let controls: DYShortLandscapeControlsState
    let clock: DDPlaybackClock
    let duration: Double
    let playing: Bool
    let seeking: Bool
    let zoomed: Bool
    let resetZoom: () -> Void
    let exit: () -> Void
    let togglePlay: () -> Void
    let seek: (Double) -> Void

    @AppStorage("douyin_danmaku_v1") private var danmakuOn = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dyLandscapeSession) private var landscapeSession
    @State private var dragging = false

    private var autoHideRevision: Int? {
        scenePhase == .active && landscapeSession?.orientation != nil &&
            controls.shown && !dragging && !seeking ? controls.revision : nil
    }

    var body: some View {
        ZStack {
            if controls.shown {
                button("返回", "chevron.backward", renewsControls: false, action: exit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                VStack(spacing: 2) {
                    button(video.liked ? "取消点赞" : "点赞", video.liked ? "heart.fill" : "heart",
                           selected: video.liked, action: video.toggleLike)
                    button(video.collected ? "取消收藏" : "收藏", video.collected ? "star.fill" : "star",
                           selected: video.collected, action: video.toggleCollect)
                    button("分享", "arrowshape.turn.up.right", action: video.actions.share)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                HStack(spacing: 8) {
                    button(playing ? "暂停" : "播放", playing ? "pause.fill" : "play.fill", action: togglePlay)
                    DYShortLandscapeProgress(clock: clock, duration: duration, dragging: $dragging, seek: seek)
                    button(danmakuOn ? "关闭弹幕" : "开启弹幕", danmakuOn ? "text.bubble.fill" : "text.bubble",
                           selected: danmakuOn) { danmakuOn.toggle() }
                }
                .frame(maxHeight: .infinity, alignment: .bottom)
            }
            if zoomed {
                Button(action: resetZoom) {
                    Label("还原", systemImage: "arrow.counterclockwise")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .frame(height: 36)
                        .ddMediaGlassCapsule()
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.landscape.resetZoom")
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .padding(8)
        .padding(safeInsets)
        .foregroundStyle(.white)
        .preference(key: DYLandscapeSystemBarsKey.self, value: [video.actions.owner: controls.shown])
        .onChange(of: dragging) { _, active in if !active { controls.show() } }
        .task(id: autoHideRevision) { [revision = autoHideRevision] in
            guard let revision else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled, autoHideRevision == revision else { return }
            controls.hide()
        }
    }

    private func button(_ label: String, _ icon: String, selected: Bool = false,
                        renewsControls: Bool = true, action: @escaping () -> Void) -> some View {
        Button {
            if renewsControls { controls.show() }
            action()
        } label: {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .frame(width: 36, height: 36)
                .ddMediaGlassCircle(selected ? .accentColor : nil)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct DYShortLandscapeProgress: View {
    let clock: DDPlaybackClock
    let duration: Double
    @Binding var dragging: Bool
    let seek: (Double) -> Void

    @State private var preview: Double?
    @GestureState private var fingerDown = false

    private var total: Double { duration.isFinite ? max(0, duration) : 0 }

    var body: some View {
        DDClockReader(clock: clock) { current in
            let elapsed = preview ?? (current.isFinite ? min(max(0, current), total) : 0)
            HStack(spacing: 8) {
                Text(DYFormat.clock(elapsed))
                GeometryReader { geometry in
                    let fraction = total > 0 ? elapsed / total : 0
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.3))
                        Capsule().fill(.white).frame(width: geometry.size.width * fraction)
                        Circle().fill(.white)
                            .frame(width: 10, height: 10)
                            .offset(x: max(0, geometry.size.width - 10) * fraction)
                    }
                    .frame(height: 4)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .updating($fingerDown) { _, active, _ in active = true }
                        .onChanged { value in
                            dragging = true
                            preview = seconds(at: value.location.x, width: geometry.size.width)
                        }
                        .onEnded { value in
                            seek(seconds(at: value.location.x, width: geometry.size.width))
                            resetDrag()
                        }, isEnabled: total > 0)
                }
                Text(DYFormat.clock(total))
            }
            .font(.caption.monospacedDigit())
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background { Color.clear.frame(height: 36).ddMediaGlassCapsule().allowsHitTesting(false) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("视频进度")
            .accessibilityValue("\(DYFormat.clock(elapsed)) / \(DYFormat.clock(total))")
            .accessibilityAdjustableAction { direction in
                guard total > 0 else { return }
                switch direction {
                case .increment: seek(min(total, elapsed + 5))
                case .decrement: seek(max(0, elapsed - 5))
                @unknown default: break
                }
            }
        }
        .onChange(of: fingerDown) { _, active in if !active { resetDrag() } }
    }

    private func seconds(at x: CGFloat, width: CGFloat) -> Double {
        min(1, max(0, x / max(1, width))) * total
    }

    private func resetDrag() {
        preview = nil
        dragging = false
    }
}

struct DYShortLandscapeEntry: View {
    let videoAspect: Double
    let fillWidth: Bool
    let bottomControls: CGFloat
    let windowSafeFrame: CGRect?
    let enter: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let fitted = DYVideoFit.contentSize(container: geometry.size, videoAspect: videoAspect, fillWidth: fillWidth)
            let viewport = geometry.frame(in: .global)
            let safeBottom = max(geometry.safeAreaInsets.bottom, viewport.maxY - (windowSafeFrame?.maxY ?? viewport.maxY))
            let videoBottom = geometry.size.height / 2 + fitted.height / 2
            let available = geometry.size.height - max(bottomControls, safeBottom)
            if available >= videoBottom + 44 {
                Button(action: enter) {
                    Label("全屏观看", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .ddMediaGlassCapsule()
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .position(x: geometry.size.width / 2, y: min(videoBottom + 26, available - 22))
                .accessibilityIdentifier("douyin.landscape.enter")
            }
        }
    }
}
