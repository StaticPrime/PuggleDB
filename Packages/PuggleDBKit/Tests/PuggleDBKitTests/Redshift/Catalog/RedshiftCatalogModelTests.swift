import Foundation
import Testing
@testable import PuggleDBKit

/// Redshift's words for kinds, distribution styles and sort keys; identity defaults; SHOW TABLE's text; the facts a
/// table's details carry and read back.
@Suite("Redshift catalog model")
struct RedshiftCatalogModelTests {
    @Test("SHOW TABLES' table_type and table_subtype name every kind")
    func kinds() {
        #expect(RedshiftObjectKind(tableType: "TABLE", subtype: "REGULAR TABLE") == .table)
        #expect(RedshiftObjectKind(tableType: "VIEW", subtype: "REGULAR VIEW") == .view)
        #expect(RedshiftObjectKind(tableType: "VIEW", subtype: "LATE BINDING VIEW") == .lateBindingView)
        #expect(RedshiftObjectKind(tableType: "VIEW", subtype: "MATERIALIZED VIEW") == .materializedView)
        #expect(RedshiftObjectKind(tableType: "EXTERNAL TABLE", subtype: "ICEBERG MATERIALIZED VIEW") == .materializedView)
        #expect(RedshiftObjectKind(tableType: "EXTERNAL TABLE", subtype: nil) == .externalTable)
        #expect(RedshiftObjectKind(tableType: "LOCAL TEMPORARY", subtype: nil) == .temporaryTable)
        #expect(RedshiftObjectKind(tableType: "TABLE", subtype: "TEMPORARY TABLE") == .temporaryTable)
        #expect(RedshiftObjectKind(tableType: "VIEW", subtype: nil) == .view)
        #expect(RedshiftObjectKind(tableType: nil, subtype: nil) == .table)
        #expect(RedshiftObjectKind.lateBindingView.relationalKind == .view && RedshiftObjectKind.temporaryTable.relationalKind == .table)
        #expect(RedshiftObjectOrigin(type: "shared") == .datashare && RedshiftObjectOrigin(type: "EXTERNAL") == .external
            && RedshiftObjectOrigin(type: "auto mounted catalog") == .external && RedshiftObjectOrigin(type: "local") == .local)
    }

    @Test("Distribution styles as SHOW TABLES, SVV_TABLE_INFO and pg_class write them, and back")
    func distribution() throws {
        #expect(RedshiftCatalogDistribution("EVEN") == RedshiftCatalogDistribution(style: .even))
        #expect(RedshiftCatalogDistribution("ALL") == RedshiftCatalogDistribution(style: .all))
        #expect(RedshiftCatalogDistribution("KEY(listid)") == RedshiftCatalogDistribution(style: .key, key: "listid"))
        #expect(RedshiftCatalogDistribution("KEY (listid)") == RedshiftCatalogDistribution(style: .key, key: "listid"))
        #expect(RedshiftCatalogDistribution("AUTO (ALL)") == RedshiftCatalogDistribution(style: .auto, effectiveStyle: .all))
        #expect(RedshiftCatalogDistribution("AUTO(EVEN)") == RedshiftCatalogDistribution(style: .auto, effectiveStyle: .even))
        #expect(RedshiftCatalogDistribution("AUTO(KEY(id))") == RedshiftCatalogDistribution(style: .auto, effectiveStyle: .key, key: "id"))
        #expect(RedshiftCatalogDistribution("auto") == RedshiftCatalogDistribution(style: .auto))
        #expect(RedshiftCatalogDistribution("") == nil && RedshiftCatalogDistribution("SOMETIMES") == nil && RedshiftCatalogDistribution("EVEN(x)") == nil)
        let odd = RedshiftCatalogDistribution(style: .auto, effectiveStyle: .key, key: "Odd Key")
        #expect(odd.description == "AUTO(KEY(\"Odd Key\"))" && odd.styleDescription == "AUTO (KEY)")
        #expect(RedshiftCatalogDistribution(odd.description) == odd)
        // SVV_TABLE_INFO's words, which DDL's table layout reads.
        #expect(RedshiftCatalogDistribution(style: .key, key: "listid").description == "KEY(listid)")
        #expect(RedshiftCatalogDistribution(style: .auto, effectiveStyle: .all).description == "AUTO(ALL)")
        #expect(RedshiftCatalogDistribution(style: .even).description == "EVEN" && RedshiftCatalogDistribution(style: .auto).description == "AUTO")
        #expect(RedshiftCatalogDistribution(classStyle: 1, key: "id") == RedshiftCatalogDistribution(style: .key, key: "id"))
        #expect(RedshiftCatalogDistribution(classStyle: 9, effectiveStyle: 11) == RedshiftCatalogDistribution(style: .auto, effectiveStyle: .even))
        #expect(RedshiftCatalogDistribution(classStyle: 3) == nil)
    }

    @Test("Sort keys from SHOW COLUMNS' places, compound and interleaved, and their text both ways")
    func sortKeys() {
        let compound = RedshiftCatalogSortKey(positions: [("a", 0), ("dateid", 1), ("id", 2)], type: "COMPOUND")
        #expect(compound == RedshiftCatalogSortKey(style: .compound, columns: ["dateid", "id"]))
        let interleaved = RedshiftCatalogSortKey(positions: [("b", 2), ("a", -1), ("c", 0)])
        #expect(interleaved == RedshiftCatalogSortKey(style: .interleaved, columns: ["a", "b"]))
        #expect(RedshiftCatalogSortKey(positions: [("a", 0)]) == .none)
        let odd = RedshiftCatalogSortKey(style: .compound, columns: ["Odd, Name", "id"])
        #expect(odd.description == "COMPOUND(\"Odd, Name\", id)")
        #expect(RedshiftCatalogSortKey(style: .compound, columns: ["user", "position"]).description == "COMPOUND(\"user\", \"position\")")
        #expect(RedshiftCatalogSortKey(odd.description) == odd)
        #expect(RedshiftCatalogSortKey("AUTO") == RedshiftCatalogSortKey(style: .auto) && RedshiftCatalogSortKey("AUTO (a)") == RedshiftCatalogSortKey(style: .auto, columns: ["a"]))
        #expect(RedshiftCatalogSortKey("AUTO(SORTKEY)") == RedshiftCatalogSortKey(style: .auto))
        #expect(RedshiftCatalogSortKey("AUTO(SORTKEY(sold_at))") == RedshiftCatalogSortKey(style: .auto, columns: ["sold_at"]))
        #expect(RedshiftCatalogSortKey(style: .auto, columns: ["sold_at"]).description == "AUTO(SORTKEY(sold_at))")
        #expect(RedshiftCatalogSortKey("interleaved (a, b)") == RedshiftCatalogSortKey(style: .interleaved, columns: ["a", "b"]))
        #expect(RedshiftCatalogSortKey(style: .interleaved, columns: ["a", "b"]).description == "INTERLEAVED(a, b)")
        #expect(RedshiftCatalogSortKey("NONE") == RedshiftCatalogSortKey.none && RedshiftCatalogSortKey("COMPOUND") == nil && RedshiftCatalogSortKey("SIDEWAYS (a)") == nil)
        #expect(odd.position(of: "id") == 2 && odd.position(of: "x") == nil)
    }

    @Test("An identity column's generator, kept as its default, is IDENTITY or GENERATED BY DEFAULT with its seed and step")
    func identityDefaults() throws {
        let always = try #require(RedshiftCatalogRows.identity(fromDefault: "\"identity\"(273248, 0, '1,1'::text)"))
        #expect(always.kind == .always && always.seed == "1" && always.step == "1")
        let byDefault = try #require(RedshiftCatalogRows.identity(fromDefault: "default_identity(273248, 1, '10,5'::text)"))
        #expect(byDefault.kind == .byDefault && byDefault.seed == "10" && byDefault.step == "5")
        #expect(RedshiftCatalogRows.identity(fromDefault: "'none'::character varying") == nil)
        #expect(RedshiftCatalogRows.identity(fromDefault: "getdate()") == nil)
    }

    @Test("SHOW TABLE's text: types, encodings, identity, defaults, keys, DISTSTYLE, SORTKEY and BACKUP")
    func showTableText() throws {
        let text = """
            CREATE TABLE public.sales (
                salesid integer NOT NULL ENCODE az64,
                listid integer NOT NULL ENCODE az64 distkey,
                id bigint IDENTITY(1,1) ENCODE az64,
                ref bigint GENERATED BY DEFAULT AS IDENTITY(-5,2) ENCODE az64,
                note character varying(256) DEFAULT 'it''s, (fine)'::character varying COLLATE case_insensitive ENCODE lzo,
                pricepaid numeric(8,2) ENCODE az64,
                saletime timestamp without time zone ENCODE raw,
                code character(3) UNIQUE ENCODE bytedict,
                PRIMARY KEY (salesid),
                FOREIGN KEY (listid) REFERENCES listing(listid),
                CONSTRAINT u_note UNIQUE (note, code)
            )
            BACKUP NO
            DISTSTYLE KEY
            INTERLEAVED SORTKEY ( saletime, listid );
            """
        let parsed = try #require(RedshiftShowTableText(text))
        #expect(parsed.name == ["public", "sales"])
        #expect(parsed.columns.map(\.name) == ["salesid", "listid", "id", "ref", "note", "pricepaid", "saletime", "code"])
        #expect(parsed.columns.map(\.type) == ["integer", "integer", "bigint", "bigint", "character varying(256)", "numeric(8,2)",
                                               "timestamp without time zone", "character(3)"])
        #expect(parsed.column("salesid")?.isNullable == false && parsed.column("note")?.isNullable == true)
        #expect(parsed.column("id")?.identity == .always && parsed.column("id")?.identitySeed == "1" && parsed.column("id")?.identityIncrement == "1")
        #expect(parsed.column("ref")?.identity == .byDefault && parsed.column("ref")?.identitySeed == "-5" && parsed.column("ref")?.identityIncrement == "2")
        #expect(parsed.column("note")?.defaultExpression == "'it''s, (fine)'::character varying")
        #expect(parsed.column("note")?.collation == "case_insensitive" && parsed.column("note")?.encoding == "lzo")
        #expect(parsed.column("listid")?.isDistributionKey == true)
        #expect(parsed.distribution == RedshiftCatalogDistribution(style: .key, key: "listid"))
        #expect(parsed.sortKey == RedshiftCatalogSortKey(style: .interleaved, columns: ["saletime", "listid"]))
        #expect(parsed.isBackedUp == false && parsed.encodesAutomatically == nil)
        #expect(parsed.constraints.map(\.kind) == [.unique, .primaryKey, .foreignKey, .unique])
        let foreign = try #require(parsed.constraints.first { $0.kind == .foreignKey })
        #expect(foreign.columns == ["listid"] && foreign.referencedTable == ["listing"] && foreign.referencedColumns == ["listid"])
        #expect(foreign.definition == "FOREIGN KEY (listid) REFERENCES listing(listid)")
        let named = try #require(parsed.constraints.last)
        #expect(named.name == "u_note" && named.columns == ["note", "code"] && named.definition == "UNIQUE (note, code)")

        let automatic = try #require(RedshiftShowTableText("CREATE TABLE \"Odd\".\"T\" (\"A b\" integer ENCODE az64)\nDISTSTYLE AUTO\nSORTKEY AUTO\nENCODE AUTO;"))
        #expect(automatic.name == ["Odd", "T"] && automatic.columns.map(\.name) == ["A b"])
        #expect(automatic.distribution == RedshiftCatalogDistribution(style: .auto) && automatic.sortKey == RedshiftCatalogSortKey(style: .auto))
        #expect(automatic.encodesAutomatically == true && automatic.isBackedUp == nil)
        #expect(RedshiftShowTableText("SELECT 1") == nil)
        #expect(RedshiftShowTableText.constraint(definition: "UNIQUE (a, b)")?.columns == ["a", "b"])
    }

    @Test("A table's facts go into its details' properties and come back from them")
    func detailsRoundTrip() throws {
        let ref = RelationalObjectRef(database: "dev", schema: "public", name: "sales")
        var id = RelationalColumnInfo(name: "id", position: 1, type: RelationalColumnType(name: "bigint", category: .integer), isNullable: false)
        id.identity = .always
        id.identitySeed = "1"
        id.identityIncrement = "1"
        let odd = RelationalColumnInfo(name: "Odd Name", position: 2, type: RelationalColumnType(name: "character varying(10)", category: .text))
        let object = RedshiftCatalogObject(object: RelationalObject(ref: ref, kind: .table, owner: "awsuser"), kind: .table)
        let facts = RedshiftTableFacts(object: object,
                                       columns: [RedshiftColumnFacts(column: id, encoding: "az64", isDistributionKey: true, sortKeyPosition: 2),
                                                 RedshiftColumnFacts(column: odd, encoding: "lzo", sortKeyPosition: 1)],
                                       distribution: RedshiftCatalogDistribution(style: .auto, effectiveStyle: .key, key: "id"),
                                       sortKey: RedshiftCatalogSortKey(style: .compound, columns: ["Odd Name", "id"]), encodesAutomatically: false, isBackedUp: false)
        let details = facts.details
        #expect(details.properties[RedshiftTableProperties.distributionStyle] == "AUTO(KEY(id))")
        #expect(details.properties[RedshiftTableProperties.sortKey] == "COMPOUND(\"Odd Name\", id)")
        #expect(details.properties[RedshiftTableProperties.columnEncodings] == "id az64, \"Odd Name\" lzo")
        #expect(details.properties[RedshiftTableProperties.encoding] == "By column" && details.properties[RedshiftTableProperties.backup] == "No")
        #expect(details.properties[RedshiftTableProperties.kind] == nil && details.properties[RedshiftTableProperties.origin] == nil)
        // The titles DDL's table layout reads its facts by.
        #expect([RedshiftTableProperties.distributionStyle, RedshiftTableProperties.sortKey, RedshiftTableProperties.encoding,
                  RedshiftTableProperties.backup] == ["Distribution Style", "Sort Key", "Encoding", "Backup"])
        let back = RedshiftTableFacts(details: details)
        #expect(back.distribution == facts.distribution && back.sortKey == facts.sortKey)
        #expect(back.columns == facts.columns)
        #expect(back.encodesAutomatically == false && back.isBackedUp == false && back.kind == .table)

        var view = RedshiftTableFacts(object: RedshiftCatalogObject(object: RelationalObject(ref: ref, kind: .view), kind: .lateBindingView,
                                                                    origin: .datashare), columns: [])
        view.viewDefinition = "select 1"
        let viewDetails = view.details
        #expect(viewDetails.properties[RedshiftTableProperties.kind] == "Late-Binding View")
        #expect(viewDetails.properties[RedshiftTableProperties.origin] == "Datashare" && viewDetails.properties[RedshiftTableProperties.sortKey] == nil)
        let viewBack = RedshiftTableFacts(details: viewDetails)
        #expect(viewBack.kind == .lateBindingView && viewBack.object.origin == .datashare)
    }

    @Test("Names in facts are quoted only when they need it, and lists split outside quotes")
    func names() {
        #expect(RedshiftCatalogNames.quotedIfNeeded("sales_2024") == "sales_2024")
        #expect(RedshiftCatalogNames.quotedIfNeeded("Sales") == "\"Sales\"")
        #expect(RedshiftCatalogNames.quotedIfNeeded("1st") == "\"1st\"")
        #expect(RedshiftCatalogNames.quotedIfNeeded("say \"hi\"") == "\"say \"\"hi\"\"\"")
        #expect(RedshiftCatalogNames.list("a, \"b, c\", \"say \"\"hi\"\"\"") == ["a", "b, c", "say \"hi\""])
        #expect(RedshiftCatalogNames.pairs("id az64, \"Odd Name\" lzo").map { "\($0.name)=\($0.word)" } == ["id=az64", "Odd Name=lzo"])
    }

    @Test("Catalog types carry their length, precision and scale, and their categories")
    func types() {
        #expect(RedshiftCatalogTypes.type(name: "character varying", length: 256) == RelationalColumnType(name: "character varying(256)", category: .text))
        #expect(RedshiftCatalogTypes.type(name: "numeric", precision: 18, scale: 2).name == "numeric(18,2)")
        #expect(RedshiftCatalogTypes.type(name: "numeric(8,2)", precision: 18, scale: 2).name == "numeric(8,2)")
        #expect(RedshiftCatalogTypes.type(name: "integer", length: 4).name == "integer")
        #expect(RedshiftCatalogTypes.category(of: "super") == .json && RedshiftCatalogTypes.category(of: "varbyte(64)") == .binary)
        #expect(RedshiftCatalogTypes.category(of: "geometry") == .spatial && RedshiftCatalogTypes.category(of: "timestamp with time zone") == .timestampWithTimeZone)
        #expect(RedshiftCatalogTypes.category(of: "interval year to month") == .interval && RedshiftCatalogTypes.category(of: "hllsketch") == .other)
    }
}
