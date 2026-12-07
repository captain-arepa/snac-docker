import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
IMAGE = os.environ.get("SNAC_TEST_IMAGE", "snac-local:production")


class ImportEmojisTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="snac-emoji-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.root.chmod(0o755)
        self.data = self.root / "data"
        self.instance = self.data / "snac"
        self.user = self.instance / "user/admin"
        self.user.mkdir(parents=True)
        (self.user / "user.json").write_text("{}")
        (self.instance / "server.json").write_text(json.dumps({
            "host": "social.example.com", "prefix": "/fedi", "protocol": "https",
        }))
        self.registry = self.instance / "emojis.json"
        self.original = {
            ":existing:": "https://example.com/existing.png",
            "category": {":categorized:": "https://example.com/categorized.png"},
            ":smile:": "&#128578;",
        }
        self.registry.write_text(json.dumps(self.original))
        self.registry.chmod(0o640)
        self.emojis = self.root / "emojis"
        self.emojis.mkdir()
        self.destination = self.user / "static/emoji"

    def run_import(self, user="admin", hook=None):
        command = [
            "docker", "run", "--rm", "--network", "none",
            "--read-only", "--cap-drop", "ALL",
            "--security-opt", "no-new-privileges:true",
            "--user", f"{os.getuid()}:{os.getgid()}",
            "--tmpfs", "/tmp:rw,noexec,nosuid,mode=1777",
            "--mount", f"type=bind,src={self.data},dst=/data",
            "--mount", f"type=bind,src={self.emojis},dst=/emojis,readonly",
            "--mount", f"type=bind,src={ROOT / 'docker/import-emojis.sh'},dst=/utility.sh,readonly",
        ]
        if hook:
            mock = self.root / "ln"
            mock.write_text("#!/bin/sh\nset -eu\n" + hook)
            mock.chmod(0o755)
            command += [
                "--mount", f"type=bind,src={mock},dst=/usr/local/bin/ln,readonly",
            ]
        command += ["--entrypoint", "sh", "-i", IMAGE, "/utility.sh"]
        return subprocess.run(command, input=f"{user}\n", text=True,
                              capture_output=True, timeout=30)

    def assert_no_lock(self):
        self.assertFalse((self.instance / ".emoji-import.lock").exists())

    def test_bulk_import_registers_urls_and_preserves_originals(self):
        names = ["wave.png", "dance.GIF", "hello.jpg", "friend.jpeg", "happy.webp"]
        for name in names:
            (self.emojis / name).write_bytes(name.encode())
        (self.emojis / "readme.txt").write_text("ignore")
        (self.emojis / "vector.svg").write_text("<svg/>")
        (self.emojis / "subfolder").mkdir()
        completed = self.run_import()
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn("Imported and registered: 5", completed.stdout)
        self.assertIn("Unsupported entries: 3", completed.stdout)
        mapping = json.loads(self.registry.read_text())
        for key, value in self.original.items():
            self.assertEqual(mapping[key], value)
        for name in names:
            path = Path(name)
            filename = path.stem + path.suffix.lower()
            self.assertEqual(mapping[f":{path.stem}:"],
                             f"https://social.example.com/fedi/admin/s/emoji/{filename}")
            self.assertEqual((self.destination / filename).read_bytes(), name.encode())
            self.assertEqual((self.emojis / name).read_bytes(), name.encode())
        self.assertEqual(self.registry.stat().st_mode & 0o777, 0o640)
        self.assert_no_lock()

    def test_conflicts_and_duplicate_stems_are_skipped(self):
        self.destination.mkdir(parents=True)
        (self.destination / "live.png").write_bytes(b"original")
        for name in ["existing.png", "categorized.png", "live.png", "new.gif", "new.png"]:
            (self.emojis / name).write_bytes(b"fixture")
        completed = self.run_import()
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn("Imported and registered: 1 | Conflicts skipped: 4", completed.stdout)
        self.assertEqual((self.destination / "live.png").read_bytes(), b"original")
        mapping = json.loads(self.registry.read_text())
        for key, value in self.original.items():
            self.assertEqual(mapping[key], value)
        self.assertIn(":new:", mapping)
        self.assert_no_lock()

    def test_invalid_filename_rolls_back_prior_images(self):
        (self.emojis / "a_valid.png").write_bytes(b"valid")
        (self.emojis / "z-invalid.png").write_bytes(b"invalid")
        completed = self.run_import()
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("Invalid shortcode", completed.stderr)
        self.assertIn("Imported and registered: 0", completed.stdout)
        self.assertEqual(list(self.destination.iterdir()), [])
        self.assertEqual(json.loads(self.registry.read_text()), self.original)
        self.assert_no_lock()

    def test_failure_and_interruption_roll_back_published_images(self):
        (self.emojis / "wave.png").write_bytes(b"fixture")
        for hook in [
            '/bin/ln "$@"\necho "Simulated publication failure" >&2\nexit 1\n',
            '/bin/ln "$@"\nkill -TERM "$PPID"\nsleep 1\n',
        ]:
            with self.subTest(hook=hook):
                completed = self.run_import(hook=hook)
                self.assertNotEqual(completed.returncode, 0)
                self.assertEqual(list(self.destination.iterdir()), [])
                self.assertEqual(json.loads(self.registry.read_text()), self.original)
                self.assertEqual((self.emojis / "wave.png").read_bytes(), b"fixture")
                self.assert_no_lock()

    def test_concurrent_registry_edit_is_not_overwritten(self):
        (self.emojis / "wave.png").write_bytes(b"fixture")
        completed = self.run_import(hook=(
            '/bin/ln "$@"\n'
            'printf \'{"other": "edit"}\\n\' > /data/snac/emojis.json\n'
        ))
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("changed during the import", completed.stderr)
        self.assertEqual(json.loads(self.registry.read_text()), {"other": "edit"})
        self.assertEqual(list(self.destination.iterdir()), [])
        self.assert_no_lock()

    def test_invalid_registry_and_user_do_not_import(self):
        (self.emojis / "wave.png").write_bytes(b"fixture")
        completed = self.run_import(user="missing")
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("does not exist", completed.stderr)
        self.assertFalse(self.destination.exists())
        self.registry.write_text("[]")
        completed = self.run_import()
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("valid JSON object", completed.stderr)
        self.assertFalse(self.destination.exists())
        self.assertEqual(self.registry.read_text(), "[]")
        self.assert_no_lock()

    def test_occupied_lock_is_preserved(self):
        lock = self.instance / ".emoji-import.lock"
        lock.mkdir()
        completed = self.run_import()
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("Cannot acquire", completed.stderr)
        self.assertTrue(lock.is_dir())


if __name__ == "__main__":
    unittest.main()
