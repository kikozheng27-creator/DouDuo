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
        let fallback = current.consumeFallback(for: beforeRetry, reason: .watchdog)
        #expect(fallback == original)
        #expect(current.id != beforeRetry)
        #expect(current.fallbackReason == .watchdog)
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

    @Test(arguments: [DYLiveTransportPolicy.Failure.error, .timeout, .watchdog, .stall])
    func fallbackIsAvailableOnlyBeforeTheFirstPicture(reason: DYLiveTransportPolicy.Failure) throws {
        let original = try #require(URL(string: "http://example.test/live.flv"))
        var beforePicture = DYLiveTransportPolicy.Attempt(url: original, isFLV: true, preferHTTPS: true)
        beforePicture.noteDisplayedPictures(nil)
        beforePicture.noteDisplayedPictures(-1)
        beforePicture.noteDisplayedPictures(0)
        var afterPicture = beforePicture
        afterPicture.noteDisplayedPictures(1)
        afterPicture.noteDisplayedPictures(0)
        afterPicture.noteDisplayedPictures(nil)

        let refused = afterPicture.consumeFallback(for: afterPicture.id, reason: reason)
        #expect(refused == nil)
        #expect(afterPicture.url.scheme == "https")
        #expect(afterPicture.fallbackReason == nil)
        let fallback = beforePicture.consumeFallback(for: beforePicture.id, reason: reason)
        #expect(fallback == original)
    }

    @Test func memoRemembersOnlyRecordedFallbackForTheOriginalCandidate() throws {
        let original = try #require(URL(string: "http://example.test/live.flv?variant=1"))
        let other = try #require(URL(string: "http://example.test/live.flv?variant=2"))
        let native = try #require(URL(string: "https://example.test/live.flv?variant=1"))
        var memo = DYLiveTransportPolicy.FallbackMemo()
        var first = DYLiveTransportPolicy.Attempt(url: original, isFLV: true, preferHTTPS: true)
        memo.record(first)
        #expect(memo[original] == nil)
        let fallback = first.consumeFallback(for: first.id, reason: .timeout)
        #expect(fallback == original)
        #expect(memo[original] == nil)
        memo.record(first)

        var reconnect = DYLiveTransportPolicy.Attempt(url: original, isFLV: true, preferHTTPS: true, fallbackMemo: memo)
        #expect(reconnect.id != first.id)
        #expect(reconnect.url == original)
        #expect(reconnect.fallbackReason == .timeout)
        let duplicate = reconnect.consumeFallback(for: reconnect.id, reason: .error)
        #expect(duplicate == nil)

        let otherCandidate = DYLiveTransportPolicy.Attempt(url: other, isFLV: true, preferHTTPS: true, fallbackMemo: memo)
        #expect(otherCandidate.url.scheme == "https")
        let hls = DYLiveTransportPolicy.Attempt(url: original, isFLV: false, preferHTTPS: true, fallbackMemo: memo)
        #expect(hls.url == original)
        #expect(hls.fallbackReason == nil)
        var nativeHTTPS = DYLiveTransportPolicy.Attempt(url: native, isFLV: true, preferHTTPS: true, fallbackMemo: memo)
        memo.record(nativeHTTPS)
        #expect(memo[native] == nil)
        #expect(nativeHTTPS.url == native)
        let nativeFallback = nativeHTTPS.consumeFallback(for: nativeHTTPS.id, reason: .error)
        #expect(nativeFallback == nil)

        var adoptingRoom = DYLiveTransportPolicy.FallbackMemo()
        let inAnotherRoom = DYLiveTransportPolicy.Attempt(url: original, isFLV: true, preferHTTPS: true, fallbackMemo: adoptingRoom)
        #expect(inAnotherRoom.url == native)
        adoptingRoom.record(reconnect)
        let afterHandoff = DYLiveTransportPolicy.Attempt(url: original, isFLV: true, preferHTTPS: true, fallbackMemo: adoptingRoom)
        #expect(afterHandoff.url == original)
        #expect(afterHandoff.fallbackReason == .timeout)

        memo = .init()
        let afterRoomChange = DYLiveTransportPolicy.Attempt(url: original, isFLV: true, preferHTTPS: true, fallbackMemo: memo)
        #expect(afterRoomChange.url == native)
        #expect(afterRoomChange.fallbackReason == nil)
    }
}
