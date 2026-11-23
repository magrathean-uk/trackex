-- trackex hub schema, migration 5: the import run that wrote a row (DEC-060). The phone sends one
-- token per import run (`trackex_import_run`); delete-keys removes a row only when the token it
-- names equals the stored one, so undoing one import can never delete another import's row that
-- shares a timestamp. NULL for tracking sources and for rows written before this migration.
ALTER TABLE points ADD COLUMN import_run TEXT
    CHECK (import_run IS NULL OR length(import_run) BETWEEN 1 AND 64);
