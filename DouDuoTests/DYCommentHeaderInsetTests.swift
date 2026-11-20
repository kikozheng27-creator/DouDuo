import CoreGraphics
import Testing

@Suite("评论标题安全区")
struct DYCommentHeaderInsetTests {
    @Test func outerSheetClearsTheStatusBar() {
        #expect(DYCommentHeaderInset.resolve(windowSafeTop: 54, paneTop: 260, paneWidth: 390,
                                             activeOcclusions: []) == 0)
    }

    @Test func panePulledUnderTheStatusBarPadsTheHeader() {
        #expect(DYCommentHeaderInset.resolve(windowSafeTop: 54, paneTop: 0, paneWidth: 380,
                                             activeOcclusions: []) == 54)
    }

    @Test func cameraOcclusionPadsTheHeaderPastItsLowerEdge() {
        let camera = CGRect(x: 256, y: 10, width: 72, height: 22)
        #expect(DYCommentHeaderInset.resolve(windowSafeTop: 54, paneTop: 54, paneWidth: 360,
                                             activeOcclusions: [camera]) == 32)
    }

    @Test func negativeMeasurementsCollapseToZero() {
        #expect(DYCommentHeaderInset.resolve(windowSafeTop: -4, paneTop: 0, paneWidth: 390,
                                             activeOcclusions: []) == 0)
    }

    @Test func negativePaneOriginClearsTheWholeStatusBar() {
        #expect(DYCommentHeaderInset.resolve(windowSafeTop: 54, paneTop: -8, paneWidth: 380,
                                             activeOcclusions: []) == 62)
    }

    @Test func partialOverlapDoesNotDoublePadAnAlreadyInsetSidePane() {
        #expect(DYCommentHeaderInset.resolve(windowSafeTop: 54, paneTop: 40, paneWidth: 380,
                                             activeOcclusions: []) == 14)
        #expect(DYCommentHeaderInset.resolve(windowSafeTop: 54, paneTop: 54, paneWidth: 380,
                                             activeOcclusions: []) == 0)
    }

    @Test func lowerAndAdjacentOcclusionsDoNotMoveTheButton() {
        let regions = [CGRect(x: 12, y: 250, width: 58, height: 25),
                       CGRect(x: -72, y: 0, width: 60, height: 40)]
        #expect(DYCommentHeaderInset.resolve(windowSafeTop: 0, paneTop: 0, paneWidth: 320,
                                             activeOcclusions: regions) == 0)
        #expect(DYCommentHeaderInset.closeTarget == 44)
    }
}
