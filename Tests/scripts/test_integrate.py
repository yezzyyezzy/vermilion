"""install.sh 和 uninstall.sh 的测试。全部在临时文件夹里，用假的用户文件夹、假的 ps 和假的应用。
    python3 Tests/scripts/test_integrate.py
想用真的 vermilion 自检，把它的路径放进 VERMILION_BINARY。
"""
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FAKE_VERMILION = '''#!/usr/bin/env python3
import json, sys
for line in sys.stdin:
    ask = json.loads(line)
    if "id" in ask:
        tools = [{"name": "request_review"}, {"name": "get_review"}] if ask["method"] == "tools/list" else []
        print(json.dumps({"jsonrpc": "2.0", "id": ask["id"], "result": {"tools": tools}}))
'''
FILES = [".claude.json", ".claude/settings.json", ".gemini/config/mcp_config.json", ".gemini/antigravity-cli/settings.json"]
SKILLS = [".claude/skills/vermilion-review", ".gemini/config/skills/vermilion-review"]


class Integrate(unittest.TestCase):
    def setUp(self):
        self.box = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.box)
        self.root, self.home, self.apps = self.box / "代码 目录", self.box / "home", self.box / "Applications"
        for folder in (self.home, self.apps, self.box / "bin"):
            folder.mkdir()
        for part in ("scripts", "integrations"):
            shutil.copytree(ROOT / part, self.root / part, ignore=shutil.ignore_patterns("__pycache__"))
        contents = self.root / "build/Vermilion.app/Contents"
        (contents / "Helpers").mkdir(parents=True)
        (contents / "Info.plist").write_text("<string>io.github.yezzyyezzy.vermilion</string>")
        self.helper = contents / "Helpers/vermilion"
        real = os.environ.get("VERMILION_BINARY")
        if real:
            shutil.copy2(real, self.helper)
        else:
            self.helper.write_text(FAKE_VERMILION)
        self.helper.chmod(0o755)
        self.fake("codesign", "exit 0")
        self.fake("ps", "echo '  1 /sbin/launchd'")

    def fake(self, name, body):
        file = self.box / "bin" / name
        file.write_text("#!/bin/bash\n" + body + "\n")
        file.chmod(0o755)

    def run_script(self, name, ok=True):
        done = subprocess.run(["bash", str(self.root / "scripts" / name)], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              env={**os.environ, "HOME": str(self.home), "VERMILION_APPLICATIONS": str(self.apps),
                                   "PATH": "%s:%s" % (self.box / "bin", os.environ["PATH"])})
        text = done.stdout.decode()
        self.assertEqual(done.returncode == 0, ok, text)
        self.assertNotIn("Traceback", text)
        return text

    def put(self, name, text):
        file = self.home / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(text.encode())
        return file

    def snapshot(self):
        return {str(f.relative_to(self.box)): f.read_bytes() for top in (self.home, self.apps)
                for f in top.rglob("*") if f.is_file()}

    def load(self, name):
        return json.loads((self.home / name).read_bytes().decode("utf-8-sig"))

    def check_installed(self):
        for name in (FILES[0], FILES[2]):
            self.assertEqual(self.load(name)["mcpServers"]["vermilion"]["command"],
                             "/Applications/Vermilion.app/Contents/Helpers/vermilion")
        allow = self.load(FILES[1])["permissions"]["allow"]
        for tool in ("mcp__vermilion__request_review", "mcp__vermilion__get_review"):
            self.assertEqual(allow.count(tool), 1)
        self.assertEqual(self.load(FILES[3])["permissions"]["allow"].count("mcp(vermilion/*)"), 1)
        for folder in SKILLS:
            self.assertTrue((self.home / folder / "SKILL.md").exists())
        self.assertTrue((self.apps / "Vermilion.app/Contents/Helpers/vermilion").exists())

    def test_nothing_there_and_twice(self):
        self.run_script("install.sh")
        self.check_installed()
        self.assertEqual((self.home / ".claude.json").stat().st_mode & 0o777, 0o600)
        before = self.snapshot()
        self.assertNotIn("已更新", self.run_script("install.sh"))
        self.assertEqual(self.snapshot(), before)
        self.run_script("uninstall.sh")
        self.assertEqual(self.load(FILES[0]), {"mcpServers": {}})
        for folder in SKILLS:
            self.assertFalse((self.home / folder).exists())
        self.run_script("uninstall.sh")

    def test_everything_else_stays_byte_for_byte(self):
        shapes = [
            # 数字的写法、转义、奇怪的缩进、一行写完、制表符、BOM、Windows 换行，都要原样留下
            '{\n  "n": 1.0e-7, "big": 123456789012345678901234567890,\n  "s": "\\u4e2d/\\ud83d",\n'
            '  "mcpServers": {\n    "other": {"command": "x", "args": [ ]}\n  },\n  "z": [1,2,\n 3]\n}',
            '{"permissions":{"deny":["Read(.env)"],"allow":["Bash(ls:*)"]},"theme":"dark"}',
            '\ufeff{\r\n\t"mcpServers": {\r\n\t\t"a": {\r\n\t\t\t"command": "a"\r\n\t\t}\r\n\t}\r\n}\r\n',
            '{\n    "permissions": {\n        "allow": [\n            "command(git)"\n        ]\n    }\n}\n',
        ]
        files = [self.put(name, text) for name, text in zip(FILES, shapes)]
        files[0].chmod(0o640)
        self.run_script("install.sh")
        self.check_installed()
        self.assertEqual(files[0].stat().st_mode & 0o777, 0o640)
        self.assertIn(b"1.0e-7", files[0].read_bytes())
        self.assertNotIn(b"\n", files[1].read_bytes())
        self.assertEqual(files[2].read_bytes().count(b"\n"), files[2].read_bytes().count(b"\r\n"))
        for file, text in zip(files, shapes):
            backups = list(file.parent.glob(file.name + ".vermilion-backup-*"))
            self.assertEqual([b.read_bytes() for b in backups], [text.encode()])
        self.run_script("uninstall.sh")
        for file, text in zip(files, shapes):
            self.assertEqual(file.read_bytes().decode(), text)

    def test_empty_containers_and_empty_files(self):
        self.put(FILES[0], '{\n  "mcpServers": {},\n  "a": 1\n}\n')
        self.put(FILES[1], '{\n  "permissions": {\n    "allow": []\n  }\n}\n')
        self.put(FILES[2], "")
        self.put(FILES[3], "{}")
        self.run_script("install.sh")
        self.check_installed()

    def test_changes_made_after_install_survive_uninstall(self):
        self.run_script("install.sh")
        data = self.load(FILES[0])
        data["mcpServers"]["later"] = {"command": "y"}
        self.put(FILES[0], json.dumps(data))
        self.put(SKILLS[0] + "/我的笔记.md", "留着")
        self.run_script("uninstall.sh")
        self.assertEqual(self.load(FILES[0]), {"mcpServers": {"later": {"command": "y"}}})
        self.assertEqual([f.name for f in (self.home / SKILLS[0]).iterdir()], ["我的笔记.md"])

    def test_stops_before_touching_anything(self):
        wrong = [(FILES[1], '{\n  // 注释\n  "a": 1\n}'), (FILES[3], '{"a": 1,}'), (FILES[1], '{"permissions": {"allow": "all"}}'),
                 (FILES[0], '{"mcpServers": {"vermilion": {"command": "/别的/vermilion"}}}'), (FILES[2], "[]")]
        for name, text in wrong:
            with self.subTest(text):
                file = self.put(name, text)
                before = self.snapshot()
                self.assertIn("停下了", self.run_script("install.sh", ok=False))
                self.assertEqual(self.snapshot(), before)
                file.unlink()

    def test_stops_while_the_tools_run(self):
        for command, name in (("claude --resume", "Claude Code"), ("/Users/a/.local/bin/agy", "AGY"),
                              ("/Users/a/.local/share/claude/versions/2.1.358 -c", "Claude Code"),
                              ("/x/build/Vermilion.app/Contents/MacOS/Vermilion", "朱批")):
            self.fake("ps", "echo '  77 %s'" % command)
            self.assertIn(name + "（进程 77）", self.run_script("install.sh", ok=False))
            self.assertEqual(self.snapshot(), {})
        for command in ("/Applications/Claude.app/Contents/MacOS/Claude", "vim /x/integrations/claude-code/mcp.json"):
            self.fake("ps", "echo '  77 %s'" % command)
            self.run_script("install.sh")

    def test_old_service_and_old_app_are_updated(self):
        self.put(FILES[0], '{"mcpServers": {"vermilion": {"command": "/旧/Vermilion.app/Contents/Helpers/vermilion"}, "b": {}}}')
        self.put(SKILLS[1] + "/SKILL.md", "旧的")
        self.run_script("install.sh")
        self.check_installed()
        with open(self.root / "build/Vermilion.app/Contents/Info.plist", "a") as file:
            file.write("新版")
        self.run_script("install.sh")
        self.assertIn("新版", (self.apps / "Vermilion.app/Contents/Info.plist").read_text())
        self.assertEqual(os.listdir(self.apps), ["Vermilion.app"])

    def test_foreign_app_and_broken_app(self):
        (self.apps / "Vermilion.app").mkdir()
        self.run_script("install.sh", ok=False)
        (self.apps / "Vermilion.app").rmdir()
        self.helper.write_text("#!/bin/bash\nexit 1\n")
        self.assertIn("还没有改任何配置", self.run_script("install.sh", ok=False))
        self.assertEqual(list(self.home.iterdir()), [])

    def test_linked_settings_stay_linked(self):
        real = self.put("dotfiles/settings.json", '{\n  "a": 1\n}\n')
        link = self.home / FILES[1]
        link.parent.mkdir()
        link.symlink_to(real)
        self.run_script("install.sh")
        self.assertTrue(link.is_symlink())
        self.assertIn("mcp__vermilion__get_review", real.read_text())


if __name__ == "__main__":
    unittest.main()
