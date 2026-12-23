import GRDB

extension Schema {
    static func registerImportProgressMigration(_ m: inout DatabaseMigrator) {
        m.registerMigration("0029-import-progress") { db in
            // import_run.finished_ms: when the whole file or Health run was in; null while it runs or when it was cut
            // off, -1 for a run from before this migration, of which nothing is known. expected_count: the points the
            // file held. undo_next_ms: the first key an undo has still to remove (`PhoneStore.undoImport`), null when
            // none is left. outbox_operation.delete_first_ms: the first key an undo's hub delete names, null for one
            // queued before. The index finds the hub deletes of one run.
            // pending_upload_undone: an undone point that is still stored is never queued for the hub again, whatever
            // asks for it (a break set on it, for example), since it would land after the delete that names it.
            try db.execute(sql: """
                ALTER TABLE import_run ADD COLUMN finished_ms INTEGER;
                ALTER TABLE import_run ADD COLUMN expected_count INTEGER;
                ALTER TABLE import_run ADD COLUMN undo_next_ms INTEGER;
                UPDATE import_run SET finished_ms = -1;
                ALTER TABLE outbox_operation ADD COLUMN delete_first_ms INTEGER;
                CREATE INDEX outbox_operation_undo_key ON outbox_operation(delete_import, delete_first_ms)
                    WHERE delete_import IS NOT NULL;
                CREATE TRIGGER pending_upload_undone BEFORE INSERT ON pending_upload
                WHEN EXISTS (SELECT 1 FROM point p JOIN import_run r ON r.id = p.import_id
                             WHERE p.id = NEW.point_id AND r.undone_ms IS NOT NULL)
                BEGIN SELECT RAISE(IGNORE); END;
                """)
        }
    }
}
