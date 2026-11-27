import Foundation
import Testing
@testable import PuggleDBKit

/// MongoDB's BSON corpus (Fixtures/bson-corpus, downloaded by Tools/fetch-bson-corpus.sh; see Fixtures/README.md),
/// split into test cases.
enum Corpus {
    struct ValidCase: Sendable, CustomTestStringConvertible {
        var file: String
        var description: String
        var canonicalBSON: [UInt8]
        var canonicalExtJSON: String
        var relaxedExtJSON: String?
        var degenerateBSON: [UInt8]?
        var degenerateExtJSON: String?
        var lossy: Bool
        var testDescription: String { "\(file): \(description)" }
    }

    struct DecodeErrorCase: Sendable, CustomTestStringConvertible {
        var file: String
        var description: String
        var bson: [UInt8]
        var testDescription: String { "\(file): \(description)" }
    }

    struct ParseErrorCase: Sendable, CustomTestStringConvertible {
        var file: String
        var bsonType: String
        var description: String
        var string: String
        var testDescription: String { "\(file): \(description)" }
    }

    struct Contents: Sendable {
        var valid: [ValidCase] = []
        var decodeErrors: [DecodeErrorCase] = []
        var parseErrors: [ParseErrorCase] = []
    }

    enum LoadError: Error {
        case missingDirectory
        case unreadable(String)
    }

    static func load() throws -> Contents {
        guard let directory = Bundle.module.url(forResource: "bson-corpus", withExtension: nil, subdirectory: "Fixtures") else {
            throw LoadError.missingDirectory
        }
        var contents = Contents()
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".json") }.sorted()
        for file in files {
            let data = try Data(contentsOf: directory.appending(path: file))
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw LoadError.unreadable(file) }
            let bsonType = json["bson_type"] as? String ?? ""
            for entry in json["valid"] as? [[String: Any]] ?? [] {
                guard let description = entry["description"] as? String,
                      let canonical = (entry["canonical_bson"] as? String).flatMap(HexCoding.decode),
                      let canonicalExtJSON = entry["canonical_extjson"] as? String
                else { throw LoadError.unreadable("\(file): a valid case is incomplete") }
                contents.valid.append(ValidCase(
                    file: file,
                    description: description,
                    canonicalBSON: canonical,
                    canonicalExtJSON: canonicalExtJSON,
                    relaxedExtJSON: entry["relaxed_extjson"] as? String,
                    degenerateBSON: (entry["degenerate_bson"] as? String).flatMap(HexCoding.decode),
                    degenerateExtJSON: entry["degenerate_extjson"] as? String,
                    lossy: entry["lossy"] as? Bool ?? false
                ))
            }
            for entry in json["decodeErrors"] as? [[String: Any]] ?? [] {
                guard let description = entry["description"] as? String,
                      let bson = (entry["bson"] as? String).flatMap(HexCoding.decode)
                else { throw LoadError.unreadable("\(file): a decode-error case is incomplete") }
                contents.decodeErrors.append(DecodeErrorCase(file: file, description: description, bson: bson))
            }
            for entry in json["parseErrors"] as? [[String: Any]] ?? [] {
                guard let description = entry["description"] as? String, let string = entry["string"] as? String else {
                    throw LoadError.unreadable("\(file): a parse-error case is incomplete")
                }
                contents.parseErrors.append(ParseErrorCase(file: file, bsonType: bsonType, description: description, string: string))
            }
        }
        return contents
    }

    /// Loaded once for all parameterized tests. Empty if loading fails; `CorpusLoadingTests`
    /// then fails loudly with the reason.
    static let contents: Contents = (try? load()) ?? Contents()

    /// Whether the corpus has been downloaded (Tools/fetch-bson-corpus.sh). Without it the corpus tests are skipped.
    static var isAvailable: Bool { !contents.valid.isEmpty }
}
