"""Read-only access to the hub's SQLite database, shared by report.py and tools/e2e/day_check_db.py.

Route (the one the lead uses by hand): ssh to the hub's machine and run sqlite3 in read-only mode, the SQL on stdin:
    ssh -- trackex-hub "sudo -n sqlite3 -init /dev/null -readonly 'file:<path>?mode=ro' -separator <US> -newline <RS>"
It needs no credential and writes nothing. A local copy of the database can be read instead (TRACKEX_HUB_DB=<file>),
opened with mode=ro and immutable=1 (no -wal or -shm file is created; the copy must be a checkpointed, closed
database). Environment: TRACKEX_HUB_SSH_HOST (the ssh alias, default trackex-hub), TRACKEX_HUB_DB_PATH (path on
that machine, no default), TRACKEX_HUB_SSH (the ssh command, default ssh). Rows come back with an explicit row
terminator, so empty values survive. Errors are fixed messages: neither ssh nor sqlite output is ever echoed. Callers
print counts and pass/fail only, never coordinates.
"""

import os
import re
import shlex
import sqlite3
import subprocess
import sys
import urllib.parse
from pathlib import Path

sys.dont_write_bytecode = True  # a tool run must not leave __pycache__ in the checkout

DEFAULT_HOST = "trackex-hub"
FIELD = "\x1f"  # unit separator: no text column of the hub schema holds it (geojson has none)
ROW = "\x1e"  # record separator: ends every row, so a row of empty values is still a row


class HubDBError(Exception):
    pass


def local_db():
    return os.environ.get("TRACKEX_HUB_DB") or None


def connect_local(db):
    """Opens a local copy read-only and immutable; the path is percent-encoded, never concatenated into the URI."""
    path = Path(db).resolve()
    if not path.is_file():
        raise HubDBError("hub database copy not found")
    try:
        return sqlite3.connect(path.as_uri() + "?mode=ro&immutable=1", uri=True, timeout=30)
    except sqlite3.Error as error:
        raise HubDBError(f"cannot open the hub database copy read-only ({type(error).__name__})") from error


def remote_command(path):
    uri = "file:" + urllib.parse.quote(path, safe="/") + "?mode=ro"
    return (f"sudo -n sqlite3 -init /dev/null -readonly {shlex.quote(uri)} "
            f"-separator {shlex.quote(FIELD)} -newline {shlex.quote(ROW)}")


def parse_remote(output):
    if output == "":
        return []
    pieces = output.split(ROW)
    if pieces[-1] != "":
        raise HubDBError("hub database read returned a truncated result")
    return [tuple(piece.split(FIELD)) for piece in pieces[:-1]]


def rows(sql, db=None):
    """Runs one read-only SELECT and returns its rows as tuples (a local copy: native values; ssh: str)."""
    db = db or local_db()
    if db:
        conn = connect_local(db)
        try:
            return [tuple("" if v is None else v for v in r) for r in conn.execute(sql).fetchall()]
        except sqlite3.Error as error:
            raise HubDBError(f"hub database query failed ({type(error).__name__})") from error
        finally:
            conn.close()
    host = os.environ.get("TRACKEX_HUB_SSH_HOST", DEFAULT_HOST)
    if not host or host.startswith("-") or re.search(r"\s", host):
        raise HubDBError("TRACKEX_HUB_SSH_HOST is not a usable host name")
    path = os.environ.get("TRACKEX_HUB_DB_PATH")
    if not path:
        raise HubDBError("set TRACKEX_HUB_DB_PATH to the database path on the hub's machine")
    command = shlex.split(os.environ.get("TRACKEX_HUB_SSH", "ssh")) + ["--", host, remote_command(path)]
    try:
        result = subprocess.run(command, input=sql, capture_output=True, text=True, timeout=300, check=False)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise HubDBError(f"cannot read the hub database over ssh ({type(error).__name__})") from error
    if result.returncode != 0:
        raise HubDBError(f"hub database read failed over ssh (exit {result.returncode})")
    return parse_remote(result.stdout)
