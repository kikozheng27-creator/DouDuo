import CoreGraphics

enum DYCommentHeaderInset {
    static let closeTarget: CGFloat = 44

    /// The panel can already start below the status bar, including in a sheet.
    static func resolve(windowSafeTop: CGFloat, paneTop: CGFloat, paneWidth: CGFloat,
                        activeOcclusions: [CGRect]) -> CGFloat {
        var top = max(0, max(0, windowSafeTop) - paneTop)
        // Measure from the panel's stationary top edge, not the padded header.
        for region in activeOcclusions.sorted(by: { $0.minY < $1.minY }) where region.width > 1 && region.height > 1 {
            let buttonRow = CGRect(x: 0, y: top, width: paneWidth, height: closeTarget)
            if buttonRow.intersects(region) { top = max(top, region.maxY) }
        }
        return top
    }
}
