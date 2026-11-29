import Foundation

// PostgreSQL's names for the text helpers it shares with the other SQL databases, so its code reads as before.

/// Numbers held exactly as decimal digits: `RelationalDecimalText`.
typealias PGDecimalText = RelationalDecimalText

/// JSON text read token by token, checked and laid out: `RelationalJSONText`.
typealias PGJSONText = RelationalJSONText

/// JSON values with exact numbers and ordered keys, as transfers read and write them: `RelationalJSONValue`.
typealias PGJSONValue = RelationalJSONValue

/// One member of a JSON object: `RelationalJSONMember`.
typealias PGJSONMember = RelationalJSONMember

/// Why JSON text doesn't read, and where: `RelationalJSONError`.
typealias PGJSONError = RelationalJSONError

/// The strict JSON reader: `RelationalJSONParser`.
typealias PGJSONParser = RelationalJSONParser

/// The JSON writer: `RelationalJSONWriter`.
typealias PGJSONWriter = RelationalJSONWriter
