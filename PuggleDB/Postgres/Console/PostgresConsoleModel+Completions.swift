import Foundation
import PuggleDBKit

/// Completions: what the editor offers at the cursor, from the database's catalog as far as it's loaded.
extension PostgresConsoleModel {
    /// Reads what completions and the schema chooser need: the database's schemas, its tables and views, and the
    /// functions in its own schemas. Columns load as statements name their tables (`completions`). It reads on the
    /// session's pooled connections, so it never waits for (or joins) the console's transaction.
    func loadCatalog() {
        guard let session = connection.session else { return }
        let database = database
        let showsSystemSchemas = !connection.profile.hidesSystemObjects
        catalogTask?.cancel()
        catalogTask = Task { [weak self] in
            guard let schemas = try? await PostgresCatalog.schemas(in: database, session: session) else { return }
            let relations = (try? await PostgresCatalog.allRelations(in: database, session: session)) ?? []
            var functions: [PGFunction] = []
            for schema in schemas where !schema.isSystem {
                functions += (try? await PostgresCatalog.functions(in: schema.name, database: database, session: session)) ?? []
            }
            guard let self, !Task.isCancelled, ScalarName.same(self.database, database) else { return }
            self.completionCatalog = PostgresSQL.CompletionCatalog(schemas: schemas.map(\.name), searchPath: self.searchPath,
                                                                  relations: relations, functions: functions)
            self.loadingColumns = []
            self.loadedColumns = []
            self.schemas = schemas.filter { !$0.isSystem || (showsSystemSchemas && ["pg_catalog", "information_schema"].contains($0.name)) }
                .map(\.name)
        }
    }

    /// The completions at `cursor` (UTF-16). Tables the statement uses whose columns aren't loaded yet are loaded,
    /// and `onCompletionsReady` asks again once they are.
    func completions(cursor: Int) -> ShellCompletions {
        var catalog = completionCatalog
        // `$user` and schemas that aren't there are already left out of the search path as the server resolves it.
        catalog.searchPath = searchPath.isEmpty ? ["public"] : searchPath
        let found = PostgresSQL.completions(in: script, cursor: cursor, catalog: catalog)
        if !found.missingColumns.isEmpty { loadColumns(of: found.missingColumns, askingAgainAt: cursor) }
        return found.completions
    }

    /// Loads the columns of every table and view in the relations' schemas (one query a schema). Schemas and tables are
    /// told apart scalar by scalar, as PostgreSQL tells them apart.
    private func loadColumns(of relations: [PGRelationRef], askingAgainAt cursor: Int) {
        guard let session = connection.session else { return }
        let schemas = Set(relations.map { ScalarName($0.schema) }).subtracting(loadingColumns)
        guard !schemas.isEmpty else {
            // Their schemas were read already: a relation still missing has no columns to offer. One whose schema is
            // still being read waits for it (which asks again, through `onCompletionsReady`), rather than being taken
            // for a relation without columns meanwhile.
            for relation in relations where completionCatalog.columns[relation] == nil && loadedColumns.contains(ScalarName(relation.schema)) {
                completionCatalog.columns[relation] = []
            }
            return
        }
        loadingColumns.formUnion(schemas)
        let database = database
        Task { [weak self] in
            var loaded: [PGRelationRef: [PGColumnInfo]] = [:]
            for schema in schemas {
                let columns = (try? await PostgresCatalog.columnsByRelation(in: schema.text, database: database, session: session)) ?? [:]
                for (name, list) in columns { loaded[PGRelationRef(database: database, schema: schema.text, name: name.text)] = list }
            }
            guard let self, ScalarName.same(self.database, database) else { return }
            self.completionCatalog.columns.merge(loaded) { _, new in new }
            self.loadedColumns.formUnion(schemas)
            self.onCompletionsReady?(cursor)
        }
    }
}
