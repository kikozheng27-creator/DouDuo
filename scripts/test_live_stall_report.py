#!/usr/bin/env python3
"""Fixture and source-scope checks for DEBUG live stall diagnostics."""
import json
from pathlib import Path
import re
import subprocess
import sys
import unittest

from live_stall_report import AUTOTEST_TIERS, analyze, parse

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "scripts/fixtures/live_stall"
PROBE = ROOT / "DouDuo/DYLiveStallProbe.swift"
STATS = ROOT / "DouDuo/DYLiveMediaStats.swift"
APP_CHANGES = ("DouyinLiveRoom.swift", "VLCPlayerBridge.swift", "DYSettingsScreen.swift", "DouyinFeedView.swift")
FRAMEWORKS = ROOT / "Vendor/VLCKit/VLCKit-all.xcframework"
IOS_SLICES = ("ios-arm64_armv7_armv7s", "ios-arm64_i386_x86_64-simulator")


def fixture(name, run=None):
    with (FIXTURES / name).open(encoding="utf-8") as handle:
        return analyze(parse(handle, run))


def swift_paths():
    result = subprocess.check_output(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--", "*.swift"], cwd=ROOT
    ).decode()
    return [path for path in result.split("\0") if path]


def release_source(source):
    """Keep ordinary Swift and preserve conditionals unrelated to DEBUG."""
    output, layers = [], []
    for line in source.splitlines():
        token = line.strip()
        if token.startswith("#if "):
            layer = False if token == "#if DEBUG" else None
            layers.append(layer)
            if layer is None and False not in layers:
                output.append(line)
        elif token == "#else" or token.startswith("#elseif "):
            if layers[-1] is None:
                if False not in layers:
                    output.append(line)
            elif token == "#else":
                layers[-1] = not layers[-1]
            else:
                raise AssertionError("Unexpected #elseif in DEBUG scope")
        elif token == "#endif":
            if layers.pop() is None and False not in layers:
                output.append(line)
        elif False not in layers:
            output.append(line)
    if layers:
        raise AssertionError("Unbalanced Swift conditional")
    return output


class ReportTests(unittest.TestCase):
    def test_adaptive_events_keep_only_allowed_values(self):
        report = analyze(parse([
            "LS1 run=abcdef01 t=1000 attempt=1 ev=autoq from=HD1 to=SD2 reason=continuous dryrun=1",
            "LS1 run=abcdef01 t=1500 attempt=1 ev=autoq from=SD2 to=SD1 reason=window dryrun=0",
            "LS1 run=abcdef01 t=2000 attempt=2 ev=autoq-block reason=pip",
            "LS1 run=abcdef01 t=3000 attempt=2 ev=autoq from=invalid to=ORIGION reason=secret dryrun=9",
        ]))
        decision, window, block, malformed = report["events"]
        self.assertEqual((decision["from"], decision["to"], decision["reason"], decision["dryrun"]),
                         ("HD1", "SD2", "continuous", 1))
        self.assertEqual((window["from"], window["to"], window["reason"], window["dryrun"]),
                         ("SD2", "SD1", "window", 0))
        self.assertEqual((block["event"], block["reason"]), ("autoq-block", "pip"))
        self.assertEqual((malformed["from"], malformed["to"], malformed["reason"], malformed["dryrun"]),
                         ("unknown", "unknown", "unknown", None))

    def test_upgrade_network_and_trial_outcomes(self):
        report = analyze(parse([
            "LS1 run=abcdef01 t=1000 attempt=1 ev=autoq from=SD1 to=SD2 reason=upgrade dryrun=1",
            "LS1 run=abcdef01 t=2000 attempt=1 ev=autoq from=ORIGION to=HD1 reason=network dryrun=0",
            "LS1 run=abcdef01 t=3000 attempt=2 load=3 ev=autoq-trial result=confirmed to=SD2 reason=picture",
            "LS1 run=abcdef01 t=4000 attempt=3 load=4 ev=autoq-trial result=failed to=HD1 reason=timeout",
            "LS1 run=abcdef01 t=5000 attempt=4 load=5 ev=autoq-trial result=cancelled to=HD1 reason=ownership",
            "LS1 run=abcdef01 t=6000 attempt=5 load=6 ev=autoq-trial result=private to=private reason=private",
        ]))
        upgrade, network, confirmed, failed, cancelled, malformed = report["events"]
        self.assertEqual((upgrade["reason"], upgrade["dryrun"]), ("upgrade", 1))
        self.assertEqual((network["reason"], network["to"]), ("network", "HD1"))
        self.assertEqual(network["from"], "ORIGION")
        for event, expected in zip((confirmed, failed, cancelled, malformed), (
            ("confirmed", "SD2", "picture", 3),
            ("failed", "HD1", "timeout", 4),
            ("cancelled", "HD1", "ownership", 5),
            ("unknown", "unknown", "unknown", 6),
        )):
            self.assertEqual(event["event"], "autoq-trial")
            self.assertEqual((event["result"], event["to"], event["reason"], event["load"]), expected)

    def test_ready_trial_without_pictures_has_distinct_failure_reason(self):
        report = analyze(parse([
            "LS1 run=abcdef01 t=1000 attempt=1 load=2 ev=autoq-trial result=failed to=HD1 reason=no-picture",
        ]))
        failure, = report["events"]
        self.assertEqual((failure["result"], failure["reason"]), ("failed", "no-picture"))

    def test_network_cap_keeps_sanitized_other_label(self):
        report = analyze(parse([
            "LS1 run=abcdef01 t=1000 attempt=1 ev=autoq from=other to=HD1 reason=network dryrun=0",
        ]))
        cap, = report["events"]
        self.assertEqual((cap["from"], cap["to"], cap["reason"]), ("other", "HD1", "network"))

    def test_normal_startup_and_healthy_rates(self):
        report = fixture("playback.txt")
        row, = report["segments"][0]["groups"]
        self.assertEqual(row["watch_s"], 3)
        self.assertEqual(row["startup_s"], 1)
        self.assertEqual(row["stall_count"], 0)
        self.assertEqual(row["stall_fraction"], 0)
        self.assertEqual(row["delta_decoded"], 80)
        self.assertEqual(row["delta_displayed"], 80)
        self.assertEqual(row["stats_unavailable_fraction"], 0)
        self.assertAlmostEqual(row["input_mbps"], .8)
        self.assertAlmostEqual(row["healthy_demux_mbps"], .64)
        self.assertIsNone(row["stall_input_mbps"])

    def test_stall_recovers_and_open_tail_is_reported(self):
        report = fixture("playback.txt")
        recovered, tail = [s["groups"][0] for s in report["segments"][1:]]
        self.assertEqual(recovered["stall_count"], 1)
        self.assertEqual(recovered["longest_stall_s"], 2)
        self.assertEqual(recovered["unrecovered_tail_s"], 0)
        self.assertEqual(recovered["stall_s"], 2)
        self.assertAlmostEqual(recovered["stall_fraction"], 2 / 3)
        self.assertAlmostEqual(recovered["stall_input_mbps"], .8)
        self.assertEqual(recovered["delta_lost"], 3)
        self.assertEqual(recovered["pip_s"], 3)
        self.assertEqual(recovered["pip_stall_s"], 2)
        self.assertEqual(recovered["thermal_max"], 3)
        self.assertAlmostEqual(recovered["battery_delta"], -.08)
        self.assertEqual(tail["stall_count"], 1)
        self.assertEqual(tail["unrecovered_tail_s"], 2)
        hd, = [m for m in report["groups"] if m["q"] == "HD1"]
        self.assertEqual(hd["stall_count"], 2)
        self.assertEqual(hd["stall_s"], 4)
        self.assertEqual(hd["unrecovered_tail_s"], 2)

    def test_wrap_reset_unavailable_and_ineligible(self):
        report = fixture("eligibility.txt")
        a, b = (segment["groups"][0] for segment in report["segments"])
        self.assertEqual(a["watch_s"], 4)
        self.assertEqual(a["unknown_edges"], 2)
        self.assertEqual(a["unknown_s"], 2)
        self.assertEqual(a["delta_displayed"], 40)
        self.assertAlmostEqual(a["input_mbps"], 8 * (100 + 100) / 2_000_000)
        self.assertAlmostEqual(a["stats_unavailable_fraction"], 1 / 11)
        self.assertEqual(a["pip_s"], 1)
        self.assertEqual(a["stall_s"], 0)
        self.assertEqual(b["watch_s"], 1)
        self.assertEqual(b["delta_displayed"], 20)
        self.assertIsNone(b["battery_delta"])
        self.assertEqual([s["run"] for s in fixture("eligibility.txt", "5678efab")["segments"]], ["5678efab"])

    def test_autotest_partition_and_filter_by_requested_quality(self):
        steps = fixture("autotest.txt")["autotest_steps"]
        self.assertEqual([(s["q"], s["outcome"]) for s in steps],
                         [("SD1", "complete"), ("HD1", "timed-out"),
                          ("FULL_HD1", "aborted"), ("SD1", "complete")])
        self.assertEqual(steps[0]["watch_s"], 2)
        self.assertEqual(steps[0]["first_frame_wait_s"], 1.2)
        self.assertEqual(steps[1]["duration_s"], 30)
        self.assertEqual(steps[1]["samples"], 1)
        self.assertIsNone(steps[1]["stall_s"])
        self.assertEqual(steps[2]["reason"], "background")
        self.assertEqual(steps[2]["stall_s"], 1)

    def test_launch_navigation_events_and_numeric_stats(self):
        report = fixture("autotest.txt")
        room, = [event for event in report["events"] if event["event"] == "autotest-room"]
        self.assertEqual(room["index"], 2)
        self.assertEqual(room["tiers"], ["SD1", "HD1", "FULL_HD1"])
        failure, = fixture("autotest.txt", "7654fedc")["events"]
        self.assertEqual((failure["event"], failure["reason"]), ("autotest-abort", "no-room"))
        started, timed_out = report["autotest_steps"][:2]
        self.assertEqual(started["stats_unavailable_fraction"], 0)
        self.assertAlmostEqual(started["input_mbps"], .8)
        self.assertEqual(started["delta_displayed"], 55)
        self.assertEqual(timed_out["stats_unavailable_fraction"], 1)

    def test_current_autotest_room_tiers(self):
        self.assertEqual(AUTOTEST_TIERS, ("SD2", "HD1", "FULL_HD1"))
        report = analyze(parse(["LS1 run=1234abcd t=0 ev=autotest-room index=2 tiers=SD2,HD1,FULL_HD1"]))
        room, = report["events"]
        self.assertEqual(room["tiers"], ["SD2", "HD1", "FULL_HD1"])

    def test_busy_and_clock_rewind_reduce_coverage_without_diluting_stall_rate(self):
        report = fixture("review.txt", "aaaa0001")
        row, = report["segments"][0]["groups"]
        self.assertEqual(row["watch_s"], 5)
        self.assertEqual(row["unknown_s"], 3)
        self.assertEqual(row["coverage_fraction"], .4)
        self.assertEqual(row["stall_fraction"], 1)
        self.assertEqual(row["stall_count"], 2)
        self.assertEqual(row["unrecovered_tail_s"], 1)
        self.assertAlmostEqual(row["stats_unavailable_fraction"], 1 / 7)
        rewind, = fixture("review.txt", "eeee0005")["groups"]
        self.assertEqual(rewind["unknown_edges"], 1)
        self.assertEqual(rewind["stall_s"], 1)
        self.assertEqual(rewind["unrecovered_tail_by_reason_s"], {"log-truncated": 1})

    def test_tails_keep_explicit_implicit_and_capped_endings(self):
        switched = fixture("review.txt", "aaaa0001")
        reasons = [segment["groups"][0]["unrecovered_tail_by_reason_s"] for segment in switched["segments"]]
        self.assertEqual(reasons, [{"source-switch": 1}, {"source-switch": 1}, {"cap": 1}])
        self.assertEqual(switched["groups"][0]["unrecovered_tail_by_reason_s"], {"source-switch": 2, "cap": 1})
        stopped = fixture("review.txt", "bbbb0002")
        self.assertEqual([s["groups"][0]["unrecovered_tail_by_reason_s"] for s in stopped["segments"]],
                         [{"ended": 1}, {"exhausted": 1}])

    def test_switching_sample_does_not_erase_tail(self):
        row, = fixture("review.txt", "aaaa0001")["segments"][1]["groups"]
        self.assertEqual(row["samples"], 3)
        self.assertEqual(row["watch_s"], 1)
        self.assertEqual(row["unrecovered_tail_by_reason_s"], {"source-switch": 1})

    def test_launch_first_frame_timeout_and_terminal_step_failures(self):
        _, timeout = fixture("review.txt", "ffff0006")["events"]
        self.assertEqual((timeout["t"], timeout["reason"]), (45100, "no-first-frame"))
        failures = fixture("review.txt", "ffff0007")["autotest_steps"]
        self.assertEqual([(s["outcome"], s["reason"]) for s in failures],
                         [("failed", "error"), ("failed", "stopped")])

    def test_early_stop_and_launch_failures_are_reported(self):
        failed = fixture("review.txt", "bbbb0002")["autotest_steps"]
        self.assertEqual([(s["outcome"], s["reason"]) for s in failed],
                         [("failed", "ended"), ("failed", "exhausted")])
        self.assertEqual(failed[0]["unrecovered_tail_by_reason_s"], {"ended": 1})
        invalid_index, = fixture("review.txt", "cccc0003")["events"]
        self.assertEqual((invalid_index["reason"], invalid_index["available"]), ("index-out-of-range", 2))
        disabled, = fixture("review.txt", "dddd0004")["autotest_steps"]
        self.assertEqual((disabled["outcome"], disabled["reason"]), ("aborted", "disabled"))

    def test_cli_json_text_and_no_unrecognized_data(self):
        command = [sys.executable, str(ROOT / "scripts/live_stall_report.py"),
                   str(FIXTURES / "eligibility.txt")]
        result = subprocess.check_output(command + ["--json"], text=True)
        self.assertEqual(json.loads(result), fixture("eligibility.txt"))
        text = subprocess.check_output(command + ["--run", "1234abcd"], text=True)
        self.assertIn("采样分辨率 1 秒", text)
        self.assertNotIn("5678efab", text)
        self.assertNotIn("example_credential", result + text)

    def test_replace_modes_are_counted_and_filtered(self):
        report = fixture("replace.txt")
        self.assertEqual(report["replace_modes"],
                         {"fresh": 2, "legacy": 1, "legacy-cap": 1, "legacy-background": 1, "unknown": 1})
        self.assertEqual([event["mode"] for event in report["events"]],
                         ["fresh", "legacy", "legacy-cap", "unknown", "legacy-background", "fresh"])
        self.assertEqual([(row["run"], row["attempt"], row["load"], row["replace_mode"])
                          for row in report["segments"]],
                         [("1234abcd", 1, 1, "fresh"), ("1234abcd", 2, 2, "legacy"),
                          ("1234abcd", 5, 5, "legacy-background"), ("5678efab", 2, 2, "fresh"),
                          ("5678efab", 3, 2, "fresh")])
        self.assertEqual(fixture("replace.txt", "5678efab")["replace_modes"], {"fresh": 1})
        self.assertEqual(fixture("playback.txt")["replace_modes"], {})
        command = [sys.executable, str(ROOT / "scripts/live_stall_report.py"), str(FIXTURES / "replace.txt")]
        text = subprocess.check_output(command, text=True)
        self.assertIn("fresh=2", text)
        self.assertIn("mode=legacy-cap", text)
        self.assertIn("1234abcd / 2 / HD1 FLV cell mode=legacy", text)
        self.assertNotIn("example_credential", text + json.dumps(report))


class SourceTests(unittest.TestCase):
    def test_probe_contained_in_debug_and_has_no_direct_playback_calls(self):
        source = PROBE.read_text(encoding="utf-8")
        self.assertEqual(source.strip().splitlines()[0], "#if DEBUG")
        self.assertEqual(source.strip().splitlines()[-1], "#endif")
        self.assertEqual(release_source(source), [])
        self.assertNotRegex(source, r"\.(?:play|pause|stop|statistics)\b|\.drawable\s*="
                           r"|\b(?:replace|setActive|liveCanProgress|setQuality)\b")

    def test_stall_diagnostic_symbols_in_app_files_are_debug_only(self):
        symbols = re.compile(
            r"\b(?:stallProbe|stallSavedQuality|stallEligibility|"
            r"DYLiveStall\w*|DOUDUO_LIVE_STALL_\w*|onReplaceMode|logReplaceMode|"
            r"pendingLegacyReplaceMode|retiringPlayers|DOUDUO_LIVE_REPLACE_LEGACY|"
            r"debug_live_stall_autotest_v1|liveStallAutotest|launchStallAutotest)\b"
        )
        for name in APP_CHANGES:
            path = f"DouDuo/{name}"
            with self.subTest(path=path):
                source = (ROOT / path).read_text(encoding="utf-8")
                self.assertRegex(source, symbols)
                self.assertNotRegex("\n".join(release_source(source)), symbols)

    def test_load_id_is_assigned_once_per_media_and_logged_on_events_and_samples(self):
        bridge = (ROOT / "DouDuo/VLCPlayerBridge.swift").read_text(encoding="utf-8")
        self.assertIn("private(set) var loadID = 0", bridge)
        self.assertEqual(bridge.count("Self.nextLoadID += 1"), 1)
        self.assertRegex("\n".join(release_source(bridge)),
                         r"Self.nextLoadID \+= 1\s+loadID = Self.nextLoadID\s+mediaPlayer.media = media")
        probe = PROBE.read_text(encoding="utf-8")
        self.assertIn('load=\\(lastLoadID) ev=\\(name)', probe)
        self.assertIn('load=\\(lastLoadID) q=\\(quality)', probe)

    def test_saved_quality_key_is_only_used_by_model_and_migration(self):
        usages = []
        for path in swift_paths():
            source = (ROOT / path).read_text(encoding="utf-8")
            reads_removed = re.sub(r'UserDefaults\.standard\.string\(forKey: "douyin_live_quality_v1"\)', "", source)
            usages.extend((path, line.strip()) for line in reads_removed.splitlines()
                          if "douyin_live_quality_v1" in line)
        path = "DouDuo/DouyinLiveRoom.swift"
        migration_key = 'let qualityKey = "douyin_live_quality_v1"'
        original_write = 'UserDefaults.standard.set(q, forKey: "douyin_live_quality_v1")'
        self.assertCountEqual(usages, [(path, migration_key), (path, original_write)])
        room = (ROOT / path).read_text(encoding="utf-8")
        self.assertIn(original_write, room.split("func setQuality(", 1)[1].split("\n    }", 1)[0])
        self.assertIn(migration_key, room.split("private static func loadSavedQuality(", 1)[1].split("\n    }", 1)[0])

    def test_native_stats_layout_matches_both_ios_headers(self):
        source = STATS.read_text(encoding="utf-8")
        swift_body = source.split("struct DYLibVLCMediaStats {", 1)[1].split("static var", 1)[0]
        fields = re.findall(r"^\s*var\s+(\w+)\s*:\s*(\w+)\s*=\s*(\S+)", swift_body, re.MULTILINE)
        self.assertEqual(len(fields), 15)
        self.assertTrue(all(initial == "0" for _, _, initial in fields))
        swift_fields = [(name, kind) for name, kind, _ in fields]
        c_types = {"int": "Int32", "float": "Float"}
        for name in IOS_SLICES:
            with self.subTest(slice=name):
                path = FRAMEWORKS / name / "MobileVLCKit.framework/Headers/vlc/libvlc_media.h"
                header = path.read_text(encoding="utf-8")
                c_body = re.search(
                    r"typedef struct libvlc_media_stats_t\s*\{(.*?)\}\s*libvlc_media_stats_t\s*;",
                    header, re.DOTALL,
                ).group(1)
                c_body = re.sub(r"/\*.*?\*/", "", c_body, flags=re.DOTALL)
                declarations = [line.split() for line in c_body.split(";") if line.strip()]
                c_fields = [(field, c_types[kind]) for kind, field in declarations]
                self.assertEqual(swift_fields, c_fields)

    def test_launch_environment_values_are_debug_only(self):
        keys = set()
        for path in swift_paths():
            text = (ROOT / path).read_text(encoding="utf-8")
            found = set(re.findall(r"DOUDUO_LIVE_STALL_[A-Z_]+", text))
            if found:
                keys.update(found)
                self.assertNotIn("DOUDUO_LIVE_STALL_", "\n".join(release_source(text)), path)
        self.assertEqual(keys, {"DOUDUO_LIVE_STALL_AUTOTEST", "DOUDUO_LIVE_STALL_AUTOTEST_MODE",
                                "DOUDUO_LIVE_STALL_ROOM_INDEX", "DOUDUO_LIVE_STALL_AUTOTEST_OBSERVE"})

    def test_pip_reconnect_rebuilds_sources_from_saved_quality(self):
        room = (ROOT / "DouDuo/DouyinLiveRoom.swift").read_text(encoding="utf-8")
        reconnect = room.split("if returnAction == .reconnectVLC {", 1)[1].split("else if", 1)[0]
        self.assertLess(reconnect.index("if stallProbe.restoreIfPossible()"), reconnect.index("startCurrentSource()"))
        source = PROBE.read_text(encoding="utf-8")
        abort, restore = source.split("private func abort(_ reason:", 1)[1].split("func restoreIfPossible()", 1)
        self.assertIn("model.quality = model.stallSavedQuality", abort)
        self.assertIn("model.restoreStallAutoObservation()", abort)
        self.assertIn("quality = snapshot.quality", room)
        self.assertIn("automaticSources = snapshot.history", room)
        self.assertIn("model.retry()\n        deferredRestore = nil", restore)

    def test_step_frames_and_end_events_belong_to_assigned_media(self):
        source = PROBE.read_text(encoding="utf-8")
        assigned, frame = source.split("func mediaAssigned(", 1)[1].split("func firstFrame()", 1)
        self.assertIn("assignedGeneration = generation", assigned)
        self.assertIn("assignedAttempt = attempt", assigned)
        self.assertIn("resetObsoleteFrame(generation:", assigned)
        self.assertIn("startSampling()", assigned)
        self.assertIn("test.firstFrame = (attempt, model.streamGeneration, now)", frame)
        self.assertIn("frame.generation != generation || frame.attempt != attempt", source)
        ended = source.split("func sourceEnded()", 1)[1].split("func sourceStopped(", 1)[0]
        for guard in ("!model.vlc.stallSwitching", "assignedGeneration == model.streamGeneration",
                      "assignedAttempt == attempt"):
            self.assertLess(ended.index(guard), ended.index('event("ended")'))
        room = (ROOT / "DouDuo/DouyinLiveRoom.swift").read_text(encoding="utf-8")
        self.assertIn("self.stallProbe.sourceEnded()", room)
        self.assertIn("stallProbe.mediaAssigned(generation: generation", room)

    def test_end_callback_does_not_clear_new_media_and_tick_checks_terminal_state(self):
        source = PROBE.read_text(encoding="utf-8")
        frame = source.split("func firstFrame()", 1)[1].split("func event(", 1)[0]
        self.assertIn("startSampling()", frame)
        ended = source.split("func sourceEnded()", 1)[1].split("func sourceStopped(", 1)[0]
        self.assertNotIn("sourceStopped(", ended)
        self.assertNotRegex(ended, r"\b(?:assignedAttempt|assignedGeneration|lastFrameAttempt|firstFrame)\s*=\s*nil")
        step = source.split("if now - firstFrame.at >= 120", 1)[1].split("else if now >= test.deadline", 1)[0]
        self.assertIn("[.ended, .error, .stopped].contains(state)", step)
        self.assertLess(step.index("failStep("), step.index("nextStep("))

    def test_launch_first_frame_deadline_is_independent_of_sampling(self):
        source = PROBE.read_text(encoding="utf-8")
        binding = source.split("private static func bindLaunchTarget(", 1)[1].split("private static func cancelPendingLaunch(", 1)[0]
        self.assertIn("Task.sleep(for: .seconds(45))", binding)
        self.assertIn("model.quality = model.stallSavedQuality", binding)
        self.assertIn('cancelPendingLaunch(owner, reason: "no-first-frame")', binding)
        stopped = source.split("func sourceStopped(", 1)[1].split("private func failStep(", 1)[0]
        self.assertIn('if reason == "exhausted"', stopped)
        self.assertLess(stopped.index("abortLaunchWithoutFirstFrame("), stopped.index("stopSampling()"))

    def test_launch_target_is_cancelable_and_explicit_index_does_not_fallback(self):
        source = PROBE.read_text(encoding="utf-8")
        self.assertIn("Self.launchTarget?.owner == ObjectIdentifier(model) && Self.launchTarget?.room == room", source)
        self.assertIn('cancelPendingLaunch(owner, reason: "room-changed")', source)
        self.assertIn("guard launchRoomIndexSetting == nil, complete.isEmpty else", source)
        self.assertIn("launchTarget = nil", source)
        settings = (ROOT / "DouDuo/DYSettingsScreen.swift").read_text(encoding="utf-8")
        self.assertIn("if !enabled { DYLiveStallProbe.disableLaunchAutotest() }", settings)
        self.assertIn("Self.launchDisabled.sink", source)

    def test_host_navigation_has_its_own_async_task(self):
        source = (ROOT / "DouDuo/DouyinFeedView.swift").read_text(encoding="utf-8")
        for host in ("DYUpstreamFeedScreen", "DYClassicFeedScreen"):
            with self.subTest(host=host):
                body = source.split(f"struct {host}:", 1)[1]
                init_task, following = body.split(".task {\n            guard !initialized", 1)[1].split(
                    "        #if DEBUG\n        .task {", 1)
                self.assertIn("await feed.loadMore(bridge)", init_task)
                self.assertIn("DOUDUO_SELFTEST", init_task)
                self.assertNotIn("navigateToTestRoom", init_task)
                self.assertIn("navigateToTestRoom", following.split("#endif", 1)[0])
                if host == "DYUpstreamFeedScreen":
                    self.assertIn("bridge.selfProfile()", init_task)

    def test_stats_worker_is_bounded_and_filters_stale_results(self):
        source = PROBE.read_text(encoding="utf-8")
        tick, sample = source.split("private func tick()", 1)[1].split("private func sampleStats(", 1)
        self.assertIn("media: switching ? nil : media", tick)
        self.assertNotIn("DYLiveMediaStatsReader.read(", tick)
        shared = STATS.read_text(encoding="utf-8")
        self.assertIn("DYLiveStatsMediaHold: @unchecked Sendable", shared)
        guard, work = shared.split("Self.statsQueue.async", 1)
        self.assertIn("guard !Self.statsInFlight", guard)
        self.assertIn('missing("busy")', sample)
        native_call, delivery = work.split("Task { @MainActor", 1)
        self.assertIn("DYLiveMediaStatsReader.read(heldMedia.media)", native_call)
        self.assertIn("Self.statsInFlight = false", delivery)
        self.assertIn("DYLiveMediaStatsSampler.sample(media)", sample)
        self.assertIn("self.samplingEpoch == epoch", sample)
        self.assertIn("model.streamGeneration == generation", sample)
        self.assertIn("self.attempt == sampledAttempt", sample)

    def test_log_cap_rotation_and_close_stops_sampling(self):
        source = PROBE.read_text(encoding="utf-8")
        self.assertIn('appendingPathComponent("ddlivestat.prev.txt")', source)
        self.assertIn("var capped = size >= limit", source)
        self.assertIn('Data(" ev=cap\\n".utf8)', source)
        self.assertIn("try files.moveItem(at: url, to: previous)", source)
        self.assertIn("Task { @MainActor in DYLiveStallProbe.logDidStop() }", source)
        self.assertIn("logAvailable = false\n", source)
        self.assertIn("logObserver = Self.logStopped.sink", source)
        self.assertIn("self?.stopSampling()", source)
        self.assertIn("guard task == nil, Self.logAvailable", source)


if __name__ == "__main__":
    unittest.main()
