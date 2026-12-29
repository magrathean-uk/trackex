"""Tests for tools/e2e/reset_check.py against containers built here."""

import sqlite3
import subprocess
import sys
import tempfile
import tracemalloc
import unittest
from pathlib import Path
from unittest import mock

TOOL = Path(__file__).resolve().parent.parent / "reset_check.py"
sys.dont_write_bytecode = True
sys.path.insert(0, str(TOOL.parent))
import reset_check  # noqa: E402
HUB = "127.0.0.1:54321"


class ResetCheckTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.container = Path(tmp.name)
        self.support = self.container / "Library/Application Support"
        for folder in ("Trackex", "Pilot/watch-logs", "com.apple.example"):
            (self.support / folder).mkdir(parents=True)
        (self.support / "reset-log.txt").write_text("run 2026-06-14T07:00:00Z build 1 request 0\neraseFiles ok\nfinish ok\n")
        (self.container / "Library/Caches").mkdir()
        self.sql("CREATE TABLE point (id INTEGER PRIMARY KEY, lat REAL)",
                 "CREATE TABLE zone (id TEXT)",
                 "CREATE TABLE grdb_migrations (identifier TEXT)", "INSERT INTO grdb_migrations VALUES ('0001-points')")

    def sql(self, *statements):
        store = sqlite3.connect(self.support / "Trackex/trackex.sqlite")
        for statement in statements:
            store.execute(statement)
        store.commit()
        store.close()

    def check(self, status, *said):
        run = subprocess.run([sys.executable, "-I", "-B", str(TOOL), str(self.container), "--mark", HUB],
                             capture_output=True, text=True, check=False)
        self.assertEqual(run.returncode, status, run.stderr)
        for text in said:
            self.assertIn(text, run.stderr)
        return run

    def test_a_clean_container_passes(self):
        # A system folder may keep what a system service wrote.
        (self.support / "com.apple.example/state").write_text(HUB)
        self.check(0)

    def test_a_folder_the_reset_does_not_know_fails(self):
        (self.support / "TrackexArchive").mkdir()
        self.check(1, "Application Support/TrackexArchive is still there")

    def test_an_unfinished_reset_fails(self):
        (self.support / "reset-trackex.json").write_text("{}")
        (self.support / "reset-log.txt").write_text("run\nfinish ok\nrun\neraseFiles failed NSCocoaErrorDomain 513\n")
        self.check(1, "reset-trackex.json is still there", "does not end with a finished reset")

    def test_a_row_left_in_any_table_fails_and_is_not_printed(self):
        self.sql("INSERT INTO zone VALUES ('synthetic zone')", "CREATE TABLE added_later (value TEXT)",
                 "INSERT INTO added_later VALUES ('kept')")
        run = self.check(1, "table zone still holds rows", "table added_later still holds rows")
        self.assertNotIn("synthetic zone", run.stderr)

    def test_a_missing_store_is_not_a_clean_one(self):
        (self.support / "Trackex/trackex.sqlite").unlink()
        self.check(1, "there is no fresh store")

    def test_a_file_that_names_the_old_hub_fails(self):
        (self.container / "Library/Caches/replies.bin").write_bytes(b"\x00https://" + HUB.encode() + b"/v1/days")
        self.check(1, "Library/Caches/replies.bin still names the old hub")

    def test_a_mark_is_found_wherever_it_lies_in_a_large_file(self):
        mark, chunk = HUB.encode(), reset_check.CHUNK_BYTES
        size = 3 * chunk
        path = self.container / "Library/Caches/large.bin"
        for at in (0, chunk - len(mark), chunk - len(mark) + 1, chunk - 1, chunk, 2 * chunk - 3, size - len(mark)):
            with self.subTest(at=at):
                data = bytearray(size)
                data[at:at + len(mark)] = mark
                path.write_bytes(data)
                self.assertEqual(reset_check.marked_files(self.container, ["x", HUB]),
                                 ["Library/Caches/large.bin still names the old hub"])
        path.write_bytes(bytes(size))
        self.assertEqual(reset_check.marked_files(self.container, [HUB]), [])

    def test_scanning_holds_a_chunk_not_the_file(self):
        for name in ("one.bin", "two.bin"):
            (self.container / "Library/Caches" / name).write_bytes(bytes(8 * 1024 * 1024))
        tracemalloc.start()
        try:
            self.assertEqual(reset_check.marked_files(self.container, [HUB]), [])
            peak = tracemalloc.get_traced_memory()[1]
        finally:
            tracemalloc.stop()
        self.assertLess(peak, 1024 * 1024)

    def test_no_marks_reads_nothing(self):
        with mock.patch.object(reset_check.os, "walk", side_effect=AssertionError("walked")):
            self.assertEqual(reset_check.marked_files(self.container, []), [])

    def test_no_container_is_bad_input(self):
        run = subprocess.run([sys.executable, "-I", "-B", str(TOOL), str(self.container / "missing")],
                             capture_output=True, text=True, check=False)
        self.assertEqual(run.returncode, 2)


if __name__ == "__main__":
    unittest.main()
