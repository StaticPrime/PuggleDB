import PuggleDBKit

/// SQL Server’s catalog reads a table tab’s details with SQL Server’s own facts, in the one batch `details` reads anyway
/// (`sqlServerDetails`): an append-only ledger table takes new rows only, and an Always Encrypted column can’t be
/// written, since PuggleDB reads its encrypted bytes rather than its values.
nonisolated extension SQLServerCatalogReader: RelationalTableDetailsReading {
    func editingDetails(of object: RelationalObjectRef, session: any RelationalSession) async throws
        -> (details: RelationalTableDetails, facts: RelationalTableEditingFacts) {
        let full = try await sqlServerDetails(of: object, session: session)
        var facts = RelationalTableEditingFacts()
        if full.ledgerKind?.uppercased() == "APPEND_ONLY" {
            facts.insertOnlyReason = "“\(object.name)” is an append-only ledger table: rows can be added to it, but never changed or deleted."
        }
        for column in full.columns where column.encryptionType != nil {
            facts.readOnlyColumns[column.name] = "Always Encrypted: PuggleDB shows its encrypted bytes, so it can’t change its values."
        }
        return (full.details, facts)
    }
}
