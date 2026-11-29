import Foundation

// MARK: Errors with advice

/// An error from a search command, with the server’s own text and, for the common ones, advice in plain words: an
/// unknown index or field, a syntax error (and where it is in the query), a missing parameter, a vector of the wrong
/// size, a page beyond the server’s maximum, an index outside database 0, and the like. It reads both the coded
/// messages of Redis 8 (`SEARCH_SYNTAX Syntax error at offset 11 near b`) and the plain ones before it.
public struct RedisSearchError: Error, Hashable, Sendable, LocalizedError, CustomStringConvertible {
    /// What went wrong, as a kind PuggleDB recognizes.
    public enum Kind: String, Hashable, Sendable {
        /// The index doesn’t exist (dropped, misspelled, or never made).
        case unknownIndex
        /// An index with that name exists already.
        case indexExists
        /// The query can’t be read; `offset` and `near` say where.
        case syntax
        /// The query names a field the index doesn’t have.
        case unknownField
        /// An option isn’t one the command takes (often after a wrong count).
        case unknownArgument
        /// An aggregation uses a property before it’s loaded or made.
        case propertyNotLoaded
        /// The query uses a `$parameter` PARAMS doesn’t give.
        case missingParameter
        /// A vector has the wrong number of bytes for its field.
        case vectorSize
        /// A page asks for more results than the server allows at once.
        case limitTooHigh
        /// An index was made outside database 0.
        case otherDatabase
        /// `ismissing()` on a field made without INDEXMISSING.
        case needsIndexMissing
        /// An empty value searched for in a field made without INDEXEMPTY.
        case needsIndexEmpty
        /// An aggregation’s cursor has ended or expired.
        case cursorNotFound
        /// The query ran past its time limit.
        case timeout
        /// The server has no search.
        case searchUnavailable
        /// The signed-in user may not run the command.
        case notPermitted
        /// Anything else, with the server’s text and no advice.
        case other
    }

    /// What went wrong.
    public var kind: Kind
    /// The error as the server sent it.
    public var serverError: RedisError
    /// What to do about it, when PuggleDB knows.
    public var advice: String?
    /// For a syntax error, where in the query it is (0-based, in UTF-8 bytes, as the server counts).
    public var offset: Int?
    /// For a syntax error, the text the server pointed at.
    public var near: String?

    /// The server’s text without its code (`Syntax error at offset 11 near b`).
    public var serverText: String {
        let message = serverError.message
        if serverError.code.hasPrefix("SEARCH_"), message.hasPrefix(serverError.code + " ") {
            return String(message.dropFirst(serverError.code.count + 1))
        }
        return serverError.text
    }

    public var errorDescription: String? {
        guard let advice else { return serverText }
        return serverText.hasSuffix(".") ? "\(serverText) \(advice)" : "\(serverText). \(advice)"
    }

    public var description: String { errorDescription ?? serverError.message }

    /// The error read, with advice for the common ones. `command` (the command that failed) lets the advice name the
    /// index or field.
    public init(_ error: RedisError, command: RedisCommand? = nil) {
        serverError = error
        let text = error.message
        let lower = text.lowercased()
        let code = error.code
        func backticked() -> String? {
            guard let open = text.firstIndex(of: "`"), let close = text[text.index(after: open)...].firstIndex(of: "`") else { return nil }
            return String(text[text.index(after: open)..<close])
        }
        let index = command.flatMap { $0.arguments.count > 1 ? String(decoding: $0.arguments[1], as: UTF8.self) : nil }
        if code == "SEARCH_INDEX_NOT_FOUND" || lower.contains("no such index") || lower.contains("unknown index name") || lower.contains("index not found") {
            kind = .unknownIndex
            let name = text.range(of: "Index not found: ").map { String(text[$0.upperBound...]) } ?? text.components(separatedBy: ": no such index").first
            advice = "There’s no index named “\(name ?? index ?? "")”. It may have been dropped or renamed; refresh the list of indexes."
        } else if code == "SEARCH_INDEX_EXISTS" || lower.contains("index already exists") {
            kind = .indexExists
            advice = "Choose another name, or drop the existing index first."
        } else if lower.contains("unknown field at offset") || lower.hasPrefix("unknown field") || lower.contains("search_field_not_found") {
            kind = .unknownField
            let field = text.range(of: " near ").map { String(text[$0.upperBound...]) }
            near = field
            advice = "The index has no field named “\(field ?? "")”. Field names are case-sensitive; check the index’s fields."
        } else if code == "SEARCH_SYNTAX" && lower.contains("indexmissing") || lower.contains("requires defining the field with 'indexmissing'") {
            kind = .needsIndexMissing
            advice = "ismissing() only works on fields made with INDEXMISSING. Fields can’t be changed once made, so add that option when making the index again."
        } else if lower.contains("indexempty") {
            kind = .needsIndexEmpty
            advice = "Searching for empty values only works on fields made with INDEXEMPTY. Fields can’t be changed once made, so add that option when making the index again."
        } else if lower.contains("syntax error") {
            kind = .syntax
            if let range = text.range(of: "offset ") {
                offset = Int(text[range.upperBound...].prefix { $0.isNumber })
            }
            near = text.range(of: " near ").map { String(text[$0.upperBound...]) }
            let place = offset.map { " at character \($0 + 1)" } ?? ""
            let what = near.map { " (near “\($0)”)" } ?? ""
            advice = "The query can’t be read\(place)\(what). Punctuation in a value needs a backslash (Border\\ Collie, a\\-b), and every bracket, brace and quote must be closed."
        } else if code == "SEARCH_ARG_UNRECOGNIZED" || lower.hasPrefix("unknown argument") || lower.contains("unknown argument `") {
            kind = .unknownArgument
            let word = backticked()
            advice = "“\(word ?? "")” isn’t an option here. Check its spelling, and the counts before it: RETURN, PARAMS, LOAD, GROUPBY and SORTBY take a count of what follows."
        } else if code == "SEARCH_PROP_NOT_FOUND" || lower.contains("not loaded nor in") {
            kind = .propertyNotLoaded
            let property = backticked()
            advice = "The pipeline uses @\(property ?? "…") before it’s there: LOAD it first (fields that aren’t SORTABLE must be loaded), or check that it’s grouped by or named with AS earlier."
        } else if code == "SEARCH_PARAM_NOT_FOUND" || lower.contains("no such parameter") || lower.contains("parameter not found") {
            kind = .missingParameter
            let parameter = backticked()
            advice = "The query uses $\(parameter ?? "…") but PARAMS gives it no value. Add PARAMS 2 \(parameter ?? "name") <value>, with DIALECT 2 or later."
        } else if lower.contains("blob size") && lower.contains("does not match") {
            kind = .vectorSize
            advice = "The vector has the wrong number of bytes for the field. Its dimensions and number type (FLOAT32 takes 4 bytes a number) must match the field’s."
        } else if code == "SEARCH_LIMIT_OVER" || lower.contains("limit exceeds maximum") {
            kind = .limitTooHigh
            let maximum = text.components(separatedBy: "maximum of ").last.flatMap { Int($0.prefix { $0.isNumber }) }
            advice = "Ask for at most \(maximum.map { $0.formatted() } ?? "the maximum") results at a time, or raise the server’s maximum (search-max-search-results on Redis 8, MAXSEARCHRESULTS before)."
        } else if lower.contains("cannot create index on db != 0") {
            kind = .otherDatabase
            advice = "Search indexes can only be made in database 0. Switch to database 0 and try again."
        } else if lower.contains("cursor not found") || lower.contains("cursor does not exist") {
            kind = .cursorNotFound
            advice = "The cursor has ended or expired (cursors close after their idle time). Run the aggregation again."
        } else if lower.contains("timeout limit was reached") || lower.contains("timeout") && code.contains("TIMEOUT") {
            kind = .timeout
            advice = "The query ran past its time limit. Narrow it, or give it more time with TIMEOUT."
        } else if lower.contains("unknown command") && lower.contains("'ft.") {
            kind = .searchUnavailable
            advice = "This database doesn’t include search, so FT commands aren’t available."
        } else if code == "NOPERM" {
            kind = .notPermitted
            advice = "The user this connection signs in as isn’t allowed to run this command. Ask an administrator for the @search permission."
        } else {
            kind = .other
            advice = nil
        }
    }

    /// The error a search command threw, with advice when it’s a server error; other errors (a lost connection, a
    /// read-only refusal) are returned as they are.
    public static func wrapping(_ error: any Error, command: RedisCommand? = nil) -> any Error {
        if let error = error as? RedisError { return RedisSearchError(error, command: command) }
        return error
    }
}
