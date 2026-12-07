#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up Amazon Redshift account holds, in one place, for every area's answers to read
/// (`SampleRedshiftAnswers.swift`, and each area's `SampleRedshift+<Area>.swift`):
/// - the provisioned cluster `pugshop` and the Serverless workgroup `pugshop`, on release 1.0.77467;
/// - databases: `dev` (the sample connections' own), `analytics`, and `marketing_share`, made from another namespace's
///   datashare;
/// - schemas: local ones, the external schema `spectrum` (from the AWS Glue Data Catalog) and the shared database's;
/// - tables (one whose primary key two rows share, and keyless ones), views (one of them late-binding), a materialized
///   view and external tables (one of them partitioned), with their distribution and sort keys, encodings, identity
///   columns, defaults, informational constraints, owners, comments, partitions and rows;
/// - a function and a stored procedure;
/// - users, groups and roles, and the privileges granted to them;
/// - datashares: one this namespace shares, one it's given with a database made from it, and one it's given without.
///
/// Names are in lower case, as Redshift keeps them. Checks count on what's here: add to it rather than change it.
nonisolated enum SampleRedshiftData {
    // MARK: The cluster and the workgroup

    /// The release `version()` ends with.
    static let version = "1.0.77467"
    /// What `version()` says.
    static let versionText = "PostgreSQL 8.0.2 on i686-pc-linux-gnu, compiled by GCC gcc (GCC) 3.4.2 20041017 (Red Hat 3.4.2-6.fc3), Redshift " + version
    /// The AWS account and Region the cluster and the workgroup are in.
    static let accountID = "123456789012"
    static let region = "us-west-2"
    /// The provisioned cluster: its identifier, node type and number of nodes.
    static let clusterIdentifier = "pugshop"
    static let nodeType = "ra3.xlplus"
    static let numberOfNodes = 2
    /// The Serverless workgroup, its namespace, and its base capacity in RPUs.
    static let workgroupName = "pugshop"
    static let namespaceName = "pugshop-ns"
    static let baseCapacity = 8
    /// The namespace's ID, which datashares name it by (a provisioned cluster has one too).
    static let namespaceID = "6b0f1a2c-3d4e-4f50-8a61-7b8c9d0e1f23"

    // MARK: Databases

    /// A made-up database.
    struct Database: Sendable {
        let name: String
        let owner: String
        /// "local", or "shared": made from another namespace's datashare (`datashare`), and read-only.
        var type = "local"
        var datashare: String?

        /// The database as a session lists it.
        var listed: RelationalDatabase { RelationalDatabase(name: name, owner: owner) }
    }

    static let databases: [Database] = [
        Database(name: "analytics", owner: "puggle"),
        Database(name: "dev", owner: "rdsdb"),
        Database(name: "marketing_share", owner: "puggle", type: "shared", datashare: "campaigns_share"),
    ]

    // MARK: Schemas

    /// A made-up schema.
    struct Schema: Sendable {
        let database: String
        let name: String
        var owner = "puggle"
        /// "local"; "external": Redshift Spectrum's, reading `externalDatabase` in the AWS Glue Data Catalog with
        /// `iamRole`; or "shared": a shared database's.
        var type = "local"
        var externalDatabase: String?
        var iamRole: String?
        var comment: String?
        /// `pg_catalog` and `information_schema`.
        var isSystem = false
    }

    static let schemas: [Schema] = [
        Schema(database: "dev", name: "public", owner: "rdsdb", comment: "Standard public schema"),
        Schema(database: "dev", name: "sales", comment: "Where the shop sells"),
        Schema(database: "dev", name: "spectrum", type: "external", externalDatabase: "pugshop_lake",
               iamRole: "arn:aws:iam::123456789012:role/pugshop-spectrum"),
        Schema(database: "dev", name: "information_schema", owner: "rdsdb", isSystem: true),
        Schema(database: "dev", name: "pg_catalog", owner: "rdsdb", isSystem: true),
        Schema(database: "analytics", name: "public", owner: "rdsdb", comment: "Standard public schema"),
        Schema(database: "analytics", name: "information_schema", owner: "rdsdb", isSystem: true),
        Schema(database: "analytics", name: "pg_catalog", owner: "rdsdb", isSystem: true),
        Schema(database: "marketing_share", name: "public", owner: "rdsdb", type: "shared"),
    ]

    // MARK: Tables and views

    /// What a made-up relation is.
    enum Kind: String, Sendable {
        case table
        case view
        /// A view made `WITH NO SCHEMA BINDING`: its names are looked up when it's read.
        case lateBindingView
        case materializedView
        /// Redshift Spectrum's: its rows are files in S3.
        case externalTable
    }

    /// A made-up column.
    struct Column: Sendable {
        let name: String
        /// The type as Redshift writes it: "integer", "character varying(100)".
        let type: String
        var nullable = true
        /// Its default, as Redshift writes it: "getdate()", "'open'::character varying".
        var defaultValue: String?
        /// `IDENTITY(seed, step)`'s seed and step: Redshift numbers the rows.
        var identity: String?
        /// Whether it's the table's distribution key.
        var distKey = false
        /// Its place in the sort key, from 1; 0 when it isn't in it.
        var sortKey = 0
        /// Its compression encoding: "az64", "lzo", "bytedict", "zstd" or "raw"; empty for views and external tables.
        var encoding = ""
        var comment: String?
        /// Its place among an external table's partition keys, from 1 (`PARTITIONED BY`, SVV_EXTERNAL_COLUMNS'
        /// `part_key`); 0 when it isn't one. A partition key's values are the partitions', not the files'.
        var partitionKey = 0

        /// How its values behave.
        var category: RelationalValueCategory { SampleRedshiftData.category(of: type) }
    }

    /// An informational constraint: Redshift keeps it and the planner trusts it, but it never checks the rows.
    struct Constraint: Sendable {
        enum Kind: String, Sendable {
            case primaryKey = "PRIMARY KEY"
            case unique = "UNIQUE"
            case foreignKey = "FOREIGN KEY"
        }

        let name: String
        let kind: Kind
        let columns: [String]
        /// A foreign key's table (`schema.name`), and its columns there.
        var references: String?
        var referencedColumns: [String] = []
    }

    /// One partition of a partitioned external table: its keys' values, in the keys' order, and the S3 folder its files are
    /// in (SVV_EXTERNAL_PARTITIONS).
    struct Partition: Sendable {
        let values: [String]
        let location: String
    }

    /// A made-up table or view, with its rows.
    struct Table: Sendable {
        let database: String
        let schema: String
        let name: String
        var kind = Kind.table
        var owner = "puggle"
        var comment: String?
        /// How its rows are spread over the slices, as SVV_TABLE_INFO writes it: "KEY(customer_id)", "EVEN", "ALL",
        /// "AUTO(EVEN)"; nil for views and external tables.
        var distStyle: String?
        /// "COMPOUND" or "INTERLEAVED" for a sort key of its own (its columns' `sortKey`), "AUTO" when Redshift chooses;
        /// nil for none.
        var sortKeyStyle: String?
        /// Whether snapshots keep it (`BACKUP YES`).
        var backup = true
        let columns: [Column]
        var constraints: [Constraint] = []
        /// A view's text, as `pg_get_viewdef` gives it; a materialized view's or late-binding view's CREATE.
        var viewText: String?
        /// An external table's files in S3, and their format.
        var location: String?
        var format: String?
        /// A partitioned external table's partitions, in order.
        var partitions: [Partition] = []
        let rows: [RelationalRow]

        var ref: RelationalObjectRef { RelationalObjectRef(database: database, schema: schema, name: name) }
        var isView: Bool { kind == .view || kind == .lateBindingView || kind == .materializedView }
    }

    static let tables: [Table] = [
        Table(database: "dev", schema: "public", name: "customers", comment: "Who buys from the shop", distStyle: "KEY(id)", sortKeyStyle: "COMPOUND",
              columns: [
                  Column(name: "id", type: "integer", nullable: false, identity: "1, 1", distKey: true, encoding: "az64"),
                  Column(name: "name", type: "character varying(100)", nullable: false, encoding: "lzo"),
                  Column(name: "email", type: "character varying(200)", encoding: "lzo", comment: "Where receipts go"),
                  Column(name: "city", type: "character varying(40)", encoding: "bytedict"),
                  Column(name: "created_at", type: "timestamp without time zone", defaultValue: "getdate()", sortKey: 1, encoding: "raw"),
              ],
              constraints: [
                  Constraint(name: "customers_pkey", kind: .primaryKey, columns: ["id"]),
                  Constraint(name: "customers_email_key", kind: .unique, columns: ["email"]),
              ],
              rows: [
                  ["1", "Biscuit", "biscuit@pugshop.example", "Portland", "2026-01-04 09:15:00"],
                  ["2", "Waffles", "waffles@pugshop.example", "Seattle", "2026-02-11 14:02:00"],
                  ["3", "Noodle", nil, "Portland", "2026-03-22 18:40:00"],
              ]),
        Table(database: "dev", schema: "public", name: "orders", distStyle: "KEY(customer_id)", sortKeyStyle: "COMPOUND",
              columns: [
                  Column(name: "id", type: "bigint", nullable: false, sortKey: 2, encoding: "az64"),
                  Column(name: "customer_id", type: "integer", nullable: false, distKey: true, encoding: "az64"),
                  Column(name: "total", type: "numeric(10,2)", encoding: "az64"),
                  Column(name: "status", type: "character varying(20)", defaultValue: "'open'::character varying", encoding: "lzo"),
                  Column(name: "placed_at", type: "timestamp without time zone", sortKey: 1, encoding: "raw"),
              ],
              constraints: [
                  Constraint(name: "orders_pkey", kind: .primaryKey, columns: ["id"]),
                  Constraint(name: "orders_customer_id_fkey", kind: .foreignKey, columns: ["customer_id"], references: "public.customers",
                             referencedColumns: ["id"]),
              ],
              rows: [
                  ["101", "1", "24.50", "open", "2026-03-01 10:00:00"],
                  ["102", "2", "8.00", "shipped", "2026-03-02 11:30:00"],
                  ["103", "1", "61.25", "open", "2026-03-04 16:45:00"],
              ]),
        // No key of any kind, and left out of snapshots.
        Table(database: "dev", schema: "public", name: "events", comment: "Clicks, kept without a key", distStyle: "AUTO(EVEN)", sortKeyStyle: "AUTO",
              backup: false,
              columns: [
                  Column(name: "at", type: "timestamp without time zone", encoding: "az64"),
                  Column(name: "kind", type: "character varying(40)", encoding: "lzo"),
                  Column(name: "payload", type: "super", encoding: "zstd"),
              ],
              rows: [
                  ["2026-03-01 10:00:00", "visit", #"{"page":"/treats"}"#],
                  ["2026-03-01 10:02:30", "cart", #"{"item":7}"#],
              ]),
        // A primary key two rows share: Redshift keeps the key without checking the rows, so a change to the row it names
        // would change both.
        Table(database: "dev", schema: "public", name: "duplicate_ids", comment: "Ids loaded twice", distStyle: "AUTO(ALL)", sortKeyStyle: "AUTO",
              columns: [
                  Column(name: "id", type: "integer", nullable: false, encoding: "az64"),
                  Column(name: "name", type: "character varying(20)", encoding: "lzo"),
              ],
              constraints: [Constraint(name: "duplicate_ids_pkey", kind: .primaryKey, columns: ["id"])],
              rows: [
                  ["1", "first"],
                  ["1", "second"],
                  ["2", "third"],
              ]),
        // No key, and every column compares exactly (no SUPER, spatial, HLLSKETCH, VARBYTE or floating-point values), so a
        // row is found by all of its values.
        Table(database: "dev", schema: "public", name: "plain_log", comment: "What happened in the shop", distStyle: "AUTO(ALL)", sortKeyStyle: "AUTO",
              columns: [
                  Column(name: "logged", type: "date", encoding: "az64"),
                  Column(name: "message", type: "character varying(100)", encoding: "lzo"),
                  Column(name: "level", type: "smallint", encoding: "az64"),
              ],
              rows: [
                  ["2026-03-01", "The shop opened", "1"],
                  ["2026-03-02", "A delivery came late", "2"],
                  ["2026-03-03", "The shop closed early", "1"],
              ]),
        Table(database: "dev", schema: "public", name: "open_orders", kind: .view,
              columns: [
                  Column(name: "id", type: "bigint"),
                  Column(name: "customer_id", type: "integer"),
                  Column(name: "total", type: "numeric(10,2)"),
              ],
              viewText: " SELECT orders.id, orders.customer_id, orders.total\n   FROM orders\n  WHERE orders.status::text = 'open'::character varying::text;",
              rows: [
                  ["101", "1", "24.50"],
                  ["103", "1", "61.25"],
              ]),
        Table(database: "dev", schema: "public", name: "recent_events", kind: .lateBindingView,
              columns: [
                  Column(name: "at", type: "timestamp without time zone"),
                  Column(name: "kind", type: "character varying(40)"),
              ],
              viewText: "create view public.recent_events as select at, kind from public.events with no schema binding;",
              rows: [
                  ["2026-03-01 10:00:00", "visit"],
                  ["2026-03-01 10:02:30", "cart"],
              ]),
        Table(database: "dev", schema: "public", name: "daily_totals", kind: .materializedView, distStyle: "AUTO(EVEN)",
              columns: [
                  Column(name: "day", type: "date", encoding: "az64"),
                  Column(name: "total", type: "numeric(38,2)", encoding: "az64"),
              ],
              viewText: "create materialized view daily_totals as select trunc(placed_at) as day, sum(total) as total from public.orders group by 1;",
              rows: [
                  ["2026-03-01", "24.50"],
                  ["2026-03-02", "8.00"],
                  ["2026-03-04", "61.25"],
              ]),
        Table(database: "dev", schema: "sales", name: "regions", distStyle: "ALL",
              columns: [
                  Column(name: "code", type: "character(2)", nullable: false, encoding: "raw"),
                  Column(name: "name", type: "character varying(40)", encoding: "lzo"),
              ],
              constraints: [Constraint(name: "regions_pkey", kind: .primaryKey, columns: ["code"])],
              rows: [
                  ["CA", "Canada"],
                  ["US", "United States"],
              ]),
        Table(database: "dev", schema: "spectrum", name: "clicks", kind: .externalTable,
              columns: [
                  Column(name: "at", type: "timestamp without time zone"),
                  Column(name: "page", type: "character varying(200)"),
                  Column(name: "visitor", type: "bigint"),
              ],
              location: "s3://pugshop-lake/clicks/", format: "PARQUET",
              rows: [
                  ["2026-03-01 10:00:00", "/treats", "7001"],
                  ["2026-03-01 10:05:00", "/toys", "7002"],
              ]),
        // Partitioned by the day: each day's files are in a folder of their own, and `day` comes from the partition, not the
        // files. The third folder's name is longer than the 128 characters a cut shows.
        Table(database: "dev", schema: "spectrum", name: "page_views", kind: .externalTable,
              columns: [
                  Column(name: "at", type: "timestamp without time zone"),
                  Column(name: "page", type: "character varying(200)"),
                  Column(name: "visitor", type: "bigint"),
                  Column(name: "day", type: "character(10)", partitionKey: 1),
              ],
              location: "s3://pugshop-lake/page_views/", format: "PARQUET",
              partitions: [
                  Partition(values: ["2026-03-01"], location: "s3://pugshop-lake/page_views/day=2026-03-01/"),
                  Partition(values: ["2026-03-02"], location: "s3://pugshop-lake/page_views/day=2026-03-02/"),
                  Partition(values: ["2026-03-03"],
                            location: "s3://pugshop-lake/page_views/backfill/2026/03/03/from-the-click-collector-that-ran-before-the-lake-moved-to-parquet-files/day=2026-03-03/"),
              ],
              rows: [
                  ["2026-03-01 10:00:00", "/treats", "7001", "2026-03-01"],
                  ["2026-03-03 09:30:00", "/toys", "7002", "2026-03-03"],
              ]),
        Table(database: "analytics", schema: "public", name: "visits", distStyle: "AUTO(KEY(id))", sortKeyStyle: "COMPOUND",
              columns: [
                  Column(name: "id", type: "bigint", nullable: false, distKey: true, encoding: "az64"),
                  Column(name: "page", type: "character varying(200)", encoding: "lzo"),
                  Column(name: "seen_at", type: "timestamp without time zone", sortKey: 1, encoding: "raw"),
              ],
              constraints: [Constraint(name: "visits_pkey", kind: .primaryKey, columns: ["id"])],
              rows: [
                  ["1", "/treats", "2026-03-01 10:00:00"],
                  ["2", "/toys", "2026-03-01 10:05:00"],
              ]),
        Table(database: "marketing_share", schema: "public", name: "campaigns",
              columns: [
                  Column(name: "id", type: "integer", nullable: false),
                  Column(name: "name", type: "character varying(80)"),
              ],
              rows: [
                  ["1", "Spring treats"],
              ]),
    ]

    // MARK: Functions and procedures

    /// A made-up function or stored procedure.
    struct Routine: Sendable {
        let database: String
        let schema: String
        let name: String
        var isProcedure = false
        /// Its arguments as SQL writes them: a SQL function's are types only ("numeric"), a procedure's are named.
        let arguments: String
        /// What a function returns; nil for a procedure.
        var returns: String?
        /// "sql", "plpythonu" or "plpgsql".
        let language: String
        /// "IMMUTABLE", "STABLE" or "VOLATILE" (a procedure's).
        var volatility = "VOLATILE"
        var owner = "puggle"
        /// What's between the `$$`s.
        let body: String
    }

    static let routines: [Routine] = [
        Routine(database: "dev", schema: "public", name: "with_tax", arguments: "numeric", returns: "numeric", language: "sql", volatility: "IMMUTABLE",
                body: "select $1 * 1.08"),
        Routine(database: "dev", schema: "public", name: "close_old_orders", isProcedure: true, arguments: "days integer", language: "plpgsql",
                body: "\nbegin\n  update public.orders set status = 'closed' where placed_at < getdate() - days;\nend;\n"),
    ]

    // MARK: Users, groups and roles

    /// A made-up user.
    struct User: Sendable {
        let name: String
        /// `usesysid`.
        let id: Int
        var isSuperuser = false
        var canCreateDatabases = false
        /// "UNLIMITED", or the most sessions it may have open.
        var connectionLimit = "UNLIMITED"
        /// When its password stops working; nil for never.
        var passwordExpires: String?
        /// Its SESSION TIMEOUT in seconds; nil for the cluster's.
        var sessionTimeout: Int?
        var groups: [String] = []
        var roles: [String] = []
        /// Redshift's own (`rdsdb`).
        var isSystem = false
    }

    static let users: [User] = [
        User(name: "rdsdb", id: 1, isSuperuser: true, canCreateDatabases: true, isSystem: true),
        User(name: "puggle", id: 100, isSuperuser: true, canCreateDatabases: true, roles: ["sys:dba"]),
        User(name: "analyst", id: 101, connectionLimit: "10", passwordExpires: "2027-01-01 00:00:00", groups: ["readers"], roles: ["reporting"]),
        User(name: "loader", id: 102, sessionTimeout: 3600, groups: ["etl"]),
        // Made by an IAM sign-in that asked for AutoCreate.
        User(name: "IAM:jane", id: 103, groups: ["readers"]),
    ]

    /// A made-up group; its members are the users that name it.
    struct Group: Sendable {
        let name: String
        /// `grosysid`.
        let id: Int

        var members: [String] { SampleRedshiftData.users.filter { $0.groups.contains(name) }.map(\.name) }
    }

    static let groups: [Group] = [
        Group(name: "etl", id: 101),
        Group(name: "readers", id: 100),
    ]

    /// A made-up role; it's granted to the users that name it, and to the roles in `grantedTo`.
    struct Role: Sendable {
        let name: String
        let id: Int
        var owner = "puggle"
        /// The roles it's granted to.
        var grantedTo: [String] = []
        /// Redshift's own (`sys:dba`, `sys:monitor`…).
        var isSystem = false

        var users: [String] { SampleRedshiftData.users.filter { $0.roles.contains(name) }.map(\.name) }
    }

    static let roles: [Role] = [
        Role(name: "auditing", id: 110_002, grantedTo: ["reporting"]),
        Role(name: "reporting", id: 110_001),
        Role(name: "sys:dba", id: 102, owner: "rdsdb", isSystem: true),
        Role(name: "sys:monitor", id: 105, owner: "rdsdb", isSystem: true),
    ]

    /// Who a privilege is granted to.
    enum Grantee: Sendable, Hashable {
        case user(String)
        case group(String)
        case role(String)
        /// PUBLIC: every user.
        case everyone
    }

    /// Privileges granted on a made-up object.
    struct Grant: Sendable {
        let database: String
        /// "database", "schema", "table" (views too), "function" or "procedure".
        let objectKind: String
        /// A database's or schema's name; a table's `schema.name`; a routine's `schema.name(argument types)`.
        let object: String
        let grantee: Grantee
        let privileges: [String]
        var withGrantOption = false
        var grantor = "puggle"
    }

    static let grants: [Grant] = [
        Grant(database: "dev", objectKind: "database", object: "dev", grantee: .everyone, privileges: ["TEMP"], grantor: "rdsdb"),
        Grant(database: "dev", objectKind: "schema", object: "public", grantee: .group("readers"), privileges: ["USAGE"]),
        Grant(database: "dev", objectKind: "schema", object: "sales", grantee: .user("analyst"), privileges: ["USAGE"], withGrantOption: true),
        Grant(database: "dev", objectKind: "table", object: "public.customers", grantee: .group("readers"), privileges: ["SELECT"]),
        Grant(database: "dev", objectKind: "table", object: "public.orders", grantee: .group("readers"), privileges: ["SELECT"]),
        Grant(database: "dev", objectKind: "table", object: "public.events", grantee: .group("etl"), privileges: ["INSERT", "SELECT"]),
        Grant(database: "dev", objectKind: "table", object: "public.open_orders", grantee: .role("reporting"), privileges: ["SELECT"]),
        Grant(database: "dev", objectKind: "function", object: "public.with_tax(numeric)", grantee: .everyone, privileges: ["EXECUTE"]),
    ]

    // MARK: Datashares

    /// Something a datashare holds: its kind ("schema", "table", "view", "function") and name (`schema.name`).
    struct DatashareObject: Sendable {
        let type: String
        let name: String
    }

    /// A made-up datashare.
    struct Datashare: Sendable {
        let name: String
        /// Whether this namespace shares it (outbound) or is given it (inbound).
        let isOutbound: Bool
        var owner = "puggle"
        /// The namespace and account that share it.
        let producerNamespace: String
        let producerAccount: String
        let objects: [DatashareObject]
        /// Who an outbound datashare is shared with: "namespace <id>" or "account <id>".
        var consumers: [String] = []
        var isPubliclyAccessible = false
        /// The database made from an inbound datashare.
        var database: String?
    }

    static let datashares: [Datashare] = [
        Datashare(name: "orders_share", isOutbound: true, producerNamespace: namespaceID, producerAccount: accountID,
                  objects: [DatashareObject(type: "schema", name: "public"), DatashareObject(type: "table", name: "public.customers"),
                            DatashareObject(type: "table", name: "public.orders")],
                  consumers: ["namespace 0f9e8d7c-6b5a-4f3e-9d2c-1b0a9f8e7d6c"]),
        Datashare(name: "campaigns_share", isOutbound: false, owner: "", producerNamespace: "a1b2c3d4-5e6f-4a7b-8c9d-0e1f2a3b4c5d",
                  producerAccount: "210987654321",
                  objects: [DatashareObject(type: "schema", name: "public"), DatashareObject(type: "table", name: "public.campaigns")],
                  database: "marketing_share"),
        // Given to this namespace, with no database made from it yet.
        Datashare(name: "pricing_share", isOutbound: false, owner: "", producerNamespace: "c3d4e5f6-a7b8-4c9d-8e0f-1a2b3c4d5e6f",
                  producerAccount: "345678901234",
                  objects: [DatashareObject(type: "schema", name: "public"), DatashareObject(type: "table", name: "public.prices")]),
    ]

    // MARK: Looking things up

    /// A database by name.
    static func database(_ name: String) -> Database? {
        databases.first { $0.name == name }
    }

    /// The schemas of a database, the system's last.
    static func schemas(in database: String) -> [Schema] {
        schemas.filter { $0.database == database }
    }

    /// The tables and views of a schema.
    static func tables(in schema: String, database: String) -> [Table] {
        tables.filter { $0.database == database && $0.schema == schema }
    }

    /// Redshift's error for a database that isn't there.
    static func missingDatabase(_ name: String) -> RelationalStatementError? {
        guard database(name) == nil else { return nil }
        return RelationalStatementError(RelationalMessage(severity: .error, code: "3D000", message: "database \"\(name)\" does not exist"))
    }
}
#endif
