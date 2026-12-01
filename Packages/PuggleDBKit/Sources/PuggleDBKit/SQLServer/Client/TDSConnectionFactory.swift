import Foundation

/// What a Test Connection run wants to hear while a connection opens.
struct TDSOpenSteps: Sendable {
    /// The stream is open (with its TLS version, if any).
    var connected: @Sendable (_ place: String, _ tlsVersion: String?) -> Void
    /// LOGIN7 is about to go.
    var signingIn: @Sendable () -> Void
    /// The server accepted the sign-in.
    var signedIn: @Sendable () -> Void
}

/// Reads packets straight from a stream, before a connection’s reader takes over.
///
/// `@unchecked Sendable`: one task at a time uses it, while a connection signs in.
final class TDSDirectPackets: @unchecked Sendable {
    let stream: any TDSByteStream
    private(set) var splitter = TDSPacketSplitter()
    /// The session ID the server’s packets carry.
    private(set) var sessionID: UInt16 = 0

    init(stream: any TDSByteStream) {
        self.stream = stream
    }

    func next() async throws -> TDSPacket {
        while true {
            if let packet = try splitter.next() {
                if packet.sessionID != 0 { sessionID = packet.sessionID }
                return packet
            }
            splitter.append(try await stream.receive())
        }
    }

    /// The payload of one whole message.
    func message() async throws -> [UInt8] {
        var payload: [UInt8] = []
        while true {
            let packet = try await next()
            payload += packet.payload
            if packet.isEndOfMessage { return payload }
        }
    }
}

/// Opens a session’s connections: the stream (with Optional encryption’s second try), PRELOGIN, TLS, LOGIN7 and the
/// login response, then SQL Server’s interactive SET options, within the connect timeout.
struct TDSConnectionFactory: Sendable {
    let profile: SQLServerProfile
    let host: String
    let port: Int
    let plan: TDSTLSPlan
    let streams: TDSStreamOpener
    /// LOGIN7’s fields; each connection fills in its database and version.
    let login: TDSLogin.Request
    /// Nil means no limit.
    let connectTimeout: Duration?
    let commandTimeout: Duration?
    let readOnlyRefusal: (@Sendable (String) -> String?)?
    private let ids = LockedValue(0)

    init(profile: SQLServerProfile, host: String, port: Int, plan: TDSTLSPlan, streams: TDSStreamOpener, login: TDSLogin.Request, connectTimeout: Duration?,
         commandTimeout: Duration?, readOnlyRefusal: (@Sendable (String) -> String?)?) {
        self.profile = profile
        self.host = host
        self.port = port
        self.plan = plan
        self.streams = streams
        self.login = login
        self.connectTimeout = connectTimeout
        self.commandTimeout = commandTimeout
        self.readOnlyRefusal = readOnlyRefusal
    }

    /// "db.example.com:1433", for steps and errors.
    var place: String { HostAddress(host: host, port: port).displayString }

    /// A signed-in connection to `database` (nil: the login’s default). Throws `DatabaseError` with a sentence. The
    /// stream has the connect timeout to open; signing in has what’s left of it.
    func open(database: String?, steps: TDSOpenSteps? = nil) async throws -> TDSClientConnection {
        let clock = ContinuousClock()
        let started = clock.now
        let stream = try await openStream()
        steps?.connected(place, stream.tlsVersion)
        let place = place
        // The sentence names the connect timeout, though only what's left of it is waited.
        let seconds = connectTimeout?.wholeSecondsText ?? ""
        let remaining = connectTimeout.map { max($0 - started.duration(to: clock.now), .seconds(1)) }
        return try await TDSDeadline.run(remaining, expire: { stream.close() }, onTimeout: {
            DatabaseError.connection(message: "\(place) didn’t finish signing in within \(seconds).")
        }) {
            try await withTaskCancellationHandler {
                try await signIn(on: stream, database: database, steps: steps)
            } onCancel: {
                stream.close()
            }
        }
    }

    /// The stream, with Optional encryption’s second try when the server offers TLS for the login alone.
    private func openStream() async throws -> any TDSByteStream {
        let strict = profile.encryption == .strict
        var encryption = TDSPrelogin.request(for: profile.encryption, knownUnforced: TDSEncryptionMemory.isUnforced(place))
        for _ in 0..<3 {
            do {
                return try await streams.open(host: host, port: port, mode: strict ? .strict(plan: plan) : .prelogin(encryption: encryption, plan: plan),
                                              timeout: connectTimeout).stream
            } catch let reconnect as TDSReconnect {
                if case .reconnectEncrypted = reconnect.outcome {
                    TDSEncryptionMemory.remember(unforced: place)
                    encryption = .on
                } else {
                    TDSEncryptionMemory.forget(place)
                    encryption = .off
                }
            }
        }
        throw DatabaseError.connection(message: "\(place) kept changing its answer about encryption, so PuggleDB stopped trying.")
    }

    private func signIn(on stream: any TDSByteStream, database: String?, steps: TDSOpenSteps?) async throws -> TDSClientConnection {
        let strict = profile.encryption == .strict
        do {
            let packets = TDSDirectPackets(stream: stream)
            if strict {
                // TDS 8.0: PRELOGIN travels inside TLS, and its ENCRYPTION answer means nothing.
                for packet in TDSPackets.split(TDSPrelogin.request(encryption: .notSupported), type: .prelogin, size: TDSPackets.initialSize) {
                    try await stream.send(packet)
                }
                _ = try TDSPrelogin.parse(try await packets.message())
            }
            steps?.signingIn()
            var request = login
            request.database = database ?? ""
            request.tdsVersion = strict ? TDSLogin.tds80 : TDSLogin.tds74
            let requested = min(max(login.packetSize, TDSPackets.minimumSize), TDSPackets.maximumSize)
            request.packetSize = stream.tlsVersion != nil ? min(requested, TDSPackets.maximumSizeWithTLS) : requested
            for packet in TDSPackets.split(TDSLogin.message(request), type: .login7, size: TDSPackets.initialSize) {
                try await stream.send(packet)
            }
            let reader = TDSTokenReader(source: { try await packets.next() })
            reader.beginMessage()
            var response = TDSLogin.Response()
            while let token = try await reader.nextToken() {
                response.add(token)
            }
            guard let ack = response.loginAck else {
                throw TDSLoginErrors.describe(response.errors, user: login.userName, database: database ?? "", place: place)
            }
            if let routing = response.routing {
                let target = HostAddress(host: routing.host, port: routing.port).displayString
                throw DatabaseError.connection(message: "\(place) sent the connection on to \(target) (Azure’s gateway, or an availability group’s read-only routing), which PuggleDB doesn’t follow yet. Connect to \(target) directly.")
            }
            guard ack.tdsVersion >= TDSLogin.tds74 || ack.tdsVersion == TDSLogin.tds80 else {
                throw DatabaseError.configuration(message: "\(place) runs a SQL Server older than 2012 (TDS \(ack.tdsVersionText)), which PuggleDB doesn’t support.")
            }
            steps?.signedIn()
            let id = ids.withLock { value -> Int in
                value += 1
                return value
            }
            let startup = TDSClientConnection.Startup(
                id: id, database: response.database ?? database ?? "", processID: Int(packets.sessionID), place: place, tdsVersion: ack.tdsVersionText,
                packetSize: response.packetSize ?? TDSPackets.initialSize, login: response, readOnlyRefusal: readOnlyRefusal, commandTimeout: commandTimeout
            )
            let connection = TDSClientConnection(stream: stream, splitter: packets.splitter, startup: startup)
            do {
                _ = try await connection.runInternal(TDSClientConnection.sessionDefaults)
            } catch {
                await connection.close()
                throw error
            }
            return connection
        } catch let error as TDSProtocolError {
            stream.close()
            throw DatabaseError.connection(message: "\(place) answered the sign-in with data PuggleDB couldn’t read (\(error.reason)).")
        } catch {
            stream.close()
            throw error
        }
    }
}
