-- trackex hub schema, migration 4: imported points (sources health, gpx and timeline) are keyed
-- under the literal device_id 'import', whatever install sent them (DEC-054), so a re-import after
-- a reinstall repeats its keys instead of adding copies or bringing back deleted points.
--
-- Rows stored under an install id are re-keyed. Order matters: cached geometry first (while the
-- rows to change still exist), then the deleted keys, then the points whose re-keyed key is
-- deleted, then duplicates (the lowest id, the first write, wins), then the rest. The day_index
-- triggers keep counts and generations right for every delete and update, so day_summary
-- recomputes itself. Re-running these statements on a migrated database changes nothing.

-- Geometry of every day holding an import row that the steps below can delete or re-key: a row
-- sharing its (ts_ms, source) with an import row under an install id, or with a deleted key under
-- an install id.
DELETE FROM day_geometry WHERE day IN (
    SELECT DISTINCT p.day FROM points p
    WHERE p.source IN ('health', 'gpx', 'timeline')
      AND (EXISTS (SELECT 1 FROM points q
                   WHERE q.source = p.source AND q.ts_ms = p.ts_ms AND q.device_id <> 'import')
           OR EXISTS (SELECT 1 FROM deleted_keys d
                      WHERE d.source = p.source AND d.ts_ms = p.ts_ms
                        AND d.device_id <> 'import')));

INSERT OR IGNORE INTO deleted_keys (device_id, ts_ms, source)
    SELECT 'import', ts_ms, source FROM deleted_keys
    WHERE source IN ('health', 'gpx', 'timeline') AND device_id <> 'import';

DELETE FROM deleted_keys WHERE source IN ('health', 'gpx', 'timeline') AND device_id <> 'import';

DELETE FROM points
WHERE source IN ('health', 'gpx', 'timeline')
  AND EXISTS (SELECT 1 FROM deleted_keys d
              WHERE d.device_id = 'import' AND d.ts_ms = points.ts_ms
                AND d.source = points.source);

DELETE FROM points
WHERE source IN ('health', 'gpx', 'timeline')
  AND id NOT IN (SELECT min(id) FROM points
                 WHERE source IN ('health', 'gpx', 'timeline') GROUP BY ts_ms, source);

UPDATE points SET device_id = 'import'
WHERE source IN ('health', 'gpx', 'timeline') AND device_id <> 'import';
