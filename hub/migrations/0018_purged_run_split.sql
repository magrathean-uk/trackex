-- trackex hub schema, migration 18: a purged run (migration 15) is now contiguous within one
-- source: it ends at the first kept point of that source and never joins two removed points more
-- than 600 s apart (issue #270). Integrate builds before this wrote one run per install from the
-- first removed point to the last one before a kept point of that install, which could span
-- months and hide routes far from the purge. Each such row is split again along the tombstones
-- still stored for its install within it, per source, under the new rule; a row with no such
-- tombstone stays only when it spans no more than 600 s. Rerunning it changes nothing.
CREATE TEMP TABLE purged_run_split AS
WITH k AS (
    SELECT r.device_id AS dev, r.from_ms AS rf, r.to_ms AS rt, d.source AS src, d.ts_ms AS ts,
           lag(d.ts_ms) OVER (
               PARTITION BY r.device_id, r.from_ms, r.to_ms, d.source ORDER BY d.ts_ms
           ) AS prev
    FROM purged_run AS r
    JOIN deleted_keys AS d
      ON d.device_id = r.device_id AND d.ts_ms >= r.from_ms AND d.ts_ms <= r.to_ms
), s AS (
    SELECT dev, rf, rt, src, ts,
           sum(CASE
                   WHEN prev IS NULL OR ts - prev > 600000 OR EXISTS (
                       SELECT 1 FROM points AS p
                       WHERE p.source = k.src AND p.ts_ms > k.prev AND p.ts_ms < k.ts
                   ) THEN 1
                   ELSE 0
               END) OVER (
               PARTITION BY dev, rf, rt, src ORDER BY ts ROWS UNBOUNDED PRECEDING
           ) AS island
    FROM k
)
SELECT dev AS device_id, min(ts) AS from_ms, max(ts) AS to_ms
FROM s GROUP BY dev, rf, rt, src, island;

DELETE FROM purged_run
WHERE to_ms - from_ms > 600000
   OR EXISTS (
       SELECT 1 FROM deleted_keys AS d
       WHERE d.device_id = purged_run.device_id
         AND d.ts_ms >= purged_run.from_ms AND d.ts_ms <= purged_run.to_ms
   );

INSERT OR IGNORE INTO purged_run (device_id, from_ms, to_ms)
SELECT device_id, from_ms, to_ms FROM temp.purged_run_split;

DROP TABLE temp.purged_run_split;
