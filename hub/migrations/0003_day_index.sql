-- trackex hub schema, migration 3: per-day bookkeeping that keeps the interface 4 reads fast at a
-- million points.
--
-- `day_index` has one row per local day that has ever held points: its current point count and a
-- generation that every insert, update or deletion of one of its points raises. Triggers keep it,
-- so every writer is covered. A row whose count falls to 0 stays, so a day's generation never
-- repeats. The inner inserts check for the row instead of using a conflict clause, because a
-- trigger's conflict clause is replaced by that of the statement that fired it.
CREATE TABLE day_index (
    day TEXT PRIMARY KEY NOT NULL,
    point_count INTEGER NOT NULL CHECK (point_count >= 0),
    generation INTEGER NOT NULL CHECK (generation >= 0)
) STRICT, WITHOUT ROWID;

INSERT INTO day_index (day, point_count, generation)
SELECT day, count(*), 1 FROM points GROUP BY day;

CREATE TRIGGER points_day_insert AFTER INSERT ON points
BEGIN
    INSERT INTO day_index (day, point_count, generation)
    SELECT NEW.day, 0, 0 WHERE NOT EXISTS (SELECT 1 FROM day_index WHERE day = NEW.day);
    UPDATE day_index SET point_count = point_count + 1, generation = generation + 1
    WHERE day = NEW.day;
END;

CREATE TRIGGER points_day_delete AFTER DELETE ON points
BEGIN
    UPDATE day_index SET point_count = point_count - 1, generation = generation + 1
    WHERE day = OLD.day;
END;

CREATE TRIGGER points_day_update AFTER UPDATE ON points
BEGIN
    UPDATE day_index SET point_count = point_count - 1, generation = generation + 1
    WHERE day = OLD.day;
    INSERT INTO day_index (day, point_count, generation)
    SELECT NEW.day, 0, 0 WHERE NOT EXISTS (SELECT 1 FROM day_index WHERE day = NEW.day);
    UPDATE day_index SET point_count = point_count + 1, generation = generation + 1
    WHERE day = NEW.day;
END;

-- The `GET /v1/days` entry of a day, current while its generation equals the day's generation in
-- `day_index`; a read recomputes a stale entry from the points.
CREATE TABLE day_summary (
    day TEXT PRIMARY KEY NOT NULL,
    generation INTEGER NOT NULL,
    distance_m REAL NOT NULL,
    duration_s INTEGER NOT NULL,
    max_speed_mps REAL,
    point_count INTEGER NOT NULL CHECK (point_count >= 0)
) STRICT, WITHOUT ROWID;
