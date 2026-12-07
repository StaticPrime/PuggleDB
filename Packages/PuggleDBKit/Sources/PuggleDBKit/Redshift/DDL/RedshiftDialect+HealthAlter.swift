import Foundation

/// Table Health's in-place changes (`RedshiftHealthAlterWriting`), written by the DDL area's builders
/// (`RedshiftTableAlter`): one ALTER TABLE for each change, in the order given.
extension RedshiftDialect: RedshiftHealthAlterWriting {
    /// One ALTER TABLE for each change; none when one of them can't be made in place: an interleaved sort key (only a
    /// new table can have one), a KEY distribution without its column, or an encoding that isn't one word.
    public func statements(altering table: RelationalObjectRef, with changes: [RedshiftHealthAlteration]) -> [String] {
        let alter = RedshiftTableAlter(table, dialect: self)
        var statements: [String] = []
        for change in changes {
            switch change {
            case .distributionStyle(.even?):
                statements.append(alter.distribution(.even))
            case .distributionStyle(.all?):
                statements.append(alter.distribution(.all))
            case .distributionStyle(nil):
                statements.append(alter.distribution(.auto))
            case .distributionStyle(.key?):
                return []
            case .distributionKey(let column):
                guard RedshiftDDLText.nonEmpty(column) != nil else { return [] }
                statements.append(alter.distribution(.key(column)))
            case .sortKey(let columns, let interleaved):
                guard !interleaved, let sql = alter.sortKey(.compound(columns)) else { return [] }
                statements.append(sql)
            case .sortKeyAuto:
                guard let sql = alter.sortKey(.auto) else { return [] }
                statements.append(sql)
            case .sortKeyNone:
                guard let sql = alter.sortKey(.none) else { return [] }
                statements.append(sql)
            case .encoding(let column, let encoding):
                let name = encoding.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }),
                      let sql = alter.encoding(column, RedshiftEncoding(name)) else { return [] }
                statements.append(sql)
            case .encodeAuto:
                statements.append(alter.encodeAutomatically())
            }
        }
        return statements
    }
}
