import Foundation

enum DYLiveTransportPolicy {
    enum Failure: String {
        case error, timeout, watchdog, downgrade, stall
    }

    struct Attempt {
        let originalURL: URL
        private(set) var url: URL
        private(set) var id = UUID()
        private(set) var fallbackReason: Failure?
        private var mayFallback: Bool

        init(url: URL, isFLV: Bool, preferHTTPS: Bool) {
            originalURL = url
            let https = isFLV && preferHTTPS ? DYLiveTransportPolicy.httpsURL(from: url) : nil
            self.url = https ?? url
            mayFallback = https != nil
        }

        /// A physical replay keeps this attempt ID. A protocol transition replaces it.
        mutating func consumeFallback(for attemptID: UUID, reason: Failure) -> URL? {
            guard id == attemptID, mayFallback else { return nil }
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
