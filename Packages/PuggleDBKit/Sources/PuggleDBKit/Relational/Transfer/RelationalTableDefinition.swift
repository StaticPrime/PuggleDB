import Foundation

/// A table’s definition as drafts the dialect writes, in the parts a copy makes at different times: the table with its
/// columns first, its keys, checks and indexes after its rows, foreign keys last. Names of a copy under another name are
/// made its own.
struct RelationalTableDefinition {
    let details: RelationalTableDetails
    /// The copy’s name, which constraint and index names follow.
    let targetName: String
    /// The longest name the target kind takes.
    let maxLength: Int

    private var sourceName: String { details.object.ref.name }

    /// Whether the object is a table, whose keys and defaults come with it; a view’s copy is its columns alone.
    var isTable: Bool {
        [.table, .partitionedTable, .foreignTable, .externalTable].contains(details.object.kind)
    }

    /// The columns as a create form describes them: types, nullability, defaults, identity, computed expressions,
    /// collations and comments; a view’s only their types and nullability.
    var columns: [RelationalColumnDraft] {
        details.columns.map { column in
            guard isTable else { return RelationalColumnDraft(name: column.name, type: column.type.name, isNullable: column.isNullable) }
            let identity = column.isIdentity
                ? RelationalColumnDraft.Identity(seed: column.identitySeed ?? "1", increment: column.identityIncrement ?? "1", isAlways: column.identity == .always)
                : nil
            return RelationalColumnDraft(name: column.name, type: column.type.name, isNullable: column.isNullable && !column.isIdentity,
                                         defaultExpression: column.computedExpression == nil ? column.defaultExpression : nil,
                                         defaultConstraintName: column.defaultConstraintName.flatMap(name), identity: identity,
                                         computedExpression: column.computedExpression, isPersisted: column.isPersisted, collation: column.collation,
                                         comment: column.comment)
        }
    }

    /// The columns a copy writes into the table it made: not computed or row version columns, and identity columns
    /// only when their values are kept, and the target's INSERTs can give them values (`writesAlwaysIdentity` false
    /// leaves out those the server always numbers).
    func writtenColumns(keepsIdentity: Bool, writesAlwaysIdentity: Bool = true) -> [RelationalColumnInfo] {
        guard isTable else { return details.columns }
        return details.columns.filter {
            $0.computedExpression == nil && !$0.isRowVersion && (keepsIdentity || !$0.isIdentity) && (writesAlwaysIdentity || $0.identity != .always)
        }
    }

    /// The primary key, unique and check constraints, in the order they can be made (the primary key first).
    var keysAndChecks: [RelationalConstraintDraft] {
        guard isTable else { return [] }
        let order: [RelationalConstraint.Kind] = [.primaryKey, .unique, .exclusion, .check]
        return order.flatMap { kind in details.constraints.filter { $0.kind == kind } }.map { constraint in
            let index = details.indexes.first { $0.name == (constraint.index ?? constraint.name) }
            return RelationalConstraintDraft(name: name(constraint.name) ?? "", kind: constraint.kind, columns: constraint.columns,
                                             expression: constraint.kind == .check || constraint.kind == .exclusion ? constraint.definition : nil,
                                             isClustered: constraint.kind == .check ? nil : index?.isClustered, isDeferrable: constraint.isDeferrable,
                                             checksExistingRows: constraint.isTrusted)
        }
    }

    /// The indexes that aren’t a key’s, a clustered one first.
    var indexes: [RelationalIndexDraft] {
        guard isTable else { return [] }
        let keyNames = Set(details.constraints.filter { [.primaryKey, .unique, .exclusion].contains($0.kind) }.flatMap { [$0.name, $0.index].compactMap { $0 } })
        return details.indexes
            .filter { !$0.isPrimary && $0.constraint == nil && !keyNames.contains($0.name) }
            .sorted { $0.isClustered && !$1.isClustered }
            .map { index in
                RelationalIndexDraft(name: renamed(index.name), keys: index.keys, includedColumns: index.includedColumns, isUnique: index.isUnique,
                                     isClustered: index.isClustered, method: index.method, predicate: index.predicate, comment: index.comment)
            }
    }

    /// The foreign keys that point at tables the copy made too, pointing at their copies.
    func foreignKeys(copied: [RelationalObjectRef: RelationalObjectRef]) -> [RelationalConstraintDraft] {
        guard isTable else { return [] }
        return details.constraints.filter { $0.kind == .foreignKey }.compactMap { constraint in
            guard let target = constraint.foreignKey,
                  let copy = copied[RelationalObjectRef(database: details.object.ref.database, schema: target.table.schema, name: target.table.name)] else { return nil }
            return RelationalConstraintDraft(name: name(constraint.name) ?? "", kind: .foreignKey, columns: constraint.columns,
                                             foreignKey: RelationalForeignKeyTarget(table: copy, columns: target.columns), onUpdate: constraint.onUpdate,
                                             onDelete: constraint.onDelete, isDeferrable: constraint.isDeferrable, checksExistingRows: constraint.isTrusted)
        }
    }

    /// The tables its foreign keys point at, in the source’s database.
    var referencedTables: [RelationalObjectRef] {
        details.constraints.compactMap { constraint in
            guard constraint.kind == .foreignKey, let target = constraint.foreignKey else { return nil }
            return RelationalObjectRef(database: details.object.ref.database, schema: target.table.schema, name: target.table.name)
        }
    }

    // MARK: Names

    /// A constraint’s name for the copy; nil for a name the server made up (it names the copy’s own).
    private func name(_ original: String) -> String? {
        Self.isServerNamed(original) ? nil : renamed(original)
    }

    private func renamed(_ original: String) -> String {
        RelationalTransferNames.renamed(original, from: sourceName, to: targetName, maxLength: maxLength)
    }

    /// Whether a name looks made up by the server: SQL Server’s `PK__orders__3213E83F1A2B3C4D`,
    /// `DF__orders__status__3B75D760`, two letters and two underscores, ending with two underscores and 8 or 16
    /// hexadecimal digits.
    static func isServerNamed(_ name: String) -> Bool {
        let characters = Array(name)
        guard characters.count > 14, characters[0].isUppercase, characters[1].isUppercase, characters[2] == "_", characters[3] == "_" else { return false }
        for length in [16, 8] where characters.count > length + 6 {
            let tail = characters.suffix(length)
            let before = characters.dropLast(length).suffix(2)
            if before.allSatisfy({ $0 == "_" }), tail.allSatisfy(\.isHexDigit) { return true }
        }
        return false
    }
}
