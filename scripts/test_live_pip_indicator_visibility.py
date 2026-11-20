"""Check that room navigation and available space gate the single PiP badge."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]


class LivePiPIndicatorVisibilityTests(unittest.TestCase):
    def test_badge_requires_an_active_entered_room_and_available_space(self):
        source = (ROOT / "DouDuo/DouyinLiveRoom.swift").read_text()
        self.assertEqual(source.count("DYLivePiPStatusBadge(status:"), 1)
        self.assertRegex(
            source,
            r"Group \{\s*if active && model\.entered \{\s*"
            r"DYLivePiPStatusBadge\(status: model\.manualPiPIndicator\)\s*\}\s*\}\s*"
            r"\.padding\(\.top, pipBadgeTop \?\? 0\)\.padding\(\.leading, 8\)\s*"
            r"\.opacity\(pipBadgeTop == nil \? 0 : 1\)\s*"
            r"\.accessibilityHidden\(pipBadgeTop == nil\)",
        )


if __name__ == "__main__":
    unittest.main()
