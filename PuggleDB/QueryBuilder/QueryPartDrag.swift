import AppKit
import PuggleDBKit
import UniformTypeIdentifiers

extension UTType {
    /// What's dragged into and around the visual query builder (declared in Info.plist).
    nonisolated static let queryPart = UTType(exportedAs: "com.pugglesoft.puggledb.query-part", conformingTo: .data)
}

extension NSPasteboard.PasteboardType {
    nonisolated static let queryPart = NSPasteboard.PasteboardType(UTType.queryPart.identifier)
}

/// Something dragged toward the visual query builder: a field from the results (with the value it was dragged from,
/// when it came from a value), or a condition, group, projection field or sort field already in the builder.
nonisolated struct QueryPartDrag: Codable, Equatable, Sendable {
    enum Kind: String, Codable {
        /// A field from the table, the tree or a column header.
        case field
        /// A condition or group in the builder, by ID.
        case item
        case projection
        case sort
    }

    var kind: Kind
    /// The field's dotted path: "address.city".
    var field: String?
    /// The value, as canonical Extended JSON of `{ v: value }`, so its type survives the trip.
    var valueJSON: String?
    /// The builder item's ID.
    var id: UUID?

    static func field(_ path: String, value: BSONValue?) -> QueryPartDrag {
        QueryPartDrag(kind: .field, field: path, valueJSON: value.map { ExtendedJSON.canonicalString(["v": $0]) }, id: nil)
    }

    static func item(_ id: UUID) -> QueryPartDrag { QueryPartDrag(kind: .item, id: id) }
    static func projection(_ id: UUID) -> QueryPartDrag { QueryPartDrag(kind: .projection, id: id) }
    static func sort(_ id: UUID) -> QueryPartDrag { QueryPartDrag(kind: .sort, id: id) }

    var value: BSONValue? {
        guard let valueJSON, let document = try? ExtendedJSON.parseStoredDocument(valueJSON) else { return nil }
        return document["v"]
    }

    var data: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    init(kind: Kind, field: String? = nil, valueJSON: String? = nil, id: UUID? = nil) {
        self.kind = kind
        self.field = field
        self.valueJSON = valueJSON
        self.id = id
    }

    init?(data: Data) {
        guard let decoded = try? JSONDecoder().decode(QueryPartDrag.self, from: data) else { return nil }
        self = decoded
    }

    /// A pasteboard item carrying the drag, plus the field's path as text for other apps.
    func pasteboardItem() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(data, forType: .queryPart)
        if let field { item.setString(field, forType: .string) }
        return item
    }

    /// An item provider carrying the drag, for SwiftUI drag sources.
    func itemProvider() -> NSItemProvider {
        let provider = NSItemProvider()
        let data = data
        provider.registerDataRepresentation(forTypeIdentifier: UTType.queryPart.identifier, visibility: .ownProcess) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }

    /// Reads every dragged part from SwiftUI drop info's item providers (several fields dragged from the tree at
    /// once arrive as several), in order, and hands them over together.
    @MainActor
    static func load(from providers: [NSItemProvider], completion: @escaping @MainActor ([QueryPartDrag]) -> Void) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.queryPart.identifier) }
        guard !matching.isEmpty else { return false }
        let collector = DropCollector(count: matching.count, completion: completion)
        for (index, provider) in matching.enumerated() {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.queryPart.identifier) { data, _ in
                let drag = data.flatMap(QueryPartDrag.init(data:))
                Task { @MainActor in collector.add(drag, at: index) }
            }
        }
        return true
    }
}

/// Gathers the parts of one drop as they load, and hands them over once every one has.
@MainActor
private final class DropCollector {
    private var parts: [QueryPartDrag?]
    private var remaining: Int
    private let completion: @MainActor ([QueryPartDrag]) -> Void

    init(count: Int, completion: @escaping @MainActor ([QueryPartDrag]) -> Void) {
        parts = Array(repeating: nil, count: count)
        remaining = count
        self.completion = completion
    }

    func add(_ part: QueryPartDrag?, at index: Int) {
        parts[index] = part
        remaining -= 1
        if remaining == 0 { completion(parts.compactMap { $0 }) }
    }
}
