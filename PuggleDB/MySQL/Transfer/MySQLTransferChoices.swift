import PuggleDBKit
import SwiftUI

extension RelationalTransferChoices {
    /// Amazon Aurora MySQL's and MySQL's: MySQL types for a new table's columns; no schemas (a database is its own);
    /// Generate Scripts' groups from MySQL's scripting; Import's word on LOAD DATA LOCAL INFILE and on how each import
    /// went in; Run SQL File through MySQL's restore, which ends saying how much of the script ran; what a MySQL copy of
    /// tables keeps and leaves out; and MySQL's options for dump tasks.
    static let mySQL = RelationalTransferChoices(
        columnTypes: ["int", "bigint", "smallint", "tinyint(1)", "decimal(18,2)", "double", "date", "datetime(6)", "timestamp(6)", "time", "char(36)",
                      "varchar(255)", "text", "json", "blob"],
        serverVersions: [], defaultSchema: "", serverDatabase: "", generateScriptsSource: MySQLGenerateScriptsSource(),
        importSupport: MySQLTableImportSupport(), scriptFileRunner: MySQLScriptFileRunner(),
        transactionNote: "MySQL commits each structure change (CREATE, ALTER, DROP) as it runs, with what came before it, so only rows changed after the last one are taken back. The transaction starts again after each.",
        copyNote: "Each table is made from its own definition (SHOW CREATE TABLE), with its keys, AUTO_INCREMENT and indexes; foreign keys are added after every table’s rows, between the tables pasted. A view is pasted as a table of its rows, and triggers aren’t copied.",
        identityName: "AUTO_INCREMENT",
        dumpTaskOptions: { options in AnyView(MySQLDatabaseDumpTaskOptions(options: options)) })
}

/// MySQL's own lists for Generate Scripts: every object its scripting can include from a database (tables, functions,
/// views, stored procedures, triggers and events), and the notes its order makes about what it can't honor. Only for a
/// session whose dialect is MySQL's own.
struct MySQLGenerateScriptsSource: RelationalGenerateScriptsSource {
    func items(in database: String, session: any RelationalSession) async throws -> [RelationalGenerateScriptsState.Item]? {
        guard session.dialect is MySQLDialect else { return nil }
        let objects = try await MySQLScripting.scriptableObjects(in: database, session: session)
        let groups = MySQLScriptableObject.Group.allCases
        return RelationalGenerateScriptsState.sorted(objects.map { object in
            let rank = groups.firstIndex(of: object.group) ?? groups.count
            let group = RelationalGenerateScriptsState.Group(id: object.group.rawValue, title: object.group.title, symbol: Self.symbol(object.group), rank: rank)
            return RelationalGenerateScriptsState.Item(target: object.target, group: group, title: object.displayName)
        })
    }

    func orderNotes(for targets: [RelationalDefinitionTarget], session: any RelationalSession) async throws -> [String] {
        guard session.dialect is MySQLDialect, !targets.isEmpty else { return [] }
        return try await MySQLScripting.order(targets, session: session).notes
    }

    /// The SF Symbol a group's rows show.
    static func symbol(_ group: MySQLScriptableObject.Group) -> String {
        switch group {
        case .tables: "tablecells"
        case .functions: "function"
        case .views: "eye"
        case .procedures: "gearshape"
        case .triggers: "bolt"
        case .events: "calendar.badge.clock"
        }
    }
}

/// The Tasks window's options for a MySQL dump task: what the shared dump task keeps of MySQL's dump (drops, CREATE
/// DATABASE and USE, triggers, definers). Views, functions, procedures and events always come along.
struct MySQLDatabaseDumpTaskOptions: View {
    @Binding var options: RelationalScriptOptions

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Drop each object first (DROP … IF EXISTS), so the script restores over what’s there", isOn: $options.checkExistence)
            Toggle("Triggers", isOn: $options.includeTriggers)
            Toggle("Keep each object’s DEFINER", isOn: $options.includeOwner)
            Toggle("Start with CREATE DATABASE and USE, so it restores into a database of its own name", isOn: $options.includeUse)
            RelationalTransferNote("Views, functions, procedures and events always come along, and every table’s rows are read from one consistent snapshot.")
        }
    }
}
