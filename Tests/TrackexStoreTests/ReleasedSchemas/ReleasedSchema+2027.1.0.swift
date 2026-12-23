// The phone store of 2027.1.0: 1.0.2 with the one migration its source on main added. No public tag names the build,
// so this one is written down from that migration. A released schema: never edited.
extension ReleasedSchema {
    static let release202710 = ReleasedSchema(
        version: "2027.1.0", migrations: release102.migrations + ["0028-hub-store-mark"],
        sql: release102.sql + """

            CREATE TABLE hub_store_mark (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                instance TEXT NOT NULL,
                deletions INTEGER NOT NULL,
                seen_ms INTEGER NOT NULL
            );
            ALTER TABLE outbox_operation ADD COLUMN resend_before_ms INTEGER;
            """)
}
