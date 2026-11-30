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

    def test_web_login_diagnostics_keep_only_request_metadata(self):
        login = (ROOT / "DouDuo/DYAppLogin.swift").read_text()
        injected = login.split("override init()", 1)[1].split("deinit", 1)[0]
        diagnostics, dry_run = injected.split('if ProcessInfo.processInfo.environment["DOUDUO_LOGIN_DRYRUN"]', 1)
        self.assertNotIn("document.cookie", injected)
        self.assertNotIn("responseText", diagnostics)
        self.assertIn("push('resp ' + kind + ' http=' + this.status)", diagnostics)
        self.assertIn("__ddDryCount", dry_run)
        self.assertNotIn("setRequestHeader", dry_run)
        self.assertNotIn("ddlogincap.txt", login)
        self.assertNotIn("DYLoginCapture", login)
        self.assertNotIn("FileHandle", login)

    def test_page_diagnostics_are_debug_counts_and_do_not_change_ui_text(self):
        login = (ROOT / "DouDuo/DYAppLogin.swift").read_text()
        tick = login.split("private func tick()", 1)[1].split("private func apply(", 1)[0]
        self.assertRegex(tick, r"#if DEBUG\s+let diagnostics = ")
        self.assertIn('let diagnostics = "const diagnostics = {};"', tick)
        self.assertNotIn("leaf.slice", tick)
        self.assertNotIn("e.src", tick)
        self.assertIn("qr: qrImg ? qrImg.src : null", tick)
        apply = login.split("private func apply(", 1)[1].split("private var lastQR", 1)[0]
        for token in ('j["seen"]', 'j["boxes"]', 'j["toast"]', "snap.prefix", "e.localizedDescription"):
            self.assertNotIn(token, apply)
        self.assertIn("self.message = t", apply)
        self.assertIn("qrStatus = t", apply)
        self.assertIn('qrStatus = j["qrTip"] as? String', apply)
        self.assertIn('if (j["verify"] as? Bool) == true, !needsWeb', apply)
        self.assertRegex(apply, r'#if DEBUG\s+DYLiveModel.log\("DDAPPLOGIN tip length=')
        self.assertRegex(apply, r'#if DEBUG\s+DYLiveModel.log\("DDAPPLOGIN scan-ask present=true"\)')
        metadata = apply.split("#if DEBUG", 1)[1].split("#endif", 1)[0]
        self.assertIn(r'after-login leaves=\(leaves) frames=\(frames) media=\(media) prompts=\(prompts)', metadata)
        self.assertNotIn("DDAPPLOGIN after-login", apply.split("#endif", 1)[1])
        for line in apply.splitlines():
            if "DYLiveModel.log" in line:
                for token in ('j["qrTip"]', 'j["qr"]', "src", r"\(t)", '" + t'):
                    self.assertNotIn(token, line)

    def test_debug_open_login_diagnostics_use_typed_metadata(self):
        web = (ROOT / "DouDuo/DouyinWebView.swift").read_text()
        finish = web.split("func webView(_ webView: WKWebView, didFinish", 1)[1]
        debug = finish.split("#if DEBUG", 1)[1].split("#endif", 1)[0]
        self.assertIn('environment["DOUDUO_OPEN"] == "login"', debug)
        login = debug.split('environment["DOUDUO_OPEN"] == "login"', 1)[1].split("DOUDUO_LOGIN_PHONE", 1)[0]
        for token in (".src", ".slice(", "String(describing:", "imgs.join"):
            self.assertNotIn(token, login)
        self.assertIn("if(qr){qr.click();(qr.parentElement||qr).click();}", login)
        self.assertIn("if(!qr&&ic){ic.click();}", login)
        self.assertIn(
            "return { qrPresent: !!qr, iconPresent: !!ic, squareCount, popupLength: box ? box.innerText.length : 0 };",
            login,
        )
        for field, kind in (("qrPresent", "Bool"), ("iconPresent", "Bool"), ("squareCount", "Int"), ("popupLength", "Int")):
            self.assertIn(f'let {field} = stats["{field}"] as? {kind}', login)
        self.assertIn(r'DDLOGIN qrPresent=\(qrPresent) iconPresent=\(iconPresent) squares=\(squareCount) popupLength=\(popupLength)', login)

if __name__ == "__main__":
    unittest.main()
