"""主线程 libvlc_media_player_destroy → pthread_join，VLC 线程卡在 input_Close / ca_Flush）。"""
import pathlib, re
s = (pathlib.Path(__file__).resolve().parent.parent / "DouDuo/VLCPlayerBridge.swift").read_text()
m = re.search(r"\n    deinit \{(.*?)\n    \}\n", s, re.S)
assert m, "VLCPlayerController 要有 deinit 接管释放"
body = m.group(1)
assert "mediaPlayer = nil" in body, "deinit 里控制器要先放手"
assert "DispatchQueue.global" in body and "release.player = nil" in body, "最后一次释放要在后台线程"
assert body.index("release.player = mediaPlayer") < body.index("mediaPlayer = nil"), "先交给 release 再放手"
assert not re.search(r"let player = mediaPlayer|guard let player = mediaPlayer", body), "deinit 不能用局部变量拿着播放器（最后一次释放会落回主线程）"
assert "private(set) var mediaPlayer: VLCMediaPlayer!" in s
fresh_release = s.split("private func releaseReplacedPlayer", 1)[1].split("private func logReplaceMode", 1)[0]
assert re.search(
    r"DispatchQueue\.main\.asyncAfter\(deadline: \.now\(\) \+ 0\.5\)[^\n]*\n"
    r"\s*DispatchQueue\.main\.async [^\n]*\n"
    r"\s*DispatchQueue\.global\(qos: \.utility\)\.async [^\n]*\n"
    r"\s*#if DEBUG.*?#endif\s*release\.player = nil",
    fresh_release, re.S,
)
assert fresh_release.index("releasesInFlight += 1") < fresh_release.index("DispatchQueue.global")
assert fresh_release.index("DispatchQueue.global(qos: .utility).async {") < fresh_release.index(".now() + 3")
assert fresh_release.index(".now() + 3") < fresh_release.index("release.player = nil")
assert re.search(r"Task \{ @MainActor [^\n]*\n\s*self\?\.releasesInFlight -= 1", fresh_release)
assert fresh_release.index("release.player = nil") < fresh_release.index("releasesInFlight -= 1")
print("ok vlc release off main")
