import Foundation

/// Compares a source document with its target field by field, as a comparison's options say.
///
/// Embedded documents are compared field by field, whatever their fields' order; arrays position by position, so
/// "tags.2" is the third item. Values compare exactly, types and all, except that with `numbersAsEqual` numbers of
/// any type compare by value (Int32 1, Int64 1, Double 1.0 and Decimal128 1 are the same). The match fields and the
/// ignored fields (and everything inside them) are left out; an ignored path inside arrays leaves out that field of
/// every item: "items.price" leaves out "items.0.price", "items.1.price", …
struct DocumentComparison: Sendable {
    let numbersAsEqual: Bool
    private let ignored: Set<String>
    private let matchFields: Set<String>

    init(_ options: CompareOptions) {
        numbersAsEqual = options.numbersAsEqual
        ignored = Set(options.ignoredFields.filter { !$0.isEmpty })
        matchFields = Set(DataCompare.keyFields(options))
    }

    /// What differs, in the source's order of fields, then the target's own.
    func differences(_ source: BSONDocument, _ target: BSONDocument) -> [FieldDifference] {
        // Equal documents (the usual case) have nothing to look into.
        if source == target { return [] }
        var differences: [FieldDifference] = []
        compareDocuments(source, target, path: [], fieldPath: [], into: &differences)
        return differences
    }

    /// The difference between the documents on each side that share a key, or nil when there's none: both missing,
    /// or the same field by field.
    func difference(key: BSONDocument, source: BSONDocument?, target: BSONDocument?) -> DocumentDifference? {
        switch (source, target) {
        case (nil, nil):
            return nil
        case (let source?, nil):
            return DocumentDifference(key: key, kind: .onlyInSource, source: source, target: nil, fields: [])
        case (nil, let target?):
            return DocumentDifference(key: key, kind: .onlyInTarget, source: nil, target: target, fields: [])
        case (let source?, let target?):
            let fields = differences(source, target)
            return fields.isEmpty ? nil : DocumentDifference(key: key, kind: .different, source: source, target: target, fields: fields)
        }
    }

    private func compareDocuments(_ source: BSONDocument, _ target: BSONDocument, path: [String], fieldPath: [String],
                                  into differences: inout [FieldDifference]) {
        let targetFields = FirstValues(target)
        let sourceFields = FirstValues(source)
        for (key, value) in sourceFields.ordered {
            let childPath = path + [key]
            let childFieldPath = fieldPath + [key]
            guard !isLeftOut(childPath, childFieldPath) else { continue }
            if let other = targetFields[key] {
                compareValues(value, other, path: childPath, fieldPath: childFieldPath, into: &differences)
            } else {
                differences.append(FieldDifference(path: Self.dotted(childPath), kind: .onlyInSource, source: value, target: nil))
            }
        }
        for (key, value) in targetFields.ordered where sourceFields[key] == nil {
            let childPath = path + [key]
            guard !isLeftOut(childPath, fieldPath + [key]) else { continue }
            differences.append(FieldDifference(path: Self.dotted(childPath), kind: .onlyInTarget, source: nil, target: value))
        }
    }

    private func compareValues(_ source: BSONValue, _ target: BSONValue, path: [String], fieldPath: [String], into differences: inout [FieldDifference]) {
        switch (source, target) {
        case let (.document(sourceDocument), .document(targetDocument)):
            if sourceDocument != targetDocument { compareDocuments(sourceDocument, targetDocument, path: path, fieldPath: fieldPath, into: &differences) }
        case let (.array(sourceItems), .array(targetItems)):
            guard sourceItems != targetItems else { return }
            for index in 0..<max(sourceItems.count, targetItems.count) {
                let itemPath = path + [String(index)]
                switch (index < sourceItems.count ? sourceItems[index] : nil, index < targetItems.count ? targetItems[index] : nil) {
                case let (sourceItem?, targetItem?):
                    compareValues(sourceItem, targetItem, path: itemPath, fieldPath: fieldPath, into: &differences)
                case let (sourceItem?, nil):
                    differences.append(FieldDifference(path: Self.dotted(itemPath), kind: .onlyInSource, source: sourceItem, target: nil))
                case let (nil, targetItem?):
                    differences.append(FieldDifference(path: Self.dotted(itemPath), kind: .onlyInTarget, source: nil, target: targetItem))
                case (nil, nil):
                    break
                }
            }
        default:
            if !isSame(source, target) {
                differences.append(FieldDifference(path: Self.dotted(path), kind: .changed, source: source, target: target))
            }
        }
    }

    /// Two values that aren't both documents or both arrays.
    func isSame(_ source: BSONValue, _ target: BSONValue) -> Bool {
        if source == target { return true }
        return numbersAsEqual && source.isNumber && target.isNumber && BSONValue.compare(source, target) == .orderedSame
    }

    /// A match field, or an ignored field (by its path, or its path without array positions).
    private func isLeftOut(_ path: [String], _ fieldPath: [String]) -> Bool {
        let dotted = Self.dotted(path)
        if matchFields.contains(dotted) || ignored.contains(dotted) { return true }
        return fieldPath.count != path.count && ignored.contains(Self.dotted(fieldPath))
    }

    static func dotted(_ path: [String]) -> String {
        path.joined(separator: ".")
    }
}

/// A document's fields by name, each its first value (as `BSONDocument`'s subscript reads it), in their order. Small
/// documents are searched in place; larger ones get a table, so comparing them stays linear.
private struct FirstValues {
    let ordered: [(key: String, value: BSONValue)]
    private let table: [String: BSONValue]?

    init(_ document: BSONDocument) {
        var ordered: [(key: String, value: BSONValue)] = []
        ordered.reserveCapacity(document.count)
        if document.count > 16 {
            var table: [String: BSONValue] = [:]
            for element in document where table[element.key] == nil {
                table[element.key] = element.value
                ordered.append((element.key, element.value))
            }
            self.table = table
        } else {
            for element in document where !ordered.contains(where: { $0.key.utf8.elementsEqual(element.key.utf8) }) {
                ordered.append((element.key, element.value))
            }
            table = nil
        }
        self.ordered = ordered
    }

    subscript(key: String) -> BSONValue? {
        if let table { return table[key] }
        return ordered.first { $0.key.utf8.elementsEqual(key.utf8) }?.value
    }
}
