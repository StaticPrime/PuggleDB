import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift external schemas")
struct RedshiftExternalSchemaTests {
    static let role = "arn:aws:iam::123456789012:role/MySpectrumRole"
    static let secret = "arn:aws:secretsmanager:us-east-2:123456789012:secret:development/MyTestDatabase-AbCdEf"

    @Test("A data catalog schema writes AWS's example clause for clause, its name folded as Redshift keeps it: catches a name made in a case Redshift then can't find")
    func dataCatalog() {
        var draft = RedshiftExternalSchemaDraft(name: " Spectrum_Schema ", source: .dataCatalog)
        draft.database = "sampledb"
        draft.region = "us-west-2"
        draft.iamRole = .chain([Self.role])
        #expect(draft.problem() == nil)
        #expect(draft.storedName() == "spectrum_schema")
        #expect(draft.createSQL() == """
            CREATE EXTERNAL SCHEMA spectrum_schema
              FROM DATA CATALOG
              DATABASE 'sampledb'
              REGION 'us-west-2'
              IAM_ROLE 'arn:aws:iam::123456789012:role/MySpectrumRole'
            """)
        // With case-sensitive names on, the name keeps its case, quoted.
        #expect(draft.createSQL(dialect: RedshiftDialect(isCaseSensitiveIdentifier: true)).hasPrefix("CREATE EXTERNAL SCHEMA \"Spectrum_Schema\"\n"))
    }

    @Test("Chained roles go in one literal without spaces, then the catalog role and CREATE EXTERNAL DATABASE: catches a space Redshift refuses inside the chain")
    func chainedRoles() {
        var draft = RedshiftExternalSchemaDraft(name: "spectrum_schema", source: .dataCatalog)
        draft.database = "spectrum_db"
        draft.iamRole = .roles("arn:aws:iam::123456789012:role/myRedshiftRole, arn:aws:iam::123456789012:role/myS3Role")
        draft.catalogRole = .chain(["arn:aws:iam::123456789012:role/myAthenaRole"])
        draft.createsExternalDatabase = true
        #expect(draft.problem() == nil)
        #expect(draft.createSQL() == """
            CREATE EXTERNAL SCHEMA spectrum_schema
              FROM DATA CATALOG
              DATABASE 'spectrum_db'
              IAM_ROLE 'arn:aws:iam::123456789012:role/myRedshiftRole,arn:aws:iam::123456789012:role/myS3Role'
              CATALOG_ROLE 'arn:aws:iam::123456789012:role/myAthenaRole'
              CREATE EXTERNAL DATABASE IF NOT EXISTS
            """)
        let change = draft.createChange()
        #expect(change.runsAlone && change.statements.count == 1 && !change.isDestructive)
        #expect(change.notes.contains { $0.contains("‘spectrum_db’ is made in the data catalog") })
        #expect(change.notes.contains { $0.contains("chained") })
    }

    @Test("SESSION roles and a catalog in another account: catches CATALOG_ID sent without the SESSION catalog role it needs")
    func sessionRoles() {
        var draft = RedshiftExternalSchemaDraft(name: "lake", source: .dataCatalog)
        draft.database = "sales"
        draft.iamRole = .session
        draft.catalogID = "210987654321"
        #expect(draft.problem() == nil)
        #expect(draft.createSQL().contains("  IAM_ROLE 'SESSION'\n  CATALOG_ID '210987654321'"))
        draft.iamRole = .clusterDefault
        #expect(draft.problem() == "A catalog in another account is reached only with the 'SESSION' catalog role.")
        draft.catalogRole = .session
        #expect(draft.problem() == nil)
        #expect(draft.createSQL().contains("  IAM_ROLE default\n  CATALOG_ROLE 'SESSION'\n  CATALOG_ID '210987654321'"))
        draft.catalogID = "12345"
        #expect(draft.problem() == "The catalog’s account is a 12-digit AWS account number.")
    }

    @Test("Hive, PostgreSQL and MySQL schemas write their host, port, role and secret as AWS's examples do: catches a SCHEMA sent to MySQL, which refuses it")
    func federatedAndHive() {
        var hive = RedshiftExternalSchemaDraft(name: "hive_schema", source: .hiveMetastore)
        hive.database = "hive_db"
        hive.uri = "172.10.10.10"
        hive.port = 99
        hive.iamRole = .chain([Self.role])
        #expect(hive.problem() == nil)
        #expect(hive.createSQL() == """
            CREATE EXTERNAL SCHEMA hive_schema
              FROM HIVE METASTORE
              DATABASE 'hive_db'
              URI '172.10.10.10' PORT 99
              IAM_ROLE 'arn:aws:iam::123456789012:role/MySpectrumRole'
            """)
        hive.uri = "thrift://172.10.10.10"
        #expect(hive.problem() == "Type the host name alone, without http:// or the like.")

        var postgres = RedshiftExternalSchemaDraft(name: "myRedshiftSchema", source: .postgres)
        postgres.ifNotExists = true
        postgres.database = "my_aurora_db"
        postgres.schema = "my_aurora_schema"
        postgres.uri = "aurora.example.us-east-2.rds.amazonaws.com"
        postgres.port = 5432
        postgres.iamRole = .chain(["arn:aws:iam::123456789012:role/MyAuroraRole"])
        #expect(postgres.problem() == "Choose the AWS Secrets Manager secret with the database’s user name and password: type its ARN.")
        postgres.secretARN = Self.secret
        #expect(postgres.problem() == nil)
        #expect(postgres.createSQL() == """
            CREATE EXTERNAL SCHEMA IF NOT EXISTS myredshiftschema
              FROM POSTGRES
              DATABASE 'my_aurora_db' SCHEMA 'my_aurora_schema'
              URI 'aurora.example.us-east-2.rds.amazonaws.com' PORT 5432
              IAM_ROLE 'arn:aws:iam::123456789012:role/MyAuroraRole'
              SECRET_ARN 'arn:aws:secretsmanager:us-east-2:123456789012:secret:development/MyTestDatabase-AbCdEf'
            """)
        #expect(postgres.createChange().notes.first == "Queries on schema myredshiftschema read schema ‘my_aurora_schema’ of database ‘my_aurora_db’ at aurora.example.us-east-2.rds.amazonaws.com:5432 as they run, signing in with the user and password in the secret.")

        var mysql = postgres
        mysql.source = .mysql
        mysql.port = nil
        #expect(mysql.problem() == nil)
        #expect(!mysql.createSQL().contains("SCHEMA 'my_aurora_schema'"))
        #expect(mysql.createSQL().contains("  FROM MYSQL\n  DATABASE 'my_aurora_db'\n  URI 'aurora.example.us-east-2.rds.amazonaws.com'\n"))
        mysql.iamRole = .session
        #expect(mysql.problem() == "IAM_ROLE can be 'SESSION' only for an AWS Glue Data Catalog schema.")
        mysql.iamRole = .chain(["arn:aws:iam::123456789012:user/someone"])
        #expect(mysql.problem() == "“arn:aws:iam::123456789012:user/someone” isn’t an IAM role’s ARN: arn:aws:iam::123456789012:role/name.")
        mysql.iamRole = .chain(Array(repeating: Self.role, count: 11))
        #expect(mysql.problem() == "IAM_ROLE chains at most 10 roles.")
        mysql.iamRole = .clusterDefault
        mysql.secretARN = "my-secret"
        #expect(mysql.problem()?.hasPrefix("“my-secret” isn’t a secret’s ARN") == true)
        mysql.secretARN = Self.secret
        mysql.port = 70000
        #expect(mysql.problem() == "The port is a number from 1 to 65535.")
    }

    @Test("Streams: Kinesis takes a role alone, Kafka its brokers and sign-in, Amazon MSK its brokers or its ARN: catches IAM sign-in offered to a Kafka cluster, which only Amazon MSK takes")
    func streams() {
        let kinesis = RedshiftExternalSchemaDraft(name: "kds", source: .kinesis)
        #expect(kinesis.problem() == nil)
        #expect(kinesis.createSQL() == "CREATE EXTERNAL SCHEMA kds\n  FROM KINESIS\n  IAM_ROLE default")

        var kafka = RedshiftExternalSchemaDraft(name: "my_schema", source: .kafka)
        kafka.iamRole = .chain(["arn:aws:iam::012345678901:role/my_role"])
        kafka.uri = "b-1.example.kafka.us-west-1.amazonaws.com:9094,b-2.example.kafka.us-west-1.amazonaws.com:9094"
        kafka.authentication = .mtls
        #expect(kafka.problem() == "Mutual TLS needs a certificate: type its ARN in AWS Certificate Manager or AWS Secrets Manager.")
        kafka.certificateARN = "arn:aws:acm:us-east-1:444455556666:certificate/certificate_ID"
        #expect(kafka.problem() == nil)
        #expect(kafka.createSQL() == """
            CREATE EXTERNAL SCHEMA my_schema
              FROM KAFKA
              IAM_ROLE 'arn:aws:iam::012345678901:role/my_role'
              URI 'b-1.example.kafka.us-west-1.amazonaws.com:9094,b-2.example.kafka.us-west-1.amazonaws.com:9094'
              AUTHENTICATION mtls
              AUTHENTICATION_ARN 'arn:aws:acm:us-east-1:444455556666:certificate/certificate_ID'
            """)
        kafka.authentication = .iam
        #expect(kafka.problem() == "IAM sign-in works only with Amazon MSK: choose Amazon MSK cluster, or mutual TLS or none.")
        kafka.authentication = .none
        kafka.certificateARN = ""
        kafka.iamRole = nil
        #expect(kafka.problem() == nil)
        #expect(!kafka.createSQL().contains("IAM_ROLE"))

        var msk = RedshiftExternalSchemaDraft(name: "msk", source: .msk)
        msk.authentication = .iam
        msk.iamRole = nil
        msk.clusterARN = "arn:aws:kafka:us-east-1:012345678901:cluster/MyTestCluster/1d9d1b8e-0000"
        #expect(msk.problem() == "Signing in with IAM needs an IAM role that can reach the cluster.")
        msk.iamRole = .clusterDefault
        #expect(msk.problem() == nil)
        #expect(msk.createSQL() == """
            CREATE EXTERNAL SCHEMA msk
              FROM MSK
              IAM_ROLE default
              AUTHENTICATION iam
              CLUSTER_ARN 'arn:aws:kafka:us-east-1:012345678901:cluster/MyTestCluster/1d9d1b8e-0000'
            """)
        msk.uri = "b-1.example:9098"
        #expect(msk.problem() == "Give the cluster’s brokers or its ARN, not both.")
        #expect(msk.createChange().notes.first?.contains("make a materialized view") == true)
    }

    @Test("A Redshift database's schema names its database and schema; every value is a Redshift literal: catches a backslash before a quote ending a literal early")
    func redshiftAndLiterals() {
        var draft = RedshiftExternalSchemaDraft(name: "sales_schema", source: .redshift)
        #expect(draft.problem() == "Type the name of the Redshift database the schema refers to.")
        draft.database = "sales_db"
        draft.schema = "public"
        #expect(draft.problem() == nil)
        #expect(draft.createSQL() == "CREATE EXTERNAL SCHEMA sales_schema\n  FROM REDSHIFT\n  DATABASE 'sales_db' SCHEMA 'public'")
        draft.database = #"it's\"#
        #expect(draft.createSQL().contains(#"DATABASE 'it''s\\' SCHEMA 'public'"#))
        #expect(RedshiftExternalSchemaDraft(name: "", source: .redshift).problem() == "Type a name for the external schema.")
        #expect(RedshiftExternalSchemaDraft(name: String(repeating: "é", count: 64), source: .redshift).problem()
            == "The name of the external schema is longer than the 127 bytes Redshift allows.")
        var catalog = RedshiftExternalSchemaDraft(name: "s", source: .dataCatalog)
        catalog.database = "db"
        catalog.region = "Oregon"
        #expect(catalog.problem() == "“Oregon” isn’t an AWS Region: us-west-2, eu-central-1…")
        catalog.region = "us-gov-west-1"
        #expect(catalog.problem() == nil)
    }

    @Test("SVV_EXTERNAL_SCHEMAS's rows read by name with their options' JSON, and their kinds named: catches a stream schema shown as a data catalog")
    func reading() {
        let result = Scripted.result(["esoid", "eskind", "schemaname", "esowner", "databasename", "esoptions"], [
            ["100", "1", "spectrum", "101", "spectrumdb", #"{"IAM_ROLE":"arn:aws:iam::123456789012:role/mySpectrumRole","REGION":"us-west-2"}"#],
            ["101", "9", "kds", "100", "", #"{"IAM_ROLE":"default"}"#],
            ["102", "5", "Remote", "100", "sales_db", nil],
        ])
        let schemas = RedshiftExternalSchemas.schemas(from: result)
        #expect(schemas.map(\.name) == ["kds", "Remote", "spectrum"])
        #expect(schemas[2].source == .dataCatalog && schemas[2].ownerID == 101 && schemas[2].databaseName == "spectrumdb")
        #expect(schemas[2].iamRole == .chain(["arn:aws:iam::123456789012:role/mySpectrumRole"]))
        #expect(schemas[2].sortedOptions.map(\.name) == ["IAM_ROLE", "REGION"])
        #expect(schemas[0].source == .kinesis && schemas[0].iamRole == .clusterDefault && schemas[0].kindTitle == "Amazon Kinesis Data Streams")
        #expect(schemas[1].kindTitle == "Remote Redshift database" && schemas[1].options.isEmpty)
        let databases = RedshiftExternalSchemas.databases(from: Scripted.result(["eskind", "esoptions", "databasename", "location", "parameters"], [
            ["1", #"{"REGION":"us-west-2"}"#, "spectrumdb", "", #"{"CreatedBy":"Redshift"}"#],
        ]))
        #expect(databases == [RedshiftExternalDatabaseInfo(name: "spectrumdb", kindNumber: 1, options: ["REGION": "us-west-2"], parameters: ["CreatedBy": "Redshift"])])
    }

    @Test("Dropping takes the data catalog's database only when asked, never a Hive metastore's: catches DROP EXTERNAL DATABASE sent for a schema that can't have one")
    func dropping() {
        let spectrum = RedshiftExternalSchemaInfo(name: "spectrum", kindNumber: 1, databaseName: "spectrumdb")
        let hive = RedshiftExternalSchemaInfo(name: "hive_schema", kindNumber: 2, databaseName: "hive_db")
        let plain = RedshiftExternalSchemas.dropChange([spectrum])
        #expect(plain.statements == ["DROP SCHEMA spectrum"] && plain.runsAlone && !plain.isDestructive)
        #expect(plain.notes == ["Drops external schema spectrum. The tables in its source and their files stay where they are."])
        let all = RedshiftExternalSchemas.dropChange([spectrum], dropsExternalDatabase: true, cascade: true)
        #expect(all.statements == ["DROP SCHEMA spectrum DROP EXTERNAL DATABASE CASCADE"] && all.isDestructive)
        #expect(all.notes.last?.contains("Also drops database ‘spectrumdb’ from the data catalog") == true)
        #expect(RedshiftExternalSchemas.dropChange([spectrum], dropsExternalDatabase: true).statements == ["DROP SCHEMA spectrum DROP EXTERNAL DATABASE CASCADE"],
                "Redshift drops a data catalog database with tables only with CASCADE")
        #expect(RedshiftExternalSchemas.dropProblem([spectrum], dropsExternalDatabase: true) == nil)
        #expect(RedshiftExternalSchemas.dropProblem([hive], dropsExternalDatabase: true)?.contains("Hive metastore") == true)
        #expect(RedshiftExternalSchemas.dropProblem([hive], dropsExternalDatabase: false) == nil)
        #expect(RedshiftExternalSchemas.dropChange([spectrum, hive]).statements == ["DROP SCHEMA spectrum, hive_schema"])
    }
}
