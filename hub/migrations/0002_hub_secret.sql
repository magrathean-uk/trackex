-- trackex hub schema, migration 2: the hub secret (interface 6).
-- Rotation derives a successor bearer as an HMAC of the replaced bearer's hash under this secret,
-- so a rotation retried with the replaced bearer returns the same successor although the hub
-- stores only bearer hashes. One row, created on first use; it travels with the database backup.
CREATE TABLE hub_secret (
    id INTEGER PRIMARY KEY NOT NULL CHECK (id = 1),
    secret BLOB NOT NULL CHECK (length(secret) = 32)
) STRICT;
