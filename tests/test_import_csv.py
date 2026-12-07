import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
IMAGE = os.environ.get("SNAC_TEST_IMAGE", "snac-local:production")
MOCK_SNAC = """#!/bin/sh
set -eu
[ "$#" -eq 3 ] && [ "$1" = import_csv ] && [ "$2" = /data/snac ] && [ "$3" = admin ]
dir=/data/snac/user/admin/import
log_dir=$dir
[ "${MOCK_LOG_PATH:-abbreviated}" = absolute ] || log_dir="~/import"
for name in following_accounts.csv blocked_accounts.csv lists.csv bookmarks.csv; do
    if [ -f "$dir/$name" ]; then
        [ "$(cat "$dir/$name")" = fixture ]
        echo "Importing from $log_dir/$name..." >&2
        case "$name" in
            following_accounts.csv) echo 'Following https://example.com/a'; echo 'Actor https://example.com/b already followed' ;;
            blocked_accounts.csv) echo 'MUTEd actor https://example.com/a' ;;
            lists.csv) echo 'Added https://example.com/a to list friends'; echo 'Following https://example.com/a' ;;
            bookmarks.csv) echo 'Bookmarked https://example.com/post' ;;
        esac
    else
        echo "Cannot open file $log_dir/$name" >&2
    fi
done
case "${MOCK_RESULT:-success}" in
    item_error) echo 'Webfinger error for account missing@example.com' >&2 ;;
    command_error) echo 'Instance unavailable' >&2; exit 7 ;;
    interrupted) kill -TERM "$PPID"; sleep 1 ;;
esac
"""


class ImportCsvTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="snac-import-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.root.chmod(0o755)
        self.data = self.root / "data"
        self.user = self.data / "snac/user/admin"
        self.user.mkdir(parents=True)
        (self.user / "user.json").write_text("{}")
        self.imports = self.root / "imports"
        self.imports.mkdir()
        self.source = self.imports / "selected file.csv"
        self.source.write_text("fixture\n")
        self.mock = self.root / "snac"
        self.mock.write_text(MOCK_SNAC)
        self.mock.chmod(0o755)

    def run_import(self, choice="1", source="selected file.csv", result="success",
                   log_path="abbreviated"):
        return subprocess.run(
            [
                "docker", "run", "--rm", "--network", "none",
                "--read-only", "--cap-drop", "ALL",
                "--security-opt", "no-new-privileges:true",
                "--user", f"{os.getuid()}:{os.getgid()}",
                "--tmpfs", "/tmp:rw,noexec,nosuid,mode=1777",
                "--mount", f"type=bind,src={self.data},dst=/data",
                "--mount", f"type=bind,src={self.imports},dst=/imports,readonly",
                "--mount", f"type=bind,src={self.mock},dst=/usr/local/bin/snac,readonly",
                "--mount", f"type=bind,src={ROOT / 'docker/import-csv.sh'},dst=/utility.sh,readonly",
                "--env", f"MOCK_RESULT={result}",
                "--env", f"MOCK_LOG_PATH={log_path}",
                "--entrypoint", "sh", "-i", IMAGE, "/utility.sh",
            ],
            input=f"admin\n{source}\n{choice}\n",
            text=True, capture_output=True, timeout=30,
        )

    def assert_cleaned(self):
        self.assertEqual(self.source.read_text(), "fixture\n")
        self.assertFalse((self.user / ".csv-import.lock").exists())
        self.assertEqual(list((self.user / "import").iterdir()), [])

    def test_each_type_is_renamed_imported_and_reported(self):
        for choice, expected in [
            ("1", "Following: 1 | MUTEd: 0 | List members added: 0 | Bookmarked: 0"),
            ("2", "Following: 0 | MUTEd: 1 | List members added: 0 | Bookmarked: 0"),
            ("3", "Following: 1 | MUTEd: 0 | List members added: 1 | Bookmarked: 0"),
            ("4", "Following: 0 | MUTEd: 0 | List members added: 0 | Bookmarked: 1"),
        ]:
            with self.subTest(choice=choice):
                completed = self.run_import(choice)
                self.assertEqual(completed.returncode, 0, completed.stderr)
                self.assertIn("Result: completed", completed.stdout)
                self.assertIn(expected, completed.stdout)
                self.assertIn("Reported item errors: 0", completed.stdout)
                self.assertIn("Container copy: removed", completed.stdout)
                self.assertEqual(completed.stderr, "")
                self.assert_cleaned()

    def test_item_failure_is_not_success_despite_zero_snac_status(self):
        completed = self.run_import(result="item_error")
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("Result: completed with errors", completed.stdout)
        self.assertIn("Reported item errors: 1", completed.stdout)
        self.assertIn("Webfinger error", completed.stderr)
        self.assert_cleaned()

    def test_absolute_log_paths_are_also_supported(self):
        completed = self.run_import(log_path="absolute")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn("Reported item errors: 0", completed.stdout)
        self.assert_cleaned()

    def test_command_failure_and_interruption_clean_up(self):
        for result in ["command_error", "interrupted"]:
            with self.subTest(result=result):
                completed = self.run_import(result=result)
                self.assertNotEqual(completed.returncode, 0)
                self.assertIn("Container copy: removed", completed.stdout)
                self.assert_cleaned()

    def test_existing_csv_is_preserved_and_not_imported(self):
        directory = self.user / "import"
        directory.mkdir()
        existing = directory / "bookmarks.csv"
        existing.write_text("keep me\n")
        completed = self.run_import()
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("would also be imported", completed.stderr)
        self.assertEqual(existing.read_text(), "keep me\n")
        self.assertFalse((self.user / ".csv-import.lock").exists())
        self.assertFalse((directory / "following_accounts.csv").exists())

    def test_occupied_lock_is_not_removed(self):
        lock = self.user / ".csv-import.lock"
        lock.mkdir()
        completed = self.run_import()
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("Cannot acquire", completed.stderr)
        self.assertTrue(lock.is_dir())

    def test_invalid_type_and_escaping_source_do_not_copy(self):
        for choice, source in [
            ("invalid", "selected file.csv"),
            ("1", "/imports/../data/snac/user/admin/user.json"),
            ("1", "missing.csv"),
        ]:
            with self.subTest(choice=choice, source=source):
                completed = self.run_import(choice, source)
                self.assertNotEqual(completed.returncode, 0)
                self.assertIn("Error:", completed.stderr)
                self.assertFalse((self.user / "import").exists())
                self.assertFalse((self.user / ".csv-import.lock").exists())


if __name__ == "__main__":
    unittest.main()
