#!/usr/bin/env python3
"""Exercise the production rail geometry with synthetic outer-screen frames."""
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "DouDuo"
LAYOUT = (APP / "DouyinDuoLayout.swift").read_text()
DOCK = (APP / "DYNavigationDock.swift").read_text()
FEED = (APP / "DouyinFeedView.swift").read_text()
CAPSULE = (APP / "DYRailCapsule.swift").read_text()


def section(source, start, end):
    return source.split(start, 1)[1].split(end, 1)[0]


def declaration(source, name):
    return re.search(rf"^{re.escape(name)}.*?^\}}", source, re.M | re.S).group()


def check_wiring():
    page = section(FEED, "struct DYUpstreamVideoPage:", "struct DYClassicVideoPage:")
    default = section(page, "private func defaultActionRail(", "private func actionRail(")
    in_column, compatibility = default.split("} else {", 1)
    assert "DYRailReservedNudge()" not in page
    assert in_column.index("columnActionRail(fg, railEdge: nil)") < in_column.index(".offset(x: outward")
    assert "isRegular: true, trailingInset: columnInset" in in_column
    assert re.search(r"\.offset\(x: DYDuoMetrics.actionRailHorizontalOffset\(\s*"
                     r"isRegular: hSize == \.regular, trailingInset: systemColumnInset,\s*"
                     r"columnWidth: actionColumnWidth, outerPadding: chromeSidePadding,\s*"
                     r"opticalLeadingInset: theme.media.expandedRailOpticalInset\)\)\s*"
                     r"\.modifier\(DYRailReservedNudge\(railEdge: nil\)\)\s*"
                     r"\.offset\(x: hSize == \.compact \? -9 : 0\)", compatibility)
    fallback = section(page, "private var systemColumnInset: CGFloat {", "private var usesOuterColumn")
    assert "let windowInset = DYDuoMetrics.windowRightInset" in fallback
    assert "return max(insets.trailing, windowInset)" in fallback
    standalone = section(page, "private func actionRail(", "private func columnActionRail(")
    assert standalone.index("if rootRailTab != nil && onBack == nil") < standalone.index("columnActionRail(fg, railEdge: edge)")
    assert ".padding(.bottom, item.images.isEmpty ? DDRailMetrics.videoRailBottomPadding : 0)" in standalone
    column_height = section(page, "private func columnActionRail(", "private func actions(")
    assert r"slots.map(\.hasCountRow)" in column_height and "hasBack: onBack != nil" in column_height
    assert "fullHeight: height(.full)" in column_height and "compactHeight: height(.compact)" in column_height
    assert ".full) -> some View" in page.split("private func actions(", 1)[1].split("VStack", 1)[0]
    column = declaration(LAYOUT, "struct DYShortVideoColumnRail<")
    assert "frame.maxY - fullHeight" in column and "occlusionOffset: fit.offset" in column
    assert "content(placement.density)" in column and "Placement(density: fit.density, offset: offset)" in column
    assert "usableBottom: frame.maxY - max(safeArea, progressClearance)" in LAYOUT
    assert "verticalSpace = max(0, usableBottom - rail.maxY)" in LAYOUT
    assert "DYShortVideoRailOcclusion.read(in: pane, progressClearance: progressClearance," in page
    assert "let windowSafeFrame = landscapeSession?.windowSafeFrame" in page
    assert "windowSafeFrame: windowSafeFrame, layoutDirection: layoutDirection)" in page
    pane_inset = section(page, "private func columnInset(for edge:", "private var readsRailPane")
    column_selection = section(page, "private func defaultVideoChrome(", "private func defaultActionRail(")
    column_path = pane_inset + column_selection + in_column
    assert all(token not in column_path for token in
               ("DYDuoMetrics.windowRightInset", "DYDuoMetrics.windowLeftInset", "systemColumnInset"))
    assert "railOcclusion.leftInset : railOcclusion.rightInset" in pane_inset
    session = (APP / "DYLandscapeFullscreen.swift").read_text()
    assert "DYOrientationController.shared.bind(session, to: window)" in session
    assert "let next = window?.safeAreaLayoutGuide.layoutFrame" in session and "windowBottomInset" not in session
    rail_progress = section(page, "private var railProgressClearance:", "@Environment(\\.dyCommentsOpen)")
    assert "!chromeMode.usesRail || usesOfflineFile" in rail_progress
    assert re.search(r"let padding = DYDuoMetrics.mediaBottomPadding\(insets.bottom\)\s+"
                     r"return DYDuoMetrics.shortVideoSeekBandHeight\(progressBottomPadding: padding,\s*"
                     r"chromeBottom: chromeInsets.bottom, scale: ui\)", rail_progress)
    call = section(page, "PlayerPage.external(id: item.id", "else if usesOfflineFile")
    assert "bottomInset: insets.bottom" in call
    player = (APP / "ShortVideoPlayer.swift").read_text()
    external = section(player, "static func external(", "struct PlayerPage:")
    assert re.search(r"PlayerPage\(id: id,[^\n]*bottomInset: bottomInset,", external)
    assert re.search(r"let progressBottomPadding = showsProgressBar \? DYDuoMetrics.mediaBottomPadding\(bottomInset\) : 0\s+"
                     r"let seekBandHeight = showsProgressBar \? DYDuoMetrics.shortVideoSeekBandHeight\(\s*"
                     r"progressBottomPadding: progressBottomPadding, chromeBottom: chromeInsets.bottom, scale: ui\) : nil",
                     player)
    padding = section(LAYOUT, "static func mediaBottomPadding(", "static func shortVideoSeekBandHeight(")
    assert padding.startswith("_ containerInset: CGFloat) -> CGFloat {")
    assert "max(max(containerInset - 16, 8), windowBottomInset - 8)" in padding
    seek_band = section(LAYOUT, "static func shortVideoSeekBandHeight(", "static func bottomSafeAreaOverlap(")
    assert re.search(r"let lineFromBottom = chromeBottom \+ progressBottomPadding \+ 8 \* scale\s+"
                     r"return max\(64, lineFromBottom \+ max\(22, 28 \* scale\)\)", seek_band)
    assert "dyShortVideoWindowBottomInset" not in (LAYOUT + page + player)
    assert "DYShortVideoColumnRail" not in section(FEED, "private func rootActionRail(", "private var railProgressRing")

    slots = section(page, "private func railSlots(", "private func cleanExitButton(")
    assert re.search(r'if let aiHost, isCurrent, item.live == nil, aiHost.selectedID == item.id,'
                     r'\s*offlinePlayback\?.onlineActionsAllowed != false, item.images.isEmpty \{'
                     r'\s*out.append\(DYRailSlot\(id: "douyin.rail.ai", icon: "sparkles", tint: fg, label: "AI 抖音"\) \{'
                     r'\s*aiHost.openAI.send\(item.id\)', slots)
    assert slots.index('"douyin.search"') < slots.index('"douyin.rail.ai"') < slots.index('"douyin.cleanScreen"')
    assert "DYRailSlot.fit" not in slots
    assert r"ForEach(slots, id: \.id)" in CAPSULE
    assert "density == .full && !slot.text.isEmpty" in CAPSULE
    assert "rowHeight(hasCount: slot.hasCountRow, density: density)" in CAPSULE
    assert "capsulePadding" in CAPSULE and "slot.countActionLabel ?? slot.label, slot.text" in CAPSULE
    for action in ("点赞", "评论", "收藏"):
        assert f'countActionLabel: "{action}"' in slots
    assert "DYTouchpadActions(id: item.id, view: AnyView(actions(fg)))" in page
    menu = page.split("private func moreMenu(", 1)[1]
    assert menu.count("DYAIMenuButton") == 1
    assert re.search(r"if !item.images.isEmpty, let aiHost, isCurrent, item.live == nil,"
                     r"\s*aiHost.selectedID == item.id, offlinePlayback\?.onlineActionsAllowed != false \{"
                     r"\s*DYAIMenuButton \{ aiHost.openAI.send\(item.id\) \}", menu)
    assert re.search(r"if item.images.isEmpty, DYVideoFit.showsLabeledControl\(on: \.upstreamMore\) \{"
                     r"\s*Toggle\(isOn: \$autoFit\).*?\.accessibilityIdentifier\(DYVideoFit.moreIdentifier\)",
                     menu, re.S)
    fit = (APP / "DYVideoFit.swift").read_text()
    assert "case .upstreamMore, .classicMore, .classicOptions: true" in fit
    assert 'static let moreIdentifier = "douyin.quick.fit"' in fit

    combined = LAYOUT + DOCK + FEED
    assert combined.count("DOUDUO_FAKE_ISLAND") == 1
    assert re.search(r'#if DEBUG\s*enum DYFakeIsland \{[^#]*"DOUDUO_FAKE_ISLAND"[^#]*#endif', LAYOUT)
    for source in (LAYOUT, section(DOCK, "private struct DYAIBubblePositionReader:", "struct DYAuthorAvatarControl:")):
        assert source.count("DYFakeIsland.frame") == 1
        assert re.search(r'#if DEBUG\s*if let fakeIsland = DYFakeIsland.frame \{ .*\.append\(fakeIsland\) \}\s*#endif', source)

    native = declaration(DOCK, "struct DYNativeVideoActions:")
    assert "262" not in native
    assert "onBack == nil && !isClean && actions != nil && verticalEdge != nil && bubbleAnchors != nil" in native
    assert "(density ?? .compact).fitting(" in native
    assert "capsuleDensity.capsuleHeight" in native and "actions.rows(capsuleDensity)" in native
    assert "VStack(spacing: DYClassicRailDensity.spacing)" in native
    assert ".padding(.vertical, DYClassicRailDensity.verticalPadding)" in native
    assert "height: DYClassicRailDensity.avatarHeight" in declaration(DOCK, "struct DYAuthorAvatarControl:")
    classic = FEED.split("struct DYClassicVideoPage:", 1)[1]
    rows = section(classic, "rows: { density in", "boost: item.images.isEmpty")
    assert "VStack(spacing: DYClassicRailDensity.spacing)" in rows
    assert rows.count("railItem(") == rows.count("density: density") == 4
    row = section(classic, "private func railItem(", "enum DYFormat")
    assert "if density == .full && !text.isEmpty" in row
    assert "density.rowHeight" in row and re.search(r"\.accessibilityLabel\([^\n]*\+ text\)", row)
    print("PASS short-video opt-ins, progress clearance, AI slot and menus, compact capsule, DEBUG fixture")


ADAPTERS = r"""
import Foundation
import CoreGraphics
enum HorizontalEdge { case leading, trailing }
enum LayoutDirection { case leftToRight, rightToLeft }
struct GeometryProxy {
    enum Kind { case division, occlusion }
    enum LayoutDirectionBehavior { case fixed }
    enum CoordinateSpace { case global }
    struct Region {
        let frame: CGRect
        var isActive = true
    }
    let globalFrame: CGRect
    struct Insets {
        var leading: CGFloat = 0
        var trailing: CGFloat = 0
        var bottom: CGFloat = 0
    }
    var safeAreaInsets = Insets()
    var divisions: [Region] = []
    var occlusions: [Region] = []
    var size: CGSize { globalFrame.size }
    func frame(in space: CoordinateSpace) -> CGRect { globalFrame }
    func reservedRegions(kind: Kind, layoutDirectionBehavior: LayoutDirectionBehavior) -> [Region] {
        kind == .division ? divisions : occlusions
    }
}
"""

CHECKS = r"""
let window = CGRect(x: 0, y: 0, width: 466, height: 678)
let homeIndicator: CGFloat = 28
let safeFrame = CGRect(x: 0, y: 0, width: window.width, height: window.height - homeIndicator)
let homeLimit = safeFrame.maxY
// A full-bleed pane can report zero for its own inset while the window has a home indicator.
let paneBottomInset: CGFloat = 0
let progressPadding = DYDuoMetrics.mediaBottomPadding(paneBottomInset)
precondition(progressPadding == 20)
let seekBand = DYDuoMetrics.shortVideoSeekBandHeight(progressBottomPadding: progressPadding, chromeBottom: 0, scale: 1)
precondition(seekBand == 64)
let progressLimit = window.maxY - seekBand

let scenarios: [(name: String, hasBack: Bool, usesRail: Bool, hasProgress: Bool,
                 clockDensity: DYRailCapsuleDensity, clockOffset: CGFloat, clearsTall: Bool)] = [
    ("default recommendation", false, false, true, .compact, 22, false),
    ("standalone compact chrome", true, true, false, .full, 47, true),
    ("offline library with progress", true, true, true, .compact, 5, false),
]
for edge: HorizontalEdge in [.leading, .trailing] {
    for direction: LayoutDirection in [.leftToRight, .rightToLeft] {
        let onLeft = (edge == .leading) == (direction == .leftToRight)
        let x: CGFloat = onLeft ? 14 : window.maxX - 68
        for scenario in scenarios {
            // Like, comments, collect, optional search, AI, clean; the standalone rail also has Back.
            let countRows = [true, true, true] + Array(repeating: false, count: scenario.usesRail ? 2 : 3)
            func height(_ density: DYRailCapsuleDensity) -> CGFloat {
                DDRailMetrics.actionRailHeight(countRows: countRows, density: density,
                                               itemSpacing: itemSpacing, groupSpacing: groupSpacing, hasBack: scenario.hasBack)
            }
            let fullHeight = height(.full)
            let compactHeight = height(.compact)
            precondition(fullHeight == (scenario.hasBack ? 386 : 375))
            precondition(compactHeight == (scenario.hasBack ? 344 : 333))
            let railBottom = window.maxY - DDRailMetrics.videoRailBottomPadding
                - DDRailMetrics.actionRailBottomPadding(inset: paneBottomInset, isVideo: true, usesRail: scenario.usesRail)
            let rail = CGRect(x: x, y: railBottom - fullHeight, width: 54, height: fullHeight)
            let pane = GeometryProxy(globalFrame: window)
            let geometry = DYShortVideoRailOcclusion.read(in: pane, progressClearance: scenario.hasProgress ? seekBand : 0,
                                                           windowSafeFrame: safeFrame, layoutDirection: direction)
            let limit = geometry.usableBottom
            precondition(limit == (scenario.hasProgress ? progressLimit : homeLimit))
            for bottom: CGFloat? in [nil, 60, 120, 180, rail.minY, 257, 300] {
                let regions = bottom.map { [CGRect(x: x - 4, y: 0, width: 62, height: $0)] } ?? []
                let fit = DYShortVideoRailFit.resolve(fullRail: rail, compactHeight: compactHeight, occlusions: regions,
                                                     usableBottom: limit, previous: .full)
                let fittedHeight = fit.density == .full ? fullHeight : compactHeight
                let fitted = CGRect(x: x, y: rail.maxY - fittedHeight, width: rail.width, height: fittedHeight)
                let move = DYReservedNudge.offset(in: GeometryProxy(globalFrame: fitted), railEdge: edge,
                                                  layoutDirection: direction, occlusionOffset: fit.offset)
                precondition(move.width == 0 && move.height == fit.offset && move.height >= 0)
                precondition(fitted.maxY + move.height <= limit)
                if bottom == 257 {
                    precondition(fit.density == scenario.clockDensity && fit.offset == scenario.clockOffset && fit.cleared, scenario.name)
                    precondition(fitted.minY + move.height == 257)
                } else if bottom == 300 {
                    precondition(fit.density == .compact && fit.cleared == scenario.clearsTall, scenario.name)
                    if !fit.cleared {
                        precondition(fitted.maxY + move.height == limit && fitted.minY + move.height < 300)
                    }
                } else {
                    precondition(fit.density == .full && fit.offset == 0 && fit.cleared, scenario.name)
                }
            }
            // At the full rail's last feasible point, keep full or retain compact according to previous density.
            func fit(at bottom: CGFloat, previous: DYRailCapsuleDensity) -> DYRailCapsuleDensity {
                let regions = [CGRect(x: x, y: 0, width: rail.width, height: bottom)]
                return DYShortVideoRailFit.resolve(fullRail: rail, compactHeight: compactHeight, occlusions: regions,
                                                   usableBottom: limit, previous: previous).density
            }
            let threshold = limit - fullHeight
            precondition(fit(at: threshold, previous: .full) == .full)
            precondition(fit(at: threshold + 1, previous: .full) == .compact)
            precondition(fit(at: threshold - 7, previous: .compact) == .compact)
            precondition(fit(at: threshold - 8, previous: .compact) == .full)
            let otherColumn = CGRect(x: onLeft ? 400 : 0, y: 0, width: 62, height: 300)
            let xTangent = CGRect(x: rail.maxX, y: 160, width: 12, height: 100)
            let other = DYShortVideoRailFit.resolve(fullRail: rail, compactHeight: compactHeight,
                occlusions: [otherColumn, xTangent], usableBottom: limit, previous: .compact)
            precondition(other.density == .full && other.offset == 0 && other.cleared)
        }
    }
}
// A split pane ending inside the window safe frame inherits neither the remote edge nor a second bottom inset.
let split = GeometryProxy(globalFrame: CGRect(x: 70, y: 0, width: 240, height: 600))
let splitSafe = CGRect(x: 44, y: 0, width: 368, height: 648)
let splitGeometry = DYShortVideoRailOcclusion.read(in: split, progressClearance: 0, windowSafeFrame: splitSafe,
                                                    layoutDirection: .leftToRight)
precondition(splitGeometry.usableBottom == 600 && splitGeometry.leftInset == 0 && splitGeometry.rightInset == 0)
let rtl = GeometryProxy(globalFrame: window, safeAreaInsets: .init(leading: 10, trailing: 62))
let rtlGeometry = DYShortVideoRailOcclusion.read(in: rtl, progressClearance: 0, windowSafeFrame: nil, layoutDirection: .rightToLeft)
precondition(rtlGeometry.leftInset == 62 && rtlGeometry.rightInset == 10)

// The reader receives a pane-local region. Both axes must translate before the column fit.
let clock = CGRect(x: 398, y: 40, width: 60, height: 217)
let paneFrame = CGRect(x: 128, y: 40, width: 338, height: 638)
let offsetPane = GeometryProxy(globalFrame: paneFrame, occlusions: [
    .init(frame: clock.offsetBy(dx: -paneFrame.minX, dy: -paneFrame.minY)),
    .init(frame: CGRect(x: 0, y: 0, width: 30, height: 80), isActive: false),
])
let paneOcclusion = DYShortVideoRailOcclusion.read(in: offsetPane, progressClearance: seekBand,
                                                    windowSafeFrame: safeFrame, layoutDirection: .leftToRight)
precondition(paneOcclusion.occlusions == [clock] && paneOcclusion.usableBottom == progressLimit)
let recommendationRows = [true, true, true, false, false, false]
func recommendationHeight(_ density: DYRailCapsuleDensity) -> CGFloat {
    DDRailMetrics.actionRailHeight(countRows: recommendationRows, density: density,
                                   itemSpacing: itemSpacing, groupSpacing: groupSpacing, hasBack: false)
}
let recommendationBottom = paneFrame.maxY - DDRailMetrics.videoRailBottomPadding
    - DDRailMetrics.actionRailBottomPadding(inset: paneBottomInset, isVideo: true, usesRail: false)
let recommendationRail = CGRect(x: 398, y: recommendationBottom - recommendationHeight(.full),
                                width: 54, height: recommendationHeight(.full))
let paneFit = DYShortVideoRailFit.resolve(fullRail: recommendationRail, compactHeight: recommendationHeight(.compact),
    occlusions: paneOcclusion.occlusions, usableBottom: paneOcclusion.usableBottom, previous: .full)
precondition(paneFit.density == .compact && paneFit.offset == 22 && paneFit.cleared)
print("PASS offset pane translates live occlusion before choosing density and displacement")

let blockedRail = CGRect(x: 398, y: 180, width: 54, height: progressLimit - 180)
let blocked = DYShortVideoRailFit.avoidOcclusions(rail: blockedRail,
    occlusions: [CGRect(x: 398, y: 0, width: 54, height: 257)], usableBottom: progressLimit)
precondition(blocked.offset == 0 && !blocked.cleared)
let shortRail = CGRect(x: 398, y: 180, width: 54, height: 35)
let upper = CGRect(x: 398, y: 0, width: 54, height: 200)
let lower = CGRect(x: 398, y: 225, width: 54, height: 250)
let chained = DYShortVideoRailFit.avoidOcclusions(rail: shortRail, occlusions: [lower, upper], usableBottom: progressLimit)
precondition(chained.offset == 295 && chained.cleared)
print("PASS 466×678 production rail heights: Clock compaction, limits, hysteresis, split pane, leading/trailing and RTL")

for (region, expected) in [
    (CGRect(x: 430, y: 0, width: 6, height: 678), CGSize(width: -24, height: 0)),
    (CGRect(x: 0, y: 330, width: 466, height: 8), CGSize(width: 0, height: 38)),
] {
    let rightRail = CGRect(x: 400, y: 300, width: 54, height: 100)
    let proxy = GeometryProxy(globalFrame: rightRail, divisions: [.init(frame: region.offsetBy(dx: -400, dy: -300))])
    for edge: HorizontalEdge? in [nil, .trailing] {
        let old = DYReservedNudge.offset(in: proxy, railEdge: edge)
        let optIn = DYReservedNudge.offset(in: proxy, railEdge: edge, occlusionOffset: 0)
        precondition(old == expected && optIn == old)
    }
}
print("PASS horizontal and vertical divisions retain their direction and budget")

let full = DYClassicRailDensity.full
let compact = DYClassicRailDensity.compact
precondition(full.capsuleHeight == 278 && compact.capsuleHeight == 222 && compact.rowHeight >= 36)
precondition(DYAIBubbleFit.minimumCapsuleGap == 52 && DYAIBubbleFit.restoreCapsuleGap == 60)
func density(_ current: DYClassicRailDensity, _ available: CGFloat) -> DYClassicRailDensity {
    current.fitting(availableHeight: available, minimumGap: DYAIBubbleFit.minimumCapsuleGap,
                    restoreGap: DYAIBubbleFit.restoreCapsuleGap)
}
let threshold = full.capsuleHeight + 52
precondition(density(full, threshold) == .full && density(full, threshold - 1) == .compact)
precondition(density(compact, threshold) == .compact && density(compact, threshold + 7) == .compact)
precondition(density(compact, threshold + 8) == .full)

let dockTop = window.maxY - 90
var currentDensity = full
var bubbleVisible = false
for (islandBottom, expectedDensity, expectedBubble): (CGFloat, DYClassicRailDensity, Bool) in [
    (0, .full, true), (60, .full, true), (120, .full, true), (180, .full, true),
    (257, .compact, true), (300, .compact, false), (60, .full, true),
] {
    let clean = CGRect(x: 402, y: max(80, islandBottom), width: 44, height: 44)
    currentDensity = density(currentDensity, dockTop - DYAIBubbleFit.cleanBottom(clean))
    let capsule = CGRect(x: 402, y: dockTop - currentDensity.capsuleHeight,
                         width: 44, height: currentDensity.capsuleHeight)
    bubbleVisible = DYAIBubbleFit.frame(clean: clean, capsule: capsule, dock: nil,
        window: window, reserved: [CGRect(x: 398, y: 0, width: 60, height: islandBottom)],
        wasVisible: bubbleVisible, usesNativeBar: true) != nil
    precondition(currentDensity == expectedDensity && bubbleVisible == expectedBubble, "island bottom \(islandBottom)")
}
print("PASS classic 278/222 pt, 52/60 pt hysteresis, overflow fallback and counts restored")

"""

if __name__ == "__main__":
    check_wiring()
    theme = (APP / "Theme.swift").read_text()
    spacings = "\n".join(f"let {name.removeprefix('action').removesuffix('Spacing').lower()}Spacing: CGFloat = "
                         + re.search(rf"let {name}: CGFloat = ([\d.]+)", theme).group(1)
                         for name in ("actionItemSpacing", "actionGroupSpacing"))
    capsule_width = re.search(r"static let width: CGFloat = ([\d.]+)", CAPSULE).group(0)
    progress = "\n".join(re.search(rf"    static func {name}\(.*?\n    }}", LAYOUT, re.S).group(0)
                         for name in ("mediaBottomPadding", "shortVideoSeekBandHeight"))
    swift = "\n".join([ADAPTERS,
                       f"enum DYRailCapsule {{ {capsule_width} }}",
                       f"enum DYDuoMetrics {{ static let windowBottomInset: CGFloat = 28\n{progress}\n}}",
                       spacings,
                       declaration(FEED, "enum DDRailMetrics"),
                       declaration(LAYOUT, "enum DYRailCapsuleDensity"),
                       declaration(LAYOUT, "enum DYShortVideoRailFit"),
                       declaration(LAYOUT, "struct DYShortVideoRailOcclusion"),
                       declaration(LAYOUT, "enum DYClassicRailDensity"),
                       declaration(LAYOUT, "enum DYReservedNudge"),
                       declaration(DOCK, "private enum DYAIBubbleFit"),
                       CHECKS])
    with tempfile.TemporaryDirectory(prefix="rail-fit-") as scratch:
        source = Path(scratch) / "main.swift"
        binary = Path(scratch) / "rail-fit"
        source.write_text(swift)
        subprocess.run(["swiftc", str(source), "-o", str(binary)], check=True)
        subprocess.run([str(binary)], check=True)
