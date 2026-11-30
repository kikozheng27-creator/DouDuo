"""音频会话守卫：前台不让第三方（VLC）关会话，我们自己要关的地方必须包 allowDeactivate。"""
import pathlib
import re
import subprocess
import tempfile
root = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
bad = []
for f in root.glob("*.swift"):
    if f.name == "DDAudioSessionGuard.swift": continue
    lines = f.read_text().splitlines()
    for i, l in enumerate(lines):
        if re.search(r"AVAudioSession\.sharedInstance\(\)\.setActive\(false", l):
            ctx = "\n".join(lines[max(0, i - 3):i + 1])
            if "allowDeactivate" not in ctx and "DOUDUO_AUDIOGUARD_TEST" not in "\n".join(lines[max(0, i - 15):i]):
                bad.append(f"{f.name}:{i+1}")
app = (root / "DouDuoApp.swift").read_text()
assert "DDAudioSessionGuard.install()" in app, "启动时要装守卫"
g = (root / "DDAudioSessionGuard.swift").read_text()
assert 'NSSelectorFromString("setActive:withOptions:error:")' in g and 'NSSelectorFromString("setActive:error:")' in g
assert 'let backgroundPlayback = UserDefaults.standard.bool(forKey: "douyin_bg_play_v1")' in g
assert "allowDepth > 0 || (!foreground && retiredReleases == 0 && !backgroundPlayback)" in g
assert 'foreground ? "foreground" : (retiredReleases > 0 ? "retired-release" : "background-playback")' in g
for method, operation in (("beginRetiredRelease", "+="), ("endRetiredRelease", "-=")):
    body = g.split(f"static func {method}() {{", 1)[1].split("\n    }", 1)[0]
    assert body.index("lock.lock()") < body.index(f"retiredReleases {operation} 1")
    assert "defer { lock.unlock() }" in body

bridge = (root / "VLCPlayerBridge.swift").read_text()
release = bridge.split("private func releaseReplacedPlayer", 1)[1].split("\n    }", 1)[0]
assert re.search(
    r"DDAudioSessionGuard\.beginRetiredRelease\(\).*?DispatchQueue\.global\(qos: \.utility\)\.async \{"
    r".*?release\.player = nil\s+DDAudioSessionGuard\.endRetiredRelease\(\)",
    release, re.S,
)
assert all(bridge.count(f"DDAudioSessionGuard.{method}()") == 1
           for method in ("beginRetiredRelease", "endRetiredRelease"))

model = (root / "DouyinLiveRoom.swift").read_text()
warm = (root / "DYFeedLiveWarm.swift").read_text()
adopt = model.split("private func adoptWarm(", 1)[1].split("\n    }", 1)[0]
assert adopt.index("DYFeedLiveWarm.stopLater(old, retiring: true)") < adopt.index("vlc = w.controller")
token = "final class RetiredRelease" + g.split("final class RetiredRelease", 1)[1].split("\n    }", 1)[0] + "\n}"
assert "init() { DDAudioSessionGuard.beginRetiredRelease() }" in token
assert "deinit { DDAudioSessionGuard.endRetiredRelease() }" in token
assert 'DispatchQueue(label: "douduo.audio.retired-release")' in token
stop_timeout = token.split("func stopStarted()", 1)[1].split("func releaseStarted()", 1)[0]
release_timeout = token.split("func releaseStarted()", 1)[1].split("func finish()", 1)[0]
for body, seconds in ((stop_timeout, 60), (release_timeout, 10)):
    assert re.search(rf"asyncAfter\(deadline: \.now\(\) \+ {seconds}\) \{{ \[weak self\] in\s+self\?\.finish\(\)", body)
assert token.count("asyncAfter(") == 2
later = warm.split("static func stopLater(", 1)[1].split("\n    }", 1)[0]
plain, delayed = later.split("silenceNow(c)", 1)
assert plain.index("pendingStops.removeValue(forKey: key)") < plain.index("previous?.work.cancel()")
assert re.search(r"let audioProtection = previous\?\.audioProtection\s+\?\? \(retiring && c\.retiredAudioRelease == nil", plain)
assert plain.index("let audioProtection = previous?.audioProtection") < plain.index("stop(c, audioProtection: audioProtection)")
assert delayed.index("pendingStops[key]?.id == id") < delayed.index("pendingStops.removeValue(forKey: key)") < delayed.index("stop(c, audioProtection: pending.audioProtection)")
assert "PendingStop(id: id, work: work, audioProtection: audioProtection)" in delayed
stop = warm.split("private static func stop(_ c:", 1)[1].split("\n    }", 1)[0]
adopt_protection = "if c.retiredAudioRelease == nil, let audioProtection { c.retiredAudioRelease = audioProtection }"
assert stop.index(adopt_protection) < stop.index("c.retiredAudioRelease?.stopStarted()") < stop.index("c.stop()")
assert stop.index("c.stop()") < stop.index("lingering.append(c)") < stop.index("DispatchQueue.main.asyncAfter(deadline: .now() + 10)")
assert warm.count("c.retiredAudioRelease = audioProtection") == 1
cancel = warm.split("static func cancelPendingStop(", 1)[1].split("\n    }", 1)[0]
assert "pendingStops.removeValue(forKey: ObjectIdentifier(c))?.work.cancel()" in cancel
assert "retiredAudioRelease" not in cancel
controller_release = bridge.split("deinit {", 1)[1].split("\n    }", 1)[0]
assert controller_release.index("let audioProtection = retiredAudioRelease") < controller_release.index("DispatchQueue.global(qos: .utility).async")
assert re.search(
    r"DispatchQueue\.global\(qos: \.utility\)\.async \{\s+audioProtection\?\.releaseStarted\(\)\s+"
    r"defer \{ audioProtection\?\.finish\(\) \}\s+release\.player = nil",
    controller_release,
)
assert "VLCPlayerCensus.releaseStarted()" in controller_release and "VLCPlayerCensus.releaseFinished()" in controller_release

# Exercise the production holder with a deterministic clock, including a retained token whose worker never returns.
harness = r"""
import Foundation

struct Clock {
    static var time = 0
    static func now() -> Clock { Clock(seconds: time) }
    let seconds: Int
    static func + (lhs: Clock, rhs: Int) -> Clock { Clock(seconds: lhs.seconds + rhs) }
}

struct TestQueue {
    init(label: String) {}
    static var jobs: [(Clock, () -> Void)] = []
    func asyncAfter(deadline: Clock, execute: @escaping () -> Void) {
        Self.jobs.append((deadline, execute))
    }
    static func advance(to end: Int) {
        while let next = jobs.indices.min(by: { jobs[$0].0.seconds < jobs[$1].0.seconds }),
              jobs[next].0.seconds <= end {
            let (deadline, run) = jobs.remove(at: next)
            Clock.time = deadline.seconds
            run()
        }
        Clock.time = end
    }
}

enum DDAudioSessionGuard {
    static var holds = 0
    static var ended = 0
    static func beginRetiredRelease() { holds += 1 }
    static func endRetiredRelease() { holds -= 1; ended += 1; precondition(holds >= 0) }
}
""" + token.replace("DispatchQueue(label:", "TestQueue(label:") + r"""

func expect(_ count: Int, ended: Int) {
    precondition(DDAudioSessionGuard.holds == count && DDAudioSessionGuard.ended == ended)
}

// A cancelled pending work item drops its protection without waiting for a timer.
weak var cancelled: RetiredRelease?
do {
    let pending = RetiredRelease()
    cancelled = pending
    expect(1, ended: 0)
}
precondition(cancelled == nil)
expect(0, ended: 1)

// Hold through the pending stop, the full linger, and any delay before the worker starts.
let delayed = RetiredRelease()
TestQueue.advance(to: 4)
expect(1, ended: 1)
delayed.stopStarted()
TestQueue.advance(to: 14)
expect(1, ended: 1)
TestQueue.advance(to: 15)
expect(1, ended: 1)
delayed.releaseStarted()
TestQueue.advance(to: 24)
expect(1, ended: 1)
TestQueue.advance(to: 25)
expect(0, ended: 2)
delayed.finish()  // The previously hung release eventually finishes.
expect(0, ended: 2)

// A completed release wins over both deadlines.
let completed = RetiredRelease()
completed.stopStarted()
TestQueue.advance(to: 35)
expect(1, ended: 2)
completed.releaseStarted()
TestQueue.advance(to: 36)
completed.finish()
expect(0, ended: 3)
TestQueue.advance(to: 85)
expect(0, ended: 3)

// A controller that never reaches the release worker still expires 60 s after its first stop.
let retained = RetiredRelease()
retained.stopStarted()
TestQueue.advance(to: 144)
expect(1, ended: 3)
retained.stopStarted()
TestQueue.advance(to: 145)
expect(0, ended: 4)

// A late worker cannot extend the hard cap from the original stop.
let late = RetiredRelease()
late.stopStarted()
TestQueue.advance(to: 204)
late.releaseStarted()
expect(1, ended: 4)
TestQueue.advance(to: 205)
expect(0, ended: 5)
TestQueue.advance(to: 214)
late.finish()
expect(0, ended: 5)
withExtendedLifetime((delayed, completed, retained, late)) {}
"""

with tempfile.TemporaryDirectory(prefix="retired-audio-") as tmp:
    source = pathlib.Path(tmp) / "main.swift"
    source.write_text(harness)
    binary = source.with_name("retired-audio")
    subprocess.run(["swiftc", str(source), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=5)

assert bad == [], "自己关会话没包 allowDeactivate（前台会被守卫拦掉）: " + ", ".join(bad)
print("ok audio guard")
