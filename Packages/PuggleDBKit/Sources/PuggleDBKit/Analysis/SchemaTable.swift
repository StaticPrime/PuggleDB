import Foundation

/// A schema analysis written out: as CSV rows for a spreadsheet, and as a `$jsonSchema` validator.
enum SchemaTable {
    static let columns = [
        "path", "type", "count", "probability", "type count", "type share", "distinct values", "top values", "minimum", "maximum", "average",
        "shortest", "longest", "average length", "earliest", "latest", "true", "false", "fewest items", "most items", "average items",
    ]

    // MARK: CSV

    static func csv(_ analysis: SchemaAnalysis) -> String {
        var rows: [BSONDocument] = []
        for field in analysis.allFields {
            for type in field.types { rows.append(row(field, type)) }
        }
        return AnalysisCSV.text(columns: columns, rows: rows)
    }

    private static func row(_ field: FieldSummary, _ type: TypeSummary) -> BSONDocument {
        let statistics = type.statistics
        var row: BSONDocument = [
            "path": .string(field.path),
            "type": .string(type.type.displayName),
            "count": .integer(field.count),
            "probability": .double(AnalysisCSV.rounded(field.probability)),
            "type count": .integer(type.count),
            "type share": .double(AnalysisCSV.rounded(type.probability)),
        ]
        if type.type != .document, type.type != .array {
            row.append("distinct values", .integer(statistics.distinctCount))
            let top = statistics.topValues.map { AnalysisCSV.compactJSON($0.value) + " (" + String($0.count) + ")" }
            row.append("top values", .string(top.joined(separator: "; ")))
        }
        if let minimum = statistics.minimum { row.append("minimum", .double(minimum)) }
        if let maximum = statistics.maximum { row.append("maximum", .double(maximum)) }
        if let average = statistics.average { row.append("average", .double(average)) }
        if let shortest = statistics.minimumLength { row.append("shortest", .integer(shortest)) }
        if let longest = statistics.maximumLength { row.append("longest", .integer(longest)) }
        if let averageLength = statistics.averageLength { row.append("average length", .double(AnalysisCSV.rounded(averageLength))) }
        if let earliest = statistics.earliest { row.append("earliest", .string(AnalysisCSV.isoText(earliest))) }
        if let latest = statistics.latest { row.append("latest", .string(AnalysisCSV.isoText(latest))) }
        if type.type == .bool {
            row.append("true", .integer(statistics.trueCount))
            row.append("false", .integer(statistics.falseCount))
        }
        if let fewest = statistics.minimumItems { row.append("fewest items", .integer(fewest)) }
        if let most = statistics.maximumItems { row.append("most items", .integer(most)) }
        if let averageItems = statistics.averageItems { row.append("average items", .double(AnalysisCSV.rounded(averageItems))) }
        return row
    }

    // MARK: $jsonSchema

    static func jsonSchema(_ analysis: SchemaAnalysis) -> BSONDocument {
        var schema: BSONDocument = ["bsonType": .string("object")]
        appendMembers(of: analysis.fields, objects: analysis.documentCount, to: &schema)
        return ["$jsonSchema": .document(schema)]
    }

    /// A field's schema: its types, the fields of its documents, and its arrays' items.
    private static func schema(_ field: FieldSummary) -> BSONDocument {
        let aliases = field.types.map { BSONValue.string($0.type.queryAlias) }
        var schema: BSONDocument = ["bsonType": aliases.count == 1 ? aliases[0] : .array(aliases)]
        if let objects = field.types.first(where: { $0.type == .document })?.count {
            // An array's positions and "[]" describe items, not keys, unless a document had them as keys.
            appendMembers(of: field.children.filter { $0.occurrences > 0 }, objects: objects, to: &schema)
        }
        if field.types.contains(where: { $0.type == .array }),
           let items = field.children.first(where: { $0.name == SchemaDescriber.itemsName }), !items.types.isEmpty {
            schema.append("items", .document(Self.schema(items)))
        }
        return schema
    }

    /// `required` (the fields every one of `objects` documents had as a key) and `properties`.
    private static func appendMembers(of fields: [FieldSummary], objects: Int, to schema: inout BSONDocument) {
        let required = fields.filter { objects > 0 && $0.occurrences == objects }.map { BSONValue.string($0.name) }
        if !required.isEmpty { schema.append("required", .array(required)) }
        guard !fields.isEmpty else { return }
        schema.append("properties", .document(BSONDocument(elements: fields.map { BSONElement(key: $0.name, value: .document(Self.schema($0))) })))
    }
}

/// Small helpers for the analysis tools' CSV text, written with the exports' own CSV writer (`CSVRowWriter`): cells
/// are quoted when they hold a comma, a quote or a line break.
enum AnalysisCSV {
    /// A header and a row per document, each document holding a row's cells by column name (a missing one is empty).
    static func text(columns: [String], rows: [BSONDocument]) -> String {
        let writer = CSVRowWriter(options: CSVExportOptions(), fields: columns)
        var bytes: [UInt8] = []
        writer.writeHeader(into: &bytes)
        for row in rows { writer.writeRow(row, into: &bytes) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// A share rounded to four decimal places, as a spreadsheet shows it.
    static func rounded(_ value: Double) -> Double {
        guard value.isFinite else { return value }
        return (value * 10_000).rounded() / 10_000
    }

    /// A value in compact relaxed Extended JSON.
    static func compactJSON(_ value: BSONValue) -> String {
        ExtendedJSON.string(value, relaxed: true, pretty: false)
    }

    /// "2026-11-02T12:00:00.000Z".
    static func isoText(_ date: Date) -> String {
        let value = BSONDate(date)
        return value.iso8601String ?? String(value.millisecondsSinceEpoch)
    }
}
