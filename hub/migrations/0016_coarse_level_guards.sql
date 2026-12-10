-- trackex hub schema, migration 16: the coarse levels of the day geometry now keep sharp corners
-- and a vertex at least every level's hop (M6). Drop the built lines and boxes once, so the
-- background warmer rebuilds them under the new rule; stored tiles are left to their builder
-- revision, which no longer matches them. Only derived caches change; rerunning it rebuilds them
-- again and loses nothing.
DELETE FROM day_line_boxes;
DELETE FROM day_geometry;
