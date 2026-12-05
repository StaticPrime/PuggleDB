import Foundation
import Testing
@testable import PuggleDBKit

/// SQLite's explorer tree on a real database file: databases, their folders, tables, views, virtual and shadow tables,
/// indexes, triggers, columns, keys and checks, and search with ids that reveal what it finds.
@Suite("SQLite explorer")
struct SQLiteExplorerTests {
    let tree = SQLiteExplorerTree()

    func child(_ title: String, of node: RelationalExplorerNode, session: any RelationalSession) async throws -> RelationalExplorerNode {
        let children = try await tree.children(of: node, session: session)
        return try #require(children.first { $0.title == title }, "\(title) isn't under \(node.title): \(children.map(\.title))")
    }

    @Test("Databases, their folders and objects, with virtual, shadow and SQLite's own tables apart")
    func folders() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            let roots = try await tree.roots(session: session)
            #expect(roots.map(\.title) == ["main", "temp"] && roots.map(\.kind) == ["database", "database"])
            #expect(roots[1].badges == [RelationalExplorerBadge("Temporary")] && roots[0].detail != nil)
            let main = roots[0]
            let folders = try await tree.children(of: main, session: session)
            #expect(folders.map(\.kind) == ["tables", "views", "virtualTables", "indexes", "triggers", "systemTables"])
            #expect(folders.allSatisfy { $0.id.hasPrefix("database:main/") && $0.database == "main" })
            let tables = try await tree.children(of: folders[0], session: session)
            #expect(tables.map(\.title) == ["customers", "lines", "notes", "odd", "orders"] && tables.allSatisfy { $0.kind == "table" && $0.isExpandable })
            let lines = try #require(tables.first { $0.title == "lines" })
            #expect(lines.badges.map(\.text) == ["WITHOUT ROWID", "STRICT"] && lines.id == "database:main/tables/table:lines")
            #expect(lines.target == .object(SQLiteCatalogFixture.ref("lines"), .table) && lines.object == SQLiteCatalogFixture.ref("lines"))
            #expect(try await tree.children(of: folders[1], session: session).map(\.title) == ["big_orders"])
            let docs = try await child("docs", of: folders[2], session: session)
            #expect(SQLiteExplorerTree.traits(of: docs) == [.virtual] && docs.badges.map(\.text) == ["fts5"] && docs.kind == "table")
            let docsFolders = try await tree.children(of: docs, session: session)
            #expect(docsFolders.map(\.kind) == ["columns", "shadowTables"])
            let shadows = try await tree.children(of: docsFolders[1], session: session)
            #expect(shadows.map(\.title) == ["docs_config", "docs_content", "docs_data", "docs_docsize", "docs_idx"])
            #expect(shadows.allSatisfy { SQLiteExplorerTree.traits(of: $0) == [.shadow] })
            #expect(try await tree.children(of: folders[5], session: session).map(\.title) == ["sqlite_sequence"])
            let indexes = try await tree.children(of: folders[3], session: session)
            // A WITHOUT ROWID table's primary key is the table itself: its index is listed under the table only.
            #expect(indexes.map(\.title) == ["orders_by_label", "sqlite_autoindex_customers_1"])
            #expect(indexes[0].detail == "on orders · lower(code) DESC, total · Partial" && indexes[1].detail == "Unique · on customers")
            let triggers = try await tree.children(of: folders[4], session: session)
            #expect(triggers.map(\.title) == ["big_orders_insert", "orders_touch"])
            #expect(triggers[1].detail == "AFTER UPDATE OF total on orders" && triggers[1].target == .trigger(SQLiteCatalogFixture.ref("orders"), "orders_touch"))
        }
    }

    @Test("A table's columns, indexes, foreign keys, checks and triggers")
    func tableChildren() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, _ in
            let main = try #require(try await tree.roots(session: session).first)
            let tables = try await child("Tables", of: main, session: session)
            let orders = try await child("orders", of: tables, session: session)
            let folders = try await tree.children(of: orders, session: session)
            #expect(folders.map(\.kind) == ["columns", "indexes", "foreignKeys", "checks", "triggers"])
            let columns = try await tree.children(of: folders[0], session: session)
            #expect(columns.map(\.title) == ["id", "customer_id", "total", "doubled", "label", "code"])
            #expect(columns[0].detail == "PK, INTEGER, null" && columns[1].detail == "FK, INTEGER, null" && columns[3].detail == "REAL, null, stored")
            #expect(columns[1].id == "database:main/tables/table:orders/columns/column:customer_id" && columns[1].kind == "column")
            let indexes = try await tree.children(of: folders[1], session: session)
            #expect(indexes.map(\.title) == ["orders_by_label"] && indexes[0].detail == "(lower(code)) DESC, total · Partial")
            #expect(indexes[0].target == .index(SQLiteCatalogFixture.ref("orders"), "orders_by_label"))
            let keys = try await tree.children(of: folders[2], session: session)
            #expect(keys.map(\.title) == ["FOREIGN KEY (customer_id) REFERENCES customers"] && keys[0].kind == "foreignKey")
            #expect(keys[0].target == .other(kind: "foreignKey", database: "main", schema: nil, name: keys[0].title, parent: SQLiteCatalogFixture.ref("orders")))
            #expect(try await tree.children(of: folders[3], session: session).map(\.title) == ["CHECK (total >= 0)"])
            #expect(try await tree.children(of: folders[4], session: session).map(\.title) == ["orders_touch"])
            let lines = try await child("lines", of: tables, session: session)
            let lineKeys = try await tree.children(of: try await child("Foreign Keys", of: lines, session: session), session: session)
            #expect(lineKeys.map(\.title) == ["line_order"] && lineKeys[0].detail == "(order_id) → orders (id)")
            let customers = try await child("customers", of: tables, session: session)
            let customerIndexes = try await tree.children(of: try await child("Indexes", of: customers, session: session), session: session)
            #expect(customerIndexes.map(\.detail) == ["Unique · email"])
            let views = try await child("Views", of: main, session: session)
            let view = try await child("big_orders", of: views, session: session)
            #expect(try await tree.children(of: view, session: session).map(\.kind) == ["columns", "triggers"])
        }
    }

    @Test("Search finds objects and columns in every database, under the ids the tree gives them")
    func search() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, folder in
            let archive = try await SQLiteConnector().createDatabase(at: folder.file("archive.sqlite"))
            try await session.attach(SQLiteAttachment(schemaName: "archive", fileBookmark: archive.fileBookmark, path: archive.path))
            _ = try await session.execute("CREATE TABLE archive.old_orders (id INTEGER PRIMARY KEY, order_note TEXT)", in: "main")
            let found = try await tree.search("ord", session: session, limit: 50)
            let ids = found.map(\.id)
            #expect(ids.contains("database:main/tables/table:orders") && ids.contains("database:main/views/view:big_orders"))
            #expect(ids.contains("database:main/tables/table:orders/indexes/index:orders_by_label"))
            #expect(ids.contains("database:main/tables/table:orders/triggers/trigger:orders_touch"))
            #expect(ids.contains("database:main/views/view:big_orders/triggers/trigger:big_orders_insert"))
            #expect(ids.contains("database:main/tables/table:lines/columns/column:order_id"))
            #expect(ids.contains("database:archive/tables/table:old_orders") && ids.contains("database:archive/tables/table:old_orders/columns/column:order_note"))
            #expect(try await tree.search("ORD*_BY", session: session, limit: 50).map(\.title) == ["orders_by_label"])
            #expect(try await tree.search("docs_d", session: session, limit: 50).map(\.id)
                == ["database:main/virtualTables/table:docs/shadowTables/table:docs_data", "database:main/virtualTables/table:docs/shadowTables/table:docs_docsize"])
            #expect(try await tree.search("o", session: session, limit: 3).count == 3)
            #expect(try await tree.search("%", session: session, limit: 3).isEmpty)

            // Each ancestor of a result is a node the tree shows, so expanding them reveals it.
            let target = try #require(found.first { $0.id == "database:main/tables/table:lines/columns/column:order_id" })
            var shown = try await tree.roots(session: session)
            for ancestor in SQLiteExplorerTree.ancestorIDs(of: target.id) {
                let node = try #require(shown.first { $0.id == ancestor }, "\(ancestor) isn't shown")
                shown = try await tree.children(of: node, session: session)
            }
            #expect(shown.contains { $0.id == target.id })
        }
    }

    @Test("Names with dots, slashes, colons and accents make ids that read back")
    func escapedIDs() async throws {
        #expect(SQLiteExplorerNodes.escape("a.b/c:d%é") == "a%2Eb%2Fc%3Ad%25%C3%A9")
        let pattern = SQLiteNamePattern("Or*_l")
        #expect(pattern.matches("orders_label") && !pattern.matches("label_orders") && pattern.like == "%or%\\_l%")
    }
}
