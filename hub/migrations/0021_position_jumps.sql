-- trackex hub schema, migration 21: a line now ends where its next point lies further away than
-- 340 m/s could reach in the time between them (`geo::segments::is_jump`), so one stray fix adds no
-- line and no distance. The stored points stay as they are; only what was derived from them under
-- the old rule goes, on the days that hold such a pair.
--
-- Two points a segment can join follow each other within one source on one day (another source or a
-- visit point between them ends the segment anyway), so the pairs are taken per day and source. The
-- pair's distance is taken as its latitude and its longitude difference, the short way round, added
-- up at the length of a degree of latitude. That is never less than the real distance, so no
-- affected day is missed; a day that is not affected can be taken too (a flight far from the
-- equator) and is only built again for nothing.
--
-- Such a day gets a new generation, so its stored summary, every tile its box touches (the tile
-- validator hashes the generations) and any copy a client validated are stale; its cached geometry
-- and line boxes are dropped, and the background warmer builds them again. No digested row
-- changes, so a managed hub's logical history digests as before. Rerunning it rebuilds the same
-- days once more and loses nothing.
CREATE TEMP TABLE position_jump_days AS
SELECT DISTINCT day FROM (
    SELECT day, ts_ms, lat, lon,
        lag(ts_ms) OVER w AS prev_ms, lag(lat) OVER w AS prev_lat, lag(lon) OVER w AS prev_lon
    FROM points WHERE event IS NULL
    WINDOW w AS (PARTITION BY day, source ORDER BY ts_ms, device_id)
)
WHERE prev_ms IS NOT NULL
    AND (abs(lat - prev_lat) + min(abs(lon - prev_lon), 360 - abs(lon - prev_lon))) * 111196
        > 340 * (max(ts_ms - prev_ms, 1000) / 1000.0);

UPDATE day_index SET generation = generation + 1
WHERE day IN (SELECT day FROM temp.position_jump_days);

DELETE FROM day_line_boxes WHERE day IN (SELECT day FROM temp.position_jump_days);

DELETE FROM day_geometry WHERE day IN (SELECT day FROM temp.position_jump_days);

DROP TABLE temp.position_jump_days;
