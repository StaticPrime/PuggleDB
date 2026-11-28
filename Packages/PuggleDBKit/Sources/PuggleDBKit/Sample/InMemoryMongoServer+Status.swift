import Foundation

/// The handshake and the server's descriptions of itself.
extension InMemoryMongoServer {
    /// `hello` (or the legacy `isMaster`): a writable standalone. `saslSupportedMechs` names the user's mechanisms when
    /// asked for a user who exists; `speculativeAuthenticate` starts a SCRAM conversation in the same round trip.
    func hello(_ command: BSONDocument, database: String, connectionID: Int, legacy: Bool) -> BSONDocument {
        var reply = BSONDocument()
        if command["helloOk"]?.isTruthyQueryFlag == true { reply.append("helloOk", .bool(true)) }
        reply.append(legacy ? "ismaster" : "isWritablePrimary", .bool(true))
        reply.append("topologyVersion", .document(["processId": .objectId(processID), "counter": .int64(0)]))
        reply.append("maxBsonObjectSize", .integer(Self.maxBSONObjectSize))
        reply.append("maxMessageSizeBytes", .integer(Self.maxMessageSizeBytes))
        reply.append("maxWriteBatchSize", .integer(Self.maxWriteBatchSize))
        reply.append("localTime", .date(now))
        reply.append("logicalSessionTimeoutMinutes", .int32(30))
        reply.append("connectionId", .integer(connectionID))
        reply.append("minWireVersion", .int32(0))
        reply.append("maxWireVersion", .integer(Self.maxWireVersion))
        reply.append("readOnly", .bool(false))
        if case .string(let user)? = command["saslSupportedMechs"], let stored = users[user] {
            let mechanisms = SampleUser.Mechanism.allCases.filter { stored.credentials[$0] != nil }
            reply.append("saslSupportedMechs", .array(mechanisms.map { .string($0.rawValue) }))
        }
        if case .document(let speculative)? = command["speculativeAuthenticate"], speculative["saslStart"] != nil {
            let source = speculative["db"]?.stringValue ?? database
            if var started = try? saslStart(speculative, database: source, connectionID: connectionID) {
                started["ok"] = nil
                reply.append("speculativeAuthenticate", .document(started))
            }
        }
        reply.append("ok", .double(1))
        return reply
    }

    func buildInfo() -> BSONDocument {
        let parts = Self.version.split(separator: ".").compactMap { Int32($0) }
        return [
            "version": .string(Self.version),
            "gitVersion": .string("puggledb-sample"),
            "modules": .array([]),
            "allocator": .string("system"),
            "javascriptEngine": .string("none"),
            "sysInfo": .string("deprecated"),
            "versionArray": .array((parts + [0, 0, 0, 0]).prefix(4).map(BSONValue.int32)),
            "buildEnvironment": .document(["distmod": .string("puggledb-sample"), "distarch": .string("arm64"), "target_os": .string("sample")]),
            "bits": .int32(64),
            "debug": .bool(false),
            "maxBsonObjectSize": .integer(Self.maxBSONObjectSize),
            "storageEngines": .array([.string("inMemory")]),
            "ok": .double(1),
        ]
    }

    /// MongoDB 8.0's sections, in its order, with the types it sends. Every command counts as a request of 180 bytes
    /// answered with 1,400. Only the asking command is ever running, so `globalLock` queues nothing and has no active
    /// clients. The in-memory engine has no cache section: there's no `wiredTiger` here, as on a server without it.
    func serverStatus() -> BSONDocument {
        let current = configuration.clock()
        let uptime = max(current.timeIntervalSince(startDate), 0)
        let dataSize = storage.values.reduce(0) { total, database in
            total + database.collections.values.reduce(0) { $0 + $1.documents.reduce(0) { $0 + BSONSize.of($1) } }
        }
        let residentMB = 64 + dataSize / 1_048_576 * 3
        let bytesIn = counters.requests * 180
        let bytesOut = counters.requests * 1_400
        let none: BSONDocument = ["total": .int32(0), "readers": .int32(0), "writers": .int32(0)]
        return [
            "host": .string(configuration.hostName),
            "version": .string(Self.version),
            "process": .string("mongod"),
            "pid": .int64(4242),
            "uptime": .double(uptime.rounded(.down)),
            "uptimeMillis": .int64(Int64(uptime * 1000)),
            "uptimeEstimate": .int64(Int64(uptime)),
            "localTime": .date(BSONDate(current)),
            "asserts": .document([
                "regular": .int32(0), "warning": .int32(0), "msg": .int32(0), "user": .int32(counters.userAsserts),
                "tripwire": .int32(0), "rollovers": .int32(0),
            ]),
            "connections": .document([
                "current": .integer(connections.count), "available": .int32(838_860 - Int32(clamping: connections.count)),
                "totalCreated": .integer(totalConnectionsCreated), "rejected": .int32(0), "active": .int32(1),
                "threaded": .integer(connections.count), "exhaustIsMaster": .int64(0), "exhaustHello": .int64(0),
                "awaitingTopologyChanges": .int64(0),
            ]),
            "globalLock": .document([
                "totalTime": .int64(Int64(uptime * 1_000_000)), "currentQueue": .document(none), "activeClients": .document(none),
            ]),
            "network": .document([
                "bytesIn": .int64(bytesIn), "bytesOut": .int64(bytesOut), "physicalBytesIn": .int64(bytesIn),
                "physicalBytesOut": .int64(bytesOut), "numSlowDNSOperations": .int64(0), "numSlowSSLOperations": .int64(0),
                "numRequests": .int64(counters.requests),
            ]),
            "opcounters": .document([
                "insert": .int64(counters.insert), "query": .int64(counters.query), "update": .int64(counters.update),
                "delete": .int64(counters.delete), "getmore": .int64(counters.getmore), "command": .int64(counters.command),
            ]),
            "storageEngine": .document([
                "name": .string("inMemory"), "supportsCommittedReads": .bool(true), "persistent": .bool(false),
            ]),
            "mem": .document([
                "bits": .int32(64), "resident": .integer(residentMB), "virtual": .integer(residentMB + 1_536), "supported": .bool(true),
            ]),
            "ok": .double(1),
        ]
    }

    /// `replSetGetStatus`, on `admin`: this is a standalone, which isn't in a replica set.
    func replSetGetStatus(database: String) throws(ServerError) -> BSONDocument {
        guard database == "admin" else { throw .unauthorized("replSetGetStatus may only be run against the admin database.") }
        throw ServerError(code: 76, codeName: "NoReplicationEnabled", message: "not running with --replSet")
    }

    /// `getCmdLineOpts`, on `admin`: the command line a standalone with the in-memory engine would have been started
    /// with, and the options it sets. With users, access control is on.
    func commandLineOptions(database: String) throws(ServerError) -> BSONDocument {
        guard database == "admin" else { throw .unauthorized("getCmdLineOpts may only be run against the admin database.") }
        var argv: [BSONValue] = [
            .string("mongod"), .string("--storageEngine"), .string("inMemory"), .string("--port"), .string(String(configuration.port)),
            .string("--bind_ip"), .string(configuration.hostName),
        ]
        var parsed: BSONDocument = ["net": .document(["bindIp": .string(configuration.hostName), "port": .integer(configuration.port)])]
        if !users.isEmpty {
            argv.append(.string("--auth"))
            parsed.append("security", .document(["authorization": .string("enabled")]))
        }
        parsed.append("storage", .document(["engine": .string("inMemory")]))
        return ["argv": .array(argv), "parsed": .document(parsed), "ok": .double(1)]
    }

    func connectionStatus(_ command: BSONDocument, connectionID: Int) -> BSONDocument {
        var users: [BSONValue] = []
        var roles: [BSONValue] = []
        if let user = connections[connectionID]?.user {
            users.append(.document(["user": .string(user.name), "db": .string(user.database)]))
            roles.append(.document(["role": .string("root"), "db": .string("admin")]))
        }
        var authInfo: BSONDocument = ["authenticatedUsers": .array(users), "authenticatedUserRoles": .array(roles)]
        if command["showPrivileges"]?.isTruthyQueryFlag == true {
            let privileges: [BSONValue] = users.isEmpty && requiresAuthentication ? [] : [
                .document(["resource": .document(["anyResource": .bool(true)]), "actions": .array([.string("anyAction")])]),
            ]
            authInfo.append("authenticatedUserPrivileges", .array(privileges))
        }
        return ["authInfo": .document(authInfo), "ok": .double(1)]
    }

    func startSession() -> BSONDocument {
        let id = makeObjectId().bytes
        let bytes = id + Array(id.prefix(4))
        let uuid = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6] & 0x0F | 0x40, bytes[7],
                               bytes[8] & 0x3F | 0x80, bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return ["id": .document(["id": .binary(BSONBinary(uuid: uuid))]), "timeoutMinutes": .int32(30), "ok": .double(1)]
    }

    func getParameter(_ command: BSONDocument) throws(ServerError) -> BSONDocument {
        let known: BSONDocument = [
            "featureCompatibilityVersion": .document(["version": .string("8.0")]),
            "authenticationMechanisms": .array([.string("SCRAM-SHA-1"), .string("SCRAM-SHA-256")]),
            "maxBSONDepth": .int32(200),
            "internalQueryFacetBufferSizeBytes": .int32(104_857_600),
        ]
        if command["getParameter"] == .string("*") {
            var reply = known
            reply.append("ok", .double(1))
            return reply
        }
        var reply = BSONDocument()
        for element in command.dropFirst() {
            if let value = known[element.key] { reply.append(element.key, value) }
        }
        guard !reply.isEmpty else { throw .invalidOptions("no option found to get") }
        reply.append("ok", .double(1))
        return reply
    }

    func hostInfo() -> BSONDocument {
        [
            "system": .document([
                "currentTime": .date(now), "hostname": .string(configuration.hostName), "cpuAddrSize": .int32(64),
                "memSizeMB": .int64(16_384), "memLimitMB": .int64(16_384), "numCores": .int32(10), "cpuArch": .string("arm64"),
                "numaEnabled": .bool(false),
            ]),
            "os": .document(["type": .string("sample"), "name": .string("PuggleDB sample server"), "version": .string("1")]),
            "extra": .document([:]),
            "ok": .double(1),
        ]
    }
}
