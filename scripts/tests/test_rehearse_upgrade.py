"""The newer-schema refusal of scripts/rehearse-hub-upgrade.sh, with stand-in hubs. Builds nothing.

Runs the script's own functions and its refusal section, not the upgrade matrix, which needs real hubs.
"""
import os
import pathlib
import re
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "rehearse-hub-upgrade.sh"
REFUSES = 'echo "database schema version 20 is newer than this hub supports (19)" >&2; exit 1'
STAYS = 'echo $$ >>"$PIDS"; exec sleep 60'
IGNORES_TERM = 'trap "" TERM; ' + STAYS


def part(start, end):
    text = SCRIPT.read_text()
    return text[text.index(start):text.index(end)]


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


class RefusalTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.work = pathlib.Path(folder.name)
        self.pids = self.work / "pids"
        (self.work / "fixtures" / "19").mkdir(parents=True)
        (self.work / "fixtures" / "19" / "trackex.sqlite").write_text("synthetic")
        (self.work / "cases").mkdir()

    def stand_in(self, name, on_serve):
        path = self.work / name
        path.write_text('#!/bin/sh\ncase "$3" in serve) %s ;; *) %s ;; esac\n' % (on_serve, REFUSES))
        path.chmod(0o755)
        return str(path)

    def start(self, on_serve):
        """The script's part, in a process group of its own."""
        program = "\n".join([
            "set -u", 'WORK=$1; H102=$2; H110=$2; CAND=$3; FIX=$WORK/fixtures; REFUSAL_DEADLINE=3',
            part("PASS=0; FAIL=0", "# ---- fixtures"), part("newer=$WORK/cases/newer", "# ---- the way back"),
            'echo "aggregate: $PASS passed, $FAIL failed"', '[ "$FAIL" -eq 0 ]'])
        process = subprocess.Popen(
            ["bash", "-c", program, "rehearsal", str(self.work), self.stand_in("old", on_serve),
             self.stand_in("candidate", REFUSES)],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, start_new_session=True,
            env={**os.environ, "PIDS": str(self.pids)})
        self.addCleanup(self.stop, process)
        return process

    def stop(self, process):
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        process.wait()
        process.stdout.close()

    def finish(self, process):
        try:
            return process.communicate(timeout=30)[0]
        except subprocess.TimeoutExpired:
            self.fail("the rehearsal did not end: a hub that stays up is not bounded")

    def started(self):
        return [int(pid) for pid in self.pids.read_text().split()]

    def test_a_hub_that_refuses_passes(self):
        process = self.start(REFUSES)
        self.assertIn("aggregate: 12 passed, 0 failed", self.finish(process))
        self.assertEqual(process.returncode, 0)

    def test_a_hub_that_stays_up_fails_and_is_stopped(self):
        for on_serve in (STAYS, IGNORES_TERM):
            with self.subTest(on_serve=on_serve):
                self.pids.unlink(missing_ok=True)
                shutil.rmtree(self.work / "cases" / "newer", ignore_errors=True)
                process = self.start(on_serve)
                out = self.finish(process)
                self.assertNotEqual(process.returncode, 0)
                for label in ("1.0.2", "1.1.0"):
                    self.assertRegex(out, re.escape(f"FAIL  {label} serve refuses the newer schema (exit timeout)"))
                self.assertEqual(len(self.started()), 2)
                self.assertEqual([pid for pid in self.started() if alive(pid)], [])

    def test_an_interrupted_rehearsal_stops_the_hub(self):
        process = self.start(STAYS)
        end = time.monotonic() + 10
        while not (self.pids.exists() and self.pids.read_text().strip()):
            self.assertLess(time.monotonic(), end, "the hub did not start")
            time.sleep(0.02)
        process.terminate()
        process.wait(timeout=30)
        self.assertEqual([pid for pid in self.started() if alive(pid)], [])


if __name__ == "__main__":
    unittest.main()
