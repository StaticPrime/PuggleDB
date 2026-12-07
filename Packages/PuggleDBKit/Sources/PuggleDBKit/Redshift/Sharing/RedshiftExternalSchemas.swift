import Foundation

/// Where an external schema's tables come from: the words after FROM in CREATE EXTERNAL SCHEMA
/// (dg/r_CREATE_EXTERNAL_SCHEMA.html).
public enum RedshiftExternalSchemaSource: String, CaseIterable, Hashable, Sendable, Identifiable {
    /// A database in the AWS Glue Data Catalog (or Athena's), whose tables Redshift Spectrum reads from Amazon S3.
    case dataCatalog
    /// A database in a Hive metastore.
    case hiveMetastore
    /// A federated query to an Amazon RDS or Aurora PostgreSQL database.
    case postgres
    /// A federated query to an Amazon RDS or Aurora MySQL database.
    case mysql
    /// Amazon Kinesis Data Streams, for streaming ingestion.
    case kinesis
    /// An Amazon MSK cluster, for streaming ingestion.
    case msk
    /// A Kafka cluster reached by its brokers, for streaming ingestion.
    case kafka
    /// Another Redshift database on the same cluster or namespace, or one made from a datashare.
    case redshift

    public var id: String { rawValue }

    /// The words after FROM.
    public var keyword: String {
        switch self {
        case .dataCatalog: "DATA CATALOG"
        case .hiveMetastore: "HIVE METASTORE"
        case .postgres: "POSTGRES"
        case .mysql: "MYSQL"
        case .kinesis: "KINESIS"
        case .msk: "MSK"
        case .kafka: "KAFKA"
        case .redshift: "REDSHIFT"
        }
    }

    /// What the form calls it.
    public var title: String {
        switch self {
        case .dataCatalog: "AWS Glue Data Catalog"
        case .hiveMetastore: "Hive metastore"
        case .postgres: "PostgreSQL database (federated query)"
        case .mysql: "MySQL database (federated query)"
        case .kinesis: "Amazon Kinesis Data Streams"
        case .msk: "Amazon MSK cluster"
        case .kafka: "Kafka cluster"
        case .redshift: "Redshift database"
        }
    }

    /// The source SVV_EXTERNAL_SCHEMAS's `eskind` names: 1 a data catalog, 2 a Hive metastore, 3 PostgreSQL, 4 a local
    /// Redshift database, 5 a remote one, 8 MySQL, 9 Kinesis, 10 Amazon MSK or Kafka (dg/r_SVV_EXTERNAL_SCHEMAS.html).
    /// Nil for 6 (Redshift's own system tables) and kinds Redshift adds later.
    public init?(kindNumber: Int) {
        switch kindNumber {
        case 1: self = .dataCatalog
        case 2: self = .hiveMetastore
        case 3: self = .postgres
        case 4, 5: self = .redshift
        case 8: self = .mysql
        case 9: self = .kinesis
        case 10: self = .msk
        default: return nil
        }
    }

    /// What the form asks for with it.
    public var fields: [RedshiftExternalSchemaField] {
        switch self {
        case .dataCatalog: [.database, .region, .iamRole, .catalogRole, .createExternalDatabase, .catalogID]
        case .hiveMetastore: [.database, .uri, .port, .iamRole]
        case .postgres: [.database, .schema, .uri, .port, .iamRole, .secretARN]
        case .mysql: [.database, .uri, .port, .iamRole, .secretARN]
        case .kinesis: [.iamRole]
        case .msk: [.iamRole, .authentication, .certificateARN, .secretARN, .uri, .clusterARN]
        case .kafka: [.iamRole, .uri, .authentication, .certificateARN, .secretARN]
        case .redshift: [.database, .schema]
        }
    }

    /// The port it uses when none is given: 9083 for a Hive metastore, 5432 for PostgreSQL, 3306 for MySQL.
    public var defaultPort: Int? {
        switch self {
        case .hiveMetastore: 9083
        case .postgres: 5432
        case .mysql: 3306
        default: nil
        }
    }

    /// It's a stream: its tables are made as materialized views on a stream or topic.
    public var isStream: Bool {
        [.kinesis, .msk, .kafka].contains(self)
    }
}

/// What CREATE EXTERNAL SCHEMA may be given, for the form to show the ones a source takes.
public enum RedshiftExternalSchemaField: String, CaseIterable, Hashable, Sendable {
    case database, schema, region, uri, port, iamRole, catalogRole, secretARN, authentication, certificateARN, clusterARN, createExternalDatabase,
         catalogID
}

/// How Redshift signs in to an Amazon MSK or Kafka cluster for streaming ingestion: `AUTHENTICATION none | iam | mtls`.
public enum RedshiftExternalSchemaAuthentication: String, CaseIterable, Hashable, Sendable, Identifiable {
    /// No sign-in.
    case none
    /// IAM, with the schema's IAM role (Amazon MSK only).
    case iam
    /// Mutual TLS, with a certificate in AWS Certificate Manager (`AUTHENTICATION_ARN`) or in AWS Secrets Manager
    /// (`SECRET_ARN`).
    case mtls

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: "None"
        case .iam: "IAM"
        case .mtls: "Mutual TLS"
        }
    }
}

/// The IAM role Redshift takes on to reach an external schema's source (`IAM_ROLE`), or its data catalog
/// (`CATALOG_ROLE`).
public enum RedshiftExternalSchemaRole: Hashable, Sendable {
    /// `default`: the role set as the cluster's or namespace's default.
    case clusterDefault
    /// `'SESSION'`: the federated identity the session signed in with (DATA CATALOG only).
    case session
    /// Roles by their ARNs: one, or several chained, each taking on the next, up to 10.
    case chain([String])

    /// The most roles a chain may have (dg/r_CREATE_EXTERNAL_SCHEMA.html).
    public static let maxChainedRoles = 10

    /// A role or chained roles typed as ARNs, separated by commas, spaces or lines.
    public static func roles(_ text: String) -> Self {
        .chain(text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init))
    }

    /// As SQL writes it: `default`, `'SESSION'`, or the ARNs in one literal, joined by commas without spaces.
    public var sql: String {
        switch self {
        case .clusterDefault: "default"
        case .session: RedshiftLiterals.string("SESSION")
        case .chain(let arns): RedshiftLiterals.string(arns.joined(separator: ","))
        }
    }

    /// What the review calls it.
    public var description: String {
        switch self {
        case .clusterDefault: "the default IAM role"
        case .session: "the session’s own identity"
        case .chain(let arns): arns.count == 1 ? "IAM role \(arns[0])" : "IAM roles \(arns.joined(separator: ", ")), chained"
        }
    }

    /// The role as SVV_EXTERNAL_SCHEMAS's options give it (`IAM_ROLE`, `CATALOG_ROLE`); nil for none.
    public init?(option text: String?) {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        switch text.lowercased() {
        case "default": self = .clusterDefault
        case "session": self = .session
        default: self = .roles(text)
        }
    }

    /// Why it can't be used, in a sentence; nil when it can. `role` names the clause ("IAM_ROLE").
    func problem(_ role: String, allowsDefault: Bool, allowsSession: Bool) -> String? {
        switch self {
        case .clusterDefault:
            return allowsDefault ? nil : "\(role) can’t be the default role here: give a role’s ARN."
        case .session:
            return allowsSession ? nil : "\(role) can be 'SESSION' only for an AWS Glue Data Catalog schema."
        case .chain(let arns):
            if arns.isEmpty { return "Type the ARN of the IAM role for \(role)." }
            if arns.count > Self.maxChainedRoles { return "\(role) chains at most \(Self.maxChainedRoles) roles." }
            if let bad = arns.first(where: { !RedshiftSharingARN.isRole($0) }) {
                return "“\(bad)” isn’t an IAM role’s ARN: arn:aws:iam::123456789012:role/name."
            }
            return nil
        }
    }
}

/// Checks of the ARNs and other AWS names the sharing tools write, so a typo is caught before Redshift is asked.
enum RedshiftSharingARN {
    /// An ARN of `service` (`arn:aws:iam::123456789012:role/name`): six parts, the account 12 digits (or none, where the
    /// service has none), with no spaces, quotes or commas.
    static func isARN(_ text: String, service: String) -> Bool {
        let parts = text.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
        guard parts.count == 6, parts[0] == "arn", parts[1].hasPrefix("aws"), parts[2] == service,
              parts[4].isEmpty || isAccount(String(parts[4])), !parts[5].isEmpty else { return false }
        return !text.contains { $0.isWhitespace || $0 == "," || $0 == "'" || $0 == "\"" }
    }

    /// An IAM role's ARN: `arn:aws:iam::123456789012:role/name` (a path before the name allowed).
    static func isRole(_ text: String) -> Bool {
        guard isARN(text, service: "iam") else { return false }
        let parts = text.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
        return parts[3].isEmpty && isAccount(String(parts[4])) && parts[5].hasPrefix("role/") && parts[5].count > "role/".count
    }

    /// An AWS account's number: 12 digits.
    static func isAccount(_ text: String) -> Bool {
        text.utf8.count == 12 && text.utf8.allSatisfy { (48...57).contains($0) }
    }

    /// An AWS Region's name: `us-west-2`, `us-gov-west-1`, `cn-north-1`.
    static func isRegion(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count >= 3, let last = parts.last, !last.isEmpty, last.utf8.allSatisfy({ (48...57).contains($0) }) else { return false }
        return parts.dropLast().allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (97...122).contains($0) } }
    }

    /// A namespace's GUID, as Redshift writes it: `13b8833d-17c6-4f16-8fe4-1a018f5ed00d`.
    static func isNamespace(_ text: String) -> Bool {
        let groups = text.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return groups.allSatisfy { $0.unicodeScalars.allSatisfy { $0.properties.isASCIIHexDigit } }
    }
}

// MARK: Creating

/// An external schema to make: CREATE EXTERNAL SCHEMA, with the clauses its source takes, in the order AWS writes them
/// (dg/r_CREATE_EXTERNAL_SCHEMA.html, dg/materialized-view-streaming-ingestion-getting-started-MSK.html).
public struct RedshiftExternalSchemaDraft: Hashable, Sendable {
    /// The schema's name, as typed; it's made folded as Redshift keeps it (`RedshiftSharingNames.newName`).
    public var name: String
    public var source: RedshiftExternalSchemaSource
    /// Nothing happens when a schema of that name is there already.
    public var ifNotExists = false
    /// The database in the source: the data catalog's or Hive metastore's database, the federated database, or the
    /// Redshift database.
    public var database = ""
    /// The schema in a PostgreSQL or Redshift database; "" for `public`.
    public var schema = ""
    /// The AWS Region of a data catalog in another Region; "" for the cluster's own.
    public var region = ""
    /// A Hive metastore's or federated database's host, without a protocol, or a Kafka cluster's brokers
    /// (`host:port,host:port`).
    public var uri = ""
    /// The port, when it isn't the source's default.
    public var port: Int?
    /// The role Redshift takes on to reach the source; nil writes none (a stream signed in to with no authentication).
    public var iamRole: RedshiftExternalSchemaRole? = .clusterDefault
    /// The role for the data catalog when it isn't `iamRole`.
    public var catalogRole: RedshiftExternalSchemaRole?
    /// The AWS Secrets Manager secret with a federated database's user and password, or a stream's mTLS certificate.
    public var secretARN = ""
    /// How Redshift signs in to an Amazon MSK or Kafka cluster.
    public var authentication = RedshiftExternalSchemaAuthentication.none
    /// The AWS Certificate Manager certificate for mutual TLS (`AUTHENTICATION_ARN`).
    public var certificateARN = ""
    /// An Amazon MSK cluster's ARN, in place of its brokers (`CLUSTER_ARN`, kept for older schemas).
    public var clusterARN = ""
    /// Makes the data catalog's database when it isn't there (`CREATE EXTERNAL DATABASE IF NOT EXISTS`).
    public var createsExternalDatabase = false
    /// The AWS account whose data catalog has the database, with a 'SESSION' catalog role.
    public var catalogID = ""

    public init(name: String = "", source: RedshiftExternalSchemaSource = .dataCatalog) {
        self.name = name
        self.source = source
        iamRole = source == .redshift ? nil : .clusterDefault
    }

    /// The schema's name as Redshift keeps it.
    public func storedName(dialect: RedshiftDialect = RedshiftDialect()) -> String {
        RedshiftSharingNames.newName(name, dialect: dialect)
    }

    private func has(_ field: RedshiftExternalSchemaField) -> Bool {
        source.fields.contains(field)
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The role that reaches the catalog when CATALOG_ROLE isn't given is the IAM role.
    private var effectiveCatalogRole: RedshiftExternalSchemaRole? { catalogRole ?? iamRole }

    /// Why it can't be made yet, in a sentence; nil when it can.
    public func problem() -> String? {
        if let problem = RedshiftSharingNames.problem(name, naming: "the external schema") { return problem }
        let database = Self.trimmed(database), uri = Self.trimmed(uri)
        if has(.database), database.isEmpty {
            switch source {
            case .redshift: return "Type the name of the Redshift database the schema refers to."
            case .postgres, .mysql: return "Type the name of the database the federated queries read."
            default: return "Type the name of the database in the \(source == .hiveMetastore ? "Hive metastore" : "data catalog")."
            }
        }
        if has(.region), !Self.trimmed(region).isEmpty, !RedshiftSharingARN.isRegion(Self.trimmed(region)) {
            return "“\(Self.trimmed(region))” isn’t an AWS Region: us-west-2, eu-central-1…"
        }
        switch source {
        case .hiveMetastore, .postgres, .mysql:
            if uri.isEmpty { return "Type the host name of the \(source == .hiveMetastore ? "Hive metastore" : "database")." }
            if uri.contains("://") { return "Type the host name alone, without http:// or the like." }
            if uri.contains(where: \.isWhitespace) { return "The host name has a space in it." }
        case .kafka:
            if uri.isEmpty { return "Type the cluster’s bootstrap brokers: host:port, separated by commas." }
        case .msk:
            let cluster = Self.trimmed(clusterARN)
            if uri.isEmpty, cluster.isEmpty { return "Type the cluster’s bootstrap brokers, or its ARN." }
            if !uri.isEmpty, !cluster.isEmpty { return "Give the cluster’s brokers or its ARN, not both." }
            if !cluster.isEmpty, !RedshiftSharingARN.isARN(cluster, service: "kafka") {
                return "“\(cluster)” isn’t an Amazon MSK cluster’s ARN: arn:aws:kafka:region:account:cluster/…"
            }
        default:
            break
        }
        if has(.port), let port, !(1...65535).contains(port) { return "The port is a number from 1 to 65535." }
        if let problem = roleProblem() { return problem }
        if has(.secretARN), [.postgres, .mysql].contains(source) {
            let secret = Self.trimmed(secretARN)
            if secret.isEmpty { return "Choose the AWS Secrets Manager secret with the database’s user name and password: type its ARN." }
            if !RedshiftSharingARN.isARN(secret, service: "secretsmanager") { return "“\(secret)” isn’t a secret’s ARN: arn:aws:secretsmanager:region:account:secret:name." }
        }
        if [.msk, .kafka].contains(source) {
            let certificate = Self.trimmed(certificateARN), secret = Self.trimmed(secretARN)
            switch authentication {
            case .mtls:
                if certificate.isEmpty, secret.isEmpty { return "Mutual TLS needs a certificate: type its ARN in AWS Certificate Manager or AWS Secrets Manager." }
                if !certificate.isEmpty, !secret.isEmpty { return "Give the certificate’s ARN in AWS Certificate Manager or in AWS Secrets Manager, not both." }
                if !certificate.isEmpty, !RedshiftSharingARN.isARN(certificate, service: "acm") { return "“\(certificate)” isn’t a certificate’s ARN: arn:aws:acm:region:account:certificate/…" }
                if !secret.isEmpty, !RedshiftSharingARN.isARN(secret, service: "secretsmanager") { return "“\(secret)” isn’t a secret’s ARN: arn:aws:secretsmanager:region:account:secret:name." }
            case .iam:
                if source == .kafka { return "IAM sign-in works only with Amazon MSK: choose Amazon MSK cluster, or mutual TLS or none." }
                fallthrough
            case .none:
                if !certificate.isEmpty || !secret.isEmpty { return "A certificate is used only with mutual TLS." }
            }
        }
        if has(.catalogID), !Self.trimmed(catalogID).isEmpty {
            if !RedshiftSharingARN.isAccount(Self.trimmed(catalogID)) { return "The catalog’s account is a 12-digit AWS account number." }
            if effectiveCatalogRole != .session { return "A catalog in another account is reached only with the 'SESSION' catalog role." }
        }
        return nil
    }

    private func roleProblem() -> String? {
        guard has(.iamRole) else { return nil }
        switch source {
        case .msk, .kafka:
            if iamRole == nil {
                return authentication == .none ? nil : "Signing in with \(authentication.title) needs an IAM role that can reach the cluster."
            }
        default:
            if iamRole == nil { return "Choose the IAM role Redshift uses to reach the \(source == .kinesis ? "streams" : "source")." }
        }
        if let problem = iamRole?.problem("IAM_ROLE", allowsDefault: true, allowsSession: source == .dataCatalog) { return problem }
        if has(.catalogRole), let problem = catalogRole?.problem("CATALOG_ROLE", allowsDefault: false, allowsSession: true) { return problem }
        return nil
    }

    /// CREATE EXTERNAL SCHEMA, a clause a line.
    public func createSQL(dialect: RedshiftDialect = RedshiftDialect()) -> String {
        let literal = RedshiftLiterals.string
        let database = Self.trimmed(database), schema = Self.trimmed(schema), region = Self.trimmed(region), uri = Self.trimmed(uri)
        var lines = ["CREATE EXTERNAL SCHEMA " + (ifNotExists ? "IF NOT EXISTS " : "") + RedshiftSharingNames.quoted(storedName(dialect: dialect), dialect: dialect),
                     "FROM " + source.keyword]
        var uriClause: String { "URI " + literal(uri) + (port.map { " PORT \($0)" } ?? "") }
        var iamClause: String? { iamRole.map { "IAM_ROLE " + $0.sql } }
        var certificateClause: String? {
            guard authentication == .mtls else { return nil }
            if !Self.trimmed(certificateARN).isEmpty { return "AUTHENTICATION_ARN " + literal(Self.trimmed(certificateARN)) }
            if !Self.trimmed(secretARN).isEmpty { return "SECRET_ARN " + literal(Self.trimmed(secretARN)) }
            return nil
        }
        switch source {
        case .dataCatalog:
            lines.append("DATABASE " + literal(database))
            if !region.isEmpty { lines.append("REGION " + literal(region)) }
            iamClause.map { lines.append($0) }
            if let catalogRole { lines.append("CATALOG_ROLE " + catalogRole.sql) }
            if createsExternalDatabase { lines.append("CREATE EXTERNAL DATABASE IF NOT EXISTS") }
            if !Self.trimmed(catalogID).isEmpty { lines.append("CATALOG_ID " + literal(Self.trimmed(catalogID))) }
        case .hiveMetastore:
            lines.append("DATABASE " + literal(database))
            lines.append(uriClause)
            iamClause.map { lines.append($0) }
        case .postgres, .mysql:
            lines.append("DATABASE " + literal(database) + (source == .postgres && !schema.isEmpty ? " SCHEMA " + literal(schema) : ""))
            lines.append(uriClause)
            iamClause.map { lines.append($0) }
            lines.append("SECRET_ARN " + literal(Self.trimmed(secretARN)))
        case .kinesis:
            iamClause.map { lines.append($0) }
        case .msk:
            iamClause.map { lines.append($0) }
            lines.append("AUTHENTICATION " + authentication.rawValue)
            certificateClause.map { lines.append($0) }
            if !uri.isEmpty { lines.append("URI " + literal(uri)) } else { lines.append("CLUSTER_ARN " + literal(Self.trimmed(clusterARN))) }
        case .kafka:
            iamClause.map { lines.append($0) }
            lines.append("URI " + literal(uri))
            lines.append("AUTHENTICATION " + authentication.rawValue)
            certificateClause.map { lines.append($0) }
        case .redshift:
            lines.append("DATABASE " + literal(database) + (schema.isEmpty ? "" : " SCHEMA " + literal(schema)))
        }
        return lines.enumerated().map { $0.offset == 0 ? $0.element : "  " + $0.element }.joined(separator: "\n")
    }

    /// The change that makes it, with what the schema will read and how.
    public func createChange(dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        let name = storedName(dialect: dialect)
        let database = Self.trimmed(database), uri = Self.trimmed(uri)
        var notes: [String] = []
        switch source {
        case .dataCatalog:
            notes.append("Schema \(name) shows the tables of database ‘\(database)’ in the AWS Glue Data Catalog\(region.isEmpty ? "" : " in \(Self.trimmed(region))"); Redshift Spectrum reads their files in Amazon S3.")
            if createsExternalDatabase { notes.append("Database ‘\(database)’ is made in the data catalog if it isn’t there.") }
        case .hiveMetastore:
            notes.append("Schema \(name) shows the tables of database ‘\(database)’ in the Hive metastore at \(uri):\(port ?? source.defaultPort ?? 9083).")
        case .postgres, .mysql:
            let place = source == .postgres ? "schema ‘\(schema.isEmpty ? "public" : Self.trimmed(schema))’ of database ‘\(database)’" : "database ‘\(database)’"
            notes.append("Queries on schema \(name) read \(place) at \(uri):\(port ?? source.defaultPort ?? 0) as they run, signing in with the user and password in the secret.")
        case .kinesis, .msk, .kafka:
            notes.append("Schema \(name) shows the \(source == .kinesis ? "streams" : "cluster’s topics"); make a materialized view on one to load it into Redshift.")
        case .redshift:
            notes.append("Schema \(name) refers to schema ‘\(schema.isEmpty ? "public" : Self.trimmed(schema))’ of Redshift database ‘\(database)’.")
        }
        if let iamRole, source != .redshift { notes.append("Redshift reaches it with \(iamRole.description).") }
        notes.append("You own the schema; others need USAGE on it to read its tables.")
        return RedshiftSharingChange(statements: [createSQL(dialect: dialect)], runsAlone: true, notes: notes)
    }
}

// MARK: Reading

/// An external schema, as SVV_EXTERNAL_SCHEMAS gives it (dg/r_SVV_EXTERNAL_SCHEMAS.html).
public struct RedshiftExternalSchemaInfo: Hashable, Sendable, Identifiable {
    public var name: String
    /// The schema's object ID.
    public var oid: Int?
    /// SVV_EXTERNAL_SCHEMAS's `eskind`.
    public var kindNumber: Int
    /// The user ID of its owner.
    public var ownerID: Int?
    /// The database in its source.
    public var databaseName: String
    /// Its options, by name (`IAM_ROLE`, `URI`, `PORT`, `SECRET_ARN`…), as `esoptions` keeps them.
    public var options: [String: String]

    public var id: String { name }

    public init(name: String, oid: Int? = nil, kindNumber: Int, ownerID: Int? = nil, databaseName: String = "", options: [String: String] = [:]) {
        self.name = name
        self.oid = oid
        self.kindNumber = kindNumber
        self.ownerID = ownerID
        self.databaseName = databaseName
        self.options = options
    }

    /// Where its tables come from; nil for Redshift's own system tables and kinds Redshift adds later.
    public var source: RedshiftExternalSchemaSource? { RedshiftExternalSchemaSource(kindNumber: kindNumber) }

    /// What its kind is called.
    public var kindTitle: String {
        switch kindNumber {
        case 4: "Local Redshift database"
        case 5: "Remote Redshift database"
        case 6: "System tables"
        default: source?.title ?? "Kind \(kindNumber)"
        }
    }

    /// Its IAM role, as its options give it.
    public var iamRole: RedshiftExternalSchemaRole? { RedshiftExternalSchemaRole(option: options.first { $0.key.uppercased() == "IAM_ROLE" }?.value) }

    /// Its options in name order, for showing.
    public var sortedOptions: [(name: String, value: String)] {
        options.sorted { RedshiftSharingNames.precedes($0.key, $1.key) }.map { (name: $0.key, value: $0.value) }
    }
}

/// A database in an external data catalog or Hive metastore, as SVV_EXTERNAL_DATABASES gives it
/// (dg/r_SVV_EXTERNAL_DATABASES.html).
public struct RedshiftExternalDatabaseInfo: Hashable, Sendable, Identifiable {
    public var name: String
    /// 1 for a data catalog, 2 for a Hive metastore.
    public var kindNumber: Int
    public var location: String
    public var options: [String: String]
    public var parameters: [String: String]

    public var id: String { "\(kindNumber):\(name)" }

    public init(name: String, kindNumber: Int, location: String = "", options: [String: String] = [:], parameters: [String: String] = [:]) {
        self.name = name
        self.kindNumber = kindNumber
        self.location = location
        self.options = options
        self.parameters = parameters
    }

    public var source: RedshiftExternalSchemaSource? { RedshiftExternalSchemaSource(kindNumber: kindNumber) }
}

/// External schemas: reading them, and dropping them.
public enum RedshiftExternalSchemas {
    /// Every external schema in the database the user can see. Only a superuser sees every one; others see the ones they
    /// own or have USAGE on.
    public static let listSQL = "SELECT * FROM svv_external_schemas ORDER BY schemaname"

    /// The databases of the external data catalogs and Hive metastores the database's external schemas use.
    public static let databasesSQL = "SELECT * FROM svv_external_databases ORDER BY databasename"

    /// SVV_EXTERNAL_SCHEMAS's rows, in name order.
    public static func schemas(from result: RelationalResult) -> [RedshiftExternalSchemaInfo] {
        RedshiftSharingRow.rows(of: result).compactMap { row in
            let name = row.text("schemaname")
            guard !name.isEmpty else { return nil }
            return RedshiftExternalSchemaInfo(name: name, oid: row.int("esoid"), kindNumber: row.int("eskind") ?? 0, ownerID: row.int("esowner"),
                                              databaseName: row.text("databasename"), options: RedshiftSharingJSON.object(row.text("esoptions")))
        }.sorted { RedshiftSharingNames.precedes($0.name, $1.name) }
    }

    /// SVV_EXTERNAL_DATABASES's rows, in name order.
    public static func databases(from result: RelationalResult) -> [RedshiftExternalDatabaseInfo] {
        RedshiftSharingRow.rows(of: result).compactMap { row in
            let name = row.text("databasename")
            guard !name.isEmpty else { return nil }
            return RedshiftExternalDatabaseInfo(name: name, kindNumber: row.int("eskind") ?? 0, location: row.text("location"),
                                                options: RedshiftSharingJSON.object(row.text("esoptions")),
                                                parameters: RedshiftSharingJSON.object(row.text("parameters")))
        }.sorted { RedshiftSharingNames.precedes($0.name, $1.name) }
    }

    // MARK: Dropping

    /// Why the schemas can't be dropped as asked, in a sentence; nil when they can. A Hive metastore's database can't be
    /// dropped from Redshift (dg/r_DROP_SCHEMA.html).
    public static func dropProblem(_ schemas: [RedshiftExternalSchemaInfo], dropsExternalDatabase: Bool) -> String? {
        if schemas.isEmpty { return "Choose the external schemas to drop." }
        guard dropsExternalDatabase else { return nil }
        if let hive = schemas.first(where: { $0.source == .hiveMetastore }) {
            return "\(hive.name)’s database is in a Hive metastore, which Redshift can’t drop it from: drop the schema alone."
        }
        if let other = schemas.first(where: { $0.source != .dataCatalog }) {
            return "\(other.name) isn’t an AWS Glue Data Catalog schema, so it has no external database to drop."
        }
        return nil
    }

    /// DROP SCHEMA for external schemas, with the data catalog's databases too when asked (`DROP EXTERNAL DATABASE`, which
    /// drops each database and its tables for every external schema that uses it), and with what's in them (`CASCADE`).
    /// CASCADE always goes with DROP EXTERNAL DATABASE: Redshift drops a database with tables in it only with CASCADE
    /// (dg/r_DROP_SCHEMA.html).
    public static func dropChange(_ schemas: [RedshiftExternalSchemaInfo], dropsExternalDatabase: Bool = false, cascade: Bool = false,
                                  dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        let names = schemas.map(\.name)
        let cascade = cascade || dropsExternalDatabase
        let sql = "DROP SCHEMA " + names.map { RedshiftSharingNames.quoted($0, dialect: dialect) }.joined(separator: ", ")
            + (dropsExternalDatabase ? " DROP EXTERNAL DATABASE" : "") + (cascade ? " CASCADE" : "")
        var notes = [(names.count == 1 ? "Drops external schema \(names[0])" : "Drops external schemas \(names.joined(separator: ", "))")
            + (dropsExternalDatabase ? "." : ". The tables in its source and their files stay where they are.")]
        if cascade { notes.append("Whatever Redshift keeps in \(names.count == 1 ? "it" : "them") goes too: views and materialized views on \(names.count == 1 ? "its" : "their") tables.") }
        if dropsExternalDatabase {
            let databases = Array(Set(schemas.map(\.databaseName).filter { !$0.isEmpty })).sorted()
            notes.append("Also drops \(databases.count == 1 ? "database ‘\(databases[0])’" : "databases " + databases.map { "‘\($0)’" }.joined(separator: ", ")) from the data catalog, with every table in \(databases.count == 1 ? "it" : "them"), for every external schema that uses \(databases.count == 1 ? "it" : "them"). Their files in Amazon S3 stay. This can’t be undone.")
        }
        return RedshiftSharingChange(statements: [sql], runsAlone: true, notes: notes, isDestructive: dropsExternalDatabase || cascade)
    }
}
