import PuggleDBKit

/// The words consoles and plans use for what a kind's server runs, where the kinds differ: SQL Server's takes batches on
/// sessions, MySQL's (`RelationalConsoleWords.mySQL`, in its folder) a statement at a time on connections, and SQLite's
/// (`RelationalConsoleWords.sqlite`, in its folder) a statement at a time on a file.
struct RelationalConsoleWords {
    /// What a console sends at a time, and several of them.
    var unit: String
    var units: String
    /// What the server numbers a console's connection as, and what the number is.
    var session: String
    var sessionHelp: String
    /// A template parameter as the kind's templates write one.
    var templateParameter: String
    /// What Execute Procedure says about its values, and about what it runs.
    var procedureValues: String
    var procedureScript: String
    /// What the console's menu of plans is called and what it does, what its Plan pane says before there's one, and what its
    /// plans are called. The commands themselves are named as the menu bar names them (`MenuBuilder.title`).
    var planMenu: String
    var planHelp: String
    var noPlan: String
    /// What a plan's tab says before there's a plan.
    var noPlanYet: String
    var estimatedPlan: String
    var actualPlan: String

    /// A kind's words (an Azure SQL Database connection's are SQL Server's, an Amazon Aurora MySQL one's MySQL's).
    static func words(for kind: DatabaseKind) -> RelationalConsoleWords {
        switch kind.windowKind {
        case .mySQL: .mySQL
        case .sqlite: .sqlite
        case .snowflake: .snowflake
        case .redshift: .redshift
        default: .sqlServer
        }
    }

    static let sqlServer = RelationalConsoleWords(
        unit: "batch", units: "batches", session: "Session", sessionHelp: "The server’s number for the console’s session (@@SPID)",
        templateParameter: "<table_name, sysname, Orders>",
        procedureValues: "Values are written as each parameter’s type needs. Output parameters and the return value show after the call.",
        procedureScript: "The batch it runs", planMenu: "Plan",
        planHelp: "Show the Estimated Plan of the Selection or the Statement at the Cursor (⇧⌘E), or Its Actual Plan (⌥⇧⌘E)",
        noPlan: "Show the estimated plan of the selection or the statement at the cursor (⇧⌘E), or its actual plan (⌥⇧⌘E). "
            + "With Query ▸ Include Actual Plan on, each run’s plan shows here too.",
        noPlanYet: "Show a statement’s estimated plan (⇧⌘E), or run it for its actual plan (⌥⇧⌘E), to see how the server runs it.",
        estimatedPlan: "Estimated Plan", actualPlan: "Actual Plan")
}

extension RelationalConsoleModel {
    /// The words of the console's kind, connected or not.
    var words: RelationalConsoleWords { RelationalConsoleWords.words(for: connection.kind) }
}
