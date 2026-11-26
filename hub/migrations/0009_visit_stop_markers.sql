-- trackex hub schema, migration 9: visit points (`event` arrived or left) are stop markers, never
-- line vertices, distance, duration or speed (`geo::segments`). The stored points stay as they are;
-- only what was derived from them under the old rule goes.
--
-- Every day holding a visit point gets a new generation, so its stored summary, every tile its box
-- touches (the tile validator hashes the generations) and any copy a client validated against the
-- old generation are stale; its cached geometry and line boxes are dropped, and the background
-- warmer builds them again. A generation only ever rises, so no validator repeats. Re-running these
-- statements is safe: it clears the same caches again and moves the same validators once more.
UPDATE day_index SET generation = generation + 1
WHERE day IN (SELECT DISTINCT day FROM points WHERE event IS NOT NULL);

DELETE FROM day_line_boxes WHERE day IN (SELECT DISTINCT day FROM points WHERE event IS NOT NULL);

DELETE FROM day_geometry WHERE day IN (SELECT DISTINCT day FROM points WHERE event IS NOT NULL);
