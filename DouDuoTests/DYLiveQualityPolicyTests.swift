import Testing

@Suite("直播清晰度策略")
struct DYLiveQualityPolicyTests {
    private struct Source: Equatable {
        let quality: String
        let isFLV: Bool
        let url: String
    }

    private let hd = Source(quality: "HD1", isFLV: true, url: "https://example.test/hd.flv")
    private let bluRayFLV = Source(quality: "FULL_HD1", isFLV: true, url: "https://example.test/br.flv")
    private let bluRayHLS = Source(quality: "FULL_HD1", isFLV: false, url: "https://example.test/br.m3u8")
    private let sd = Source(quality: "SD1", isFLV: false, url: "https://example.test/sd.m3u8")

    @Test func automaticKeepsTheEntireSourceOrder() {
        let ordered = [hd, bluRayFLV, bluRayHLS, sd]
        let policy = DYLiveQualityPolicy(sources: ordered, preferredSources: nil)
        #expect(policy.candidates == ordered)
        #expect(policy.isMissingPreference == false)
        #expect(policy.allowsCrossQualityFallback)
    }

    @Test func availableManualTierKeepsOnlyItsOwnSourcesInOrder() {
        let policy = DYLiveQualityPolicy(sources: [hd, bluRayFLV, sd, bluRayHLS], preferredSources: [bluRayFLV, bluRayHLS])
        #expect(policy.candidates == [bluRayFLV, bluRayHLS])
        #expect(policy.isMissingPreference == false)
        #expect(policy.allowsCrossQualityFallback == false)
    }

    @Test func manualTierCanUseAURLAlreadyDeduplicatedFromTheAutomaticQueue() {
        let shared = Source(quality: "FULL_HD1", isFLV: hd.isFLV, url: hd.url)
        let policy = DYLiveQualityPolicy(sources: [hd, sd], preferredSources: [shared])
        #expect(policy.candidates == [shared])
        #expect(policy.isMissingPreference == false)
        #expect(policy.allowsCrossQualityFallback == false)
    }

    @Test func missingTierUsesAutomaticOrder() {
        let ordered = [hd, sd]
        let policy = DYLiveQualityPolicy(sources: ordered, preferredSources: [])
        #expect(policy.candidates == ordered)
        #expect(policy.isMissingPreference)
        #expect(policy.allowsCrossQualityFallback)
    }

    @Test func unresolvedRoomDoesNotReportAMissingTier() {
        let policy = DYLiveQualityPolicy<Source>(sources: [], preferredSources: [])
        #expect(policy.candidates.isEmpty)
        #expect(policy.isMissingPreference == false)
        #expect(policy.allowsCrossQualityFallback)
    }

    @Test func manualExhaustionIdentifiesTheTierAndCause() {
        #expect(DYLiveSourceFailure.timeout.message(requiredQualityName: "蓝光") == "蓝光暂时播放不了（连接超时）")
        #expect(DYLiveSourceFailure.playback.message(requiredQualityName: "蓝光") == "蓝光播放出错")
    }

    @Test(arguments: [DYLiveSourceFailure.timeout, .playback])
    func automaticExhaustionKeepsTheExistingMessage(reason: DYLiveSourceFailure) {
        #expect(reason.message(requiredQualityName: nil) == "直播连接失败，请重试或上滑换台")
    }
}
