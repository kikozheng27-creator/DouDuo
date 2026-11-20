"""Guard against reintroducing raw account credentials into diagnostic logs."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]

class AccountLogRedactionTests(unittest.TestCase):
    def test_account_diagnostics_use_only_session_presence(self):
        text = (ROOT / "DouDuo/DYAccounts.swift").read_text()
        self.assertNotIn("debugSessionValue", text)
        self.assertNotIn("now sessionid=", text)
        self.assertEqual(text.count('DYLiveModel.log("DDACCOUNT hasSession='), 2)
        for line in text.splitlines():
            if "DDACCOUNT hasSession=" in line:
                self.assertIn("await DYLoginState.hasSession()", line)
                self.assertNotIn(".value", line)

if __name__ == "__main__":
    unittest.main()
