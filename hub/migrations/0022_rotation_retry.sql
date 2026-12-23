-- trackex hub schema, migration 22: a rotation whose successor nobody has presented yet.
-- When the reply to a rotation is lost, the phone holds only the replaced bearer. A row here lets that
-- bearer ask for the same successor again until `until_ms`, the expiry it had when it was replaced. The
-- row goes with the first use of the successor. It holds no secret and is not part of the digested history.
-- A table of its own, written idempotently, so a fixture that rewinds `user_version` can migrate again.
CREATE TABLE IF NOT EXISTS rotation_retry (
    device_id TEXT PRIMARY KEY NOT NULL REFERENCES devices (device_id) ON DELETE CASCADE,
    until_ms INTEGER NOT NULL
) STRICT;
