-- trackex hub schema, migration 4: imported points (sources health, gpx and timeline) are keyed
-- under the literal device_id 'import', whatever install sent them (DEC-054), so a re-import after
-- a reinstall repeats its keys instead of adding copies or bringing back deleted points.
--
-- Rows stored under an install id are re-keyed. Order matters: cached geometry first (while the
-- rows to change still exist), then the deleted keys, then the points whose re-keyed key is
-- deleted, then duplicates (the lowest id, the first write, wins, keeping a break_before or keep
-- set on any copy, and breaking round it when the copies disagree on position or local day), then
-- the rest. The day_index triggers keep counts and generations right for every
-- delete and update, so day_summary recomputes itself. Re-running these statements on a migrated database changes nothing.

-- Deleted keys looked up by (source, ts_ms), so the geometry clear below costs one index search
-- per import row instead of a scan of deleted_keys.
CREATE INDEX IF NOT EXISTS deleted_keys_by_source ON deleted_keys (source, ts_ms);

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

-- Copies of one key that disagree on position (by more than 1e-6 degrees, about 0.1 m, so parser
-- rounding between app versions does not count) or local day: an earlier delete-area judged the
-- edges of every copy, but the kept copy's edges to the fixes either side once the others are
-- gone were never judged against its circle (which the hub does not store). The line breaks
-- before the kept copy and before the next fix of its source on every local day within three
-- days (mixed UTC offsets), and those days' geometry goes.
DELETE FROM day_geometry WHERE day IN (
    SELECT q.day FROM points q
    JOIN (SELECT source, ts_ms FROM points WHERE source IN ('health', 'gpx', 'timeline')
          GROUP BY source, ts_ms
          HAVING count(*) > 1
             AND (max(lat) - min(lat) > 1e-6 OR max(lon) - min(lon) > 1e-6
                  OR min(day) <> max(day))) m
      ON q.source = m.source AND q.ts_ms >= m.ts_ms AND q.ts_ms <= m.ts_ms + 259200000);

UPDATE points SET break_before = 1
WHERE break_before = 0 AND id IN (
    WITH moved AS (
        SELECT source, ts_ms FROM points WHERE source IN ('health', 'gpx', 'timeline')
        GROUP BY source, ts_ms
        HAVING count(*) > 1
           AND (max(lat) - min(lat) > 1e-6 OR max(lon) - min(lon) > 1e-6
                OR min(day) <> max(day)))
    SELECT q.id FROM moved m JOIN points q ON q.source = m.source AND q.ts_ms = m.ts_ms
    UNION ALL
    SELECT q.id FROM (SELECT p.source, p.day, min(p.ts_ms) AS ts_ms
                      FROM moved m JOIN points p
                        ON p.source = m.source AND p.ts_ms > m.ts_ms
                       AND p.ts_ms <= m.ts_ms + 259200000
                      GROUP BY m.source, m.ts_ms, p.day) n
    JOIN points q ON q.source = n.source AND q.day = n.day AND q.ts_ms = n.ts_ms);

-- A break_before or keep on any copy of a key survives on the copy kept below, so rebuilt
-- geometry never joins across a deleted area and never simplifies away a bend that keeps a line
-- clear of one.
UPDATE points SET keep = 1
WHERE source IN ('health', 'gpx', 'timeline') AND keep = 0
  AND EXISTS (SELECT 1 FROM points q
              WHERE q.source = points.source AND q.ts_ms = points.ts_ms AND q.keep = 1);

UPDATE points SET break_before = 1
WHERE source IN ('health', 'gpx', 'timeline') AND break_before = 0
  AND EXISTS (SELECT 1 FROM points q
              WHERE q.source = points.source AND q.ts_ms = points.ts_ms AND q.break_before = 1);

DELETE FROM points
WHERE source IN ('health', 'gpx', 'timeline')
  AND id NOT IN (SELECT min(id) FROM points
                 WHERE source IN ('health', 'gpx', 'timeline') GROUP BY ts_ms, source);

UPDATE points SET device_id = 'import'
WHERE source IN ('health', 'gpx', 'timeline') AND device_id <> 'import';
