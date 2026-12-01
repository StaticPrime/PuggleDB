import Foundation

/// What one connection has sent and received, counted by the client since it signed in: the console’s Client
/// Statistics. For one run, take the counters before and after it and subtract (`since`).
public struct SQLServerClientStatistics: Hashable, Sendable, Codable {
    /// Requests sent and answered.
    public var roundTrips: Int
    /// TDS packets sent and received.
    public var packetsSent: Int
    public var packetsReceived: Int
    /// Bytes sent and received, packet headers included (before TLS).
    public var bytesSent: Int
    public var bytesReceived: Int
    /// SELECT statements that returned a result set, and the rows they returned (those `maxRows` dropped included).
    public var selectStatements: Int
    public var rowsSelected: Int
    /// INSERT, UPDATE, DELETE and MERGE statements, and the rows they changed.
    public var changeStatements: Int
    public var rowsChanged: Int
    /// Transactions begun.
    public var transactions: Int
    /// Time spent waiting for the server: from a request’s last packet leaving to its answer’s first packet arriving.
    public var serverTime: Duration
    /// Time from each request’s first packet to the end of its answer.
    public var totalTime: Duration

    public init(roundTrips: Int = 0, packetsSent: Int = 0, packetsReceived: Int = 0, bytesSent: Int = 0, bytesReceived: Int = 0,
                selectStatements: Int = 0, rowsSelected: Int = 0, changeStatements: Int = 0, rowsChanged: Int = 0, transactions: Int = 0,
                serverTime: Duration = .zero, totalTime: Duration = .zero) {
        self.roundTrips = roundTrips
        self.packetsSent = packetsSent
        self.packetsReceived = packetsReceived
        self.bytesSent = bytesSent
        self.bytesReceived = bytesReceived
        self.selectStatements = selectStatements
        self.rowsSelected = rowsSelected
        self.changeStatements = changeStatements
        self.rowsChanged = rowsChanged
        self.transactions = transactions
        self.serverTime = serverTime
        self.totalTime = totalTime
    }

    /// Time the client spent on its side: the total less the server’s.
    public var clientTime: Duration { max(totalTime - serverTime, .zero) }

    /// The counts since `earlier`, a snapshot of the same connection taken before.
    public func since(_ earlier: SQLServerClientStatistics) -> SQLServerClientStatistics {
        SQLServerClientStatistics(
            roundTrips: roundTrips - earlier.roundTrips, packetsSent: packetsSent - earlier.packetsSent,
            packetsReceived: packetsReceived - earlier.packetsReceived, bytesSent: bytesSent - earlier.bytesSent,
            bytesReceived: bytesReceived - earlier.bytesReceived, selectStatements: selectStatements - earlier.selectStatements,
            rowsSelected: rowsSelected - earlier.rowsSelected, changeStatements: changeStatements - earlier.changeStatements,
            rowsChanged: rowsChanged - earlier.rowsChanged, transactions: transactions - earlier.transactions,
            serverTime: serverTime - earlier.serverTime, totalTime: totalTime - earlier.totalTime
        )
    }
}

extension SQLServerConnection {
    /// Connections without counters (scripted ones in tests) report none.
    public var clientStatistics: SQLServerClientStatistics {
        get async { SQLServerClientStatistics() }
    }
}
