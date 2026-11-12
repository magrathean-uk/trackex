-- trackex hub schema, migration 1. Times are UTC milliseconds since the Unix epoch (`*_ms`).
-- Applied by `store::migrations`, which sets `PRAGMA user_version` to the migration number.

-- Interface 1 points. `day` is the local date of `ts_ms + utc_offset_min`; the idempotency key of
-- interface 2 is (device_id, ts_ms, source) and the first write wins.
CREATE TABLE points (
    id INTEGER PRIMARY KEY,
    device_id TEXT NOT NULL,
    ts_ms INTEGER NOT NULL,
    utc_offset_min INTEGER NOT NULL CHECK (utc_offset_min BETWEEN -840 AND 840),
    day TEXT NOT NULL CHECK (day GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'),
    lat REAL NOT NULL CHECK (lat BETWEEN -90 AND 90),
    lon REAL NOT NULL CHECK (lon BETWEEN -180 AND 180),
    altitude REAL,
    horizontal_accuracy REAL NOT NULL CHECK (horizontal_accuracy >= -1),
    speed REAL NOT NULL CHECK (speed >= -1),
    course REAL NOT NULL CHECK (course >= -1 AND course < 360),
    source TEXT NOT NULL
        CHECK (source IN ('phone', 'watch', 'health', 'gpx', 'timeline', 'overland')),
    event TEXT CHECK (event IS NULL OR event IN ('arrived', 'left')),
    synthetic INTEGER NOT NULL CHECK (synthetic IN (0, 1)),
    break_before INTEGER NOT NULL CHECK (break_before IN (0, 1)),
    keep INTEGER NOT NULL CHECK (keep IN (0, 1)),
    UNIQUE (device_id, ts_ms, source)
) STRICT;

CREATE INDEX points_by_day ON points (day, ts_ms);
CREATE INDEX points_by_source ON points (source, ts_ms);

-- Interface 5: the idempotency key of every deleted point and nothing else (no coordinates).
CREATE TABLE deleted_keys (
    device_id TEXT NOT NULL,
    ts_ms INTEGER NOT NULL,
    source TEXT NOT NULL
        CHECK (source IN ('phone', 'watch', 'health', 'gpx', 'timeline', 'overland')),
    PRIMARY KEY (device_id, ts_ms, source)
) STRICT, WITHOUT ROWID;

-- Interface 6: paired devices. Bearers are stored only as hashes. The previous bearer keeps a
-- grace window after a rotation; `max_expires_ms` is the absolute lifetime from pairing.
CREATE TABLE devices (
    device_id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    bearer_hash BLOB NOT NULL UNIQUE,
    created_ms INTEGER NOT NULL,
    expires_ms INTEGER NOT NULL,
    max_expires_ms INTEGER NOT NULL,
    previous_bearer_hash BLOB UNIQUE,
    previous_valid_until_ms INTEGER,
    revoked_ms INTEGER
) STRICT;

-- Interface 6: single-use invitations, stored by the hash of their one-time code.
CREATE TABLE invitations (
    code_hash BLOB PRIMARY KEY NOT NULL,
    created_ms INTEGER NOT NULL,
    expires_ms INTEGER NOT NULL,
    used_ms INTEGER,
    device_id TEXT REFERENCES devices (device_id)
) STRICT;

CREATE TRIGGER invitations_single_use
BEFORE UPDATE OF used_ms ON invitations
WHEN OLD.used_ms IS NOT NULL
BEGIN
    SELECT RAISE(ABORT, 'invitation already used');
END;

-- Interface 3/4: simplified geometry per local day and level (0..3), rebuilt from the points.
CREATE TABLE day_geometry (
    day TEXT NOT NULL,
    level INTEGER NOT NULL CHECK (level BETWEEN 0 AND 3),
    geojson TEXT NOT NULL,
    vertex_count INTEGER NOT NULL CHECK (vertex_count >= 0),
    PRIMARY KEY (day, level)
) STRICT, WITHOUT ROWID;
