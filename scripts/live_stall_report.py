#!/usr/bin/env python3
"""Summarize privacy-filtered LS1 live playback diagnostics."""
from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass, replace
import json
import math
import re

QUALITIES = {"SD1", "SD2", "HD1", "FULL_HD1", "ORIGION", "unknown"}
AUTOTEST_TIERS = ("SD2", "HD1", "FULL_HD1")
PROTOCOLS = {"FLV", "HLS", "unknown"}
NETWORKS = {"wifi", "cell", "wired", "other", "none", "unknown"}
PIP_PHASES = {"idle", "preparing", "warming", "prepared", "takenOver"}
EVENTS = {
    "run", "cap", "ended", "exhausted", "fallback", "replace", "autoq", "autoq-block", "autoq-trial",
    "autotest-begin", "autotest-step", "autotest-first-frame", "autotest-step-timeout", "autotest-step-failed",
    "autotest-end", "autotest-abort", "autotest-room",
}
ADAPTIVE_TIERS = {"FULL_HD1", "HD1", "SD2", "SD1"}
ADAPTIVE_REASONS = {"continuous", "window", "network", "upgrade"}
TRIAL_RESULTS = {"confirmed", "failed", "cancelled"}
TRIAL_REASONS = {"picture", "no-picture", "error", "timeout", "budget", "ended", "pip", "background", "cover", "inactive",
                 "interruption", "room-changed", "manual-quality", "restart", "left-room", "stopped", "autotest", "ownership"}
ADAPTIVE_BLOCKS = {"manual", "autotest", "pip", "recovery", "playback", "no-lower-tier", "replacement-busy", "eligible"}
REPLACE_MODES = ("fresh", "legacy", "legacy-cap", "legacy-background")
ABORT_REASONS = {"room-changed", "left-room", "background", "pip", "manual-quality", "disabled",
                 "no-room", "no-first-frame", "index-out-of-range", "log-closed"}
STEP_FAILURE_REASONS = {"ended", "exhausted", "error", "stopped"}
ATTEMPT_END_REASONS = {"ended": "ended", "exhausted": "exhausted", "fallback": "source-switch"}
COUNTERS = ("readBytes", "demuxReadBytes", "decodedVideo", "displayedPictures",
            "lostPictures", "lostAudioBuffers")
REQUIRED_FLAGS = {
    "active": "1", "visible": "1", "sameRoom": "1", "entered": "1", "cover": "0",
    "pipStarting": "0", "paused": "0", "interrupted": "0", "suspended": "0",
    "browsing": "0", "switching": "0",
}
MAX_INTERVAL_MS = 2500
METHOD = (
    "采样分辨率 1 秒。两端均合格且间距不超过 2.5 秒才计入观看；"
    "档位、协议或网络变化的边不计入分组。统计不可用、可疑计数器重置、媒体时钟回退，"
    "以及首帧后画面计数不变且缺少媒体时间的区间标为 UNKNOWN。"
    "卡顿占比以可判定时长为分母，覆盖率为可判定时长除以有效观看时长。"
    "首帧首次被观测到的区间计入起播。画中画阶段时长按两端均为非 idle 计算，卡顿只统计合格的 VLC 区间。"
)


def enum_value(value, choices):
    return value if value in choices else "unknown"


def integer(value, low=0, high=(1 << 63) - 1):
    if value is None or not re.fullmatch(r"-?[0-9]{1,19}", value):
        return None
    number = int(value)
    return number if low <= number <= high else None


def battery(value):
    try:
        number = float(value)
        return number if math.isfinite(number) and 0 <= number <= 1 else None
    except (TypeError, ValueError, OverflowError):
        return None


@dataclass(frozen=True)
class Sample:
    order: int
    t: int
    attempt: int
    load: int | None
    group: tuple
    eligible: bool
    switching: bool
    pip: str
    stats_ok: bool
    counters: dict
    mt: int | None
    thermal: int | None
    battery: float | None


@dataclass(frozen=True)
class Event:
    order: int
    t: int
    kind: str
    attempt: int | None
    load: int | None
    quality: str
    reason: str
    index: int | None
    tiers: tuple
    available: int | None
    mode: str
    from_tier: str
    to_tier: str
    dryrun: int | None
    result: str


def parse(lines, selected_run=None):
    runs = defaultdict(list)
    for order, line in enumerate(lines):
        if not line.startswith("LS1 "):
            continue
        fields = dict(part.split("=", 1) for part in line.split()[1:] if "=" in part)
        run = fields.get("run", "")
        t = integer(fields.get("t"))
        if not re.fullmatch(r"[0-9a-fA-F]{8,64}", run) or t is None:
            continue
        if selected_run is not None and run != selected_run:
            continue
        attempt = integer(fields.get("attempt"))
        load = integer(fields.get("load"), low=1)
        quality = enum_value(fields.get("q"), QUALITIES)
        event = fields.get("ev")
        if event in EVENTS:
            allowed_reasons = {
                "autotest-step-failed": STEP_FAILURE_REASONS,
                "autoq": ADAPTIVE_REASONS,
                "autoq-block": ADAPTIVE_BLOCKS,
                "autoq-trial": TRIAL_REASONS,
            }.get(event, ABORT_REASONS)
            reason = enum_value(fields.get("reason"), allowed_reasons)
            logged_tiers = fields.get("tiers", "").split(",")
            tiers = tuple(tier for tier in ("SD1", *AUTOTEST_TIERS) if tier in logged_tiers)
            runs[run].append(Event(order, t, event, attempt, load, quality, reason,
                                   integer(fields.get("index")), tiers, integer(fields.get("available")),
                                   enum_value(fields.get("mode"), REPLACE_MODES),
                                   enum_value(fields.get("from"), ADAPTIVE_TIERS | {"ORIGION", "other"}),
                                   enum_value(fields.get("to"), ADAPTIVE_TIERS),
                                   integer(fields.get("dryrun"), high=1),
                                   enum_value(fields.get("result"), TRIAL_RESULTS)))
        elif event is None and attempt is not None:
            pip = enum_value(fields.get("pip"), PIP_PHASES)
            eligible = pip not in {"takenOver", "unknown"} and all(
                fields.get(key) == expected for key, expected in REQUIRED_FLAGS.items()
            )
            group = (quality, enum_value(fields.get("proto"), PROTOCOLS),
                     enum_value(fields.get("net"), NETWORKS))
            counters = {key: integer(fields.get(key), -(1 << 31), (1 << 31) - 1) for key in COUNTERS}
            runs[run].append(Sample(order, t, attempt, load, group, eligible, fields.get("switching") == "1",
                                    pip, fields.get("stats") == "ok",
                                    counters, integer(fields.get("mt")), integer(fields.get("th"), 0, 3),
                                    battery(fields.get("bat"))))
    return runs


def counter_deltas(before, after):
    if not before.stats_ok or not after.stats_ok:
        return None
    deltas = {}
    for key in COUNTERS:
        old, new = before.counters[key], after.counters[key]
        if old is None or new is None:
            continue
        old, new = old & 0xffffffff, new & 0xffffffff
        delta = (new - old) & 0xffffffff
        # Signed overflow is continuous in the unsigned view. A full unsigned
        # wrap looks like a reset to a low value, so discard that ambiguous edge.
        if new < old or delta >= (1 << 31):
            return None
        deltas[key] = delta
    return deltas if "displayedPictures" in deltas else None


class Metrics:
    def __init__(self):
        self.watch = self.startup = self.stall = self.unknown = 0
        self.pip = self.pip_stall = self.unknown_edges = 0
        self.stall_count = self.longest = self.tail = self.current_stall = 0
        self.tail_reasons = defaultdict(int)
        self.samples = self.unavailable = 0
        self.thermal = self.first_battery = self.last_battery = None
        self.rates = defaultdict(lambda: [0, 0])
        self.counters = defaultdict(int)

    def sample(self, row):
        if not self.samples:
            self.first_battery = row.battery
        self.samples += 1
        self.last_battery = row.battery
        self.unavailable += not row.stats_ok
        if row.thermal is not None:
            self.thermal = row.thermal if self.thermal is None else max(self.thermal, row.thermal)

    def rate(self, category, key, deltas, duration):
        if key in deltas:
            total = self.rates[category]
            total[0] += deltas[key]
            total[1] += duration

    def edge(self, duration, eligible, pip, kind, deltas):
        if pip:
            self.pip += duration
        if kind != "stall":
            self.current_stall = 0
        if not eligible:
            return
        self.watch += duration
        if deltas is not None:
            self.rate("input", "readBytes", deltas, duration)
            for key, value in deltas.items():
                self.counters[key] += value
        if kind == "unknown":
            self.unknown += duration
            self.unknown_edges += 1
            return
        if kind == "startup":
            self.startup += duration
        elif kind == "healthy":
            self.rate("healthy_demux", "demuxReadBytes", deltas, duration)
        elif kind == "stall":
            self.stall += duration
            if not self.current_stall:
                self.stall_count += 1
            self.current_stall += duration
            self.longest = max(self.longest, self.current_stall)
            self.rate("stall_input", "readBytes", deltas, duration)
            if pip:
                self.pip_stall += duration

    def end_segment(self, reason=None):
        if reason and self.current_stall:
            self.tail += self.current_stall
            self.tail_reasons[reason] += self.current_stall
        self.current_stall = 0

    def result(self):
        known = self.watch - self.unknown

        def mbps(key):
            count, duration = self.rates[key]
            return 8 * count / (1000 * duration) if duration else None

        def observed(milliseconds):
            return milliseconds / 1000 if known else None

        return {
            "samples": self.samples,
            "watch_s": self.watch / 1000,
            "coverage_fraction": known / self.watch if self.watch else None,
            "startup_s": observed(self.startup),
            "stall_count": self.stall_count if known else None,
            "stall_s": observed(self.stall),
            "stall_fraction": self.stall / known if known else None,
            "longest_stall_s": observed(self.longest),
            "unrecovered_tail_s": observed(self.tail),
            "unrecovered_tail_by_reason_s": {reason: duration / 1000 for reason, duration in self.tail_reasons.items()},
            "input_mbps": mbps("input"),
            "healthy_demux_mbps": mbps("healthy_demux"),
            "stall_input_mbps": mbps("stall_input"),
            "delta_decoded": self.counters.get("decodedVideo"),
            "delta_displayed": self.counters.get("displayedPictures"),
            "delta_lost": self.counters.get("lostPictures"),
            "pip_s": self.pip / 1000,
            "pip_stall_s": observed(self.pip_stall) if self.pip else 0,
            "thermal_max": self.thermal,
            "battery_first": self.first_battery,
            "battery_last": self.last_battery,
            "battery_delta": (self.last_battery - self.first_battery
                              if self.first_battery is not None and self.last_battery is not None else None),
            "stats_unavailable_fraction": self.unavailable / self.samples if self.samples else None,
            "unknown_s": self.unknown / 1000,
            "unknown_edges": self.unknown_edges,
        }


def summarize_segment(rows, sinks, end_reason, stopped_at=None):
    seen_frame = False
    before = None
    last_steady = max((row.order for row in rows if not row.switching
                       and (stopped_at is None or row.order < stopped_at)), default=-1)
    for row in rows:
        metrics = sinks(row)
        for metric in metrics:
            metric.sample(row)
        if stopped_at is not None and row.order >= stopped_at:
            if before is not None:
                for metric in sinks(before):
                    metric.end_segment(end_reason)
            before = None
            continue
        if row.switching and row.order > last_steady:
            # Trailing stop/replacement samples cannot establish recovery.
            continue
        if before is not None:
            duration = row.t - before.t
            same_group = row.group == before.group
            continuous = 0 < duration <= MAX_INTERVAL_MS and same_group
            if not continuous:
                for metric in sinks(before):
                    metric.end_segment()
            else:
                pip = before.pip not in {"idle", "unknown"} and row.pip not in {"idle", "unknown"}
                eligible = before.eligible and row.eligible
                mt_delta = row.mt - before.mt if row.mt is not None and before.mt is not None else None
                deltas = counter_deltas(before, row) if eligible and (mt_delta is None or mt_delta >= 0) else None
                kind = "unknown"
                if deltas is not None:
                    if not seen_frame:
                        kind = "startup"
                    elif deltas["displayedPictures"] > 0:
                        kind = "healthy"
                    elif mt_delta is not None:
                        kind = "stall" if mt_delta < 200 else "healthy"
                for metric in metrics:
                    metric.edge(duration, eligible, pip, kind, deltas)
        # A nonzero count already observed at a boundary proves that this
        # attempt has displayed a picture, even if the initial frame was missed.
        if row.stats_ok and row.counters["displayedPictures"] not in {None, 0}:
            seen_frame = True
        before = row
    if before is not None:
        for metric in sinks(before):
            metric.end_segment(end_reason)


def step_windows(rows):
    active = False
    step = None
    frame = None
    for row in rows:
        if not isinstance(row, Event):
            continue
        if row.kind == "autotest-begin":
            if step is not None:
                yield step, row, frame, "incomplete", None
            active, step, frame = True, None, None
        elif active and row.kind == "autotest-step":
            if step is not None:
                yield step, row, frame, "complete", None
            step, frame = row, None
        elif step is not None and row.kind == "autotest-first-frame" and row.quality == step.quality:
            if frame is None:
                frame = row
        elif step is not None and row.quality == step.quality and row.kind in {
            "autotest-step-timeout", "autotest-step-failed",
        }:
            failed = row.kind == "autotest-step-failed"
            yield step, row, frame, "failed" if failed else "timed-out", row.reason if failed else None
            step, frame = None, None
        elif active and row.kind in {"autotest-end", "autotest-abort"}:
            if step is not None:
                aborted = row.kind == "autotest-abort"
                yield step, row, frame, "aborted" if aborted else "complete", row.reason if aborted else None
            step, frame, active = None, None, False
    if step is not None:
        yield step, None, frame, "incomplete", None


def analyze(runs):
    groups = defaultdict(Metrics)
    replace_modes = Counter()
    segments, steps, events = [], [], []
    for run, rows in runs.items():
        # Stats arrive asynchronously and can be written after a newer busy sample.
        timeline = sorted(rows, key=lambda row: (row.t, row.order))
        rows = [replace(row, order=index) for index, row in enumerate(timeline)]
        by_attempt = defaultdict(list)
        load_replace_modes = {}
        stopped = {}
        capped = False
        for row in rows:
            if isinstance(row, Sample):
                by_attempt[row.attempt].append(row)
            elif row.kind == "replace":
                replace_modes[row.mode] += 1
                # A new VLCMedia wrapper can change the attempt ID within the same load.
                if row.load is not None:
                    load_replace_modes[row.load] = row.mode
                events.append({"run": run, "t": row.t, "event": row.kind, "attempt": row.attempt,
                               "load": row.load, "mode": row.mode})
            elif row.kind in {"autoq", "autoq-block", "autoq-trial"}:
                event = {"run": run, "t": row.t, "event": row.kind, "attempt": row.attempt,
                         "reason": row.reason}
                if row.kind == "autoq":
                    event.update({"from": row.from_tier, "to": row.to_tier, "dryrun": row.dryrun})
                elif row.kind == "autoq-trial":
                    event.update({"to": row.to_tier, "result": row.result, "load": row.load})
                events.append(event)
            elif row.kind in ATTEMPT_END_REASONS or row.kind == "cap":
                events.append({"run": run, "t": row.t, "event": row.kind, "attempt": row.attempt})
                if row.kind == "cap":
                    capped = True
                elif row.attempt is not None:
                    stopped.setdefault(row.attempt, (row.order, ATTEMPT_END_REASONS[row.kind]))
            elif row.kind == "autotest-room":
                events.append({"run": run, "t": row.t, "event": row.kind, "attempt": None,
                               "index": row.index, "tiers": list(row.tiers)})
            elif row.kind == "autotest-abort":
                event = {"run": run, "t": row.t, "event": row.kind, "attempt": None, "reason": row.reason}
                if row.reason == "index-out-of-range":
                    event["available"] = row.available
                events.append(event)
        last_sample_order = max((samples[-1].order for samples in by_attempt.values()), default=-1)
        attempt_ends = {}
        for attempt, samples in by_attempt.items():
            local = defaultdict(Metrics)
            def sinks(row):
                return local[row.group], groups[row.group]

            final_reason = ("cap" if capped else "log-truncated") if samples[-1].order == last_sample_order else "source-switch"
            stop_order, reason = stopped.get(attempt, (None, final_reason))
            attempt_ends[attempt] = (stop_order, reason)
            summarize_segment(samples, sinks, reason, stop_order)
            load = samples[0].load
            segments.append({
                "run": run, "attempt": attempt, "load": load,
                "replace_mode": load_replace_modes.get(load),
                "groups": [dict(zip(("q", "proto", "net"), key), **metric.result())
                           for key, metric in local.items()],
            })
        for first, end, frame, outcome, reason in step_windows(rows):
            metric = Metrics()
            for attempt, samples in by_attempt.items():
                selected = [row for row in samples if first.order < row.order
                            and (end is None or row.order < end.order) and row.group[0] == first.quality]
                if selected:
                    stop_order, terminal_reason = attempt_ends[attempt]
                    reached_end = (selected[-1].order == samples[-1].order
                                   or (stop_order is not None and end is not None and stop_order < end.order))
                    summarize_segment(selected, lambda _: (metric,), terminal_reason if reached_end else None, stop_order)
            steps.append({"run": run, "q": first.quality, "outcome": outcome, "reason": reason,
                          "duration_s": (end.t - first.t) / 1000 if end else None,
                          "first_frame_wait_s": (frame.t - first.t) / 1000 if frame else None,
                          **metric.result()})
    return {
        "resolution_s": 1,
        "method": METHOD,
        "segments": segments,
        "groups": [dict(zip(("q", "proto", "net"), key), **metric.result())
                   for key, metric in groups.items()],
        "autotest_steps": steps,
        "events": events,
        "replace_modes": dict(replace_modes),
    }


METRIC_LABELS = {
    "samples": "样本数", "watch_s": "有效观看秒", "coverage_fraction": "可判定覆盖率",
    "startup_s": "起播等待秒", "stall_count": "卡顿次数",
    "stall_s": "卡顿秒", "stall_fraction": "卡顿占比", "longest_stall_s": "最长卡顿秒",
    "unrecovered_tail_s": "未恢复尾段秒", "input_mbps": "平均输入 Mbps",
    "unrecovered_tail_by_reason_s": "尾段终止原因与时长",
    "healthy_demux_mbps": "健康窗口消耗 Mbps", "stall_input_mbps": "卡顿窗口输入 Mbps",
    "delta_decoded": "Δ解码", "delta_displayed": "Δ显示", "delta_lost": "Δ丢帧",
    "pip_s": "PiP 非 idle 秒", "pip_stall_s": "其中卡顿秒", "thermal_max": "最高热状态",
    "battery_first": "起始电量", "battery_last": "结束电量", "battery_delta": "电量变化",
    "stats_unavailable_fraction": "统计不可用样本占比", "unknown_s": "UNKNOWN 秒",
    "unknown_edges": "UNKNOWN 边数",
}


def format_value(value):
    if value is None:
        return "—"
    if isinstance(value, float):
        return f"{value:.6g}"
    if isinstance(value, dict):
        return ", ".join(f"{reason}={format_value(seconds)}" for reason, seconds in value.items()) or "—"
    return str(value)


def print_text(report):
    print(report["method"])
    print("\n媒体段")
    for segment in report["segments"]:
        mode = f' mode={segment["replace_mode"]}' if segment["replace_mode"] is not None else ""
        for row in segment["groups"]:
            print(f'{segment["run"]} / {segment["attempt"]} / {row["q"]} {row["proto"]} {row["net"]}{mode}')
            print("  " + "  ".join(f"{label}={format_value(row[key])}" for key, label in METRIC_LABELS.items()))
    print("\n按档位、协议、网络汇总")
    for row in report["groups"]:
        print(f'{row["q"]} {row["proto"]} {row["net"]}')
        print("  " + "  ".join(f"{label}={format_value(row[key])}" for key, label in METRIC_LABELS.items()))
    print("\n自动测试分档")
    columns = ("run", "q", "outcome", "reason", "duration_s", "first_frame_wait_s", *METRIC_LABELS)
    headers = ("run", "档位", "结果", "原因", "分档经过秒", "首帧等待秒", *METRIC_LABELS.values())
    print("\t".join(headers))
    for row in report["autotest_steps"]:
        print("\t".join(format_value(row[key]) for key in columns))
    print("\n播放事件")
    if report["replace_modes"]:
        print("换流模式次数 " + format_value(report["replace_modes"]))
    for event in report["events"]:
        line = " ".join(format_value(event[key]) for key in ("run", "t", "attempt", "event"))
        if "index" in event:
            line += f' index={format_value(event["index"])} tiers={",".join(event["tiers"])}'
        if "reason" in event:
            line += f' reason={event["reason"]}'
        if "available" in event:
            line += f' available={format_value(event["available"])}'
        if event["event"] == "autoq":
            line += f' from={event["from"]} to={event["to"]} dryrun={format_value(event["dryrun"])}'
        if event["event"] == "autoq-trial":
            line += f' to={event["to"]} result={event["result"]} load={format_value(event["load"])}'
        if "mode" in event:
            line += f' load={format_value(event["load"])} mode={event["mode"]}'
        print(line)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--run")
    args = parser.parse_args()
    try:
        with open(args.log, encoding="utf-8", errors="replace") as handle:
            report = analyze(parse(handle, args.run))
    except OSError:
        parser.exit(1, "无法读取直播诊断日志。\n")
    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2, allow_nan=False))
    else:
        print_text(report)


if __name__ == "__main__":
    main()
