import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB grid values")
struct DynamoDBGridValuesTests {
    private let values = DynamoDBGridValues()

    private func column(_ items: [DynamoDBItem], _ name: String) -> RelationalColumnType {
        let layout = DynamoDBItemColumns(items: items)
        return DynamoDBGridValues.columnType(layout.columns.first { $0.name == name }!)
    }

    @Test("a column's type carries DynamoDB's type codes, one or several, and a category for its color")
    func columnTypes() {
        let items: [DynamoDBItem] = [["n": .number(DynamoDBNumber(1)), "mixed": .string("a"), "tags": .stringSet(["x"])],
                                     ["n": .number(DynamoDBNumber(2)), "mixed": .number(DynamoDBNumber(3))]]
        let number = column(items, "n")
        #expect(number.nativeID == "N" && number.category == .decimal)
        #expect(DynamoDBGridValues.valueType(of: number) == .number)
        let mixed = column(items, "mixed")
        #expect(DynamoDBGridValues.valueType(of: mixed) == nil)
        #expect(Set(DynamoDBGridValues.valueTypes(of: mixed)) == [.string, .number])
        #expect(column(items, "tags").category == .json)
    }

    @Test("numbers sort by value with every digit, never through a Double; missing cells sort last")
    func sorting() {
        let number = RelationalColumnType(name: "Number", category: .decimal, nativeID: "N")
        #expect(values.compare("12345678901234567890.12345678901234567", "12345678901234567890.12345678901234568", type: number) == .orderedAscending)
        #expect(values.compare("10", "9", type: number) == .orderedDescending)
        #expect(values.compare("1E+2", "100", type: number) == .orderedSame)
        #expect(values.compare(nil, "1", type: number) == .orderedDescending)
        let text = RelationalColumnType(name: "String", category: .text, nativeID: "S")
        #expect(values.compare("10", "9", type: text) == .orderedAscending)
        let mixed = RelationalColumnType(name: "String or Number", category: .other, nativeID: "S|N")
        #expect(values.compare("10", "9", type: mixed) == .orderedDescending)
    }

    @Test("a cell's text reads back as its value: exactly in a column of one type, by the first type it reads as in a mixed one")
    func cellValues() {
        let number = RelationalColumnType(name: "Number", category: .decimal, nativeID: "N")
        #expect(DynamoDBGridValues.value(fromCellText: "0.10", type: number) == .number(DynamoDBNumber("0.10")!))
        let text = RelationalColumnType(name: "String", category: .text, nativeID: "S")
        #expect(DynamoDBGridValues.value(fromCellText: "42", type: text) == .string("42"))
        let mixed = RelationalColumnType(name: "Mixed", category: .other, nativeID: "S|N|BOOL")
        #expect(DynamoDBGridValues.value(fromCellText: "42", type: mixed) == .number(DynamoDBNumber(42)))
        #expect(DynamoDBGridValues.value(fromCellText: "true", type: mixed) == .bool(true))
        #expect(DynamoDBGridValues.value(fromCellText: "pug", type: mixed) == .string("pug"))
        #expect(values.problem(with: "1e200", for: number) != nil)
        #expect(values.problem(with: "pug", for: number) == "“pug” isn’t a number.")
    }

    @Test("rows copy as PartiQL INSERTs without the attributes a row hasn't, and binary data as a note")
    func inserts() {
        let items: [DynamoDBItem] = [["sku": .string("TOY-04"), "name": .string("Squeaky toy"), "price": .number(DynamoDBNumber("3.25")!)],
                                     ["sku": .string("BED-02"), "sizes": .stringSet(["S", "M"]), "photo": .binary(Data([1, 2]))]]
        let layout = DynamoDBItemColumns(items: items, keys: ["sku"])
        let columns = layout.columns.map { RelationalColumn(name: $0.name, type: DynamoDBGridValues.columnType($0)) }
        let rows: [RelationalRow] = layout.rows.map { row in row.map { $0.map(DynamoDBItemColumns.cellText) } }
        let statements = DynamoDBGridValues.insertStatements(into: "products", columns: columns, rows: rows)
        #expect(statements == ["INSERT INTO \"products\" VALUE {'sku': 'TOY-04', 'name': 'Squeaky toy', 'price': 3.25};",
                               "-- An item with binary data can be inserted only with a ? parameter."])
    }

    @Test("maps, lists and sets are edited over several lines; binary cells are base64")
    func editing() {
        let map = RelationalColumnType(name: "Map", category: .json, nativeID: "M")
        #expect(values.editingText("{\"a\":1}", type: map).contains("\n"))
        let binary = RelationalColumnType(name: "Binary", category: .binary, nativeID: "B")
        #expect(values.bytes(of: "AQI=", type: binary) == Data([1, 2]))
        #expect(values.text(ofBytes: Data([1, 2]), type: binary) == "AQI=")
        #expect(values.display("a\nb", type: map, limit: 0) == "a⏎b")
    }
}
