import GRDB

extension Schema {
    static let landingIndexMigration = "0032-landing-index"
    /// The landing statements name this index (`PhoneStore.landingDeadline`), so a later migration must keep it.
    static let landingIndex = "outbox_operation_landing"

    /// 0031 and 0032, in that order.
    static func registerEvidenceAndLandingMigrations(_ m: inout DatabaseMigrator) {
        registerDeletionEvidenceMigration(&m)
        registerLandingIndexMigration(&m)
    }

    private static func registerLandingIndexMigration(_ m: inout DatabaseMigrator) {
        m.registerMigration(landingIndexMigration) { db in
            // #86: most operations never get a landing time, but those that do keep it for good. The index serves the
            // search for the few that can still hold a delete: the -1 of migration 0021, a cancellation still pending
            // and the windows that have not ended.
            try db.execute(sql: """
                CREATE INDEX \(landingIndex) ON outbox_operation(landing_until_ms) WHERE landing_until_ms IS NOT NULL
                """)
        }
    }
}
