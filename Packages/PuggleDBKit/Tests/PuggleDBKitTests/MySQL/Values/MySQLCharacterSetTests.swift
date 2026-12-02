import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s collations by ID and name, as MySQL 8.0.46 and 8.4.13 list them, and the characters each character set can
/// hold.
@Suite("MySQL character sets", .timeLimit(.minutes(1)))
struct MySQLCharacterSetTests {
    @Test("Collation IDs give their collation, character set, widest character, default and padding: catches 255 read as anything but utf8mb4_0900_ai_ci",
          arguments: [(UInt16(255), "utf8mb4_0900_ai_ci", "utf8mb4", 4, true, false), (45, "utf8mb4_general_ci", "utf8mb4", 4, false, true),
                      (46, "utf8mb4_bin", "utf8mb4", 4, false, true), (309, "utf8mb4_0900_bin", "utf8mb4", 4, false, false),
                      (63, "binary", "binary", 1, true, false), (33, "utf8mb3_general_ci", "utf8mb3", 3, true, true), (8, "latin1_swedish_ci", "latin1", 1, true, true),
                      (11, "ascii_general_ci", "ascii", 1, true, true), (54, "utf16_general_ci", "utf16", 4, true, true), (35, "ucs2_general_ci", "ucs2", 2, true, true),
                      (1, "big5_chinese_ci", "big5", 2, true, true), (248, "gb18030_chinese_ci", "gb18030", 4, true, true), (95, "cp932_japanese_ci", "cp932", 2, true, true),
                      (12, "ujis_japanese_ci", "ujis", 3, true, true), (323, "utf8mb4_mn_cyrl_0900_as_cs", "utf8mb4", 4, false, false)])
    func byID(_ id: UInt16, _ collation: String, _ name: String, _ widest: Int, _ isDefault: Bool, _ pads: Bool) throws {
        let set = try #require(MySQLCharacterSet.with(id: id))
        #expect(set.id == id && set.collation == collation && set.name == name)
        #expect(set.maxBytesPerCharacter == widest && set.isDefault == isDefault && set.padsWithSpaces == pads)
        #expect(set.isBinary == (id == 63))
    }

    @Test("Every one of the 286 collations is there, and IDs MySQL doesn’t use aren’t: catches a table that lost a line")
    func everyCollation() {
        let ids = (0...UInt16(1023)).filter { MySQLCharacterSet.with(id: $0) != nil }
        #expect(ids.count == 286)
        #expect(MySQLCharacterSet.with(id: 0) == nil && MySQLCharacterSet.with(id: 17) == nil && MySQLCharacterSet.with(id: 324) == nil)
        let names = Set(ids.compactMap { MySQLCharacterSet.with(id: $0)?.name })
        #expect(names.count == 41)
        for id in ids {
            guard let set = MySQLCharacterSet.with(id: id) else { continue }
            #expect(set.collation.hasPrefix(set.name), "\(id)")
            #expect(MySQLCharacterSet.with(collation: set.collation) == set, "\(set.collation)")
        }
        // One default collation per character set.
        #expect(ids.filter { MySQLCharacterSet.with(id: $0)?.isDefault == true }.count == 41)
    }

    @Test("Collation names read in any case, the old utf8_ names as utf8mb3_, and character sets give their default: catches utf8_general_ci unknown")
    func byName() {
        #expect(MySQLCharacterSet.with(collation: "UTF8MB4_BIN")?.id == 46)
        #expect(MySQLCharacterSet.with(collation: "utf8_general_ci")?.id == 33)
        #expect(MySQLCharacterSet.with(collation: " latin1_bin ")?.id == 47)
        #expect(MySQLCharacterSet.with(collation: "nope_ci") == nil)
        #expect(MySQLCharacterSet.defaultCollation(of: "utf8mb4")?.id == 255)
        #expect(MySQLCharacterSet.defaultCollation(of: "UTF8")?.id == 33)
        #expect(MySQLCharacterSet.defaultCollation(of: "latin1")?.id == 8)
        #expect(MySQLCharacterSet.defaultCollation(of: "binary")?.id == 63)
        #expect(MySQLCharacterSet.defaultCollation(of: "klingon") == nil)
    }

    @Test("Binary collations compare by code, and a collation made by hand still tells its padding: catches utf8mb4_bin compared ignoring case")
    func comparison() {
        #expect(MySQLCharacterSet.with(id: 46)?.comparesByCode == true)
        #expect(MySQLCharacterSet.with(id: 63)?.comparesByCode == true)
        #expect(MySQLCharacterSet.with(id: 255)?.comparesByCode == false)
        let made = MySQLCharacterSet(id: 4000, collation: "utf8mb4_xx_0900_ai_ci", name: "utf8mb4", maxBytesPerCharacter: 4)
        #expect(!made.padsWithSpaces)
        #expect(MySQLCharacterSet(id: 4001, collation: "latin1_xx_ci", name: "latin1", maxBytesPerCharacter: 1).padsWithSpaces)
    }

    @Test("Each character set knows the characters it can’t hold: catches an emoji let into utf8mb3 or Japanese into latin1")
    func holding() {
        #expect(MySQLText.firstUnheld(in: "Crème €", characterSet: "latin1") == nil)
        #expect(MySQLText.firstUnheld(in: "日本", characterSet: "latin1") == "日")
        #expect(MySQLText.firstUnheld(in: "naïve 🐶", characterSet: "utf8mb3") == "🐶")
        #expect(MySQLText.firstUnheld(in: "naïve", characterSet: "ascii") == "ï")
        #expect(MySQLText.firstUnheld(in: "🐶", characterSet: "utf8mb4") == nil)
        #expect(MySQLText.firstUnheld(in: "Привет", characterSet: "cp1251") == nil)
        #expect(MySQLText.firstUnheld(in: "Привет€日", characterSet: "cp1251") == "日")
        #expect(MySQLText.firstUnheld(in: "日本", characterSet: "sjis") == nil)
        #expect(MySQLText.firstUnheld(in: "\u{81}", characterSet: "latin1") == nil)
        #expect(MySQLText.byteCount(of: "é日🐶", characterSet: "utf8mb4") == 9)
        #expect(MySQLText.byteCount(of: "é日🐶", characterSet: "utf16") == 8)
        #expect(MySQLText.byteCount(of: "Crème", characterSet: "latin1") == 5)
        #expect(MySQLText.byteCount(of: "日本", characterSet: "sjis") == 4)
    }

    @Test("latin1 reads and writes code page 1252, its five holes as C1 controls: catches 0x80 read as U+0080 instead of €")
    func latin1() {
        let bytes: [UInt8] = Array(0x80...0x9F)
        let text = bytes.withUnsafeBytes { MySQLText.latin1($0) }
        #expect(text.unicodeScalars.count == 32)
        #expect(text.unicodeScalars.first == "€" && text.unicodeScalars.last == "Ÿ")
        #expect(Array(text.unicodeScalars)[1] == "\u{81}")
        for scalar in text.unicodeScalars { #expect(MySQLText.latin1Byte(scalar) != nil) }
        #expect(text.unicodeScalars.compactMap(MySQLText.latin1Byte) == bytes)
        #expect(MySQLText.latin1Byte("Ā") == nil)
    }
}
