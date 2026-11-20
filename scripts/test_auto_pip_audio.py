#!/usr/bin/env python3
"""自动画中画的声音口径
前台变速照样交给独立引擎（不断声），只在离开 App、要进系统画中画时把声音交回 AVPlayer 原生。"""
import re, sys
from pathlib import Path
root = Path(__file__).resolve().parent.parent
pip = (root / "DouDuo/DYAutoPiP.swift").read_text()
controller = (root / "DouDuo/DYPictureInPicture.swift").read_text()
player = (root / "DouDuo/ShortVideoPlayer.swift").read_text()
seam = (root / "DouDuo/SeamlessAudioPlayer.swift").read_text()
fail = 0
def check(ok, msg):
    global fail
    print(("PASS " if ok else "FAIL ") + msg); fail += 0 if ok else 1

body = re.search(r"static func bindsNativeAudio\(preference: Bool, cleanScreen: Bool\) -> Bool \{\s*([^}]*)\}", pip)
check(body is not None and body.group(1).strip() == "cleanScreen", "绑定时只有清屏全程锁原生声音，自动画中画不锁")
check("DYAutoPiP.bindsNativeAudio(preference: autoPiP, cleanScreen: cleanScreen)" in player, "PlayerPage 绑定声音用 bindsNativeAudio")
check("DYAutoPiP.requiresNativeAudio(preference: autoPiP, cleanScreen: cleanScreen)" not in player.split("private func bindSeamlessAudio")[1].split("private func setup")[0],
      "绑定处不再用 requiresNativeAudio（那会让前台加速断声）")
pb = player.split("private func pauseForBackground()")[1].split("private func pauseInlineForBackground")[0]
i_keep = pb.find("if keepsPlaybackOnBackgroundExit {")
i_sample = pb.find("pictureInPicture.notePlayingOnExit()")
i_back = pb.find('seamAudio.returnToNativeAudio(reason: "pip-exit")')
keep_policy = player.split("private var keepsPlaybackOnBackgroundExit:", 1)[1].split("}", 1)[0]
check(0 <= i_keep < i_sample < i_back and "pictureInPicture.keepsPlaybackOnExit" in keep_policy,
      "保留播放进画中画的分支里先采样，再把声音交回原生")
check(re.search(r"willResignActiveNotification\)\) \{ _ in\s*"
                r"pictureInPicture\.sampleShortVideoPlaybackOnExit\(keepingPlayback: keepsPlaybackOnBackgroundExit\)"
                r"\s*pauseForBackground\(\)", player) is not None,
      "实际离开前台时先采样（包括未获准保播），再执行可能交回原生声音的后台策略")
sampler = controller.split("func sampleShortVideoPlaybackOnExit(", 1)[1].split("func didEnterBackground", 1)[0]
check("guard onStarted == nil" in sampler and "playingWhenLeaving = keepingPlayback &&" in sampler,
      "短视频采样以本次是否保播及当前速率覆盖旧值")
will_start = controller.split("func pictureInPictureControllerWillStartPictureInPicture", 1)[1].split(
    "func pictureInPictureControllerDidStartPictureInPicture", 1)[0]
check("if onStarted == nil, !playingWhenLeaving { notePlayingOnExit() }" in will_start
      and "playingWhenLeaving = (layer?.player?.rate" not in will_start,
      "短视频 willStart 只补记在播，不用此刻可能已被系统停住的速率覆盖离开时的采样")
return_to_inline = controller.split("func returnToInline()", 1)[1].split("private func applyReturnPlaybackSnapshot", 1)[0]
check(0 <= return_to_inline.find("applyReturnPlaybackSnapshot()") < return_to_inline.find("playingWhenLeaving = false"),
      "启动中返回时先消费离开前的播放意图")
did_stop = controller.split("func pictureInPictureControllerDidStopPictureInPicture", 1)[1].split(
    "layer?.player?.isMuted = true", 1)[0]
check("applyReturnPlaybackSnapshot()" in did_stop and "didApplyShortVideoReturnSnapshot = false" not in did_stop,
      "短视频停止后仍对迟到的恢复回调去重")
unavailable = player.split("onPictureInPictureUnavailable: {", 1)[1].split("onPictureInPictureResume:", 1)[0]
pause = "if !DDPlayback.bgPlay { pauseInlineForBackground() }"
release = "DDPlayback.shared.releaseAudioSessionIfIdleInBackground()"
check(pause in unavailable and release in unavailable and unavailable.index(pause) < unavailable.index(release),
      "短视频画中画未能启动时保留后台播放选项，按原策略暂停后复查音频会话")
close = player.split("onPictureInPictureClose: {", 1)[1].split("onPictureInPictureUnavailable:", 1)[0]
check(0 <= close.find("pauseInlineForBackground()") < close.find(release),
      "后台关闭小窗后先暂停，再复查音频会话")
check("func returnToNativeAudio(reason: String) -> Bool" in seam, "SeamlessController 有就地交回原生的接口")
rb = seam.split("func returnToNativeAudio(reason: String) -> Bool")[1].split("private func beginEngineHandoff")[0]
check("enableAudioTracks" in rb and "stopEngineOutput()" in rb and "cancelHandoff()" in rb, "交回时停引擎、作废进行中的交接、重新打开原生音轨")
sampler_src = controller.split("func sampleShortVideoPlaybackOnExit", 1)[1].split("func didEnterBackground", 1)[0]
check("guard onStarted == nil, !starting, !active" in sampler_src,
      "启动已在进行时，失焦采样不覆盖本次已记下的播放意图")
did_stop_src = controller.split("func pictureInPictureControllerDidStopPictureInPicture", 1)[1].split("func pictureInPictureController(", 1)[0]
check(0 <= did_stop_src.find("applyReturnPlaybackSnapshot()") < did_stop_src.find("starting = false"),
      "短视频 didStop 先定返回快照，再清启动状态")
print(f"checks failed={fail}")
sys.exit(1 if fail else 0)
