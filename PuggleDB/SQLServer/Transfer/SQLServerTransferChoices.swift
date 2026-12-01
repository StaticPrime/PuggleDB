import Foundation
import PuggleDBKit

extension RelationalTransferChoices {
    /// SQL Server's and Azure SQL Database's: T-SQL types for a new table's columns, the servers Generate Scripts can
    /// write for (`SQLServerScriptTarget.choices`: SQL Server 2016 to 2025, and Azure SQL Database), `dbo`, `master`
    /// for statements about databases, and its scripting's own chooser and order notes.
    static let sqlServer = RelationalTransferChoices(
        columnTypes: ["int", "bigint", "smallint", "tinyint", "bit", "decimal(18,2)", "money", "float", "real", "date", "datetime2(7)",
                      "datetimeoffset(7)", "time(7)", "uniqueidentifier", "nvarchar(50)", "nvarchar(255)", "nvarchar(max)", "varchar(255)",
                      "varbinary(max)", "xml"],
        serverVersions: SQLServerScriptTarget.choices.map { ($0.majorVersion, $0.displayName) },
        defaultSchema: "dbo", serverDatabase: "master", generateScriptsSource: SQLServerGenerateScriptsSource())
}

/// SQL Server's own lists for Generate Scripts: every object its scripting can include (users, roles, types, partition
/// functions, rules, triggers… besides schemas, tables, views and routines, the system's left out), and the notes its
/// dependency order makes about references it can't honor. Only for a session whose dialect is SQL Server's own: any
/// other (the made-up sample server's) lists the catalog's objects.
struct SQLServerGenerateScriptsSource: RelationalGenerateScriptsSource {
    func items(in database: String, session: any RelationalSession) async throws -> [RelationalGenerateScriptsState.Item]? {
        guard session.dialect is SQLServerDialect else { return nil }
        let objects = try await SQLServerScripting.scriptableObjects(in: database, session: session)
        let groups = SQLServerScriptableObject.Group.allCases
        return RelationalGenerateScriptsState.sorted(objects.map { object in
            let rank = groups.firstIndex(of: object.group) ?? groups.count
            let group = RelationalGenerateScriptsState.Group(id: object.group.rawValue, title: object.group.title, symbol: Self.symbol(object.group), rank: rank)
            return RelationalGenerateScriptsState.Item(target: object.target, group: group, title: object.displayName)
        })
    }

    func orderNotes(for targets: [RelationalDefinitionTarget], session: any RelationalSession) async throws -> [String] {
        guard session.dialect is SQLServerDialect, !targets.isEmpty else { return [] }
        return try await SQLServerScripting.order(targets, session: session).notes
    }

    /// The SF Symbol a group's rows show.
    static func symbol(_ group: SQLServerScriptableObject.Group) -> String {
        switch group {
        case .users: "person"
        case .roles: "person.2"
        case .applicationRoles: "person.badge.key"
        case .schemas: "folder"
        case .assemblies: "shippingbox"
        case .xmlSchemaCollections: "chevron.left.forwardslash.chevron.right"
        case .types, .tableTypes: "t.square"
        case .partitionFunctions: "function"
        case .partitionSchemes: "square.split.2x1"
        case .rules: "checkmark.shield"
        case .defaults: "equal.square"
        case .sequences: "number"
        case .synonyms: "arrow.triangle.turn.up.right.diamond"
        case .tables: "tablecells"
        case .views: "eye"
        case .functions: "function"
        case .procedures: "gearshape"
        case .aggregates: "sum"
        case .databaseTriggers: "bolt"
        }
    }
}
