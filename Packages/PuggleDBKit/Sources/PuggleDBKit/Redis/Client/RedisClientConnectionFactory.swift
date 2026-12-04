import Foundation

/// What a connection's handshake found.
struct RedisClientHello: Sendable {
    /// The protocol the connection speaks.
    var protocolVersion: RedisProtocolVersion
    /// The server's ID for the connection; nil before Redis 5.0.
    var clientID: Int64?
    /// What `HELLO` said about the server (the name it gives itself, its version, its mode and role, its modules);
    /// nil without a `HELLO`.
    var server: String?
    /// The server's version as `HELLO` gives it ("8.2.1").
    var version: String?
    /// "standalone", "cluster" or "sentinel".
    var mode: String?
    /// "master" or "replica".
    var role: String?
    /// The modules `HELLO` lists.
    var modules: [RedisModule] = []
}

/// What a Test Connection run wants to hear while a connection opens.
struct RedisClientOpenSteps: Sendable {
    /// The stream is open (with its TLS version, if any).
    var connected: @Sendable (_ place: String, _ tlsVersion: String?) -> Void
    /// The handshake is about to start.
    var signingIn: @Sendable () -> Void
    /// The handshake is done.
    var signedIn: @Sendable (RedisClientHello) -> Void
}

/// Opens connections to a session's servers: the stream (TLS, proxy or SSH tunnel), then the handshake, within the
/// connect timeout.
///
/// The handshake signs in and names the connection:
/// - `HELLO 3 [AUTH user password] SETNAME name` when the profile's protocol allows RESP3, which also gives the
///   connection's ID;
/// - on a server before 6.0 (which doesn't know `HELLO`), one that refuses RESP3 (`NOPROTO`) or won't let the user run
///   `HELLO`, and when the profile asks for RESP2: `AUTH [user] password`, `CLIENT SETNAME` and `CLIENT ID` (nil
///   before 5.0) in one round trip. A server that has no password set and is sent one lets the connection in anyway.
/// Then `SELECT` when the database isn't 0, and `READONLY` on a cluster's replica, so it serves reads. A refused
/// sign-in throws `DatabaseError.configuration` with advice and never the password.
///
/// Servers are reached where `addresses` says: the address they announce, or the host the session reached first with
/// the port they announce.
struct RedisClientConnectionFactory: Sendable {
    /// Opens the byte streams: directly, through the proxy, or through the SSH tunnel, with or without TLS.
    let streams: RedisClientStreamOpener
    /// Empty signs in as the default user.
    let username: String
    /// The password for `username` (or the default user); nil or empty without one.
    let password: String?
    /// The name pooled connections give themselves.
    let clientName: String
    /// How long each server has, from connecting to signed in.
    let connectTimeout: Duration
    /// Nil waits as long as it takes.
    let commandTimeout: Duration?
    /// The protocol the profile asks for.
    let preference: RedisProtocolPreference
    /// Where announced addresses are reached.
    let addresses: RedisClientAddressMap
    /// Whether the connections go to sentinels, which a refused sign-in's sentence names.
    let isSentinel: Bool
    /// Whether the server turned out not to know `HELLO`, so later connections go straight to RESP2.
    private let lacksHello = LockedValue(false)
    private let ids = LockedValue(0)

    /// A factory for these settings; the client name is made fit for `CLIENT SETNAME`.
    init(streams: RedisClientStreamOpener, username: String, password: String?, clientName: String, connectTimeout: Duration, commandTimeout: Duration?,
         preference: RedisProtocolPreference, addresses: RedisClientAddressMap = RedisClientAddressMap(), isSentinel: Bool = false) {
        self.addresses = addresses
        self.isSentinel = isSentinel
        self.streams = streams
        self.username = username
        self.password = password
        self.clientName = Self.clientName(clientName)
        self.connectTimeout = connectTimeout
        self.commandTimeout = commandTimeout
        self.preference = preference
    }

    /// Whether the connection signs in: with a user name, or a password for the default user.
    var signsIn: Bool { !username.isEmpty || !(password ?? "").isEmpty }

    /// A signed-in connection to `node`, using `database`, named `name` (else the factory's client name); a cluster's
    /// replica (`readOnlyReplica`) is asked to serve reads. Throws `DatabaseError` with a sentence, or
    /// `CancellationError`. `full` hears when the server refused the connection for want of room.
    func open(_ node: RedisNode, database: Int, name: String? = nil, deliversMessages: Bool = false, guardian: RedisClientCommandGuard? = nil,
              readOnlyReplica: Bool = false, steps: RedisClientOpenSteps? = nil,
              full: () -> Void = {}) async throws -> (connection: RedisClientConnection, hello: RedisClientHello) {
        let clock = ContinuousClock()
        var start = clock.now
        let targets = addresses.targets(for: node, connectTimeout: connectTimeout)
        var opened: (any RedisClientStream)?
        var firstFailure: DatabaseError?
        for (index, target) in targets.enumerated() {
            start = clock.now
            do {
                opened = try await streams.open(host: target.host, port: node.port, timeout: target.timeout)
                addresses.record(node, reachedAt: target.host)
                break
            } catch let error as DatabaseError where error.isConnectionFailure {
                firstFailure = firstFailure ?? error
                guard index == targets.count - 1 else { continue }
                // Neither way reached it: the announced address's failure says the most, with what else was tried.
                let tried = targets.dropFirst().map { "\(RedisNode(host: $0.host, port: node.port).address)" }
                let detail = (firstFailure ?? error).errorDescription ?? "Couldn’t reach \(node.address)."
                throw tried.isEmpty ? error : DatabaseError.connection(message: detail + " PuggleDB also tried \(tried.joined(separator: " and ")).")
            }
        }
        guard let stream = opened else { throw firstFailure ?? DatabaseError.connection(message: "Couldn’t reach \(node.address).") }
        steps?.connected(node.address, stream.tlsVersion)
        let id = ids.withLock { value -> Int in
            value += 1
            return value
        }
        let connection = RedisClientConnection(
            stream: stream, node: node, id: id, commandTimeout: commandTimeout, deliversMessages: deliversMessages, guardian: guardian
        )
        steps?.signingIn()
        let remaining = connectTimeout - start.duration(to: clock.now)
        let limit = connectTimeout
        let watchdog = Task { [weak connection] in
            try? await Task.sleep(for: max(remaining, .zero))
            guard !Task.isCancelled, let connection else { return }
            connection.fail(RedisClientFailure(kind: .timedOut, error: .connection(
                message: "\(node.address) didn’t finish signing in within \(limit.wholeSecondsText). Check that it’s a Redis server, or raise the connect timeout in the connection’s settings."
            )))
        }
        defer { watchdog.cancel() }
        do {
            let hello = try await handshake(connection, database: database, name: name.map(Self.clientName) ?? clientName, readOnlyReplica: readOnlyReplica,
                                            full: full)
            connection.adopt(protocolVersion: hello.protocolVersion, clientID: hello.clientID)
            steps?.signedIn(hello)
            return (connection, hello)
        } catch let failure as RedisClientFailure {
            connection.closeNow()
            // A server that refuses the connection says why before it ends it.
            if let refusal = connection.refusalBeforeSignIn {
                if Self.hasNoRoom(refusal) { full() }
                throw signInError(refusal, place: connection.place)
            }
            throw failure.error
        } catch {
            connection.closeNow()
            throw error
        }
    }

    // MARK: Handshake

    private func handshake(_ connection: RedisClientConnection, database: Int, name: String, readOnlyReplica: Bool,
                           full: () -> Void) async throws -> RedisClientHello {
        let place = connection.place
        // The sentence for a refused sign-in, telling `full` when the server has no room.
        func refused(_ error: RedisError) -> DatabaseError {
            if Self.hasNoRoom(error) { full() }
            return signInError(error, place: place)
        }
        var hello: RedisClientHello?
        if preference == .resp3 || (preference == .automatic && !lacksHello.value) {
            var arguments: [RedisArgument] = ["3"]
            if signsIn {
                arguments += ["AUTH", RedisArgument(username.isEmpty ? "default" : username), RedisArgument(password ?? "")]
            }
            arguments += ["SETNAME", RedisArgument(name)]
            let reply = try await connection.exchange([RedisCommand("HELLO", arguments: arguments)], timeout: nil)[0]
            if let error = reply.error {
                let unknown = Self.isUnknownCommand(error)
                guard unknown || error.code == "NOPROTO" || error.code == "NOPERM" else { throw refused(error) }
                if preference == .resp3 {
                    throw DatabaseError.configuration(
                        message: "\(place) doesn’t speak RESP3, which Redis 6 and later do. Choose RESP2 or Automatic for the protocol in the connection’s settings."
                    )
                }
                if unknown { lacksHello.set(true) }
            } else {
                hello = Self.hello(from: reply, protocolVersion: .resp3)
            }
        }
        var commands: [RedisCommand] = []
        if hello == nil {
            if signsIn {
                commands.append(username.isEmpty
                    ? RedisCommand("AUTH", RedisArgument(password ?? ""))
                    : RedisCommand("AUTH", RedisArgument(username), RedisArgument(password ?? "")))
            }
            commands.append(RedisCommand("CLIENT", "SETNAME", RedisArgument(name)))
            commands.append(RedisCommand("CLIENT", "ID"))
        }
        if database != 0 {
            commands.append(RedisCommand("SELECT", RedisArgument(database)))
        }
        // Its reply doesn't matter: a replica that refuses still answers with MOVED.
        if readOnlyReplica { commands.append(RedisCommand("READONLY")) }
        guard !commands.isEmpty else { return hello ?? RedisClientHello(protocolVersion: .resp2) }
        let replies = try await connection.exchange(commands, timeout: nil)
        var result = hello ?? RedisClientHello(protocolVersion: .resp2)
        var index = 0
        if hello == nil {
            if signsIn {
                if let error = replies[index].error, !Self.isNoPasswordSet(error) { throw refused(error) }
                index += 1
            }
            // A proxy may not know CLIENT SETNAME; only a refused sign-in matters.
            if let error = replies[index].error, error.code == "NOAUTH" { throw signInError(error, place: place) }
            index += 1
            if let error = replies[index].error, error.code == "NOAUTH" { throw signInError(error, place: place) }
            result.clientID = replies[index].int
            index += 1
        }
        if database != 0, let error = replies[index].error {
            throw selectError(error, database: database, place: place)
        }
        return result
    }

    /// The description of the server in a `HELLO` reply.
    static func hello(from reply: RedisValue, protocolVersion: RedisProtocolVersion) -> RedisClientHello {
        RedisClientHello(
            protocolVersion: reply.field("proto")?.int.flatMap { RedisProtocolVersion(rawValue: Int($0)) } ?? protocolVersion,
            clientID: reply.field("id")?.int,
            server: reply.field("server")?.string,
            version: reply.field("version")?.string,
            mode: reply.field("mode")?.string,
            role: reply.field("role")?.string,
            modules: reply.field("modules").map(RedisClientServerProbe.modules(from:)) ?? []
        )
    }

    // MARK: Errors

    /// Whether the server refused the connection for want of room: it has `maxclients` connections already.
    static func hasNoRoom(_ error: RedisError) -> Bool {
        error.message.lowercased().contains("max number of clients reached")
    }

    /// A refused sign-in as a sentence with advice. Server errors never hold the password.
    func signInError(_ error: RedisError, place: String) -> DatabaseError {
        let message = error.message.lowercased()
        if error.code == "WRONGPASS" || message.contains("invalid password") || message.contains("invalid username-password pair") {
            if isSentinel {
                return .configuration(message: !username.isEmpty
                    ? "The sentinel \(place) refused the user name or password for \(username). Check the sentinels’ user and password in the connection’s settings."
                    : "The sentinel \(place) refused the password. Check the sentinels’ password in the connection’s settings (and their user, if they sign in with users).")
            }
            if !username.isEmpty {
                return .configuration(message: "The server refused the user name or password for \(username): one of them is wrong, or the user is turned off.")
            }
            return .configuration(
                message: "The server refused the password: it’s wrong, or the default user is turned off. If the server signs in with users, enter the user name too."
            )
        }
        if error.code == "NOAUTH" {
            if isSentinel {
                return .configuration(message: "The sentinel \(place) needs a password to sign in. Enter the sentinels’ password in the connection’s settings.")
            }
            return .configuration(message: "\(place) needs a password to sign in. Enter it in the connection’s settings.")
        }
        if message.contains("wrong number of arguments for 'auth'") || message.contains("wrong number of arguments for `auth`") {
            return .configuration(message: "\(place) runs a Redis older than 6.0, which has no users. Leave the user name empty and sign in with the password alone.")
        }
        if error.code == "NOPERM" {
            return .configuration(message: "The server doesn’t let \(username.isEmpty ? "the default user" : username) sign in this way: \(error.text)")
        }
        if message.contains("max number of clients reached") {
            return .connection(message: "\(place) has no room for another connection (max number of clients reached). Close some connections, or raise maxclients on the server.")
        }
        if error.code == "LOADING" {
            return .connection(message: "\(place) is loading its data into memory and can’t take commands yet. Try again in a moment.")
        }
        return .connection(message: "\(place) refused the connection: \(error.text)")
    }

    /// A refused `SELECT` as a sentence with advice.
    func selectError(_ error: RedisError, database: Int, place: String) -> DatabaseError {
        let message = error.message.lowercased()
        if message.contains("out of range") || message.contains("invalid db index") {
            return .configuration(message: "\(place) has no database \(database). Choose a database the server has (they’re numbered from 0) in the connection’s settings.")
        }
        if message.contains("cluster mode") {
            return .configuration(message: "\(place) is part of a cluster, which has only database 0. Choose database 0 in the connection’s settings.")
        }
        if error.code == "NOPERM" {
            return .configuration(
                message: "\(username.isEmpty ? "The default user" : username) isn’t allowed to run SELECT, so database \(database) can’t be opened. Choose database 0, or let the user run SELECT."
            )
        }
        if Self.isUnknownCommand(error) {
            return .configuration(message: "\(place) has no logical databases: it doesn’t know SELECT. Choose database 0 in the connection’s settings.")
        }
        return .configuration(message: "\(place) refused to open database \(database): \(error.text)")
    }

    /// "unknown command 'HELLO'" (and Redis 5's backquoted form), or a proxy's "unsupported command".
    static func isUnknownCommand(_ error: RedisError) -> Bool {
        let message = error.message.lowercased()
        return message.contains("unknown command") || message.contains("unsupported command")
    }

    /// AUTH with a password sent to a server that has none set: Redis 5's "Client sent AUTH, but no password is set",
    /// and Redis 6's "AUTH <password> called without any password configured for the default user".
    static func isNoPasswordSet(_ error: RedisError) -> Bool {
        let message = error.message.lowercased()
        return message.contains("no password is set") || message.contains("without any password configured")
    }

    /// A name `CLIENT SETNAME` takes: printable ASCII without spaces (anything else becomes "-"), "PuggleDB" when empty.
    static func clientName(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "PuggleDB" }
        return String(trimmed.unicodeScalars.map { (0x21...0x7E).contains($0.value) ? Character($0) : "-" })
    }
}
