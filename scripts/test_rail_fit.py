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
    assert all(f"{tier}Height: height(.{tier})" in column_height for tier in ("full", "tight", "compact"))
    assert "allowsDensityChanges: usesOuterColumn" in column_height
    assert "usesOuterColumn: Bool { DYDuoMetrics.isDuoHardware && hingeClosed }" in page
    actions = section(page, "private func actions(", "private func railSlots(")
    assert ".full) -> some View" in actions.split("VStack", 1)[0]
    assert actions.index("VStack(spacing: theme.media.actionGroupSpacing)") < actions.index("if let onBack")
    more_stack = actions.split("VStack(spacing: DDRailMetrics.moreSpacing(theme.media.actionGroupSpacing, density: density))", 1)[1]
    assert more_stack.index("DYRailCapsule(") < more_stack.index("moreMenu(fg).hiddenWhenClean(cleanScreen)")
    column = declaration(LAYOUT, "struct DYShortVideoColumnRail<")
    assert "frame.maxY - fullHeight" in column and "occlusionOffset: fit.offset" in column
    assert "content(allowsDensityChanges ? placement.density : .full)" in column
    assert "Placement(density: fit.density, offset: offset)" in column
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
    assert "density.showsCounts && !slot.text.isEmpty" in CAPSULE
    assert "rowHeight(hasCount: slot.hasCountRow, density: density)" in CAPSULE
    assert "DDRailMetrics.rowSpacing(theme.media.actionItemSpacing, density: density)" in CAPSULE
    assert "DDRailMetrics.verticalPadding(for: density)" in CAPSULE
    assert "slot.countActionLabel ?? slot.label, slot.text" in CAPSULE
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
    assert "bubbleLayout?.density ?? .full" in native
    assert ".onChange(of: bubbleLayout?.density, initial: true)" in native
    assert "capsuleDensity.capsuleHeight" in native and "actions.rows(capsuleDensity)" in native
    assert "VStack(spacing: capsuleDensity.avatarSpacing)" in native
    assert ".padding(.vertical, capsuleDensity.verticalPadding)" in native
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

precondition(DYRailCapsuleDensity.full.showsCounts && DYRailCapsuleDensity.tight.showsCounts)
precondition(!DYRailCapsuleDensity.compact.showsCounts)
precondition(DDRailMetrics.rowHeight(hasCount: true, density: .tight) == 50)
precondition(DDRailMetrics.rowHeight(hasCount: false, density: .tight) == 36)
precondition(DDRailMetrics.rowSpacing(itemSpacing, density: .full) == 9)
precondition(DDRailMetrics.rowSpacing(itemSpacing, density: .tight) == 5)
precondition(DDRailMetrics.verticalPadding(for: .full) == 8 && DDRailMetrics.verticalPadding(for: .tight) == 6)
precondition(DDRailMetrics.moreSpacing(groupSpacing, density: .full) == 12)
precondition(DDRailMetrics.moreSpacing(groupSpacing, density: .tight) == 6)
precondition(DDRailMetrics.moreSpacing(groupSpacing, density: .compact) == 12)

let scenarios: [(name: String, hasBack: Bool, usesRail: Bool, hasProgress: Bool,
                 clockDensity: DYRailCapsuleDensity, clockOffset: CGFloat, clearsTall: Bool)] = [
    ("default recommendation", false, false, true, .tight, 34, false),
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
            let tightHeight = height(.tight)
            let compactHeight = height(.compact)
            precondition(fullHeight == (scenario.hasBack ? 386 : 375))
            precondition(tightHeight == (scenario.hasBack ? 360 : 345))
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
                let fit = DYShortVideoRailFit.resolve(fullRail: rail, tightHeight: tightHeight, compactHeight: compactHeight,
                                                     occlusions: regions, usableBottom: limit, previous: .full,
                                                     allowsDensityChanges: true)
                let fittedHeight = height(fit.density)
                let fitted = CGRect(x: x, y: rail.maxY - fittedHeight, width: rail.width, height: fittedHeight)
                let move = DYReservedNudge.offset(in: GeometryProxy(globalFrame: fitted), railEdge: edge,
                                                  layoutDirection: direction, occlusionOffset: fit.offset)
                precondition(move.width == 0 && move.height == fit.offset && move.height >= 0)
                precondition(fitted.maxY + move.height <= limit)
                if bottom == 257 {
                    precondition(fit.density == scenario.clockDensity && fit.offset == scenario.clockOffset && fit.cleared, scenario.name)
                    precondition(fitted.minY + move.height == 257)
                    if !scenario.hasBack {
                        precondition(fit.density.showsCounts && fitted.maxY + move.height == 602 && limit == 614)
                    }
                } else if bottom == 300 {
                    precondition(fit.density == .compact && fit.cleared == scenario.clearsTall, scenario.name)
                    if !fit.cleared {
                        precondition(fitted.maxY + move.height == limit && fitted.minY + move.height < 300)
                    }
                } else {
                    precondition(fit.density == .full && fit.offset == 0 && fit.cleared, scenario.name)
                }
            }
            // Keep a tier at its limit, and require four additional points before enlarging it again.
            func fit(at bottom: CGFloat, previous: DYRailCapsuleDensity) -> DYRailCapsuleDensity {
                let regions = [CGRect(x: x, y: 0, width: rail.width, height: bottom)]
                return DYShortVideoRailFit.resolve(fullRail: rail, tightHeight: tightHeight, compactHeight: compactHeight,
                                                   occlusions: regions, usableBottom: limit, previous: previous,
                                                   allowsDensityChanges: true).density
            }
            let fullThreshold = limit - fullHeight
            precondition(fit(at: fullThreshold, previous: .full) == .full)
            precondition(fit(at: fullThreshold + 1, previous: .full) == .tight)
            precondition(fit(at: fullThreshold - 3, previous: .tight) == .tight)
            precondition(fit(at: fullThreshold - 4, previous: .tight) == .full)
            let tightThreshold = limit - tightHeight
            precondition(fit(at: tightThreshold, previous: .tight) == .tight)
            precondition(fit(at: tightThreshold + 1, previous: .tight) == .compact)
            precondition(fit(at: tightThreshold - 3, previous: .compact) == .compact)
            precondition(fit(at: tightThreshold - 4, previous: .compact) == .tight)
            precondition(fit(at: fullThreshold - 4, previous: .compact) == .full)
            if !scenario.hasBack {
                for (bottom, fromFull, fromCompact): (CGFloat, DYRailCapsuleDensity, DYRailCapsuleDensity) in [
                    (257, .tight, .tight), (264, .tight, .tight), (265, .tight, .tight),
                    (266, .tight, .compact), (269, .tight, .compact), (270, .compact, .compact),
                ] {
                    let regions = [CGRect(x: x, y: 0, width: 62, height: bottom)]
                    for (previous, expected) in [(DYRailCapsuleDensity.full, fromFull), (.compact, fromCompact)] {
                        let fit = DYShortVideoRailFit.resolve(fullRail: rail, tightHeight: tightHeight, compactHeight: compactHeight,
                            occlusions: regions, usableBottom: limit, previous: previous, allowsDensityChanges: true)
                        let railEnd = rail.maxY + fit.offset
                        precondition(fit.density == expected && fit.cleared && fit.offset >= 0)
                        precondition(railEnd <= limit && railEnd - height(fit.density) == bottom)
                    }
                }
                let taller = [CGRect(x: x, y: 0, width: 62, height: 270)]
                let inner = DYShortVideoRailFit.resolve(fullRail: rail, tightHeight: tightHeight, compactHeight: compactHeight,
                    occlusions: taller, usableBottom: limit, previous: .compact, allowsDensityChanges: false)
                precondition(inner.density == .full && rail.maxY + inner.offset == limit && !inner.cleared)
            }
            let otherColumn = CGRect(x: onLeft ? 400 : 0, y: 0, width: 62, height: 300)
            let xTangent = CGRect(x: rail.maxX, y: 160, width: 12, height: 100)
            let other = DYShortVideoRailFit.resolve(fullRail: rail, tightHeight: tightHeight, compactHeight: compactHeight,
                occlusions: [otherColumn, xTangent], usableBottom: limit, previous: .compact, allowsDensityChanges: true)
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
let paneFit = DYShortVideoRailFit.resolve(fullRail: recommendationRail, tightHeight: recommendationHeight(.tight),
    compactHeight: recommendationHeight(.compact), occlusions: paneOcclusion.occlusions,
    usableBottom: paneOcclusion.usableBottom, previous: .full, allowsDensityChanges: true)
precondition(paneFit.density == .tight && paneFit.offset == 34 && paneFit.cleared)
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
print("PASS default 345 pt tight rail: enters through 269 pt, restores through 265 pt; measured 264–265 pt clears")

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
precondition(full.capsuleHeight == 278 && compact.capsuleHeight == 212 && compact.rowHeight == 36)
precondition(DYAIBubbleFit.minimumCapsuleGap == 52 && DYAIBubbleFit.restoreCapsuleGap == 60)
let dockClearance: CGFloat = 90
let dockLimit = window.maxY - dockClearance
func classicLayout(cleanBottom: CGFloat, previous: DYClassicRailDensity? = nil)
    -> (density: DYClassicRailDensity, slotHeight: CGFloat) {
    DYClassicRailDensity.toolbarLayout(cleanBottom: cleanBottom, controlsBottom: cleanBottom,
        windowHeight: window.height, dockClearance: dockClearance, previous: previous,
        minimumGap: DYAIBubbleFit.minimumCapsuleGap, restoreGap: DYAIBubbleFit.restoreCapsuleGap)
}
func density(_ previous: DYClassicRailDensity?, _ available: CGFloat) -> DYClassicRailDensity {
    classicLayout(cleanBottom: dockLimit - available, previous: previous).density
}
let threshold = full.capsuleHeight + 52
precondition(density(full, threshold) == .full && density(full, threshold - 1) == .compact)
precondition(density(compact, threshold) == .compact && density(compact, threshold + 7) == .compact)
precondition(density(compact, threshold + 8) == .full)
precondition(density(nil, threshold + 7) == .compact && density(nil, threshold + 8) == .full)

// 5007dfb's native-bubble slot used the old capsule height as its minimum.
func headSlotHeight(density: DYClassicRailDensity, controlsBottom: CGFloat,
                    windowHeight: CGFloat, dockClearance: CGFloat) -> CGFloat {
    let minimum: CGFloat = density == .full ? 278 : 222
    let available = max(0, windowHeight - controlsBottom)
    let preferred = (available - 112).rounded(.down)
    let slot = max(minimum, min(preferred, (available - dockClearance).rounded(.down)))
    return max(minimum, (slot / 4).rounded(.down) * 4)
}
var comparedFull = false
var comparedCompact = false
for height: CGFloat in [320, 678, 850] {
    for clearance: CGFloat in [90, 128] {
        for controlsBottom in stride(from: CGFloat(0.25), through: height + 20, by: 3.25) {
            for offset: CGFloat in [0, 1.5, 12] {
                let cleanBottom = controlsBottom + offset
                for previous: DYClassicRailDensity? in [nil, .full, .compact] {
                    let layout = DYClassicRailDensity.toolbarLayout(cleanBottom: cleanBottom, controlsBottom: controlsBottom,
                        windowHeight: height, dockClearance: clearance, previous: previous, minimumGap: 52, restoreGap: 60)
                    let headBudget = (height - clearance - cleanBottom).rounded(.down)
                    let expected: DYClassicRailDensity = headBudget - 278 >= (previous == .full ? 52 : 60) ? .full : .compact
                    let slot = headSlotHeight(density: expected, controlsBottom: controlsBottom,
                                              windowHeight: height, dockClearance: clearance)
                    precondition(layout.density == expected && layout.slotHeight == slot)
                    if expected == .full { comparedFull = true } else { comparedCompact = true }
                }
            }
        }
    }
}
precondition(comparedFull && comparedCompact)
print("PASS classic full and compact slots match 5007dfb across the control/clean-bottom sweep")

var currentDensity: DYClassicRailDensity?
var bubbleVisible = false
for (islandBottom, expectedDensity, expectedBubble): (CGFloat, DYClassicRailDensity, Bool) in [
    (0, .full, true), (60, .full, true), (120, .full, true), (180, .full, true),
    (257, .compact, true), (300, .compact, false), (60, .full, true),
] {
    let clean = CGRect(x: 402, y: max(80, islandBottom), width: 44, height: 44)
    let cleanBottom = DYAIBubbleFit.cleanBottom(clean)
    let layout = classicLayout(cleanBottom: cleanBottom, previous: currentDensity)
    currentDensity = layout.density
    let capsule = CGRect(x: 402, y: dockLimit - layout.density.capsuleHeight,
                         width: 44, height: layout.density.capsuleHeight)
    if islandBottom == 60 {
        precondition(layout.density == .full && layout.slotHeight == 440)
    }
    bubbleVisible = DYAIBubbleFit.frame(clean: clean, capsule: capsule, dock: nil,
        window: window, reserved: [CGRect(x: 398, y: 0, width: 60, height: islandBottom)],
        wasVisible: bubbleVisible, usesNativeBar: true) != nil
    precondition(currentDensity == expectedDensity && bubbleVisible == expectedBubble, "island bottom \(islandBottom)")
}
print("PASS classic 278/212 pt, 52/60 pt hysteresis, and the 440 pt small-island slot matches HEAD")

// In the Clock screenshot the prior capsule ends near 588 pt, independently of the clean control.
let homeTab = CGRect(x: 400, y: 607, width: 48, height: 48)
for (cleanBottom, measuredBottom, expectedSlot, canAppear): (CGFloat, CGFloat, CGFloat, Bool) in [
    (312, 588, 252, true), (312, 589, 252, true), (350, 588, 222, false),
] {
    let clean = CGRect(x: 400, y: cleanBottom - 48, width: 48, height: 48)
    let layout = classicLayout(cleanBottom: cleanBottom)
    let headSlot = headSlotHeight(density: .compact, controlsBottom: cleanBottom,
                                  windowHeight: window.height, dockClearance: dockClearance)
    precondition(layout.density == .compact && layout.slotHeight == expectedSlot)
    let oldGap = measuredBottom - 222 - cleanBottom
    let bottomFixed = CGRect(x: 402, y: measuredBottom - layout.slotHeight, width: 44, height: layout.slotHeight)
    let topFixed = CGRect(x: 402, y: measuredBottom - headSlot, width: 44, height: layout.slotHeight)
    for slot in [bottomFixed, topFixed] {
        let capsule = CGRect(x: slot.minX, y: slot.maxY - compact.capsuleHeight,
                             width: slot.width, height: compact.capsuleHeight)
        let gap = capsule.minY - DYAIBubbleFit.cleanBottom(clean)
        precondition(slot.contains(capsule) && capsule.maxY == measuredBottom && capsule.maxY < homeTab.minY)
        precondition(gap == oldGap + 10 && (gap >= 60) == canAppear)
        let bubble = DYAIBubbleFit.frame(clean: clean, capsule: capsule, dock: (raw: homeTab, visible: homeTab),
            window: window, reserved: [CGRect(x: 398, y: 23, width: 60, height: 107)],
            wasVisible: false, usesNativeBar: true)
        precondition((bubble != nil) == canAppear, "clean bottom \(cleanBottom)")
    }
}
print("PASS device geometry: top- and bottom-fixed slots both stay above Home and turn 54–55 pt into 64–65 pt")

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
