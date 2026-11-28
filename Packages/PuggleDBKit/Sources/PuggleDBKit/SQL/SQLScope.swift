import Foundation

/// A statement's collections, and which one each column names.
///
/// A column's first part names a collection when it's one's alias, or its name when it has no alias (or when no other
/// collection has that name), matched without regard to case: `o.total`, `orders.total`. Otherwise, with one
/// collection the whole column is a path in its documents (`address.city`); in a join every column must start with its
/// collection, since nothing says which collection has which fields.
struct SQLScope: Sendable {
    struct Source: Sendable {
        var collection: String
        var alias: String?
        /// The alias, or the collection's name when there's none: what columns start with.
        var qualifier: String
        /// Where a joined collection's documents are once joined: under its qualifier. Nil for FROM's, at the top.
        var prefix: String?
        var range: NSRange
    }

    let sources: [Source]
    private let source: SQLSource

    init(_ select: SQLSelect, source: SQLSource) throws(SQLError) {
        self.source = source
        var sources: [Source] = []
        let tables = [select.from] + select.joins.map(\.table)
        for (index, table) in tables.enumerated() {
            let qualifier = table.alias?.text ?? table.name.text
            if let earlier = sources.first(where: { $0.qualifier.lowercased() == qualifier.lowercased() }) {
                let range = table.alias?.range ?? table.name.range
                let message = earlier.collection == table.name.text && table.alias == nil
                    ? "\(qualifier) appears twice: give each an alias, like \(qualifier) AS a JOIN \(qualifier) AS b."
                    : "\(qualifier) names two collections here: give each its own alias."
                throw source.error(message, at: range)
            }
            if index > 0, !SQLField.isPlainName(qualifier) {
                throw source.error("Give \(table.name.text) an alias, like JOIN \(SQLQuery.quotedName(table.name.text)) AS x: joined "
                                   + "documents go in a field named after it.", at: table.name.range)
            }
            sources.append(Source(collection: table.name.text, alias: table.alias?.text, qualifier: qualifier,
                                  prefix: index == 0 ? nil : qualifier, range: table.alias?.range ?? table.name.range))
        }
        self.sources = sources
    }

    var isJoin: Bool { sources.count > 1 }

    /// Where a collection's fields are in the joined documents: "" for FROM's, "c." for one joined as c.
    func prefix(of source: Int) -> String {
        sources[source].prefix.map { $0 + "." } ?? ""
    }

    // MARK: Collections

    /// The collection a qualifier (`o` in `o.total` or `o.*`) names, or nil when none does.
    func source(qualifiedBy text: String) -> Int? {
        let lowered = text.lowercased()
        if let index = sources.firstIndex(where: { $0.qualifier.lowercased() == lowered }) { return index }
        let byName = sources.indices.filter { sources[$0].collection.lowercased() == lowered }
        return byName.count == 1 ? byName[0] : nil
    }

    /// The collection of `c.*`.
    func source(ofStar qualifier: SQLName) throws(SQLError) -> Int {
        guard let index = source(qualifiedBy: qualifier.text) else {
            throw source.error("\(qualifier.text).*: there's no collection called \(qualifier.text) in this statement.", at: qualifier.range)
        }
        return index
    }

    // MARK: Columns

    /// The expression with each column matched to its collection and path. `allowed` limits which collections it may
    /// use (an ON can't use collections joined after it), and `clause` names where it is, for that error.
    func resolve(_ expression: SQLExpression, allowed: ClosedRange<Int>? = nil) throws(SQLError) -> SQLExpression {
        if case .column(let parts) = expression.kind {
            let field = try resolve(parts, range: expression.range)
            if let allowed, !allowed.contains(field.source) {
                throw source.error("\(source.text(of: expression.range)): \(sources[field.source].qualifier) is joined after this ON, which "
                                   + "can only use the collections before it and the one it joins.", at: expression.range)
            }
            return SQLExpression(kind: .field(field), range: expression.range)
        }
        return try expression.mapChildren { child throws(SQLError) in try resolve(child, allowed: allowed) }
    }

    private func resolve(_ parts: [SQLName], range: NSRange) throws(SQLError) -> SQLField {
        // The longest run of leading names that's a qualifier, leaving at least one part for the path.
        if parts.count > 1 {
            for length in stride(from: parts.count - 1, through: 1, by: -1) {
                let prefix = parts[0..<length]
                guard !prefix.contains(where: \.isIndex) else { continue }
                if let index = source(qualifiedBy: prefix.map(\.text).joined(separator: ".")) {
                    return SQLField(source: index, path: Self.path(parts[length...]))
                }
            }
        }
        if !isJoin {
            return SQLField(source: 0, path: Self.path(parts[...]))
        }
        let text = source.text(of: range)
        if parts.count > 1 {
            throw source.error("\(text): there's no collection called \(parts[0].text) in this statement.", at: range)
        }
        let examples = sources.prefix(2).map { "\($0.qualifier).\(text)" }
        throw source.error("\(text): say which collection it's from, like \(examples.joined(separator: " or ")).", at: range)
    }

    private static func path(_ parts: ArraySlice<SQLName>) -> [SQLPathPart] {
        parts.map { part in
            if part.isIndex, let index = Int(part.text) { return .index(index) }
            return .field(part.text)
        }
    }
}
