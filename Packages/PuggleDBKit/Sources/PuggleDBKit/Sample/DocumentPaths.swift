/// One value a query path reaches in a document, for matching: `nil` is a missing field. `arrayIndex` is the position
/// in the first array the path went through, which the positional `$` operator uses.
struct PathCandidate {
    var value: BSONValue?
    var arrayIndex: Int?
}

/// How the sample server follows dotted paths through documents and arrays, the way MongoDB does for queries, sorts
/// and aggregation expressions (which each follow arrays a little differently).
enum DocumentPath {
    /// "a.b.c" → ["a", "b", "c"]. Empty parts are kept: they name fields called "".
    static func components(_ dotted: String) -> [String] {
        dotted.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    }

    /// The array position a path part names: decimal digits without a leading zero ("0" itself is fine).
    static func arrayIndex(_ component: String) -> Int? {
        let utf8 = component.utf8
        guard !utf8.isEmpty, utf8.count <= 9, utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else { return nil }
        if utf8.count > 1, utf8.first == UInt8(ascii: "0") { return nil }
        return Int(component)
    }

    // MARK: Matching

    /// Every value `path` reaches in `document`, as query operators see them.
    ///
    /// - A document's field is followed by name; a missing field, or a field that isn't a document or array with more
    ///   path left, gives one missing candidate (so `{ "a.b": null }` matches `{ a: 5 }`).
    /// - An array is followed into each element that's a document, and, when the part is a number, into that
    ///   element; scalar elements give nothing (so `{ "a.b": null }` doesn't match `{ a: [1, 2] }`).
    /// - When `expandingLeafArrays`, an array at the end of the path gives each element and then the array itself;
    ///   `$size` and `$elemMatch` look at the array alone. An array reached by position is never expanded.
    static func candidates(_ path: [String], in document: BSONDocument, expandingLeafArrays: Bool) -> [PathCandidate] {
        var result: [PathCandidate] = []
        collect(.document(document), path[...], arrayIndex: nil, expanding: expandingLeafArrays, into: &result)
        return result
    }

    private static func collect(
        _ value: BSONValue?,
        _ path: ArraySlice<String>,
        arrayIndex: Int?,
        expanding: Bool,
        into result: inout [PathCandidate]
    ) {
        guard let first = path.first else {
            if expanding, case .array(let elements)? = value {
                for (index, element) in elements.enumerated() {
                    result.append(PathCandidate(value: element, arrayIndex: arrayIndex ?? index))
                }
            }
            result.append(PathCandidate(value: value, arrayIndex: arrayIndex))
            return
        }
        let rest = path.dropFirst()
        switch value {
        case .document(let document)?:
            collect(document[first], rest, arrayIndex: arrayIndex, expanding: expanding, into: &result)
        case .array(let elements)?:
            if let index = Self.arrayIndex(first), index < elements.count {
                let element = elements[index]
                if rest.isEmpty {
                    result.append(PathCandidate(value: element, arrayIndex: arrayIndex ?? index))
                } else {
                    switch element {
                    case .document, .array:
                        collect(element, rest, arrayIndex: arrayIndex ?? index, expanding: expanding, into: &result)
                    default:
                        break
                    }
                }
            }
            for (index, element) in elements.enumerated() {
                if case .document = element {
                    collect(element, path, arrayIndex: arrayIndex ?? index, expanding: expanding, into: &result)
                }
            }
        default:
            result.append(PathCandidate(value: nil, arrayIndex: arrayIndex))
        }
    }

    // MARK: Sorting

    /// The value a sort on `path` orders `document` by: the smallest value the path reaches when ascending, the
    /// largest when descending. An array counts as its elements; an empty array sorts below null (as undefined); a
    /// missing field sorts as null.
    static func sortKey(_ path: [String], in document: BSONDocument, ascending: Bool) -> BSONValue {
        var values: [BSONValue] = []
        collectSortValues(.document(document), path[...], into: &values)
        guard var best = values.first else { return .null }
        for value in values.dropFirst() {
            let order = BSONValue.compare(value, best)
            if ascending ? order == .orderedAscending : order == .orderedDescending { best = value }
        }
        return best
    }

    private static func collectSortValues(_ value: BSONValue?, _ path: ArraySlice<String>, into values: inout [BSONValue]) {
        guard let first = path.first else {
            if case .array(let elements)? = value {
                if elements.isEmpty { values.append(.undefined) } else { values.append(contentsOf: elements) }
            } else {
                values.append(value ?? .null)
            }
            return
        }
        switch value {
        case .document(let document)?:
            collectSortValues(document[first], path.dropFirst(), into: &values)
        case .array(let elements)?:
            let before = values.count
            if let index = arrayIndex(first), index < elements.count, path.count == 1 {
                values.append(elements[index])
            }
            for element in elements {
                if case .document = element { collectSortValues(element, path, into: &values) }
            }
            if values.count == before { values.append(.null) }
        default:
            values.append(.null)
        }
    }

    // MARK: Aggregation

    /// The value of an aggregation field path ("$a.b"): through an array of documents it gives the array of what
    /// each document holds there, skipping documents without it; scalars and nested arrays in the array are skipped,
    /// and a numeric part names a field, not a position. Nil when missing.
    static func aggregationValue(_ path: ArraySlice<String>, in document: BSONDocument) -> BSONValue? {
        guard let first = path.first else { return .document(document) }
        guard let value = document[first] else { return nil }
        let rest = path.dropFirst()
        guard !rest.isEmpty else { return value }
        switch value {
        case .document(let inner): return aggregationValue(rest, in: inner)
        case .array(let elements): return .array(aggregationArray(rest, elements))
        default: return nil
        }
    }

    private static func aggregationArray(_ path: ArraySlice<String>, _ elements: [BSONValue]) -> [BSONValue] {
        var result: [BSONValue] = []
        for element in elements {
            if case .document(let document) = element, let value = aggregationValue(path, in: document) {
                result.append(value)
            }
        }
        return result
    }

    // MARK: Values along a path

    /// Every value along `path` for `distinct`: arrays of documents are followed, and an array at the end of the path
    /// gives its elements (a nested array stays one value). Missing fields give nothing.
    static func distinctValues(_ path: [String], in document: BSONDocument) -> [BSONValue] {
        var values: [BSONValue] = []
        collectDistinct(.document(document), path[...], into: &values)
        return values
    }

    private static func collectDistinct(_ value: BSONValue?, _ path: ArraySlice<String>, into values: inout [BSONValue]) {
        guard let first = path.first else {
            if case .array(let elements)? = value { values.append(contentsOf: elements) } else if let value { values.append(value) }
            return
        }
        switch value {
        case .document(let document)?:
            collectDistinct(document[first], path.dropFirst(), into: &values)
        case .array(let elements)?:
            if let index = arrayIndex(first), index < elements.count {
                collectDistinct(elements[index], path.dropFirst(), into: &values)
            }
            for element in elements {
                if case .document = element { collectDistinct(element, path, into: &values) }
            }
        default:
            break
        }
    }

    /// The value at a dotted path, following documents only (no arrays): for `$lookup`, unique index keys and
    /// explain's index bounds, which compare whole values.
    static func plainValue(_ path: [String], in document: BSONDocument) -> BSONValue? {
        var current: BSONValue = .document(document)
        for component in path {
            switch current {
            case .document(let inner):
                guard let next = inner[component] else { return nil }
                current = next
            case .array(let elements):
                guard let index = arrayIndex(component), index < elements.count else { return nil }
                current = elements[index]
            default:
                return nil
            }
        }
        return current
    }
}
