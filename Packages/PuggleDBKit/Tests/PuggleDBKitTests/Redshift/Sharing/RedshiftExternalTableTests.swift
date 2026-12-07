import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift external tables")
struct RedshiftExternalTableTests {
    static let salesPart = RelationalObjectRef(database: "dev", schema: "spectrum", name: "sales_part")

    static func column(_ name: String, _ type: String) -> RedshiftExternalColumnDraft {
        RedshiftExternalColumnDraft(name: name, type: type)
    }

    @Test("A partitioned text table writes AWS's example clause for clause, and runs on its own: catches CREATE EXTERNAL TABLE sent inside a transaction, which Redshift refuses")
    func partitionedText() {
        var draft = RedshiftExternalTableDraft(schema: "spectrum", name: "Sales_Part",
                                               columns: [Self.column("salesid", "integer"), Self.column("pricepaid", "decimal(8,2)"), Self.column("saletime", "timestamp")],
                                               preset: .delimited)
        draft.partitionColumns = [Self.column("saledate", "char(10)")]
        draft.rowFormat = .delimited(fields: "|", lines: "")
        draft.location = "s3://redshift-downloads/tickit/spectrum/sales_partition/"
        draft.properties = [RedshiftExternalProperty(key: "numRows", value: "172000")]
        #expect(draft.problem() == nil)
        #expect(draft.createSQL() == """
            CREATE EXTERNAL TABLE spectrum.sales_part (
              salesid integer,
              pricepaid decimal(8,2),
              saletime timestamp
            )
            PARTITIONED BY (saledate char(10))
            ROW FORMAT DELIMITED
              FIELDS TERMINATED BY '|'
            STORED AS TEXTFILE
            LOCATION 's3://redshift-downloads/tickit/spectrum/sales_partition/'
            TABLE PROPERTIES ('numRows'='172000')
            """)
        let change = draft.createChange()
        #expect(change.runsAlone && change.statements.count == 1)
        #expect(change.notes.contains("Fields end at each ‘|’, and rows at each line break."))
        #expect(change.notes.contains("Add its partitions next: until they’re added, the table reads no rows."))
        #expect(draft.ref(in: "dev") == Self.salesPart)
    }

    @Test("JSON, Parquet and classes of their own write their SerDe, properties and formats: catches SERDEPROPERTIES written without the SerDe they belong to")
    func formats() {
        var json = RedshiftExternalTableDraft(schema: "spectrum", name: "events", columns: [Self.column("id", "bigint"), Self.column("payload", "struct<a:int,b:array<varchar(20)>>")],
                                              preset: .json)
        json.rowFormat = .serde(RedshiftExternalTables.jsonSerDe, properties: [RedshiftExternalProperty(key: "strip.outer.array", value: "true")])
        json.location = "s3://bucket/events/"
        #expect(json.problem() == nil)
        #expect(json.createSQL().hasSuffix("""
            )
            ROW FORMAT SERDE 'org.openx.data.jsonserde.JsonSerDe'
            WITH SERDEPROPERTIES ('strip.outer.array'='true')
            STORED AS TEXTFILE
            LOCATION 's3://bucket/events/'
            """))
        var parquet = RedshiftExternalTableDraft(schema: "spectrum", name: "p", columns: [Self.column("blob", "varbyte")])
        parquet.location = "s3://bucket/p/manifest"
        #expect(parquet.problem() == nil)
        #expect(parquet.createSQL().hasSuffix(")\nSTORED AS PARQUET\nLOCATION 's3://bucket/p/manifest'"))
        parquet.fileFormat = .classes(input: "org.apache.hudi.hadoop.HoodieParquetInputFormat", output: "org.apache.hadoop.hive.ql.io.parquet.MapredParquetOutputFormat")
        parquet.rowFormat = .serde("org.apache.hadoop.hive.ql.io.parquet.serde.ParquetHiveSerDe", properties: [])
        #expect(parquet.problem() == "VARBYTE columns are read only from Parquet and ORC files.")
        parquet.columns = [Self.column("id", "int")]
        #expect(parquet.problem() == nil)
        #expect(parquet.createSQL().contains("STORED AS INPUTFORMAT 'org.apache.hudi.hadoop.HoodieParquetInputFormat' OUTPUTFORMAT 'org.apache.hadoop.hive.ql.io.parquet.MapredParquetOutputFormat'\n"))
        parquet.fileFormat = .classes(input: "not a class", output: "x.Y")
        #expect(parquet.problem() == "Type the input format’s class name.")
        #expect(RedshiftExternalFileFormat(inputFormat: "org.apache.hadoop.hive.ql.io.parquet.MapredParquetInputFormat", outputFormat: "") == .parquet)
        #expect(RedshiftExternalFileFormat(inputFormat: "org.apache.hadoop.mapred.TextInputFormat", outputFormat: "") == .textFile)
    }

    @Test("Delimiters take a character or an escape, written as the character it stands for in a Redshift literal: catches \\t sent as a backslash and a t")
    func delimiters() {
        #expect(RedshiftExternalTables.delimiter("|") == "|")
        #expect(RedshiftExternalTables.delimiter(#"\t"#) == "\t")
        #expect(RedshiftExternalTables.delimiter(#"\001"#) == "\u{1}")
        #expect(RedshiftExternalTables.delimiter(#"\177"#) == "\u{7F}")
        #expect(RedshiftExternalTables.delimiter(#"\\"#) == "\\")
        #expect(RedshiftExternalTables.delimiter(#"\200"#) == nil)
        #expect(RedshiftExternalTables.delimiter(#"\0"#) == nil)
        #expect(RedshiftExternalTables.delimiter("ab") == nil)
        #expect(RedshiftExternalTables.delimiter("é") == nil)
        var draft = RedshiftExternalTableDraft(schema: "s", name: "t", columns: [Self.column("a", "int")], preset: .delimited)
        draft.location = "s3://b/t/"
        draft.rowFormat = .delimited(fields: #"\t"#, lines: #"\n"#)
        #expect(draft.problem() == nil)
        #expect(draft.createSQL().contains("ROW FORMAT DELIMITED\n  FIELDS TERMINATED BY '\t'\nSTORED AS TEXTFILE"))
        #expect(draft.createChange().notes.contains("Fields end at each tab, and rows at each line break."))
        draft.rowFormat = .delimited(fields: #"\"#, lines: #"\001"#)
        #expect(draft.createSQL().contains(#"  FIELDS TERMINATED BY '\\'"# + "\n  LINES TERMINATED BY '\u{1}'"))
        #expect(draft.createChange().notes.contains(#"Fields end at each ‘\’, and rows at each character \001."#))
        draft.rowFormat = .delimited(fields: "||", lines: "")
        #expect(draft.problem() == #"The field delimiter is one ASCII character, or an escape: \t, or octal \001 to \177."#)
    }

    @Test("Columns are checked before Redshift is asked: catches a type that ends the statement, a pseudocolumn's name, and a partition column named like a column")
    func problems() {
        var draft = RedshiftExternalTableDraft(schema: "spectrum", name: "t", columns: [Self.column("id", "int")])
        draft.location = "s3://bucket/t/"
        #expect(draft.problem() == nil)
        draft.columns = [Self.column("id", "int; DROP TABLE users; --")]
        #expect(draft.problem() == "Column id’s type has “;” in it, which a type doesn’t.")
        draft.columns = [Self.column("id", "int) AS SELECT 1")]
        #expect(draft.problem() == "Column id’s type closes a bracket it didn’t open.")
        draft.columns = [Self.column("id", "decimal(8,2")]
        #expect(draft.problem() == "Column id’s type leaves a bracket or a quote open.")
        draft.columns = [Self.column("id", "map<int,array<float>>"), Self.column("$PATH", "varchar(10)")]
        #expect(draft.problem() == "$path is a name Redshift keeps for its own pseudocolumn: choose another.")
        draft.columns = [Self.column("id", "int"), Self.column("ID", "int")]
        #expect(draft.problem() == "Two columns are named id.")
        draft.columns = [Self.column("id", "int")]
        draft.partitionColumns = [Self.column("Id", "date")]
        #expect(draft.problem() == "Partition column id has a column’s name: a partition column can’t be one of the table’s columns.")
        draft.partitionColumns = [Self.column("raw", "varbyte(100)")]
        #expect(draft.problem() == "Partition column raw can’t be VARBYTE.")
        draft.partitionColumns = []
        draft.location = "https://bucket.s3.amazonaws.com/t/"
        #expect(draft.problem() == "The location is an Amazon S3 folder or manifest file: s3://bucket/folder/.")
        draft.location = "s3://bucket/t/"
        draft.properties = [RedshiftExternalProperty(key: "numRows", value: "1"), RedshiftExternalProperty(key: "numRows", value: "2")]
        #expect(draft.problem() == "Table property numRows is given twice.")
        draft.properties = [RedshiftExternalProperty(key: "", value: "")]
        #expect(draft.problem() == nil)
        #expect(!draft.createSQL().contains("TABLE PROPERTIES"))
        draft.columns = []
        #expect(draft.problem() == "Add the table’s columns.")
        #expect(RedshiftExternalTableDraft(schema: "", name: "t").problem() == "Choose the external schema to make the table in.")
    }

    @Test("Partitions are added as AWS writes them, at most 100 to a statement, each value a Redshift literal: catches a quote in a value ending its literal early")
    func addingPartitions() {
        let event = RelationalObjectRef(database: "dev", schema: "spectrum", name: "sales_event")
        let partitions = ["101", "102"].map { id in
            RedshiftExternalPartitionSpec(values: [RedshiftExternalPartitionValue(column: "salesmonth", value: "2008-01"), RedshiftExternalPartitionValue(column: "event", value: id)],
                                          location: "s3://redshift-downloads/tickit/spectrum/salesevent/salesmonth=2008-01/event=\(id)/")
        }
        #expect(RedshiftExternalTables.partitionProblem(partitions, keys: ["salesmonth", "event"]) == nil)
        let change = RedshiftExternalTables.addPartitions(partitions, to: event)
        #expect(change.statements == ["""
            ALTER TABLE spectrum.sales_event ADD IF NOT EXISTS
              PARTITION (salesmonth='2008-01', event='101') LOCATION 's3://redshift-downloads/tickit/spectrum/salesevent/salesmonth=2008-01/event=101/'
              PARTITION (salesmonth='2008-01', event='102') LOCATION 's3://redshift-downloads/tickit/spectrum/salesevent/salesmonth=2008-01/event=102/'
            """])
        #expect(change.runsAlone && !change.isDestructive)
        #expect(change.notes.first == "Adds 2 partitions to spectrum.sales_event.")
        let many = (1...250).map { RedshiftExternalPartitionSpec(values: [RedshiftExternalPartitionValue(column: "d", value: "\($0)")], location: "s3://b/d=\($0)/") }
        let chunked = RedshiftExternalTables.addPartitions(many, to: event, ifNotExists: false)
        #expect(chunked.statements.count == 3 && chunked.statements[0].hasPrefix("ALTER TABLE spectrum.sales_event ADD\n  PARTITION (d='1')"))
        #expect(chunked.statements[2].components(separatedBy: "\n").count == 51)
        #expect(chunked.notes.first?.contains("100 to a statement") == true)
        let quoted = RedshiftExternalPartitionSpec(values: [RedshiftExternalPartitionValue(column: "Region Name", value: #"it's \"#)], location: "s3://b/x/")
        #expect(RedshiftExternalTables.addPartitions([quoted], to: event).statements[0].contains(#"PARTITION ("Region Name"='it''s \\') LOCATION 's3://b/x/'"#))
        #expect(RedshiftExternalTables.partitionProblem([quoted], keys: ["region"]) == "Give a value for each partition column: region.")
        #expect(RedshiftExternalTables.partitionProblem([quoted, quoted], keys: ["Region Name"]) == #"Partition Region Name=it's \ is given twice."#)
        #expect(RedshiftExternalTables.partitionProblem([], keys: []) == "The table isn’t partitioned.")
    }

    @Test("Dropping partitions, moving locations, setting properties and formats, and dropping tables each run on their own: catches SET FILE FORMAT offered for ORC, which it doesn't take")
    func changing() {
        let partition = RedshiftExternalPartitionSpec(values: [RedshiftExternalPartitionValue(column: "saledate", value: "2008-01")], location: "s3://b/2008-01/")
        let dropped = RedshiftExternalTables.dropPartitions([partition, partition], from: Self.salesPart)
        #expect(dropped.statements == Array(repeating: "ALTER TABLE spectrum.sales_part DROP PARTITION (saledate='2008-01')", count: 2))
        #expect(dropped.runsAlone && dropped.isDestructive && dropped.notes.first?.contains("stay in Amazon S3") == true)
        #expect(RedshiftExternalTables.setPartitionLocation(partition, to: " s3://b/new/ ", of: Self.salesPart).statements
            == ["ALTER TABLE spectrum.sales_part PARTITION (saledate='2008-01') SET LOCATION 's3://b/new/'"])
        #expect(RedshiftExternalTables.setLocation("s3://b/all/", of: Self.salesPart).statements == ["ALTER TABLE spectrum.sales_part SET LOCATION 's3://b/all/'"])
        #expect(RedshiftExternalTables.setProperties([RedshiftExternalProperty(key: "numRows", value: "170000")], of: Self.salesPart).statements
            == ["ALTER TABLE spectrum.sales_part SET TABLE PROPERTIES ('numRows'='170000')"])
        #expect(RedshiftExternalTables.setFileFormat(.parquet, of: Self.salesPart)?.statements == ["ALTER TABLE spectrum.sales_part SET FILE FORMAT PARQUET"])
        #expect(RedshiftExternalTables.setFileFormat(.orc, of: Self.salesPart) == nil)
        let drop = RedshiftExternalTables.drop([Self.salesPart])
        #expect(drop.statements == ["DROP TABLE spectrum.sales_part"] && drop.runsAlone && drop.isDestructive)
        #expect(drop.notes.first == "Drops external table spectrum.sales_part from its catalog. The files stay in Amazon S3.")
    }

    @Test("Set Table Properties sends named properties that change something, each once and spelled as Redshift reads it, and leaves the rest alone: catches 'numrows' sent for numRows, which Redshift keeps as a property of its own")
    func settingProperties() {
        func property(_ key: String, _ value: String) -> RedshiftExternalProperty { RedshiftExternalProperty(key: key, value: value) }
        let current = ["numRows": "170000", "EXTERNAL": "TRUE"]
        #expect(RedshiftExternalTables.propertiesProblem([], current: current) == "Add a property to set.")
        #expect(RedshiftExternalTables.propertiesProblem([property(" ", "")], current: current) == "Add a property to set.")
        #expect(RedshiftExternalTables.propertiesProblem([property("", "1")], current: current) == "Name each property.")
        #expect(RedshiftExternalTables.propertiesProblem([property("numRows", "1"), property(" numRows ", "2")], current: current)
            == "Property ‘numRows’ is given twice.")
        #expect(RedshiftExternalTables.propertiesProblem([property("numrows", "1")], current: current) == "Property names are case-sensitive: write ‘numRows’.")
        #expect(RedshiftExternalTables.propertiesProblem([property("numRows", "170000")], current: current) == "‘numRows’ has that value already.")
        #expect(RedshiftExternalTables.propertiesProblem([property("numRows", "170000"), property("EXTERNAL", "TRUE")], current: current)
            == "Each property has that value already.")
        let given = [property("numRows", "171000"), property("serialization.null.format", ""), property("", "")]
        #expect(RedshiftExternalTables.propertiesProblem(given, current: current) == nil)
        let change = RedshiftExternalTables.setProperties(given, of: Self.salesPart)
        #expect(change.statements == ["ALTER TABLE spectrum.sales_part SET TABLE PROPERTIES ('numRows'='171000', 'serialization.null.format'='')"])
        #expect(change.runsAlone && !change.isDestructive && change.notes.first == "Sets numRows, serialization.null.format on spectrum.sales_part.")
    }

    @Test("Set File Format offers only the formats Redshift sets, and a change from the table's own: catches ORC chosen, which SET FILE FORMAT refuses")
    func settingFileFormat() {
        #expect(RedshiftExternalTables.fileFormatProblem(.orc, current: .parquet) == "Redshift changes a table’s file format only to Parquet, Text, Avro, RCFile or SequenceFile.")
        #expect(RedshiftExternalTables.fileFormatProblem(.parquet, current: .parquet) == "It reads its files as Parquet already.")
        #expect(RedshiftExternalTables.fileFormatProblem(.textFile, current: .parquet) == nil)
        #expect(RedshiftExternalTables.fileFormatProblem(.parquet, current: .orc) == nil)
        let change = RedshiftExternalTables.setFileFormat(.textFile, of: Self.salesPart)
        #expect(change?.statements == ["ALTER TABLE spectrum.sales_part SET FILE FORMAT TEXTFILE"] && change?.runsAlone == true)
        #expect(change?.notes.first == "spectrum.sales_part reads its files as Text from now on. The files aren’t changed.")
    }

    @Test("SVV_EXTERNAL_TABLES, COLUMNS and PARTITIONS read by name, with JSON parameters and values: catches another database's table of the same name listed here")
    func reading() {
        let tables = RedshiftExternalTables.tables(from: Scripted.result(
            ["redshift_database_name", "schemaname", "tablename", "tabletype", "location", "input_format", "output_format", "serialization_lib", "serde_parameters", "compressed", "parameters"], [
                ["dev", "spectrum", "sales", "EXTERNAL_TABLE", "s3://b/sales/", "org.apache.hadoop.hive.ql.io.parquet.MapredParquetInputFormat",
                 "org.apache.hadoop.hive.ql.io.parquet.MapredParquetOutputFormat", "org.apache.hadoop.hive.ql.io.parquet.serde.ParquetHiveSerDe",
                 #"{"serialization.format":"1"}"#, "0", #"{"EXTERNAL":"TRUE","numRows":"172000"}"#],
                ["other", "spectrum", "elsewhere", "EXTERNAL_TABLE", "s3://b/x/", "", "", "", "", "0", ""],
            ]), database: "DEV")
        #expect(tables.map(\.name) == ["sales"])
        #expect(tables[0].fileFormat == .parquet && tables[0].parameters["numRows"] == "172000" && tables[0].serdeParameters["serialization.format"] == "1")
        #expect(tables[0].ref == RelationalObjectRef(database: "dev", schema: "spectrum", name: "sales"))
        let columns = RedshiftExternalTables.columns(from: Scripted.result(["schemaname", "tablename", "columnname", "external_type", "columnnum", "part_key", "is_nullable"], [
            ["spectrum", "sales_event", "event", "int", "4", "2", " "],
            ["spectrum", "sales_event", "salesid", "int", "1", "0", "true"],
            ["spectrum", "sales_event", "salesmonth", "char(10)", "3", "1", "false"],
        ]))
        #expect(columns.map(\.name) == ["salesid", "salesmonth", "event"])
        #expect(columns[0].isNullable == true && columns[1].isNullable == false && columns[2].isNullable == nil)
        #expect(RedshiftExternalTables.partitionKeys(of: columns) == ["salesmonth", "event"])
        let partitions = RedshiftExternalTables.partitions(from: Scripted.result(["schemaname", "tablename", "values", "location", "compressed"], [
            ["spectrum", "sales_event", #"["2008-02","101"]"#, "s3://b/salesmonth=2008-02/event=101", "0"],
            ["spectrum", "sales_event", #"["2008-01","102"]"#, "s3://b/salesmonth=2008-01/event=102", "0"],
        ]))
        #expect(partitions.map(\.values) == [["2008-01", "102"], ["2008-02", "101"]])
        #expect(partitions[0].spec(keys: ["salesmonth", "event"])?.displayName == "salesmonth=2008-01, event=102")
        #expect(partitions[0].spec(keys: ["salesmonth"]) == nil)
        #expect(!partitions[0].mayBeCut && RedshiftExternalPartitionInfo(values: ["x"], location: String(repeating: "a", count: 128)).mayBeCut)
        #expect(RedshiftExternalTables.listSQL(schema: "it's") == "SELECT * FROM svv_external_tables WHERE schemaname = 'it''s' ORDER BY tablename")
        #expect(RedshiftExternalTables.partitionsSQL(of: Self.salesPart) == "SELECT * FROM svv_external_partitions WHERE schemaname = 'spectrum' AND tablename = 'sales_part'")
    }

    @Test("SHOW EXTERNAL TABLE … PARTITION gives each partition's whole location, read past its quotes and literals: catches a location cut at 128 characters shown as whole")
    func showPartitions() {
        let text = """
            "CREATE EXTERNAL TABLE my_schema.alldatatypes_parquet_test_partitioned (
                csmallint smallint,
                "partition (x)" int
            )
            PARTITIONED BY (cdate date)
            ROW FORMAT SERDE 'org.apache.hadoop.hive.ql.io.parquet.serde.ParquetHiveSerDe'
            STORED AS INPUTFORMAT 'org.apache.hadoop.hive.ql.io.parquet.MapredParquetInputFormat'
            OUTPUTFORMAT 'org.apache.hadoop.hive.ql.io.parquet.MapredParquetOutputFormat'
            LOCATION 's3://amzn-s3-demo-bucket/alldatatypes_parquet_partitioned PARTITION (no)';
            ALTER TABLE my_schema.alldatatypes_parquet_test_partitioned ADD IF NOT EXISTS PARTITION (cdate='2021-01-01') LOCATION 's3://amzn-s3-demo-bucket/alldatatypes_parquet_partitioned2/cdate=2021-01-01';
            ALTER TABLE my_schema.alldatatypes_parquet_test_partitioned ADD IF NOT EXISTS PARTITION (cdate='2021-01-02', "Other Key"='it''s \\\\ here') LOCATION 's3://amzn-s3-demo-bucket/alldatatypes_parquet_partitioned2/cdate=2021-01-02';"
            """
        let definition = RedshiftExternalTables.definitionText(from: Scripted.result(["ddl"], [[text]]))
        #expect(definition.hasPrefix("CREATE EXTERNAL TABLE my_schema.") && definition.hasSuffix("cdate=2021-01-02';"))
        let partitions = RedshiftExternalTables.partitions(inDefinition: definition)
        #expect(partitions == [
            RedshiftExternalPartitionSpec(values: [RedshiftExternalPartitionValue(column: "cdate", value: "2021-01-01")],
                                          location: "s3://amzn-s3-demo-bucket/alldatatypes_parquet_partitioned2/cdate=2021-01-01"),
            RedshiftExternalPartitionSpec(values: [RedshiftExternalPartitionValue(column: "cdate", value: "2021-01-02"), RedshiftExternalPartitionValue(column: "Other Key", value: #"it's \ here"#)],
                                          location: "s3://amzn-s3-demo-bucket/alldatatypes_parquet_partitioned2/cdate=2021-01-02"),
        ])
        #expect(RedshiftExternalTables.showPartitionsSQL(of: Self.salesPart) == "SHOW EXTERNAL TABLE spectrum.sales_part PARTITION")
        #expect(RedshiftExternalTables.partitions(inDefinition: "CREATE EXTERNAL TABLE s.t (a int) PARTITIONED BY (d date) STORED AS PARQUET LOCATION 's3://b/';").isEmpty)
    }
}
