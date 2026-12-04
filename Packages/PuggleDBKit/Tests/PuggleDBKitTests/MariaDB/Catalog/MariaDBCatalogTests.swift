import Foundation
import Testing
@testable import PuggleDBKit

/// MariaDB's catalog, SQL, values, transfers and Query Code as PuggleDB reads and writes them, without a server.
@Suite("MariaDB: catalog, SQL, values and Query Code")
struct MariaDBCatalogTests {
    static let mariaDB = MySQLServerInfo(versionString: "11.8.2-MariaDB", flavor: .mariaDB)
    static let mariaDB1011 = MySQLServerInfo(versionString: "10.11.20-MariaDB", flavor: .mariaDB)
    static let mySQL = MySQLServerInfo(versionString: "8.4.5")

    @Test("Defaults as MariaDB writes them read as values or expressions: catches a quoted default shown with its quotes, NULL read as text, or NEXTVAL taken for a literal")
    func defaults() {
        #expect(MariaDBDefault("'US'").value == "US" && !MariaDBDefault("'US'").isExpression)
        #expect(MariaDBDefault("'it''s'").value == "it's" && MariaDBDefault("'a\\\\b\\n'").value == "a\\b\n")
        #expect(MariaDBDefault("NULL").value == nil && MariaDBDefault(nil).value == nil)
        #expect(MariaDBDefault("0").value == "0" && !MariaDBDefault("0").isExpression && !MariaDBDefault("b'0'").isExpression)
        #expect(MariaDBDefault("current_timestamp()").isExpression && MariaDBDefault("nextval(`pugshop`.`gift_card_numbers`)").isExpression)
        #expect(MariaDBDefault.quotedDefault(in: "`pin` char(4) NOT NULL DEFAULT '0000' INVISIBLE") == "0000")
    }

    @Test("Table types, sequences and the names a view's definition gives read as MariaDB writes them: catches a sequence or a system-versioned table shown as a view, or a view's alias taken for a table")
    func tableTypes() {
        #expect(MySQLTableType.kind("SEQUENCE") == .sequence && MySQLTableType.kind("SYSTEM VERSIONED") == .table && MySQLTableType.kind("VIEW") == .view)
        #expect(MySQLTableType.isSystemVersioned("SYSTEM VERSIONED") && !MySQLTableType.isSystemVersioned("BASE TABLE"))
        #expect(MySQLTableType.tables(server: Self.mariaDB).contains("SYSTEM VERSIONED") && !MySQLTableType.tables(server: Self.mySQL).contains("SYSTEM VERSIONED"))
        let create = "CREATE SEQUENCE `gift_card_numbers` as int unsigned start with 5001 minvalue 5001 maxvalue 99999 increment by 7 cache 10 nocycle ENGINE=InnoDB"
        #expect(MySQLSequenceInfo.dataType(inCreateStatement: create) == "int unsigned")
        #expect(MySQLSequenceInfo.dataType(inCreateStatement: "CREATE SEQUENCE `s` start with 1 minvalue 1") == nil)
        let definition = "select `p`.`name` AS `name`,`pugshop`.`products`.`price` AS `price`,`pugshop`.`stock_value`(`p`.`id`) AS `v` "
            + "from (`pugshop`.`products` `p` join `other`.`cats` `c`) where `p`.`name` <> 'a`b'"
        let names = MariaDBCatalogSQL.qualifiedNames(in: definition).map { $0.database + "." + $0.name }
        #expect(names == ["p.name", "pugshop.products", "pugshop.stock_value", "p.id", "other.cats"])
        #expect(MariaDBCatalogSQL.uses(definition, named: "other", "cats") && !MariaDBCatalogSQL.uses(definition, named: "pugshop", "orders"))
    }

    @Test("Catalog queries and DDL take MariaDB's own forms only on MariaDB: catches MySQL's SRS_ID, IS_VISIBLE or ENFORCED asked of MariaDB, or MariaDB's forms sent to MySQL")
    func catalogForms() {
        let ref = RelationalObjectRef(database: "shop", schema: "", name: "orders")
        #expect(MySQLCatalogSQL.checks(ref, server: Self.mariaDB).contains("LEVEL") && MySQLCatalogSQL.checks(ref, server: Self.mySQL).contains("ENFORCED"))
        #expect(!MySQLCatalogSQL.indexes(ref, server: Self.mariaDB).contains("IS_VISIBLE") && MySQLCatalogSQL.indexes(ref, server: Self.mySQL).contains("IS_VISIBLE"))
        #expect(!MySQLCatalogSQL.columns(in: "shop", table: "orders", server: Self.mariaDB).contains("SRS_ID"))
        #expect(MySQLCatalogSQL.columns(in: "shop", table: "orders", server: Self.mySQL).contains("SRS_ID"))
        #expect(MariaDBDDL.typeName("point SRID 4326") == "point REF_SYSTEM_ID=4326" && MariaDBDDL.typeName("int") == "int")
        #expect(MariaDBDDL.keepingHistory("ALTER TABLE `t` ADD `c` INT") == "SET STATEMENT system_versioning_alter_history = KEEP FOR ALTER TABLE `t` ADD `c` INT")
        let sequence = MySQLCreateStatement(text: "CREATE SEQUENCE `s` start with 1")
        #expect(sequence.ifNotExists(server: Self.mariaDB) == "CREATE SEQUENCE IF NOT EXISTS `s` start with 1" && sequence.ifNotExists(server: Self.mySQL) == nil)
        let procedure = MySQLCreateStatement(text: "CREATE PROCEDURE `p`() SELECT 1")
        #expect(procedure.ifNotExists(server: Self.mariaDB1011) == "CREATE PROCEDURE IF NOT EXISTS `p`() SELECT 1")
        #expect(MySQLCreateStatement.isSecondaryIndex("VECTOR KEY `v` (`embedding`)"))
        #expect(MySQLDialect(server: Self.mariaDB).kind == .mariaDB && MySQLDialect(server: Self.mySQL).kind == .mySQL)
    }

    @Test("A CHECK written on a MariaDB column is written again when the column changes, and dropped by writing the column without it: catches a check lost on MODIFY, or DROP CONSTRAINT sent for one MariaDB keeps in its column")
    func columnChecks() {
        let ref = RelationalObjectRef(database: "shop", schema: "", name: "prices")
        let details = RelationalTableDetails(object: RelationalObject(ref: ref, kind: .table),
                                             columns: [RelationalColumnInfo(name: "cents", position: 1, type: RelationalColumnType(name: "int", category: .integer), isNullable: false)],
                                             constraints: [RelationalConstraint(name: "cents", kind: .check, columns: ["cents"], definition: "`cents` > 0"),
                                                           RelationalConstraint(name: "small", kind: .check, columns: [], definition: "`cents` < 100")])
        let maria = MySQLDialect(server: Self.mariaDB)
        let comment = maria.mySQLPlan([.setComment(column: "cents", text: "x")], for: details).statements.joined()
        #expect(comment.contains("MODIFY COLUMN `cents` int NOT NULL COMMENT 'x' CHECK (`cents` > 0)") && comment.contains("ALGORITHM=COPY"), "\(comment)")
        let renamed = maria.mySQLPlan([.renameColumn(name: "cents", to: "pence"), .setComment(column: "pence", text: "x")], for: details).statements.joined()
        #expect(renamed.contains("CHANGE COLUMN `cents` `pence` int NOT NULL COMMENT 'x' CHECK (`pence` > 0)"), "\(renamed)")
        let dropped = maria.mySQLPlan([.dropConstraint(name: "cents"), .dropConstraint(name: "small")], for: details).statements.joined()
        #expect(dropped.contains("MODIFY COLUMN `cents` int NOT NULL") && !dropped.contains("CHECK") && dropped.contains("DROP CONSTRAINT `small`")
                && !dropped.contains("DROP CONSTRAINT `cents`"), "\(dropped)")
        let mySQL = MySQLDialect(server: Self.mySQL).mySQLPlan([.setComment(column: "cents", text: "x")], for: details).statements.joined()
        #expect(!mySQL.contains("CHECK"), "\(mySQL)")
        let scripted = MariaDBDDL.columnCheckDrop("cents", details: details, server: Self.mariaDB, unqualified: true)?.joined() ?? ""
        #expect(scripted.hasPrefix("ALTER TABLE `prices`") && scripted.contains("MODIFY COLUMN `cents` int NOT NULL") && !scripted.contains("CHECK"), "\(scripted)")
        #expect(MariaDBDDL.columnCheckDrop("small", details: details, server: Self.mariaDB) == nil && MariaDBDDL.columnCheckDrop("cents", details: details, server: Self.mySQL) == nil)
    }

    @Test("Filters on MariaDB write its vector, JSON and case-insensitive pattern forms and read them back: catches STRING_TO_VECTOR, CAST(… AS JSON) or REGEXP_LIKE sent to MariaDB")
    func filters() {
        let types = RelationalColumnTypes([("e", RelationalColumnType(name: "vector(3)", category: .vector)), ("doc", RelationalColumnType(name: "json", category: .json)),
                                           ("name", RelationalColumnType(name: "varchar(20)", category: .text))])
        let mariaDB = MySQLDialect(server: Self.mariaDB)
        func clause(_ dialect: MySQLDialect, _ condition: RelationalCondition) -> String {
            dialect.whereClause(RelationalConditionGroup(items: [.condition(condition)]), types: types)
        }
        let cases: [(RelationalCondition, String)] = [
            (RelationalCondition(column: "e", values: ["[1,2,3]"]), "e = VEC_FromText('[1,2,3]')"),
            (RelationalCondition(column: "e", op: .contains, values: ["2"]), "VEC_ToText(e) LIKE '%2%'"),
            (RelationalCondition(column: "doc", values: ["{\"a\": 1}"]), "doc = '{\"a\": 1}'"),
            (RelationalCondition(column: "name", op: .matchesRegexIgnoringCase, values: ["^ab"]), "name REGEXP '(?i)^ab'"),
        ]
        for (condition, expected) in cases {
            let written = clause(mariaDB, condition)
            #expect(written == expected)
            #expect(mariaDB.whereClause(mariaDB.readConditions(written, types: types), types: types) == written, "\(written)")
        }
        let mySQL = MySQLDialect(server: Self.mySQL)
        #expect(clause(mySQL, cases[0].0) == "e = STRING_TO_VECTOR('[1,2,3]')" && clause(mySQL, cases[2].0).contains("AS JSON"))
        #expect(clause(mySQL, cases[3].0).hasPrefix("REGEXP_LIKE("))
    }

    @Test("Row changes and scripts on MariaDB write JSON as text, vectors through VEC_FromText and exact text in utf8mb4_nopad_bin: catches MySQL's casts and collation sent to MariaDB")
    func values() {
        typealias Values = MySQLRowChangeStatements.Values
        #expect(Values.literal("abc", kind: .text, comparing: true, exactText: true, isMariaDB: true).hasSuffix("COLLATE utf8mb4_nopad_bin"))
        #expect(Values.literal("abc", kind: .text, comparing: true, exactText: true).hasSuffix("COLLATE utf8mb4_0900_bin"))
        #expect(Values.literal("{}", kind: .json, comparing: true, exactText: false, isMariaDB: true) == "'{}'")
        #expect(Values.literal("[1]", kind: .vector, comparing: false, exactText: false, isMariaDB: true) == "VEC_FromText('[1]')")
        let mariaDB = MySQLDialect(server: Self.mariaDB)
        #expect(mariaDB.typedLiteral("{\"a\":1}", type: RelationalColumnType(name: "json", category: .json)) == "'{\"a\":1}'")
        #expect(mariaDB.typedLiteral("[1,2]", type: RelationalColumnType(name: "vector(2)", category: .vector)) == "VEC_FromText('[1,2]')")
        #expect(MySQLDialect(server: Self.mySQL).typedLiteral("{}", type: RelationalColumnType(name: "json", category: .json)) == "CAST('{}' AS JSON)")
        #expect(MariaDBTypes.category(of: "uuid") == .uuid && MariaDBTypes.category(of: "INET6") == .network && MariaDBTypes.category(of: "int") == nil)
        #expect(!MySQLSpatialSystems.mariaDB.isLatitudeFirst(4326) && !MySQLSpatialSystems.mariaDB.isGeographic(4326))
        #expect(MySQLSpatialSystems.builtIn.isLatitudeFirst(4326))
        let column = RelationalColumnInfo(name: "e", position: 1, type: RelationalColumnType(name: "vector(2)", category: .vector))
        let table = RelationalObjectRef(database: "shop", schema: "", name: "t")
        #expect(MySQLLoadDataPlan(table: table, columns: [column], fileName: "f", isMariaDB: true).statement.contains("VEC_FromText(@puggledb_v0)"))
        #expect(MySQLLoadDataPlan(table: table, columns: [column], fileName: "f").statement.contains("STRING_TO_VECTOR(@puggledb_v0)"))
        // MariaDB's results give a vector as its bytes, which go back as they are; MySQL's never do, and stay as they were.
        let vector = MySQLValueCodec.columnType(forTypeName: "vector(2)")
        #expect(Values.literal("0x0000803F00002040", kind: .vector, comparing: true, exactText: false, isMariaDB: true) == "0x0000803F00002040")
        #expect(Values.literal("0x0000803F00002040", kind: .vector, comparing: true, exactText: false) == "STRING_TO_VECTOR('0x0000803F00002040')")
        #expect(mariaDB.typedLiteral("0x0000803f00002040", type: vector) == "0x0000803F00002040")
        #expect(MySQLDialect(server: Self.mySQL).typedLiteral("0x0000803F00002040", type: vector) == "'0x0000803F00002040'")
        let sent = try? MySQLValueCodec.encodeParameter("0x0000803F00002040", type: vector, spatialSystems: .mariaDB)
        #expect(sent?.data == Data([8, 0, 0, 0x80, 0x3F, 0, 0, 0x20, 0x40]))
        #expect((try? MySQLValueCodec.encodeParameter("0x0000803F00002040", type: vector, spatialSystems: .builtIn)) == nil)
        #expect(MySQLValueCheck.problem(with: "0x0000803F00002040", for: vector, spatialSystems: .mariaDB) == nil)
        #expect(MySQLValueCheck.problem(with: "0x0000803F00", for: vector, spatialSystems: .mariaDB) == "That’s 5 bytes, but a vector’s numbers are four bytes each.")
        #expect(MySQLValueCheck.problem(with: "0x0000803F0000204000000000", for: vector, spatialSystems: .mariaDB) == "That’s 3 numbers, but vector(2) holds 2.")
        #expect(MySQLValueCheck.problem(with: "0x0000803F00002040", for: vector, spatialSystems: .builtIn) != nil)
    }

    @Test("Result columns MariaDB's extended metadata names read as UUID, addresses, JSON and vectors: catches a vector shown as hex, or a UUID as plain text")
    func extendedMetadata() throws {
        var uuid = MySQLColumnDefinition(name: "id", columnLength: 144, type: .string)
        uuid.mariaDBTypeName = "uuid"
        #expect(MySQLValueCodec.columnType(for: uuid).category == .uuid && MySQLValueCodec.columnType(for: uuid).name == "uuid")
        var address = MySQLColumnDefinition(name: "ip", columnLength: 156, type: .string)
        address.mariaDBTypeName = "inet6"
        #expect(MySQLValueCodec.columnType(for: address).category == .network)
        var json = MySQLColumnDefinition(name: "doc", columnLength: 4_294_967_295, type: .blob)
        json.mariaDBFormat = "json"
        #expect(MySQLValueCodec.columnType(for: json).category == .json)
        var vector = MySQLColumnDefinition(name: "v", characterSetID: MySQLCharacterSet.binaryID, columnLength: 8, type: .varString)
        vector.mariaDBTypeName = "vector"
        #expect(MySQLValueCodec.columnType(for: vector).category == .vector)
        let bytes = Data([0, 0, 0x80, 0x3F, 0, 0, 0x20, 0x40])
        #expect(try MySQLValueCodec.text(fromTextProtocol: bytes, column: vector, limit: nil, spatialSystems: .mariaDB).text == "[1,2.5]")
        let plain = MySQLColumnDefinition(name: "v", characterSetID: MySQLCharacterSet.binaryID, columnLength: 8, type: .varString)
        #expect(try MySQLValueCodec.text(fromTextProtocol: bytes, column: plain, limit: nil, spatialSystems: .builtIn).text?.hasPrefix("0x") == true)
        // Written back from its nativeID, a vector is still a vector, and a MySQL column's nativeID is as it was.
        let returned = MySQLTypeInfo(columnType: MySQLValueCodec.columnType(for: vector))
        #expect(returned.kind == .vector && returned.length == 2)
        #expect(MySQLDialect(server: Self.mariaDB).typedLiteral("[1,2.5]", type: MySQLValueCodec.columnType(for: vector)) == "VEC_FromText('[1,2.5]')")
        #expect(MySQLTypeInfo(column: plain).nativeID.split(separator: ",").count == 5 && MySQLTypeInfo(column: vector).nativeID.hasSuffix(",vector,"))
    }

    @Test("MariaDB's /*M! comments are code on MariaDB and comments on MySQL, in the read-only check and in coloring: catches a write hidden in one let through on a read-only MariaDB connection")
    func versionComments() {
        #expect(MySQLStatementSafety.check("SELECT 1 /*M!100500 ; DELETE FROM t */", isMariaDB: true) != nil)
        #expect(MySQLStatementSafety.check("/*M!999999 DELETE FROM t */ SELECT 1", isMariaDB: true) != nil)
        #expect(MySQLStatementSafety.check("SELECT 1 /*M!100500 , 2 */", isMariaDB: true) == nil)
        #expect(MySQLStatementSafety.check("SELECT 1 /*M!100500 ; DELETE FROM t */") == nil)
        let text = "SELECT NEXTVAL(s) /*M!100500 , 1 */"
        let mariaDB = MySQLDialect(server: Self.mariaDB).tokens(in: text)
        let mySQL = MySQLDialect(server: Self.mySQL).tokens(in: text)
        #expect(mariaDB.contains { $0.kind == .function } && !mySQL.contains { $0.kind == .function })
        #expect(mariaDB.contains { $0.kind == .number } && !mySQL.contains { $0.kind == .number })
        #expect(MySQLDialect(server: Self.mariaDB).format("select 1 /*M!100500 ,2 */").contains("/*M!100500"))
    }

    @Test("Dumps make MariaDB's sequences with SHOW CREATE SEQUENCE and DROP SEQUENCE, and name a default's sequence without the dumped database: catches a sequence dumped as a table, or a restore elsewhere taking the first database's sequence")
    func dumpObjects() {
        let sequence = MySQLDatabaseDumpObject.sequence(RelationalObjectRef(database: "shop", schema: "", name: "numbers"))
        #expect(sequence.showCreate == "SHOW CREATE SEQUENCE `shop`.`numbers`" && sequence.keyword == "SEQUENCE" && !sequence.isCompound)
        #expect(sequence.dropName == "`numbers`" && sequence.displayName == "shop.numbers")
        #expect(MySQLTransferTypes.serverIdentitySQL(Self.mariaDB).contains("mariadb_server_started") && MySQLTransferTypes.serverIdentitySQL(Self.mySQL).contains("@@server_uuid"))
        let ref = RelationalObjectRef(database: "shop", schema: "", name: "t")
        #expect(MySQLTransferTypes.identitySQL(for: ref, server: Self.mariaDB).contains("mariadb_server_started") && !MySQLTransferTypes.identitySQL(for: ref, server: Self.mariaDB).contains("@@server_uuid"))
        let table = "CREATE TABLE `t` (\n  `id` int(11) NOT NULL DEFAULT nextval(`shop`.`s`),\n  `last` int(11) DEFAULT lastval( `shop`.`s`),\n"
            + "  `other` int(11) DEFAULT nextval(`stock`.`s`),\n  `note` varchar(30) DEFAULT 'nextval(`shop`.`s`)'\n)"
        #expect(MariaDBDDL.sequencesUnqualified(in: table, database: "shop") == "CREATE TABLE `t` (\n  `id` int(11) NOT NULL DEFAULT nextval(`s`),\n"
                + "  `last` int(11) DEFAULT lastval( `s`),\n  `other` int(11) DEFAULT nextval(`stock`.`s`),\n  `note` varchar(30) DEFAULT 'nextval(`shop`.`s`)'\n)")
        let subject = MySQLScriptSubject.table(RelationalObjectRef(database: "shop", schema: "", name: "t"))
        let options = RelationalScriptOptions()
        #expect(MySQLScriptingBuilder.createText(MySQLCreateStatement(text: table), subject: subject, options: options, server: Self.mariaDB).contains("nextval(`s`)"))
        #expect(MySQLScriptingBuilder.createText(MySQLCreateStatement(text: table), subject: subject, options: options, server: Self.mySQL).contains("nextval(`shop`.`s`)"))
    }

    @Test("Query Code for a MariaDB connection names MariaDB, reads MARIADB_PASSWORD and connects Java with MariaDB Connector/J's TLS modes: catches MySQL Connector/J's collation sent to MariaDB")
    func queryCode() {
        let profile = MySQLProfile(kind: .mariaDB, host: "db.example.com", authentication: .password(user: "app"), tlsMode: .verifyIdentity)
        let java = MySQLQueryCode.generate(sql: "SELECT ?", parameters: [RelationalParameter(value: "1")], profile: profile, database: "shop", language: .java)
        #expect(java.contains("jdbc:mariadb://db.example.com:3306/shop") && java.contains("\"verify-full\"") && java.contains("MARIADB_PASSWORD"))
        #expect(!java.contains("utf8mb4_0900_ai_ci") && !java.contains("jdbc:mysql:"))
        let go = MySQLQueryCode.generate(sql: "SELECT ?", parameters: [RelationalParameter(value: "1")], profile: profile, database: "shop", language: .go)
        #expect(go.contains("which MariaDB converts") && go.contains("MARIADB_PASSWORD"))
        #expect(MySQLQueryCodeSQL.returnsRowsOnMariaDB("DELETE FROM t WHERE id = 1 RETURNING id") && !MySQLQueryCodeSQL.returnsRows("DELETE FROM t RETURNING id"))
        #expect(!MySQLQueryCodeSQL.returnsRowsOnMariaDB("DELETE FROM t WHERE note = 'returning'"))
        #expect(MySQLQueryCodeInput.mariaDBSSLMode(.preferred) == "trust" && MySQLQueryCodeInput.mariaDBSSLMode(.verifyCA) == "verify-ca")
        let mySQL = MySQLProfile(host: "db.example.com", authentication: .password(user: "app"), tlsMode: .verifyIdentity)
        #expect(MySQLQueryCode.generate(sql: "SELECT 1", parameters: [], profile: mySQL, database: "shop", language: .java).contains("jdbc:mysql://"))
    }

    @Test("Sentences about values, WKT, names, restores and rounded FLOATs name MariaDB on MariaDB and stay MySQL's on MySQL: catches MySQL named on a MariaDB connection")
    func wording() {
        func message(_ work: () throws -> Void) -> String {
            do { try work(); return "" } catch let error as MySQLValueError { return error.message } catch { return "\(error)" }
        }
        let decimal = MySQLValueCodec.columnType(forTypeName: "decimal(5,2)", collation: nil)
        let bigint = MySQLValueCodec.columnType(forTypeName: "bigint", collation: nil)
        for (systems, name, other) in [(MySQLSpatialSystems.mariaDB, "MariaDB", "MySQL"), (MySQLSpatialSystems.builtIn, "MySQL", "MariaDB")] {
            let sentences = [MySQLValueCheck.problem(with: "NaN", for: decimal, spatialSystems: systems) ?? "",
                             MySQLValueCheck.problem(with: "-inf", for: MySQLValueCodec.columnType(forTypeName: "double", collation: nil), spatialSystems: systems) ?? "",
                             message { _ = try MySQLValueCodec.encodeParameter("1e70", type: decimal, spatialSystems: systems) },
                             message { _ = try MySQLValueCodec.encodeParameter("99999999999999999999", type: bigint, spatialSystems: systems) },
                             message { _ = try MySQLSpatial.bytes(of: "CIRCLE(1 2)", systems: systems) },
                             message { _ = try MySQLSpatial.bytes(of: "POINT(1 2 3)", systems: systems) }]
            for sentence in sentences { #expect(sentence.contains(name) && !sentence.contains(other), "\(sentence)") }
        }
        #expect(MySQLValueEncoder.notANumber("NaN", isMariaDB: true).message == "MariaDB can’t store NaN or infinity.")
        #expect(MySQLValueEncoder.notANumber("NaN").message == "MySQL can’t store NaN or infinity.")
        #expect(MySQLQuoting.nameProblem("a😀", server: Self.mariaDB)?.hasPrefix("MariaDB’s names can’t hold emoji") == true)
        #expect(MySQLQuoting.nameProblem("a😀")?.hasPrefix("MySQL’s names can’t hold emoji") == true)
        let failure = MySQLScriptRestore.Failure(line: 2, message: "Boom")
        let options = MySQLScriptRestore.Options(stopsOnError: true, singleTransaction: true)
        #expect(MySQLScriptRestore.summary(applied: 1, failed: 1, firstFailure: failure, wasStopped: false, options: options, isMariaDB: true).contains("what MariaDB committed"))
        #expect(MySQLScriptRestore.summary(applied: 1, failed: 1, firstFailure: failure, wasStopped: false, options: options).contains("what MySQL committed"))
        #expect(MySQLExactNumbers.roundedSentence(isMariaDB: true).contains("as MariaDB writes them"))
        #expect(MySQLExactNumbers.roundedSentence == "The FLOAT values in this result show with 6 significant digits, as MySQL writes them in text: the statement couldn’t be prepared to read them whole.")
        let long = MySQLTableDraft(table: RelationalObjectRef(database: "d", schema: "", name: String(repeating: "a", count: 65)), columns: [])
        #expect(long.problem(server: Self.mariaDB) == "MariaDB names are at most 64 characters long.")
        #expect(long.problem == "MySQL names are at most 64 characters long.")
    }
}
