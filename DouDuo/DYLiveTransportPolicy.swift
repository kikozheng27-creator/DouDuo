import Foundation

enum DYLiveTransportPolicy {
    enum Failure: String {
        case error, timeout, watchdog, stall
    }

    /// Owned by one room visit or one recommendation card.
    struct FallbackMemo {
        private var reasons: [URL: Failure] = [:]

        subscript(url: URL) -> Failure? { reasons[url] }

        mutating func record(_ attempt: Attempt) {
            guard let reason = attempt.fallbackReason else { return }
            reasons[attempt.originalURL] = reason
        }
    }

    struct Attempt {
        let originalURL: URL
        private(set) var url: URL
        private(set) var id = UUID()
        private(set) var fallbackReason: Failure?
        private var hasShownPicture = false
        private var mayFallback: Bool

        init(url: URL, isFLV: Bool, preferHTTPS: Bool, fallbackMemo: FallbackMemo = .init()) {
            originalURL = url
            fallbackReason = isFLV ? fallbackMemo[url] : nil
            let https = isFLV && preferHTTPS && fallbackReason == nil ? DYLiveTransportPolicy.httpsURL(from: url) : nil
            self.url = https ?? url
            mayFallback = https != nil
        }

        mutating func noteDisplayedPictures(_ count: Int32?) {
            if let count, count > 0 { hasShownPicture = true }
        }

        /// A physical replay keeps this attempt ID. A protocol transition replaces it.
        mutating func consumeFallback(for attemptID: UUID, reason: Failure) -> URL? {
            guard id == attemptID, mayFallback, !hasShownPicture else { return nil }
            mayFallback = false
            fallbackReason = reason
            id = UUID()
            url = originalURL
            return url
        }
    }

    private static func httpsURL(from url: URL) -> URL? {
        guard url.pathExtension.lowercased() != "m3u8" else { return nil }
        let original = url.absoluteString
        guard original.prefix(7).lowercased() == "http://" else { return nil }
        let remainder = original.dropFirst(7)
        guard let rewritten = URL(string: "https://" + remainder),
              rewritten.absoluteString.dropFirst(8).utf8.elementsEqual(remainder.utf8) else { return nil }
        return rewritten
    }
}
