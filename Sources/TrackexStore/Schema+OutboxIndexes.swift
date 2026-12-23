import GRDB

extension Schema {
    static func registerOutboxIndexMigration(_ m: inout DatabaseMigrator) {
        m.registerMigration("0030-outbox-indexes") { db in
            // An acknowledged operation is kept, so the table grows by about one row for each recorded point while the
            // hub answers. These serve what every flush, the counts Settings shows and the Import screen ask: the few
            // operations that still wait, the last acknowledgement of each kind and the undo deletes of one import.
            try db.execute(sql: """
                CREATE INDEX outbox_operation_state ON outbox_operation(state, kind);
                CREATE INDEX outbox_operation_acked ON outbox_operation(kind, acked_ms);
                CREATE INDEX outbox_operation_import ON outbox_operation(delete_import, state)
                    WHERE delete_import IS NOT NULL;
                """)
        }
    }
}
