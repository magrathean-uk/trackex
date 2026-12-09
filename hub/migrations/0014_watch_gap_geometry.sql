-- trackex hub schema, migration 14: an older hub drew a Watch day's edge across a privacy gap
-- whose first later point fell on another local day (HUB-08). Drop the built lines, boxes and
-- every stored tile once wherever a gap is recorded, so they rebuild under the current rule, and
-- raise those days' generations so their summaries are recomputed. Only derived caches change;
-- rerunning it rebuilds them again and loses nothing.
DELETE FROM day_line_boxes
WHERE EXISTS (SELECT 1 FROM watch_privacy_gap)
  AND day IN (SELECT DISTINCT day FROM points WHERE source = 'watch');

DELETE FROM day_geometry
WHERE EXISTS (SELECT 1 FROM watch_privacy_gap)
  AND day IN (SELECT DISTINCT day FROM points WHERE source = 'watch');

UPDATE day_index SET generation = generation + 1
WHERE EXISTS (SELECT 1 FROM watch_privacy_gap)
  AND day IN (SELECT DISTINCT day FROM points WHERE source = 'watch');

DELETE FROM tiles WHERE EXISTS (SELECT 1 FROM watch_privacy_gap);
