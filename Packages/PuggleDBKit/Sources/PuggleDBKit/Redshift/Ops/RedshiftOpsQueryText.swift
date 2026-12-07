import Foundation

/// A statement's text as Redshift's query logs keep it, made readable again.
///
/// **Pieces.** SYS_QUERY_TEXT keeps a statement in rows of up to 4,000 characters, `sequence` 0, 1, … in order. The
/// column is CHAR(4000), so the last piece comes padded with blanks. AWS's own reassembly trims every piece, which glues
/// two words together wherever a real blank fell at the end of a full piece; so the pieces are joined here as they are,
/// and only the last one is trimmed (dg/SYS_QUERY_TEXT.html, dg/r_STL_QUERYTEXT.html).
///
/// **Escapes.** The logs write a newline as the two characters `\n` and a backslash as `\\` ("Before running the
/// reconstructed SQL, replace any ( \n ) special characters with a new line", dg/r_STL_QUERYTEXT.html). They're undone
/// after the pieces are joined, as one escape can be split between two pieces.
public enum RedshiftOpsQueryText {
    /// Whether the logs' `\n` and `\\` are read back as a newline and a backslash. One switch, in case a live cluster
    /// shows that SYS_QUERY_HISTORY's or SYS_QUERY_TEXT's text isn't escaped after all.
    public static let decodesEscapes = true

    /// The text without the blanks a CHAR column pads it with: trailing spaces only, so a statement's own last line
    /// break stays.
    public static func trimmingTrailingBlanks(_ text: String) -> String {
        guard let last = text.unicodeScalars.lastIndex(where: { $0 != " " }) else { return "" }
        return String(text.unicodeScalars[...last])
    }

    /// The text with the logs' escapes undone: `\n` a newline and `\\` a backslash, the two AWS names. A backslash
    /// before anything else is kept as it is, with what follows it.
    public static func decoded(_ text: String) -> String {
        guard decodesEscapes, text.unicodeScalars.contains("\\") else { return text }
        var result = String.UnicodeScalarView()
        var escaping = false
        for scalar in text.unicodeScalars {
            if escaping {
                escaping = false
                switch scalar {
                case "n": result.append("\n")
                case "\\": result.append("\\")
                default:
                    result.append("\\")
                    result.append(scalar)
                }
            } else if scalar == "\\" {
                escaping = true
            } else {
                result.append(scalar)
            }
        }
        if escaping { result.append("\\") }
        return String(result)
    }

    /// A statement from its logged pieces: in `sequence` order, every piece but the last as it is, the last without its
    /// padding, then the escapes undone.
    public static func assembled(_ pieces: [(sequence: Int, text: String)]) -> String {
        let ordered = pieces.sorted { $0.sequence < $1.sequence }
        guard let last = ordered.last else { return "" }
        let joined = ordered.dropLast().map(\.text).joined() + trimmingTrailingBlanks(last.text)
        return decoded(joined)
    }

    /// The pieces of one statement's text, in order. On Serverless it's billed like any other statement.
    public static func piecesSQL(queryID: Int64) -> String {
        "SELECT sequence, text FROM sys_query_text WHERE query_id = \(queryID) ORDER BY sequence"
    }

    /// The pieces in a result of `piecesSQL`, as sent (padding and escapes kept).
    public static func pieces(from result: RelationalResult) -> [(sequence: Int, text: String)] {
        RedshiftOpsRows(result).all.compactMap { row in
            guard let sequence = row.int("sequence") else { return nil }
            return (sequence, row.raw("text") ?? "")
        }
    }

    /// One statement's whole text from SYS_QUERY_TEXT; empty when Redshift has none for it (it may keep a statement's
    /// text for less time than its history row, and shows a regular user only their own).
    public static func read(queryID: Int64, on session: any RelationalSession, in database: String = "") async throws -> String {
        assembled(pieces(from: try await session.query(piecesSQL(queryID: queryID), in: RedshiftOpsSQL.database(database, on: session))))
    }
}
