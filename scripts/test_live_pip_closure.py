"""Guard live PiP dependencies, DEBUG trace privacy, and observer cleanup."""
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SESSION = ROOT / "DouDuo/DYLivePiPSession.swift"


def definition(source, signature):
    start = source.index(signature)
    indent = signature[:len(signature) - len(signature.lstrip())]
    end = source.index("\n" + indent + "}\n", start) + len(indent) + 2
    return source[start:end]


def source_lines(source):
    """Yield source lines and whether an enclosing branch requires DEBUG."""
    conditions = []
    for line in source.splitlines():
        directive = line.strip().split(maxsplit=1)
        if directive and directive[0] == "#if":
            conditions.append(directive[1] == "DEBUG")
        elif directive and directive[0] in ("#else", "#elseif"):
            conditions[-1] = directive == ["#elseif", "DEBUG"]
        elif directive == ["#endif"]:
            conditions.pop()
        else:
            yield line, any(conditions)


class LivePiPClosureTests(unittest.TestCase):
    def test_retired_experiment_has_no_source_or_project_references(self):
        paths = ("DouDuo/DouyinLiveRoom.swift", "DouDuo/DYLivePiPSession.swift",
                 "DouDuo/DYPictureInPicture.swift", "DouDuo/VLCPlayerBridge.swift",
                 "project.yml", "DouDuo.xcodeproj/project.pbxproj")
        tokens = ("smem", "AVSampleBufferDisplayLayer", "SampleBufferPiP", "VLCIngress",
                  "HEVCAccessUnit", "DYHEVCLiveProbe", "DYHEVCProbe",
                  "DOUDUO_HEVC_LIVE_PIP", "PoCLog")
        for path in paths:
            source = (ROOT / path).read_text()
            for token in tokens:
                with self.subTest(path=path, token=token):
                    self.assertNotIn(token, source)

    def test_trace_is_debug_only_and_outputs_no_raw_credentials_or_room_ids(self):
        session = SESSION.read_text()
        mark = definition(session, "    nonisolated static func mark(")
        body = mark.split("{", 1)[1].strip()
        self.assertTrue(body.startswith("#if DEBUG\n"))
        self.assertTrue(body.endswith("#endif\n    }"))
        self.assertIn("ProcessInfo.processInfo.systemUptime", mark)

        symbols = re.compile(
            r"\b(?:DYLiveTrace|traceAppObservers|observeTraceNotifications|removeTraceObservers|"
            r"traceKind|traceGeneration|traceState|traceSnapshot|traceLiveController|roomTraceTag|"
            r"traceItem|traceSincePrepare|traceFirstProgress|traceVLCPlaying|traceGap|traceProgress|tracePrepareStartedAt|"
            r"DOUDUO_LIVE_PREFER_FLV|DOUDUO_DUAL_MODE_PIP_DIAGNOSTICS)\b"
        )
        call = re.compile(r"(?:DYLiveTrace\.mark|traceSnapshot|traceLiveController)\(")
        permitted_hash = re.compile(
            r"(?:Self|DYLiveModel)\.roomTraceTag\((?:(?:self|model)\.)?(?:loadedRoom|currentID|room\.id|roomID)\)"
        )
        forbidden = re.compile(
            r"(?i)url|cookie|sessionid|requestHeaders?|\bheaders?\b|https?://|"
            r"roomID|webRid|loadedRoom|currentID|room\.id|localizedDescription|accessToken"
        )
        for name in ("DYLivePiPSession", "DYPictureInPicture", "DouyinLiveRoom", "DouyinFeedView"):
            source = (ROOT / "DouDuo" / (name + ".swift")).read_text()
            lines = list(source_lines(source))
            for index, (line, debug) in enumerate(lines):
                if symbols.search(line):
                    self.assertTrue(debug, f"{name}: trace code outside DEBUG")
                match = call.search(line)
                if not match or line.lstrip().startswith(("func ", "private func ")):
                    continue
                arguments = line[match.end():]
                while arguments.count("(") >= arguments.count(")"):
                    index += 1
                    continuation, in_debug = lines[index]
                    self.assertTrue(in_debug, f"{name}: trace argument outside DEBUG")
                    arguments += "\n" + continuation
                self.assertIsNone(forbidden.search(permitted_hash.sub("<hashed>", arguments)),
                                  f"{name}: sensitive field in trace call")
        for source, signature in (
            (session, "    var traceItem:"),
            ((ROOT / "DouDuo/DYPictureInPicture.swift").read_text(), "    var traceState:"),
        ):
            self.assertIsNone(forbidden.search(definition(source, signature)))

    def test_trace_notification_tokens_are_released_on_invalidate_and_deinit(self):
        source = SESSION.read_text()
        deinit = definition(source, "    deinit {")
        remove = definition(source, "    private func removeTraceObservers()")
        invalidate = definition(source, "    func invalidate()")
        trace_invalidate = invalidate.split("        statusObservation?.invalidate()", 1)[0]
        self.assertIn("removeTraceObservers()", trace_invalidate)
        self.assertIn("traceAppObservers += appEvents.map", source)
        swift = r"""
import Foundation

enum DYLiveTrace {
    static func mark(_ event: String, gen: UUID, _ state: String) {}
}

final class Calls: @unchecked Sendable {
    var count = 0
}

final class Session {
    enum Phase { case idle }
    let phase = Phase.idle
    let generation = UUID()
    let traceSincePrepare = ""
    var rateObserver: NSObjectProtocol?
    var resignObserver: NSObjectProtocol?
    var traceAppObservers: [NSObjectProtocol] = []

    func observe(_ event: Notification.Name, calls: Calls) {
        traceAppObservers.append(NotificationCenter.default.addObserver(forName: event, object: nil, queue: nil) { _ in
            calls.count += 1
        })
    }
""" + deinit + "\n" + remove + "\n" + trace_invalidate + r"""
    }
}

let event = Notification.Name("trace-fixture")
let calls = Calls()
for _ in 0..<30 {
    var session: Session? = Session()
    weak var released = session
    let before = calls.count
    session?.observe(event, calls: calls)
    NotificationCenter.default.post(name: event, object: nil)
    precondition(calls.count == before + 1)
    session?.invalidate()
    precondition(session?.traceAppObservers.isEmpty == true)
    NotificationCenter.default.post(name: event, object: nil)
    precondition(calls.count == before + 1)
    session?.observe(event, calls: calls)
    NotificationCenter.default.post(name: event, object: nil)
    precondition(calls.count == before + 2)
    session = nil
    precondition(released == nil)
    NotificationCenter.default.post(name: event, object: nil)
    precondition(calls.count == before + 2)
}
"""
        with tempfile.TemporaryDirectory(prefix="live-pip-closure-") as temporary:
            root = Path(temporary)
            fixture = root / "main.swift"
            fixture.write_text(swift)
            subprocess.run(["xcrun", "swift", "-D", "DEBUG", "-module-cache-path", str(root / "cache"),
                            str(fixture)], check=True, timeout=60)


if __name__ == "__main__":
    unittest.main()
