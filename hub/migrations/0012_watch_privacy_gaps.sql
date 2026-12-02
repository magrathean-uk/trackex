-- A dropped Watch fix leaves only a boundary for that install. The first eligible
-- successor can change as out-of-order transfers arrive. Keep the effective break
-- independent of the explicit break on any point row.
CREATE TABLE watch_privacy_gap (
    device_id TEXT NOT NULL,
    t_ms INTEGER NOT NULL,
    PRIMARY KEY (device_id, t_ms)
) STRICT, WITHOUT ROWID;

CREATE VIEW watch_gap_successor AS
    SELECT (
        SELECT id FROM points
        WHERE device_id = gap.device_id AND source = 'watch' AND ts_ms > gap.t_ms
        ORDER BY ts_ms LIMIT 1
    ) AS point_id
    FROM watch_privacy_gap AS gap;
