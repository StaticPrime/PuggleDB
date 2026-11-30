import AppKit
import PuggleDBKit

/// Asks for the values of a statement’s parameters before it runs: `$1`, `$2`… and `:name` (values, sent apart from
/// the SQL, each may be NULL), and `:"name"` (a name, written into the statement). The shared Parameters sheet
/// (`RelationalParametersSheet`) asks; the values last given are filled in.
@MainActor
enum PostgresParametersSheet {
    /// The values typed, by "$1", ":name" and ":\"name\"" (nil for NULL); nil when cancelled.
    static func ask(_ request: PostgresParameterRequest, remembered: [String: String?], action: String = "Run",
                    over window: NSWindow?) async -> [String: String?]? {
        let fields = request.keys.map { RelationalParameterField(key: $0, isName: $0.hasPrefix(":\"")) }
        return await RelationalParametersSheet.ask(fields, namesNote: namesNote, remembered: remembered, action: action, over: window)
    }

    /// What the sheet says about `:"name"` parameters, when the statement has them.
    static let namesNote = "A name in double quotes, such as :\"column\", stands for a table or column: it’s written into the statement, quoted when it needs to be."
}
