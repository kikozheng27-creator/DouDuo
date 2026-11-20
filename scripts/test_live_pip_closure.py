"""Keep the retired VLC callback and sample-buffer PiP out of the live path."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]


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


if __name__ == "__main__":
    unittest.main()
