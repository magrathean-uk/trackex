"""Read-only access to the hub's SQLite database, shared by report.py and tools/e2e/day_check_db.py.

Route (the one the lead uses by hand): ssh to the VPS and run sqlite3 in read-only mode, the SQL on stdin:
    ssh vps "sudo -n sqlite3 -readonly 'file:/var/lib/bolyki/trackex/db/trackex.sqlite?mode=ro' -separator '|'"
It needs no credential and writes nothing. A local copy of the database can be read instead (TRACKEX_HUB_DB=<file>,
opened with mode=ro). Environment: TRACKEX_HUB_SSH_HOST (default vps), TRACKEX_HUB_DB_PATH (path on the VPS),
TRACKEX_HUB_SSH (the ssh command, default ssh). Callers must print counts and pass/fail only, never coordinates.
"""

import os
import shlex
import sqlite3
import subprocess

DEFAULT_HOST = "vps"
DEFAULT_REMOTE_DB = "/var/lib/bolyki/trackex/db/trackex.sqlite"
SEPARATOR = "\x1f"  # unit separator: no text column of the hub schema holds it (geojson has none)


class HubDBError(Exception):
    pass


def local_db():
    return os.environ.get("TRACKEX_HUB_DB") or None


def rows(sql, db=None):
    """Runs one read-only SELECT and returns its rows as tuples of str (NULL is None for a local file, "" remote)."""
    db = db or local_db()
    if db:
        try:
            conn = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=30)
        except sqlite3.Error as error:
            raise HubDBError(f"cannot open {os.path.basename(db)} read-only ({error})") from error
        try:
            return [tuple(r) for r in conn.execute(sql).fetchall()]
        except sqlite3.Error as error:
            raise HubDBError(f"hub database query failed ({error})") from error
        finally:
            conn.close()
    host = os.environ.get("TRACKEX_HUB_SSH_HOST", DEFAULT_HOST)
    path = os.environ.get("TRACKEX_HUB_DB_PATH", DEFAULT_REMOTE_DB)
    remote = f"sudo -n sqlite3 -readonly {shlex.quote('file:' + path + '?mode=ro')} -separator {shlex.quote(SEPARATOR)}"
    command = shlex.split(os.environ.get("TRACKEX_HUB_SSH", "ssh")) + [host, remote]
    try:
        result = subprocess.run(command, input=sql, capture_output=True, text=True, timeout=300, check=False)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise HubDBError(f"cannot read the hub database over ssh ({type(error).__name__})") from error
    if result.returncode != 0:
        first = (result.stderr.strip().splitlines() or ["no message"])[0][:160]
        raise HubDBError(f"hub database read failed over ssh (exit {result.returncode}): {first}")
    return [tuple(line.split(SEPARATOR)) for line in result.stdout.splitlines() if line]
