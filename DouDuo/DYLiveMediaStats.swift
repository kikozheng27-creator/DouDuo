import Darwin
import Dispatch
import Foundation
import VLCKitSPM

// Keep the full libvlc_media_stats_t layout, including the counters we do not log.
private struct DYLibVLCMediaStats {
    var i_read_bytes: Int32 = 0
    var f_input_bitrate: Float = 0
    var i_demux_read_bytes: Int32 = 0
    var f_demux_bitrate: Float = 0
    var i_demux_corrupted: Int32 = 0
    var i_demux_discontinuity: Int32 = 0
    var i_decoded_video: Int32 = 0
    var i_decoded_audio: Int32 = 0
    var i_displayed_pictures: Int32 = 0
    var i_lost_pictures: Int32 = 0
    var i_played_abuffers: Int32 = 0
    var i_lost_abuffers: Int32 = 0
    var i_sent_packets: Int32 = 0
    var i_sent_bytes: Int32 = 0
    var f_send_bitrate: Float = 0

    static var matchesCLayout: Bool {
        let fields: [PartialKeyPath<Self>] = [
            \.i_read_bytes, \.f_input_bitrate, \.i_demux_read_bytes, \.f_demux_bitrate,
            \.i_demux_corrupted, \.i_demux_discontinuity, \.i_decoded_video, \.i_decoded_audio,
            \.i_displayed_pictures, \.i_lost_pictures, \.i_played_abuffers, \.i_lost_abuffers,
            \.i_sent_packets, \.i_sent_bytes, \.f_send_bitrate,
        ]
        return MemoryLayout<Self>.size == 60 && MemoryLayout<Self>.stride == 60
            && MemoryLayout<Self>.alignment == 4
            && fields.enumerated().allSatisfy { index, field in
                MemoryLayout<Self>.offset(of: field) == index * 4
            }
    }
}

struct DYLiveMediaStats: Sendable {
    let displayedPictures: Int32
    let lostPictures: Int32
    let demuxReadBytes: Int32

    #if DEBUG
    fileprivate let readBytes: Int32
    fileprivate let inputBitrate: Float
    fileprivate let demuxBitrate: Float
    fileprivate let decodedVideo: Int32
    fileprivate let lostAudioBuffers: Int32
    #endif

    fileprivate init(_ counters: DYLibVLCMediaStats) {
        displayedPictures = counters.i_displayed_pictures
        lostPictures = counters.i_lost_pictures
        demuxReadBytes = counters.i_demux_read_bytes
        #if DEBUG
        readBytes = counters.i_read_bytes
        inputBitrate = counters.f_input_bitrate
        demuxBitrate = counters.f_demux_bitrate
        decodedVideo = counters.i_decoded_video
        lostAudioBuffers = counters.i_lost_abuffers
        #endif
    }
}

struct DYLiveMediaStatsRead: Sendable {
    let stats: DYLiveMediaStats?
    let cost: UInt64
    let completedAt = ProcessInfo.processInfo.systemUptime

    #if DEBUG
    var fields: String {
        guard let stats else { return Self.missing(cost: cost) }
        return "stats=ok readBytes=\(stats.readBytes) demuxReadBytes=\(stats.demuxReadBytes) "
            + "inputBitrate=\(stats.inputBitrate) demuxBitrate=\(stats.demuxBitrate) "
            + "decodedVideo=\(stats.decodedVideo) displayedPictures=\(stats.displayedPictures) "
            + "lostPictures=\(stats.lostPictures) lostAudioBuffers=\(stats.lostAudioBuffers) cost=\(cost)"
    }

    static func missing(_ status: String = "unknown", cost: UInt64 = 0) -> String {
        "stats=\(status) readBytes=- demuxReadBytes=- inputBitrate=- demuxBitrate=- "
            + "decodedVideo=- displayedPictures=- lostPictures=- lostAudioBuffers=- cost=\(cost)"
    }
    #endif
}

private enum DYLiveMediaStatsReader {
    private typealias Descriptor = @convention(c) (AnyObject, Selector) -> UnsafeMutableRawPointer?
    // Swift requires a raw pointer in the C function type for a Swift-defined struct.
    private typealias GetStats = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32
    private static let descriptorSelector = NSSelectorFromString("libVLCMediaDescriptor")
    private static let getStats: GetStats? = {
        guard DYLibVLCMediaStats.matchesCLayout,
              let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "libvlc_media_get_stats") else { return nil }
        return unsafeBitCast(symbol, to: GetStats.self)
    }()

    static func read(_ media: VLCMedia) -> DYLiveMediaStatsRead {
        var unavailable: DYLiveMediaStatsRead { DYLiveMediaStatsRead(stats: nil, cost: 0) }
        guard let getStats, media.responds(to: descriptorSelector) else { return unavailable }
        let implementation: IMP? = media.method(for: descriptorSelector)
        guard let implementation else { return unavailable }
        let descriptor = unsafeBitCast(implementation, to: Descriptor.self)
        return withExtendedLifetime(media) {
            guard let handle = descriptor(media, descriptorSelector) else { return unavailable }
            var counters = DYLibVLCMediaStats()
            let start = DispatchTime.now().uptimeNanoseconds
            let result = withUnsafeMutablePointer(to: &counters) { getStats(handle, UnsafeMutableRawPointer($0)) }
            let cost = (DispatchTime.now().uptimeNanoseconds - start) / 1000
            return DYLiveMediaStatsRead(stats: result != 0 ? DYLiveMediaStats(counters) : nil, cost: cost)
        }
    }
}

// Only the media wrapper is held across the native call. The player stays on MainActor.
private struct DYLiveStatsMediaHold: @unchecked Sendable {
    let media: VLCMedia
}

@MainActor
enum DYLiveMediaStatsSampler {
    private static let statsQueue = DispatchQueue(label: "DouDuo.live.stats", qos: .utility)
    private static var statsInFlight = false

    static func sample(_ media: VLCMedia, apply: @escaping @MainActor (DYLiveMediaStatsRead) -> Void) -> Bool {
        guard !Self.statsInFlight else { return false }
        Self.statsInFlight = true
        let heldMedia = DYLiveStatsMediaHold(media: media)
        Self.statsQueue.async {
            let read = DYLiveMediaStatsReader.read(heldMedia.media)
            Task { @MainActor in
                Self.statsInFlight = false
                // Keep the sampled wrapper alive through identity validation.
                withExtendedLifetime(heldMedia) { apply(read) }
            }
        }
        return true
    }
}
