-- trackex hub schema, migration 23: migration 18 split purged runs that were too wide but left what
-- had been built under the wide runs: day generations, lines, boxes and summaries. This drops that
-- derived data. Only caches change, so a managed hub's logical history digests as before.
--
-- The wide runs are gone, so the days are found from what remains. Each run started and ended on a
-- removed point of its install, whose deletion key is kept, so it lay between that install's first
-- and last key. It can only have broken a line that touches it, and a line joins points at most
-- 600 s apart, so every affected day holds a point (of any install) within 600 s of that span. A
-- span can hold days that were not affected: they are only built again for nothing. A database with
-- no purged run had none to split, and nothing changes.
--
-- Such a day gets a new generation, so its stored summary, every tile its box touches (the tile
-- validator hashes the generations) and any copy a client validated are stale; its summary, cached
-- lines and line boxes are dropped, and they are built again. Rerunning it rebuilds the same days
-- once more and loses nothing.
CREATE TEMP TABLE purge_repair_days AS
SELECT DISTINCT p.day AS day
FROM (
    SELECT min(ts_ms) - 600000 AS from_ms, max(ts_ms) + 600000 AS to_ms
    FROM deleted_keys
    WHERE EXISTS (SELECT 1 FROM purged_run)
    GROUP BY device_id
) AS s
JOIN points AS p ON p.ts_ms >= s.from_ms AND p.ts_ms <= s.to_ms;

UPDATE day_index SET generation = generation + 1
WHERE day IN (SELECT day FROM temp.purge_repair_days);

DELETE FROM day_summary WHERE day IN (SELECT day FROM temp.purge_repair_days);

DELETE FROM day_line_boxes WHERE day IN (SELECT day FROM temp.purge_repair_days);

DELETE FROM day_geometry WHERE day IN (SELECT day FROM temp.purge_repair_days);

DROP TABLE temp.purge_repair_days;
