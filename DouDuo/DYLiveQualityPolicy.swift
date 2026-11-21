struct DYLiveQualityPolicy<Source> {
    let candidates: [Source]
    let isMissingPreference: Bool
    let allowsCrossQualityFallback: Bool

    // nil is automatic; an empty list is an unavailable manual tier.
    init(sources: [Source], preferredSources: [Source]?) {
        if let preferredSources, !preferredSources.isEmpty {
            candidates = preferredSources
            isMissingPreference = false
            allowsCrossQualityFallback = false
        } else {
            isMissingPreference = preferredSources != nil && !sources.isEmpty
            allowsCrossQualityFallback = true
            candidates = sources
        }
    }
}

enum DYLiveSourceFailure: String {
    case timeout = "startup timeout"
    case playback = "decoder/network error"

    func message(requiredQualityName: String?) -> String {
        guard let name = requiredQualityName else { return "直播连接失败，请重试或上滑换台" }
        switch self {
        case .timeout: return "\(name)暂时播放不了（连接超时）"
        case .playback: return "\(name)播放出错"
        }
    }
}
