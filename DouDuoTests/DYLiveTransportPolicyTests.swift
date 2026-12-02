import Foundation
import Testing

struct DYLiveTransportPolicyTests {
    @Test(arguments: ["http", "HTTP", "hTtP"])
    func rewritesOnlyTheLeadingScheme(scheme: String) throws {
        let remainder = "Example.test:80/a%2fb/live.flv?sig=Ab%2F%2b%3D&u=http%3A%2F%2F#t%20é"
        let original = try #require(URL(string: "\(scheme)://\(remainder)"))
        var attempt = DYLiveTransportPolicy.Attempt(url: original, isFLV: true, preferHTTPS: true)

        #expect(attempt.url.scheme == "https")
        #expect(attempt.url.port == 80)
        #expect(attempt.url.absoluteString.dropFirst(8).utf8.elementsEqual(original.absoluteString.dropFirst(7).utf8))
        #expect(attempt.originalURL.absoluteString == original.absoluteString)
        let fallback = attempt.consumeFallback(for: attempt.id, reason: .error)
        #expect(fallback?.absoluteString == original.absoluteString)
    }

    @Test(arguments: [
        "https://example.test:80/live.flv",
        "ddstream://example.test/live.flv",
        "file:///tmp/live.flv",
        "rtmp://example.test/live.flv",
        "http://example.test/live.M3U8?next=.flv"
    ])
    func preservesIneligibleURLs(address: String) throws {
        let original = try #require(URL(string: address))
        var attempt = DYLiveTransportPolicy.Attempt(url: original, isFLV: true, preferHTTPS: true)

        #expect(attempt.url.absoluteString == original.absoluteString)
        let fallback = attempt.consumeFallback(for: attempt.id, reason: .timeout)
        #expect(fallback == nil)
    }

    @Test(arguments: [false, true])
    func preservesHTTPWithSettingOffOrNonFLVCandidate(isFLV: Bool) throws {
        let original = try #require(URL(string: "http://example.test/live"))
        var attempt = DYLiveTransportPolicy.Attempt(url: original, isFLV: isFLV, preferHTTPS: !isFLV)

        #expect(attempt.url == original)
        let fallback = attempt.consumeFallback(for: attempt.id, reason: .watchdog)
        #expect(fallback == nil)
    }

    @Test func consumesFallbackOnceAndRejectsStaleAttempts() throws {
        let original = try #require(URL(string: "http://example.test/live.flv"))
        let old = DYLiveTransportPolicy.Attempt(url: original, isFLV: true, preferHTTPS: true)
        var current = DYLiveTransportPolicy.Attempt(url: original, isFLV: true, preferHTTPS: true)
        let beforeRetry = current.id

        let staleFallback = current.consumeFallback(for: old.id, reason: .timeout)
        #expect(staleFallback == nil)
        #expect(current.url.scheme == "https")
        let fallback = current.consumeFallback(for: beforeRetry, reason: .downgrade)
        #expect(fallback == original)
        #expect(current.id != beforeRetry)
        #expect(current.fallbackReason == .downgrade)
        let repeatedFallback = current.consumeFallback(for: current.id, reason: .error)
        #expect(repeatedFallback == nil)
        #expect(current.url == original)
    }

    @Test func keepsHTTPAndNativeHTTPSAsDistinctCandidates() throws {
        let http = try #require(URL(string: "http://example.test/live.flv"))
        let https = try #require(URL(string: "https://example.test/live.flv"))
        var upgraded = DYLiveTransportPolicy.Attempt(url: http, isFLV: true, preferHTTPS: true)
        let native = DYLiveTransportPolicy.Attempt(url: https, isFLV: true, preferHTTPS: true)

        #expect(upgraded.url == native.url)
        #expect(Set([upgraded.originalURL, native.originalURL]).count == 2)
        let fallback = upgraded.consumeFallback(for: upgraded.id, reason: .stall)
        #expect(fallback == http)
    }
}
