"""Run the production Featured detail scheduler with a clock and transport fixture."""
from pathlib import Path
import subprocess
import tempfile

APP = Path(__file__).resolve().parents[1] / "DouDuo"


def section(source, start, end):
    left = source.index(start)
    return source[left:source.index(end, left + len(start))]


FIXTURE = r"""
@MainActor enum Clock {
    static var now: TimeInterval = 0
}

struct DYLiveRoom {
    let id: String
    let webRid: String
    let url: URL
    func hlsURL(for quality: String) -> URL? { quality == "HD1" ? url : nil }
}

@MainActor final class DouyinBridge {
    let detail = DYLiveRoom(id: "room", webRid: "web", url: URL(string: "https://fixture.invalid/detail")!)
    var followSession = 1
    var prefetches = 0
    var lookups = 0
    var reply: CheckedContinuation<DYFeaturedPiPMetadata?, Never>?

    func prefetchFeaturedPiP(_ input: DYFeaturedPiPInput) -> Task<DYFeaturedPiPMetadata?, Never>? {
        prefetches += 1
        return Task { await withCheckedContinuation { reply = $0 } }
    }

    func resolveLivePlaybackRoom(webRid: String) async -> DYLiveRoom? {
        lookups += 1
        return detail
    }
}

@MainActor final class Model {
    struct Session { var preparing = true }
    let input = DYFeaturedPiPInput(generation: UUID(), roomID: "room", webRid: "web",
                                  quality: "HD1", listedHLS: URL(string: "https://fixture.invalid/listed")!)
    var pipSession = Session()
    var featuredPrefetchInput: DYFeaturedPiPInput? { input }
    var pendingFeaturedPiPInput: DYFeaturedPiPInput?
    var pipAttempts = DYLivePiPAttempts()
    weak var featuredPiPBridge: DouyinBridge?
    var featuredPiPDetail: DYFeaturedPiPDetail?
    var replacements = 0
    func preparePiPHandoffIfNeeded() { replacements += 1 }

    func beginPrefetch(using bridge: DouyinBridge) async -> Task<DYFeaturedPiPMetadata?, Never> {
        updateFeaturedPrefetch(input, using: bridge)
        updateFeaturedPrefetch(input, using: bridge)
        while bridge.reply == nil { await Task.yield() }
        precondition(bridge.prefetches == 1 && bridge.lookups == 0)
        return featuredPrefetch!.task
    }

    func failListed() {
        _ = pipAttempts.record(.noPicture)
        pipSession.preparing = false
        pendingFeaturedPiPInput = input
    }

    /* fields */
    /* scheduler */
}

@main @MainActor enum Scenarios {
    static func main() async {
        for result in ["fresh", "pending", "expired", "empty", "listed succeeds"] {
            let model = Model()
            let bridge = DouyinBridge()
            Clock.now = 0
            let prefetch = await model.beginPrefetch(using: bridge)
            let metadata = DYFeaturedPiPMetadata(url: bridge.detail.url, receivedAt: Clock.now)
            if result != "pending" {
                bridge.reply?.resume(returning: result == "empty" ? nil : metadata)
                _ = await prefetch.value
            }
            await model.resolveFeaturedPiP(model.input, using: bridge)
            precondition(model.replacements == 0 && bridge.lookups == 0)
            if result == "listed succeeds" {
                model.updateFeaturedPrefetch(nil, using: bridge)
                precondition(prefetch.isCancelled && model.featuredPiPDetail == nil)
                continue
            }

            Clock.now = result == "expired" ? 15 : 2
            model.failListed()
            let resolution = Task { await model.resolveFeaturedPiP(model.input, using: bridge) }
            if result == "pending" { bridge.reply?.resume(returning: metadata) }
            await resolution.value
            precondition(model.replacements == 1 && model.featuredPiPDetail?.url == bridge.detail.url)
            precondition(bridge.lookups == (result == "expired" || result == "empty" ? 1 : 0))
        }
    }
}
"""


def main():
    live = (APP / "DouyinLiveRoom.swift").read_text()
    types = section(live, "struct DYFeaturedPiPInput:", "enum DDLogWriter")
    fields = section(live, "    private var prefetchGeneration:", "    private var pipActiveObserver:")
    scheduler = section(live, "    func updateFeaturedPrefetch(", "    private func suspendForBackground()")
    assert "model.updateFeaturedPrefetch(input, using: bridge)" in live
    assert "await model.resolveFeaturedPiP(detailInput, using: bridge)" in live
    program = "import Foundation\n" + types + FIXTURE.replace("/* fields */", fields).replace(
        "/* scheduler */", scheduler.replace("ProcessInfo.processInfo.systemUptime", "Clock.now"))
    with tempfile.TemporaryDirectory(prefix="featured-pip-cold-start-") as temporary:
        root = Path(temporary)
        source, binary = root / "Scenarios.swift", root / "check"
        source.write_text(program)
        subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path", str(root / "cache"),
                        str(APP / "DYLivePiPPolicy.swift"), str(source), "-o", str(binary)], check=True)
        subprocess.run([str(binary)], check=True, timeout=15)


if __name__ == "__main__":
    main()
