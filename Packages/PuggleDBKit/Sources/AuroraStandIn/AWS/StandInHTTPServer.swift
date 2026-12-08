import Foundation
import Network
import os

/// A small HTTP/1.1 server on a free port of 127.0.0.1, enough for AWS’s protocols: requests with a `Content-Length`
/// body, answered one at a time on each connection, which stays open for the next request unless the client says
/// otherwise. The Redshift stand-in's fake AWS endpoint and test identity providers use it too.
package final class StandInHTTPServer: Sendable {
    /// One request.
    package struct Request: Sendable {
        package var method: String
        /// The path, without its query: "/".
        package var path: String
        /// The query’s parameters, percent-decoded, in order.
        package var query: [(name: String, value: String)]
        /// The headers as sent, in order.
        package var headers: [(name: String, value: String)]
        package var body: Data

        package init(method: String, path: String = "/", query: [(name: String, value: String)] = [], headers: [(name: String, value: String)], body: Data = Data()) {
            self.method = method
            self.path = path
            self.query = query
            self.headers = headers
            self.body = body
        }

        /// A header’s value (any case), several joined with commas; nil when it isn’t there.
        package func header(_ name: String) -> String? {
            let values = headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
            return values.isEmpty ? nil : values.joined(separator: ",")
        }

        /// The body read as a form (`application/x-www-form-urlencoded`): its parameters, decoded, in order.
        package var form: [(name: String, value: String)] {
            StandInHTTPServer.parameters(String(decoding: body, as: UTF8.self), plusIsSpace: true)
        }
    }

    /// One response.
    package struct Response: Sendable {
        /// How a response ends its connection, for tests of a client's handling of broken replies.
        package enum Ending: Sendable, Hashable {
            /// The response is sent, and the connection stays open when the client asked for that.
            case reply
            /// Nothing is sent: the connection is closed.
            case drop
            /// The status line and headers are sent, promising a body that never comes: the connection is reset instead.
            case reset
        }

        package var status: Int
        package var headers: [(name: String, value: String)]
        package var body: Data
        package var ending: Ending = .reply

        package init(status: Int, headers: [(name: String, value: String)] = [], body: Data = Data()) {
            self.status = status
            self.headers = headers
            self.body = body
        }
    }

    private let listener: StandInListener
    private let connections: OSAllocatedUnfairLock<[ObjectIdentifier: NWConnection]>
    /// The port it listens on.
    package var port: UInt16 { listener.port }

    private init(listener: StandInListener, connections: OSAllocatedUnfairLock<[ObjectIdentifier: NWConnection]>) {
        self.listener = listener
        self.connections = connections
    }

    /// Starts listening and answers every request with `handler`: in plain HTTP, or over TLS with `tls`.
    package static func start(label: String, tls: NWProtocolTLS.Options? = nil,
                              handler: @escaping @Sendable (Request) async -> Response) async throws -> StandInHTTPServer {
        let connections = OSAllocatedUnfairLock<[ObjectIdentifier: NWConnection]>(initialState: [:])
        let queue = DispatchQueue(label: label + ".connections")
        let parameters = StandInListener.tcpParameters()
        if let tls { parameters.defaultProtocolStack.applicationProtocols.insert(tls, at: 0) }
        let listener = try await StandInListener.start(parameters: parameters, label: label) { connection in
            connections.withLock { $0[ObjectIdentifier(connection)] = connection }
            Task {
                await serve(connection, queue: queue, handler: handler)
                connections.withLock { _ = $0.removeValue(forKey: ObjectIdentifier(connection)) }
            }
        }
        return StandInHTTPServer(listener: listener, connections: connections)
    }

    /// Stops listening and closes every connection.
    package func stop() {
        listener.stop()
        for connection in connections.withLock({ Array($0.values) }) { connection.forceCancel() }
    }

    private static func serve(_ connection: NWConnection, queue: DispatchQueue, handler: @escaping @Sendable (Request) async -> Response) async {
        do {
            try await StandInNetwork.start(connection, queue: queue, timeout: 10)
        } catch {
            return
        }
        let stream = StandInPacketChannel(connection)
        var buffer: [UInt8] = []
        while true {
            do {
                guard let (request, keepsAlive) = try await readRequest(from: connection, buffer: &buffer) else { break }
                var response = await handler(request)
                if response.ending == .drop { break }
                if response.ending == .reset {
                    let head = "HTTP/1.1 \(response.status) \(reason(response.status))\r\nContent-Length: \(max(response.body.count, 64))\r\n\r\n"
                    try? await stream.send(Array(head.utf8) + [UInt8](response.body.prefix(response.body.count / 2)))
                    connection.forceCancel()
                    return
                }
                // A reply to HEAD says how long the body would be itself.
                if !response.headers.contains(where: { $0.name.lowercased() == "content-length" }) {
                    response.headers.append(("Content-Length", String(response.body.count)))
                }
                response.headers.append(("Date", httpDate(Date())))
                response.headers.append(("Connection", keepsAlive ? "keep-alive" : "close"))
                var head = "HTTP/1.1 \(response.status) \(reason(response.status))\r\n"
                for header in response.headers { head += "\(header.name): \(header.value)\r\n" }
                try await stream.send(Array((head + "\r\n").utf8) + [UInt8](response.body))
                if !keepsAlive { break }
            } catch {
                break
            }
        }
        connection.cancel()
    }

    /// The next request on the connection, and whether the connection stays open after it; nil when the client closed
    /// it between requests.
    private static func readRequest(from connection: NWConnection, buffer: inout [UInt8]) async throws -> (Request, Bool)? {
        let separator: [UInt8] = [13, 10, 13, 10]
        var headEnd: Int?
        while headEnd == nil {
            headEnd = buffer.firstRange(of: separator)?.lowerBound
            if headEnd != nil { break }
            guard let more = try await receive(connection) else {
                if buffer.isEmpty { return nil }
                throw StandInConnectionClosed()
            }
            buffer += more
        }
        guard let headEnd else { return nil }
        let head = String(decoding: buffer[..<headEnd], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count == 3 else { throw StandInWireError("The request line can’t be read.") }
        var headers: [(name: String, value: String)] = []
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers.append((String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
        let length = Int(headers.first { $0.name.lowercased() == "content-length" }?.value ?? "0") ?? 0
        let bodyStart = headEnd + 4
        while buffer.count < bodyStart + length {
            guard let more = try await receive(connection) else { throw StandInConnectionClosed() }
            buffer += more
        }
        let body = Data(buffer[bodyStart..<bodyStart + length])
        buffer.removeFirst(bodyStart + length)
        let target = String(requestLine[1])
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        let query = target.contains("?") ? parameters(String(target.split(separator: "?", maxSplits: 1)[1]), plusIsSpace: false) : []
        let connectionHeader = headers.first { $0.name.lowercased() == "connection" }?.value.lowercased() ?? ""
        let request = Request(method: String(requestLine[0]), path: path, query: query, headers: headers, body: body)
        return (request, connectionHeader != "close" && requestLine[2] == "HTTP/1.1")
    }

    private static func receive(_ connection: NWConnection) async throws -> [UInt8]? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: [UInt8](data))
                } else if let error {
                    continuation.resume(throwing: error)
                } else if isComplete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    /// `a=1&b=two` as decoded pairs, in order; in a form, `+` is a space.
    package static func parameters(_ text: String, plusIsSpace: Bool) -> [(name: String, value: String)] {
        text.split(separator: "&", omittingEmptySubsequences: true).map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func decode(_ part: Substring) -> String {
                let text = plusIsSpace ? part.replacingOccurrences(of: "+", with: " ") : String(part)
                return text.removingPercentEncoding ?? text
            }
            return (decode(parts[0]), parts.count > 1 ? decode(parts[1]) : "")
        }
    }

    /// "Tue, 01 Dec 2026 12:00:00 GMT".
    package static func httpDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 204: "No Content"
        case 206: "Partial Content"
        case 302: "Found"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 411: "Length Required"
        case 500: "Internal Server Error"
        default: "Status"
        }
    }
}
