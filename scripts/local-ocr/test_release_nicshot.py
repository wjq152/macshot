"""release-nicshot.sh 测试: 假 sign_update + 假 gh, 不联网、不真签名、不真发布。"""
import os
import stat
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

SCRIPT = Path(__file__).with_name("release-nicshot.sh")
NS = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
FAKE_SIG = "Zm9vLWVmZmVjdGl2ZS1zaWduYXR1cmUtZm9yLXRlc3Rpbmc="


def _write_exe(path: Path, body: str) -> Path:
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)
    return path


class ReleaseNicshotTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.dmg = root / "NicShot-1.2.0.dmg"
        self.dmg.write_bytes(b"fake-signed-dmg-bytes")
        self.bin_dir = root / "sparkle-bin"
        self.bin_dir.mkdir()
        self.sign_log = root / "sign-args.txt"
        _write_exe(self.bin_dir / "sign_update", f"""#!/bin/bash
printf '%s\\n' "$@" > "{self.sign_log}"
echo 'sparkle:edSignature="{FAKE_SIG}" length="{len(self.dmg.read_bytes())}"'
""")
        self.gh_dir = root / "fake-bin"
        self.gh_dir.mkdir()
        _write_exe(self.gh_dir / "git", "#!/bin/bash\necho 4138903141ed597866b900333f69b4e827833ebb\n")
        self.gh_log = root / "gh-args.txt"
        _write_exe(self.gh_dir / "gh", f"""#!/bin/bash
printf '%s\\n' "$@" >> "{self.gh_log}"
printf -- '---\\n' >> "{self.gh_log}"
case "$*" in
  *--notes-file*) prev=""; for a in "$@"; do [ "$prev" = "--notes-file" ] && cat "$a" >> "{self.gh_log}"; prev="$a"; done ;;
esac
case "$1" in
  release) [ "$2" = view ] && exit 1; exit 0 ;;
  api) echo "nicshot-v1.2.0"; exit 0 ;;
esac
exit 0
""")
        self.env = {
            **os.environ,
            "SPARKLE_BIN": str(self.bin_dir),
            "PATH": f"{self.gh_dir}:{os.environ['PATH']}",
        }

    def tearDown(self):
        self.tmp.cleanup()

    def run_script(self, *extra):
        return subprocess.run(
            [str(SCRIPT), str(self.dmg), "1.2.0", "128", *extra],
            env=self.env, capture_output=True, text=True,
        )

    def test_local_only_generates_valid_appcast(self):
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        sign_args = self.sign_log.read_text().splitlines()
        self.assertIn("--account", sign_args)
        self.assertIn("com.wjq152.nicshot", sign_args)
        self.assertFalse(self.gh_log.exists(), "默认不应调用 gh")

        appcast = self.dmg.parent / "appcast.xml"
        item = ET.parse(appcast).getroot().find(".//item")
        self.assertIsNotNone(item)
        self.assertEqual(item.findtext("sparkle:version", namespaces=NS), "128")
        self.assertEqual(item.findtext("sparkle:shortVersionString", namespaces=NS), "1.2.0")
        self.assertEqual(item.findtext("sparkle:minimumSystemVersion", namespaces=NS), "14.5")
        enc = item.find("enclosure")
        self.assertEqual(
            enc.get("url"),
            "https://github.com/wjq152/macshot/releases/download/nicshot-v1.2.0/NicShot.dmg",
        )
        self.assertEqual(enc.get("length"), str(len(self.dmg.read_bytes())))
        self.assertEqual(enc.get(f"{{{NS['sparkle']}}}edSignature"), FAKE_SIG)

    def test_publish_creates_release_with_notes_and_latest(self):
        r = self.run_script("--publish", "--dry-run")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("DRY-RUN 将执行", r.stdout)
        # dry-run 不应真正 create; 去掉 dry-run 后验证发布参数与 notes
        self.gh_log.write_text("", encoding="utf-8")
        r = self.run_script("--publish")
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        log = self.gh_log.read_text()
        self.assertIn("release", log)
        self.assertIn("create", log)
        self.assertIn("nicshot-v1.2.0", log)
        self.assertIn("wjq152/macshot", log)
        self.assertIn("NicShot.dmg", log)
        self.assertIn("appcast.xml", log)
        self.assertIn("releases/latest", r.stdout)
        self.assertIn("releases/latest/download/appcast.xml", log)
        self.assertIn("GPL-3.0", log)
        self.assertIn("Apple Silicon", log)
        self.assertIn("ad-hoc", log)
        self.assertIn("未经 Apple 公证", log)
        self.assertNotIn("xattr", log)
        self.assertNotIn("quarantine", log)
        script = SCRIPT.read_text()
        self.assertNotIn("--ed-key-file", script)
        self.assertNotIn("SPARKLE_ED_KEY_FILE", script)
        self.assertNotIn("NICSHOT_RELEASE_REPO", script)
        self.assertIn('"com.wjq152.nicshot"', script)
        self.assertIn('"wjq152/macshot"', script)


if __name__ == "__main__":
    unittest.main()
