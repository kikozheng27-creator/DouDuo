"""音频会话守卫：前台不让第三方（VLC）关会话，我们自己要关的地方必须包 allowDeactivate。"""
import pathlib, re, sys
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
assert bad == [], "自己关会话没包 allowDeactivate（前台会被守卫拦掉）: " + ", ".join(bad)
print("ok audio guard")
