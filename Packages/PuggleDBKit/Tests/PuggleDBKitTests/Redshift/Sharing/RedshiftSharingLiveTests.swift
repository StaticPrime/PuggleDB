import Foundation
import Testing
@testable import PuggleDBKit

/// The Sharing area against the local Redshift stand-in, through the real connector: this namespace's GUID; the
/// SVV_EXTERNAL_* reads; a datashare made, filled, granted, read back from SVV_DATASHARES, SHOW DATASHARES,
/// SVV_DATASHARE_OBJECTS, DESC DATASHARE and SVV_DATASHARE_CONSUMERS, changed, revoked and dropped, each change sent as
/// the app sends it; who sees a datashare; the cluster's datashare seen from the workgroup; an external schema over
/// another database of the cluster; and an external table's properties and file format set. The stand-in keeps an AWS
/// Glue Data Catalog schema and its tables as records, reaching neither AWS Glue nor Amazon S3: what Redshift does with
/// the catalog and the files needs a real account. Every name has a random suffix, and each test drops what it made.
/// Runs only through rs-run.sh (`RedshiftLive`).
@Suite("Live: Redshift sharing", .serialized, .enabled(if: RedshiftLive.isAvailable), .timeLimit(.minutes(3)))
struct RedshiftSharingLiveTests {
    /// A session signed in to the stand-in's cluster, or its workgroup, as `user`, over TLS checked against the run's CA.
    static func session(user: String = "puggle_admin", serverless: Bool = false) async throws -> any RedshiftSession {
        let parts = try #require(RedshiftLive.parts(of: serverless ? RedshiftLive.serverlessURL : RedshiftLive.url))
        let ca = try #require(RedshiftLive.caPEM)
        let profile = RedshiftProfile(name: "Live sharing", deployment: serverless ? .serverless : .provisioned, host: parts.host, port: parts.port,
                                      database: parts.database, user: user, authentication: .password,
                                      tls: TLSSettings(caCertificate: CACertificate(fileName: "standin-ca.pem", pem: ca)))
        let password = user == parts.user ? parts.password : try #require(RedshiftLive.password(of: user))
        return try await RedshiftConnector(appVersion: "test").open(profile, secrets: ConnectionSecrets(password: password))
    }

    /// The Sharing area's reads on a session's own database.
    static func catalog(_ session: any RedshiftSession) -> RedshiftSharingCatalog {
        RedshiftSharingCatalog(session: session, database: session.defaultDatabase)
    }

    /// A suffix that keeps a test's names apart from every other run's.
    static func suffix() -> String {
        String(UInt32.random(in: 1...UInt32.max))
    }

    /// Runs statements one at a time, each on a pooled connection, failing with the server's words.
    static func run(_ session: any RedshiftSession, _ statements: String...) async throws {
        for statement in statements {
            _ = try await RedshiftSharingQueries.run(statement, in: session.defaultDatabase, on: session)
        }
    }

    /// Runs statements to clean up, ignoring what fails: what a test made may be gone already.
    static func cleanUp(_ session: any RedshiftSession, _ statements: [String]) async {
        for statement in statements {
            _ = try? await RedshiftSharingQueries.run(statement, in: session.defaultDatabase, on: session)
        }
    }

    /// Sends a change as the app's review sheet does: on a connection of its own, its statements together in one
    /// transaction block, with ROLLBACK when one fails, or each on its own when the change runs alone. Returns the
    /// warnings Redshift sent; the first error is thrown.
    @discardableResult
    static func apply(_ change: RedshiftSharingChange, on session: any RedshiftSession) async throws -> [String] {
        let connection = try await session.openRedshiftConnection(to: session.defaultDatabase)
        var messages: [RelationalMessage] = []
        func send(_ sql: String) async throws {
            var collector = RelationalResultCollector()
            for try await event in connection.run(sql) {
                collector.add(event)
            }
            messages += collector.messages
            if let error = collector.firstError { throw RelationalStatementError(error) }
        }
        do {
            if change.runsAlone {
                for statement in change.statements { try await send(statement) }
            } else {
                try await send("BEGIN")
                do {
                    for statement in change.statements { try await send(statement) }
                    try await send("COMMIT")
                } catch {
                    try? await send("ROLLBACK")
                    throw error
                }
            }
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
        return RedshiftSharingWarnings.warnings(in: messages)
    }

    /// The SQLSTATE and words of a server's error; nil for any other error.
    static func serverError(_ error: any Error) -> (code: String, message: String)? {
        guard let server = error as? any RelationalServerError else { return nil }
        return (server.serverMessage.code, server.serverMessage.message)
    }

    /// What a datashare shares, as "type name" in the order the tools list it.
    static func objects(_ catalog: RedshiftSharingCatalog, _ share: RedshiftDatashareInfo) async throws -> [String] {
        try await catalog.objects(of: share).value.map { $0.type.lowercased() + " " + $0.name }
    }

    /// What DESC DATASHARE lists for a datashare, as "type name" in the order the tools list it.
    static func described(_ catalog: RedshiftSharingCatalog, _ share: RedshiftDatashareInfo) async throws -> [String] {
        try await catalog.describe(share).value.map { $0.type.lowercased() + " " + $0.name }
    }

    /// The datashare of that name SVV_DATASHARES lists, outbound unless asked for the other way.
    static func share(_ name: String, in catalog: RedshiftSharingCatalog, direction: RedshiftDatashareInfo.Direction = .outbound) async throws
        -> RedshiftDatashareInfo? {
        try await catalog.datashares().value.first { $0.name == name && $0.direction == direction }
    }

    @Test("current_namespace gives this namespace's GUID in lower case: the same in every session on the cluster, and another one on the workgroup")
    func namespace() async throws {
        try await RedshiftLive.withOverrides {
            let first = try await Self.session(user: "puggle")
            let second = try await Self.session(user: "puggle")
            let workgroup = try await Self.session(user: "puggle", serverless: true)
            do {
                let cluster = try await Self.catalog(first).namespace()
                #expect(RedshiftSharingARN.isNamespace(cluster), "current_namespace gave “\(cluster)” on the cluster.")
                #expect(cluster == cluster.lowercased())
                #expect(try await Self.catalog(second).namespace() == cluster)
                let other = try await Self.catalog(workgroup).namespace()
                #expect(RedshiftSharingARN.isNamespace(other), "current_namespace gave “\(other)” on the workgroup.")
                #expect(other != cluster)
            } catch {
                for session in [first, second, workgroup] { await session.disconnect() }
                throw error
            }
            for session in [first, second, workgroup] { await session.disconnect() }
        }
    }

    @Test("SVV_EXTERNAL_SCHEMAS, SVV_EXTERNAL_DATABASES, SVV_EXTERNAL_TABLES, SVV_EXTERNAL_COLUMNS and SVV_EXTERNAL_PARTITIONS have every column the tools read, give nothing for a schema that isn't there, and list only sources the tools know")
    func externalReads() async throws {
        let schema = "sh_live_none_\(Self.suffix())"
        let table = RelationalObjectRef(database: "dev", schema: schema, name: "nothing")
        let reads: [(sql: String, columns: [String])] = [
            (RedshiftExternalSchemas.listSQL, ["esoid", "eskind", "schemaname", "esowner", "databasename", "esoptions"]),
            (RedshiftExternalSchemas.databasesSQL, ["eskind", "esoptions", "databasename", "location", "parameters"]),
            (RedshiftExternalTables.listSQL(schema: schema), ["redshift_database_name", "schemaname", "tablename", "tabletype", "location", "input_format",
                                                              "output_format", "serialization_lib", "serde_parameters", "compressed", "parameters"]),
            (RedshiftExternalTables.columnsSQL(of: table), ["redshift_database_name", "schemaname", "tablename", "columnname", "external_type", "columnnum",
                                                            "part_key", "is_nullable"]),
            (RedshiftExternalTables.partitionsSQL(of: table), ["values", "location", "input_format", "output_format", "serialization_lib", "serde_parameters",
                                                               "compressed", "parameters"]),
        ]
        try await RedshiftLive.withOverrides {
            let session = try await Self.session(user: "puggle")
            do {
                for read in reads {
                    let (result, warnings) = try await RedshiftSharingQueries.run(read.sql, in: session.defaultDatabase, on: session)
                    let names = Set(result.columns.map { $0.name.lowercased() })
                    #expect(read.columns.filter { !names.contains($0) } == [], "\(read.sql) gave \(result.columns.map(\.name)).")
                    #expect(warnings == [], "\(read.sql) warned.")
                }
                let catalog = Self.catalog(session)
                #expect(try await catalog.externalTables(inSchema: schema).value == [])
                #expect(try await catalog.externalColumns(of: table).value == [])
                #expect(try await catalog.partitions(of: table).value == [])
                for found in try await catalog.externalSchemas().value {
                    #expect(found.source != nil, "\(found.name) has eskind \(found.kindNumber).")
                }
                for found in try await catalog.externalDatabases().value {
                    #expect([1, 2].contains(found.kindNumber), "\(found.name) has eskind \(found.kindNumber).")
                }
            } catch {
                await session.disconnect()
                throw error
            }
            await session.disconnect()
        }
    }

    @Test("A datashare made with a schema and a table, given another table, made publicly accessible, set to include new objects, granted to the workgroup's namespace, revoked, cut back and dropped, each change in one transaction block, reads back after each from SVV_DATASHARES, SHOW DATASHARES, SVV_DATASHARE_OBJECTS, DESC DATASHARE and SVV_DATASHARE_CONSUMERS")
    func roundTrip() async throws {
        let suffix = Self.suffix()
        let schema = "sh_live_\(suffix)", name = "live_share_\(suffix)"
        try await RedshiftLive.withOverrides {
            let admin = try await Self.session()
            let workgroup = try await Self.session(user: "puggle", serverless: true)
            do {
                try await Self.run(admin, "CREATE SCHEMA \(schema)", "CREATE TABLE \(schema).orders (id integer, total numeric(12,2))",
                                   "CREATE TABLE \(schema).customers (id integer, name varchar(40))")
                let catalog = Self.catalog(admin)
                let namespace = try await catalog.namespace()
                let consumer = try await Self.catalog(workgroup).namespace()
                let users = try await catalog.userNames()

                // Made with the schema and orders, its name folded to lower case.
                let made = RedshiftDatashares.create("Live_Share_\(suffix)", objects: [.schema(schema), .table(schema: schema, name: "orders")],
                                                     database: admin.defaultDatabase)
                #expect(made.statements == ["CREATE DATASHARE \(name)", "ALTER DATASHARE \(name) ADD SCHEMA \(schema)",
                                            "ALTER DATASHARE \(name) ADD TABLE \(schema).orders"])
                #expect(try await Self.apply(made, on: admin) == [])
                var share = try #require(try await Self.share(name, in: catalog), "SVV_DATASHARES doesn't list \(name).")
                #expect(share.sourceDatabase == admin.defaultDatabase && share.consumerDatabase.isEmpty)
                #expect(share.producerNamespace == namespace && RedshiftSharingARN.isAccount(share.producerAccount))
                #expect(!share.isPubliclyAccessible && users[share.ownerID ?? -1] == "puggle_admin")
                let shown = try await catalog.shownDatashares(like: name).value
                #expect(shown.map(\.name) == [name] && shown.first?.direction == .outbound)
                #expect(try await Self.objects(catalog, share) == ["schema \(schema)", "table \(schema).orders"])
                #expect(try await Self.described(catalog, share) == ["schema \(schema)", "table \(schema).orders"])

                // Another table, in a schema it shares already.
                let added = RedshiftDatashares.add([.table(schema: schema, name: "customers")], to: name, sharedSchemas: [schema])
                #expect(added.statements == ["ALTER DATASHARE \(name) ADD TABLE \(schema).customers"])
                try await Self.apply(added, on: admin)
                #expect(try await Self.objects(catalog, share) == ["schema \(schema)", "table \(schema).customers", "table \(schema).orders"])

                // Publicly accessible, and new objects in the schema shared too.
                try await Self.apply(RedshiftDatashares.setPubliclyAccessible(true, share: name), on: admin)
                share = try #require(try await Self.share(name, in: catalog))
                #expect(share.isPubliclyAccessible)
                try await Self.apply(RedshiftDatashares.setIncludeNew(true, schema: schema, share: name), on: admin)
                let schemaRow = try await catalog.objects(of: share).value.first { $0.kind == .schema }
                #expect(schemaRow?.includesNew == true)

                // Granted to the workgroup's namespace, then revoked.
                try await Self.apply(RedshiftDatashares.grantUsage(on: name, to: .namespace(consumer)), on: admin)
                let consumers = try await catalog.consumers(of: name).value
                #expect(consumers.map(\.namespace) == [consumer])
                let granted = try #require(consumers.first)
                #expect(granted.consumer(producerAccount: share.producerAccount) == .namespace(consumer))
                let revoke = RedshiftDatashares.revokeUsage(on: name, from: [granted.consumer(producerAccount: share.producerAccount)])
                #expect(revoke.statements == ["REVOKE USAGE ON DATASHARE \(name) FROM NAMESPACE '\(consumer)'"])
                try await Self.apply(revoke, on: admin)
                #expect(try await catalog.consumers(of: name).value == [])

                // Orders taken out, then the datashare dropped.
                let shared = try await catalog.objects(of: share).value
                let removed = RedshiftDatashares.remove([.table(schema: schema, name: "orders")], from: name, shared: shared)
                #expect(removed.statements == ["ALTER DATASHARE \(name) REMOVE TABLE \(schema).orders"])
                try await Self.apply(removed, on: admin)
                #expect(try await Self.objects(catalog, share) == ["schema \(schema)", "table \(schema).customers"])
                try await Self.apply(RedshiftDatashares.drop(name), on: admin)
                #expect(try await Self.share(name, in: catalog) == nil)
                #expect(try await catalog.shownDatashares(like: name).value == [])
            } catch {
                await Self.cleanUp(admin, ["DROP DATASHARE \(name)", "DROP SCHEMA \(schema) CASCADE"])
                await admin.disconnect()
                await workgroup.disconnect()
                throw error
            }
            await Self.cleanUp(admin, ["DROP DATASHARE \(name)", "DROP SCHEMA \(schema) CASCADE"])
            await admin.disconnect()
            await workgroup.disconnect()
        }
    }

    @Test("A change that fails part way leaves nothing behind: the datashare made earlier in its block goes with the ROLLBACK")
    func rollback() async throws {
        let suffix = Self.suffix()
        let name = "live_share_\(suffix)", missing = "sh_live_missing_\(suffix)"
        try await RedshiftLive.withOverrides {
            let admin = try await Self.session()
            do {
                let change = RedshiftDatashares.create(name, objects: [.schema(missing)], database: admin.defaultDatabase)
                #expect(change.statements == ["CREATE DATASHARE \(name)", "ALTER DATASHARE \(name) ADD SCHEMA \(missing)"])
                do {
                    try await Self.apply(change, on: admin)
                    Issue.record("A datashare was given schema \(missing), which isn't there.")
                } catch {
                    let refusal = try #require(Self.serverError(error), "\(error)")
                    #expect(refusal.message.contains(missing), "\(refusal.code): \(refusal.message)")
                }
                #expect(try await Self.share(name, in: Self.catalog(admin)) == nil, "\(name) outlived its ROLLBACK.")
            } catch {
                await Self.cleanUp(admin, ["DROP DATASHARE \(name)"])
                await admin.disconnect()
                throw error
            }
            await Self.cleanUp(admin, ["DROP DATASHARE \(name)"])
            await admin.disconnect()
        }
    }

    @Test("Superusers, a datashare's owner and users granted ALTER on it see it in SVV_DATASHARES, SHOW DATASHARES, SVV_DATASHARE_OBJECTS and SVV_DATASHARE_CONSUMERS, and others see no rows; only a superuser sets INCLUDENEW; puggle_limited can't make a datashare")
    func visibility() async throws {
        let suffix = Self.suffix()
        let schema = "sh_live_\(suffix)", name = "live_share_\(suffix)"
        try await RedshiftLive.withOverrides {
            let admin = try await Self.session()
            let puggle = try await Self.session(user: "puggle")
            let limited = try await Self.session(user: "puggle_limited")
            let workgroup = try await Self.session(user: "puggle", serverless: true)
            let cleanup = ["DROP DATASHARE \(name)", "DROP DATASHARE limited_\(name)", "DROP SCHEMA \(schema) CASCADE"]
            do {
                try await Self.run(admin, "CREATE SCHEMA \(schema)", "CREATE TABLE \(schema).orders (id integer)")
                let consumer = try await Self.catalog(workgroup).namespace()
                try await Self.apply(RedshiftDatashares.create(name, objects: [.schema(schema), .table(schema: schema, name: "orders")],
                                                               consumers: [.namespace(consumer)], database: admin.defaultDatabase), on: admin)
                let share = try #require(try await Self.share(name, in: Self.catalog(admin)))

                // puggle sees nothing of it, without an error.
                let theirs = Self.catalog(puggle)
                #expect(try await Self.share(name, in: theirs) == nil)
                #expect(try await theirs.shownDatashares(like: name).value == [])
                #expect(try await theirs.objects(of: share).value == [])
                #expect(try await theirs.consumers(of: name).value == [])

                // With ALTER on it, puggle sees all of it.
                let grant = RedshiftGrantSQL.grant(["ALTER"], on: .datashare(name, database: admin.defaultDatabase), to: RedshiftGrantee(kind: .user, name: "puggle"))
                #expect(grant == "GRANT ALTER ON DATASHARE \(name) TO puggle")
                try await Self.run(admin, grant)
                #expect(try await Self.share(name, in: theirs) != nil)
                #expect(try await theirs.shownDatashares(like: name).value.map(\.name) == [name])
                #expect(try await Self.objects(theirs, share) == ["schema \(schema)", "table \(schema).orders"])
                #expect(try await theirs.consumers(of: name).value.map(\.namespace) == [consumer])

                // Only a superuser sets INCLUDENEW.
                do {
                    try await Self.apply(RedshiftDatashares.setIncludeNew(true, schema: schema, share: name), on: puggle)
                    Issue.record("puggle set INCLUDENEW on \(name).")
                } catch {
                    #expect(Self.serverError(error) != nil, "\(error)")
                }

                // puggle_limited isn't a superuser or the database's owner, and has no CREATE DATASHARE.
                do {
                    try await Self.apply(RedshiftDatashares.create("limited_\(name)", database: limited.defaultDatabase), on: limited)
                    Issue.record("puggle_limited made a datashare.")
                } catch {
                    #expect(Self.serverError(error) != nil, "\(error)")
                }
            } catch {
                await Self.cleanUp(admin, cleanup)
                for session in [admin, puggle, limited, workgroup] { await session.disconnect() }
                throw error
            }
            await Self.cleanUp(admin, cleanup)
            for session in [admin, puggle, limited, workgroup] { await session.disconnect() }
        }
    }

    @Test("The cluster's datashare granted to the workgroup's namespace shows there as inbound with its objects; CREATE DATABASE … FROM DATASHARE is refused inside a transaction block, and on its own makes a database that SVV_DATASHARES names")
    func consumerSide() async throws {
        let suffix = Self.suffix()
        let schema = "sh_live_\(suffix)", name = "live_share_\(suffix)", database = "live_share_db_\(suffix)"
        try await RedshiftLive.withOverrides {
            let admin = try await Self.session()
            let consumerAdmin = try await Self.session(serverless: true)
            do {
                try await Self.run(admin, "CREATE SCHEMA \(schema)", "CREATE TABLE \(schema).orders (id integer)")
                let producer = try await Self.catalog(admin).namespace()
                let consumerCatalog = Self.catalog(consumerAdmin)
                let consumer = try await consumerCatalog.namespace()
                try await Self.apply(RedshiftDatashares.create(name, objects: [.schema(schema), .table(schema: schema, name: "orders")],
                                                               consumers: [.namespace(consumer)], database: admin.defaultDatabase), on: admin)

                // The workgroup sees it coming in.
                let inbound = try #require(try await Self.share(name, in: consumerCatalog, direction: .inbound), "The workgroup doesn't list \(name) as inbound.")
                #expect(inbound.producerNamespace == producer && inbound.consumerDatabase.isEmpty)
                let shown = try await consumerCatalog.shownDatashares(like: name).value
                #expect(shown.map(\.direction) == [.inbound])
                #expect(try await Self.objects(consumerCatalog, inbound) == ["schema \(schema)", "table \(schema).orders"])
                #expect(RedshiftDatashares.describeSQL(inbound) == "DESC DATASHARE \(name) OF " + (inbound.producerAccount.isEmpty ? "" : "ACCOUNT '\(inbound.producerAccount)' ")
                        + "NAMESPACE '\(producer)'")
                #expect(try await Self.described(consumerCatalog, inbound) == ["schema \(schema)", "table \(schema).orders"])

                // A database from it: refused inside a block, made on its own.
                let make = RedshiftDatashares.createDatabase(database, from: name, producerNamespace: producer)
                #expect(make.runsAlone && make.statements == ["CREATE DATABASE \(database) FROM DATASHARE \(name) OF NAMESPACE '\(producer)'"])
                var inBlock = make
                inBlock.runsAlone = false
                do {
                    try await Self.apply(inBlock, on: consumerAdmin)
                    Issue.record("CREATE DATABASE … FROM DATASHARE ran inside a transaction block.")
                } catch {
                    let refusal = Self.serverError(error)
                    #expect(refusal?.code == "25001", "\(error)")
                }
                try await Self.apply(make, on: consumerAdmin)
                let made = try #require(try await Self.share(name, in: consumerCatalog, direction: .inbound))
                #expect(made.consumerDatabase == database)
            } catch {
                await Self.cleanUp(consumerAdmin, ["DROP DATABASE \(database)"])
                await Self.cleanUp(admin, ["DROP DATASHARE \(name)", "DROP SCHEMA \(schema) CASCADE"])
                await admin.disconnect()
                await consumerAdmin.disconnect()
                throw error
            }
            await Self.cleanUp(consumerAdmin, ["DROP DATABASE \(database)"])
            await Self.cleanUp(admin, ["DROP DATASHARE \(name)", "DROP SCHEMA \(schema) CASCADE"])
            await admin.disconnect()
            await consumerAdmin.disconnect()
        }
    }

    @Test("An external schema over a schema of another database on the cluster is made on its own, listed in SVV_EXTERNAL_SCHEMAS as a Redshift database's, and dropped on its own")
    func localExternalSchema() async throws {
        let suffix = Self.suffix()
        let database = "sh_live_db_\(suffix)", name = "sh_live_ext_\(suffix)"
        try await RedshiftLive.withOverrides {
            let admin = try await Self.session()
            do {
                try await Self.run(admin, "CREATE DATABASE \(database)")
                var draft = RedshiftExternalSchemaDraft(name: name, source: .redshift)
                draft.database = database
                draft.schema = "public"
                #expect(draft.problem() == nil)
                let make = draft.createChange()
                #expect(make.runsAlone && make.statements == ["CREATE EXTERNAL SCHEMA \(name)\n  FROM REDSHIFT\n  DATABASE '\(database)' SCHEMA 'public'"])
                try await Self.apply(make, on: admin)
                let catalog = Self.catalog(admin)
                let found = try #require(try await catalog.externalSchemas().value.first { $0.name == name }, "SVV_EXTERNAL_SCHEMAS doesn't list \(name).")
                #expect(found.source == .redshift && found.databaseName == database, "eskind \(found.kindNumber), database “\(found.databaseName)”")
                let drop = RedshiftExternalSchemas.dropChange([found])
                #expect(drop.runsAlone && drop.statements == ["DROP SCHEMA \(name)"])
                try await Self.apply(drop, on: admin)
                #expect(try await catalog.externalSchemas().value.contains { $0.name == name } == false)
            } catch {
                await Self.cleanUp(admin, ["DROP SCHEMA \(name)", "DROP DATABASE \(database)"])
                await admin.disconnect()
                throw error
            }
            await Self.cleanUp(admin, ["DROP SCHEMA \(name)", "DROP DATABASE \(database)"])
            await admin.disconnect()
        }
    }

    @Test("An external table's properties and file format are set each on its own, as Set Table Properties… and Set File Format… send them, and SVV_EXTERNAL_TABLES shows them; inside a transaction block each is refused")
    func externalTableSettings() async throws {
        let suffix = Self.suffix()
        let schema = "sh_live_lake_\(suffix)", lake = "sh_live_lake_db_\(suffix)"
        try await RedshiftLive.withOverrides {
            let admin = try await Self.session()
            let cleanUp = ["DROP SCHEMA \(schema) DROP EXTERNAL DATABASE CASCADE", "DROP SCHEMA \(schema) CASCADE"]
            do {
                var schemaDraft = RedshiftExternalSchemaDraft(name: schema, source: .dataCatalog)
                schemaDraft.database = lake
                schemaDraft.createsExternalDatabase = true
                #expect(schemaDraft.problem() == nil)
                try await Self.apply(schemaDraft.createChange(), on: admin)
                var tableDraft = RedshiftExternalTableDraft(schema: schema, name: "clicks", columns: [RedshiftExternalColumnDraft(name: "id", type: "integer")])
                tableDraft.location = "s3://pugshop-lake/clicks/"
                try await Self.apply(tableDraft.createChange(), on: admin)
                let table = RelationalObjectRef(database: admin.defaultDatabase, schema: schema, name: "clicks")
                let catalog = Self.catalog(admin)
                let made = try #require(try await catalog.externalTables(inSchema: schema).value.first { $0.name == "clicks" }, "SVV_EXTERNAL_TABLES doesn't list clicks.")
                #expect(made.fileFormat == .parquet, "input format “\(made.inputFormat)”")

                let given = [RedshiftExternalProperty(key: "numRows", value: "1200"), RedshiftExternalProperty(key: "skip.header.line.count", value: "1")]
                #expect(RedshiftExternalTables.propertiesProblem(given, current: made.parameters) == nil)
                let properties = RedshiftExternalTables.setProperties(given, of: table)
                #expect(RedshiftExternalTables.fileFormatProblem(.textFile, current: made.fileFormat) == nil)
                let format = try #require(RedshiftExternalTables.setFileFormat(.textFile, of: table))
                for change in [properties, format] {
                    #expect(change.runsAlone)
                    var inBlock = change
                    inBlock.runsAlone = false
                    do {
                        try await Self.apply(inBlock, on: admin)
                        Issue.record("\(change.statements.first ?? "") ran inside a transaction block.")
                    } catch {
                        #expect(Self.serverError(error)?.code == "25001", "\(error)")
                    }
                    try await Self.apply(change, on: admin)
                }
                let set = try #require(try await catalog.externalTables(inSchema: schema).value.first { $0.name == "clicks" })
                #expect(set.parameters["numRows"] == "1200" && set.parameters["skip.header.line.count"] == "1", "\(set.parameters)")
                #expect(set.fileFormat == .textFile, "input format “\(set.inputFormat)”")
                #expect(RedshiftExternalTables.propertiesProblem(given, current: set.parameters) == "Each property has that value already.")
                #expect(RedshiftExternalTables.fileFormatProblem(.textFile, current: set.fileFormat) == "It reads its files as Text already.")
            } catch {
                await Self.cleanUp(admin, cleanUp)
                await admin.disconnect()
                throw error
            }
            await Self.cleanUp(admin, cleanUp)
            await admin.disconnect()
        }
    }
}
