import Foundation
import PuggleDBKit

/// What the fake AWS endpoint needs from the stand-in's shared state, which conforms: the clusters' and workgroups'
/// states that the fronts read, the temporary database credentials the fronts take, the sessions a pause or a reboot
/// ends, and the record of what happened. `RedshiftStandInAWSMemoryHost` plays it in tests of the endpoint alone.
public protocol RedshiftStandInAWSHost: Actor {
    /// The clusters, workgroups, namespaces and snapshots AWS describes, with their states. The fake AWS endpoint seeds
    /// it when it starts (unless something seeded it already) and changes it as requests and time move it on. The
    /// fronts ask it `admission(to:deployment:at:)` before they take a connection.
    var controlPlane: RedshiftStandInControlPlane { get set }

    /// Amazon S3's buckets and objects, which the fake AWS endpoint serves and the fronts' COPY and UNLOAD read and
    /// write.
    nonisolated var objectStore: RedshiftStandInS3Store { get }

    /// Keeps temporary database credentials the fake AWS endpoint issued, so the fronts take them until they expire.
    func issue(_ credential: RedshiftStandInDatabaseCredential)

    /// Ends every session on a cluster or workgroup (its identifier or name), as a pause, a reboot or a resize does,
    /// telling each client `reason`.
    func endSessions(on target: String, reason: String) async

    /// Records what happened: the fake AWS endpoint sends `awsRequest` and `stateChanged`.
    func record(_ event: RedshiftStandInEvent)
}

extension RedshiftStandInAWSHost {
    /// Runs `change` on the control plane inside the host, so what it reads and what it changes happen at once.
    public func withControlPlane<Result: Sendable>(_ change: @Sendable (inout RedshiftStandInControlPlane) -> Result) -> Result {
        change(&controlPlane)
    }

    /// Makes the changes that ended by `date` final and records their new states, in one step so nothing else is
    /// recorded between a change ending and its record. Returns the sessions still to end, with the reason each is told.
    func settleControlPlane(at date: Date) -> [(target: String, reason: String)] {
        var sessionsToEnd: [(target: String, reason: String)] = []
        for effect in controlPlane.settle(at: date) {
            switch effect {
            case .stateChanged(let resource, let status):
                record(.stateChanged(resource: resource, status: status))
            case .endSessions(let target, let reason):
                sessionsToEnd.append((target, reason))
            }
        }
        return sessionsToEnd
    }
}

/// Temporary database credentials the fake AWS endpoint issued (`GetClusterCredentials`, `GetClusterCredentialsWithIAM`
/// or Redshift Serverless's `GetCredentials`): what a front takes from a client that signs in with them, and who the
/// session is then. Printing them shows `****` in place of the password.
public struct RedshiftStandInDatabaseCredential: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The call that issued them.
    public enum Source: String, Sendable, Hashable, Codable {
        /// `GetClusterCredentials`, for a database user by name (a workgroup's as `redshift-serverless-<workgroup>`).
        case clusterCredentials = "GetClusterCredentials"
        /// `GetClusterCredentialsWithIAM`, for the database user the IAM identity maps to.
        case clusterCredentialsWithIAM = "GetClusterCredentialsWithIAM"
        /// Redshift Serverless's `GetCredentials`, for the database user the IAM identity maps to.
        case serverlessCredentials = "GetCredentials"
    }

    public var source: Source
    /// The user name the client signs in with: "IAM:puggle_iam", "IAMA:alice", "IAMR:puggledb-saml".
    public var signInUser: String
    /// The temporary password.
    public var password: String
    /// When the fronts stop taking them.
    public var expiration: Date
    /// The cluster's identifier or the workgroup's name they sign in to.
    public var target: String
    public var deployment: RedshiftDeployment
    /// The database they're limited to (`DbName`); nil for any.
    public var database: String?
    /// The database user the session runs as: "alice" for "IAM:alice" and "IAMA:alice" (`GetClusterCredentials`), and
    /// the sign-in name itself ("IAMR:puggledb-saml", "IAM:puggledb-tester") for the IAM identity's own credentials.
    public var sessionUser: String
    /// Whether a front makes `sessionUser` when it doesn't exist yet: "IAMA:" asks for it, and the IAM identity's own
    /// users are always made on first use.
    public var createsUser: Bool
    /// The groups the session joins for its own length (`DbGroups`).
    public var groups: [String]
    /// The IAM identity that asked for them: "arn:aws:iam::123456789012:user/puggledb-tester", or an assumed role's
    /// session ("arn:aws:sts::123456789012:assumed-role/puggledb-saml/alice").
    public var requestedBy: String

    public init(source: Source, signInUser: String, password: String, expiration: Date, target: String, deployment: RedshiftDeployment,
                database: String?, sessionUser: String, createsUser: Bool, groups: [String], requestedBy: String) {
        self.source = source
        self.signInUser = signInUser
        self.password = password
        self.expiration = expiration
        self.target = target
        self.deployment = deployment
        self.database = database
        self.sessionUser = sessionUser
        self.createsUser = createsUser
        self.groups = groups
        self.requestedBy = requestedBy
    }

    /// Whether a front still takes them at `date`.
    public func isValid(at date: Date = Date()) -> Bool {
        date < expiration
    }

    /// Whether they sign in to `target` (a cluster's identifier or a workgroup's name) of that deployment.
    public func signsIn(to target: String, deployment: RedshiftDeployment) -> Bool {
        self.target == target && self.deployment == deployment
    }

    /// Whether they may open `database`: any database when `database` (theirs) is nil.
    public func allows(database name: String) -> Bool {
        database.map { $0 == name } ?? true
    }

    public var description: String {
        "RedshiftStandInDatabaseCredential(\(source.rawValue), user: \(signInUser), password: ****, target: \(target), expiration: \(expiration))"
    }

    public var debugDescription: String { description }
}

/// Whether a cluster or workgroup takes connections now, as the control plane says.
public enum RedshiftStandInAdmission: Sendable, Hashable {
    /// It takes connections.
    case open
    /// It takes connections, but refuses writes: a classic resize copies the data to the new nodes meanwhile.
    case readOnly(status: String)
    /// It takes none: `status` is AWS's word for why ("paused", "pausing", "resuming", "rebooting", "resizing").
    case closed(status: String)

    /// Whether a connection gets in at all.
    public var takesConnections: Bool {
        if case .closed = self { return false }
        return true
    }
}

/// A host that keeps everything in memory, for the fake AWS endpoint's own tests and for running it without fronts.
public actor RedshiftStandInAWSMemoryHost: RedshiftStandInAWSHost {
    /// One `endSessions(on:reason:)` call.
    public struct EndedSessions: Sendable, Hashable {
        public var target: String
        public var reason: String
    }

    public var controlPlane: RedshiftStandInControlPlane
    public nonisolated let objectStore: RedshiftStandInS3Store
    /// The credentials issued so far, in order.
    public private(set) var credentials: [RedshiftStandInDatabaseCredential] = []
    /// The sessions ended so far, in order.
    public private(set) var endedSessions: [EndedSessions] = []
    /// The events recorded so far, in order.
    public private(set) var events: [RedshiftStandInEvent] = []

    public init(controlPlane: RedshiftStandInControlPlane = RedshiftStandInControlPlane(), objectStore: RedshiftStandInS3Store = RedshiftStandInS3Store()) {
        self.controlPlane = controlPlane
        self.objectStore = objectStore
    }

    public func issue(_ credential: RedshiftStandInDatabaseCredential) {
        credentials.append(credential)
    }

    public func endSessions(on target: String, reason: String) async {
        endedSessions.append(EndedSessions(target: target, reason: reason))
    }

    public func record(_ event: RedshiftStandInEvent) {
        events.append(event)
    }
}
