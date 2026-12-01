#if DEBUG
import Foundation
import PuggleDBKit

/// The Transfer area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): reads of a table's canned
/// rows as the transfers' SQL asks for them (a page for a preview, chosen columns for an export), and the INSERTs an
/// import of the self-test's CSV file sends into dbo.Products.
nonisolated extension SampleSQLServerData {
    static var transfer: SampleSQLServerCanned {
        var canned = SampleSQLServerCanned()
        canned.respond = { request in tableRead(request) ?? importedProducts(request) }
        return canned
    }

    /// `SELECT * | [a], [b] FROM [schema].[table]`, with `TOP (n)` or an `ORDER BY … OFFSET m ROWS FETCH NEXT n ROWS
    /// ONLY` page, of a table with canned rows: those rows, with the columns asked for. Anything else (a WHERE, a join)
    /// is left to the other answers.
    static func tableRead(_ request: SampleSQLServerRequest) -> [RelationalEvent]? {
        let key = request.key
        guard key.hasPrefix("select "), !key.contains(" where "), let from = key.range(of: " from [") else { return nil }
        var list = String(key[key.index(key.startIndex, offsetBy: 7)..<from.lowerBound]).trimmingCharacters(in: .whitespaces)
        var limit: Int?
        if list.hasPrefix("top ("), let close = list.firstIndex(of: ")") {
            limit = Int(list[list.index(list.startIndex, offsetBy: 5)..<close])
            list = String(list[list.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
        let name = key[from.upperBound...]
        guard let schemaEnd = name.firstIndex(of: "]"), name[schemaEnd...].hasPrefix("].[") else { return nil }
        let schema = String(name[..<schemaEnd])
        let tableStart = name.index(schemaEnd, offsetBy: 3)
        guard let tableEnd = name[tableStart...].firstIndex(of: "]") else { return nil }
        let table = String(name[tableStart..<tableEnd])
        let rest = String(name[name.index(after: tableEnd)...]).trimmingCharacters(in: .whitespaces)
        guard rest.isEmpty || rest.hasPrefix("order by ") else { return nil }
        let data = merged
        guard let details = data.details.values.first(where: { details in
            let ref = details.object.ref
            return ref.database.caseInsensitiveCompare(request.database) == .orderedSame && ref.schema.lowercased() == schema && ref.name.lowercased() == table
        }), let rows = data.rows[details.object.ref] else { return nil }
        var indexes = Array(details.columns.indices)
        if list != "*" {
            let names = list.split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " []")) }
            let found = names.map { name in details.columns.firstIndex { $0.name.lowercased() == name } }
            guard found.allSatisfy({ $0 != nil }) else { return nil }
            indexes = found.compactMap { $0 }
        }
        var offset = 0
        if let range = rest.range(of: #"offset (\d+) rows"#, options: .regularExpression) {
            offset = Int(rest[range].split(separator: " ")[1]) ?? 0
        }
        if let range = rest.range(of: #"fetch next (\d+) rows only"#, options: .regularExpression) {
            limit = Int(rest[range].split(separator: " ")[2])
        }
        let page = rows.dropFirst(offset).prefix(limit ?? rows.count)
        let ref = details.object.ref
        let columns = indexes.map { index in
            RelationalColumn(name: details.columns[index].name, type: details.columns[index].type,
                             origin: RelationalColumnOrigin(object: ref, column: details.columns[index].name))
        }
        return result(columns, page.map { row in indexes.map { row.indices.contains($0) ? row[$0] : nil } })
    }

    /// The INSERTs an import of the self-test's toys sends into dbo.Products: taken, nothing returned.
    static func importedProducts(_ request: SampleSQLServerRequest) -> [RelationalEvent]? {
        request.key.hasPrefix("insert into [dbo].[products] ([name], [price], [instock]) values (") ? [] : nil
    }
}
#endif
