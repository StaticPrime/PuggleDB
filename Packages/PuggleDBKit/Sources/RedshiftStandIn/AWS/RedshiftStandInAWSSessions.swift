import AuroraStandIn
import Foundation
import os
import PuggleDBKit

/// Who signed an AWS request: the IAM user the test keys belong to, or a role session AWS STS or IAM Identity Center's
/// portal gave out.
struct RedshiftStandInAWSCaller: Sendable, Hashable {
    /// "arn:aws:iam::123456789012:user/puggledb-tester", or "arn:aws:sts::123456789012:assumed-role/puggledb-saml/alice".
    var arn: String
    /// GetCallerIdentity's UserId: "AIDA…" for the user, "AROA…:alice" for a role session.
    var userID: String
    /// The role's name for a role session; nil for the IAM user.
    var roleName: String?
    /// The IAM user's name, or the role's.
    var name: String

    /// The database user GetClusterCredentialsWithIAM and Redshift Serverless's GetCredentials sign in as:
    /// "IAM:puggledb-tester" for the user, "IAMR:puggledb-saml" for a role.
    var databaseUser: String {
        (roleName == nil ? "IAM:" : "IAMR:") + name
    }

    /// The IAM user the test keys belong to.
    static func testUser(_ names: RedshiftStandInAWSNames) -> RedshiftStandInAWSCaller {
        RedshiftStandInAWSCaller(arn: names.testUserARN, userID: RedshiftStandInAWSNames.testUserID, roleName: nil,
                                 name: RedshiftStandInAWSNames.testUserName)
    }

    /// Whether it's a session of the role Redshift takes on to read and write S3 (`…/puggledb-copy`), which may do
    /// nothing else here.
    var isCopyRole: Bool {
        roleName == RedshiftStandInAWSSessions.copyRoleName
    }

    /// AWS's refusal of `action` on `resource` for this caller: "User: … is not authorized to perform: …".
    func denied(_ action: String, on resource: String, json: Bool = false) -> RedshiftStandInAWSError {
        RedshiftStandInAWSError(code: json ? "AccessDeniedException" : "AccessDenied",
                                message: "User: \(arn) is not authorized to perform: \(action) on resource: \(resource) because no identity-based "
                                    + "policy allows the \(action) action",
                                status: json ? 400 : 403)
    }
}

/// The temporary keys AWS STS gave out (AssumeRole, AssumeRoleWithSAML, AssumeRoleWithWebIdentity) and IAM Identity
/// Center's portal handed over (GetRoleCredentials). The request check takes each with its session token until it
/// expires.
final class RedshiftStandInAWSSessions: Sendable {
    /// One role session: its keys and who signs with them.
    struct Session: Sendable, Hashable {
        var credentials: AWSCredentials
        var expiration: Date
        var caller: RedshiftStandInAWSCaller
    }

    /// The name of the role Redshift takes on for COPY and UNLOAD.
    static let copyRoleName = "puggledb-copy"

    let names: RedshiftStandInAWSNames
    private let sessions = OSAllocatedUnfairLock<[String: Session]>(initialState: [:])

    init(names: RedshiftStandInAWSNames) {
        self.names = names
    }

    /// New keys for a session of the role `roleARN` named `sessionName`, lasting `duration` seconds from `date`.
    func issue(roleARN: String, sessionName: String, duration: TimeInterval, at date: Date) -> Session {
        let roleName = roleARN.split(separator: "/").last.map(String.init) ?? roleARN
        let roleID = "AROA" + RedshiftStandInAWSFormat.stableCharacters(17, for: "role|" + roleARN)
        let caller = RedshiftStandInAWSCaller(arn: "arn:aws:sts::\(names.account):assumed-role/\(roleName)/\(sessionName)",
                                              userID: roleID + ":" + sessionName, roleName: roleName, name: roleName)
        let credentials = AWSCredentials(accessKeyID: "ASIA" + RedshiftStandInAWSFormat.keyCharacters(16),
                                         secretAccessKey: Data(RedshiftStandInDigest.randomBytes(30)).base64EncodedString(),
                                         sessionToken: "IQoJb3JpZ2luX2Vj" + Data(RedshiftStandInDigest.randomBytes(240)).base64EncodedString())
        let session = Session(credentials: credentials, expiration: date.addingTimeInterval(duration), caller: caller)
        sessions.withLock { $0[credentials.accessKeyID] = session }
        return session
    }

    /// The session whose access key ID is `keyID`, expired or not; nil when there's none.
    func session(_ keyID: String) -> Session? {
        sessions.withLock { $0[keyID] }
    }

    /// The temporary key the request check takes for `keyID`.
    func temporaryKey(_ keyID: String) -> StandInAWSTemporaryKey? {
        session(keyID).map { StandInAWSTemporaryKey(credentials: $0.credentials, expiration: $0.expiration) }
    }

    /// Ends every session at `date`, so their keys are refused as expired from then on.
    func expireAll(at date: Date) {
        sessions.withLock { all in
            all = all.mapValues { session in
                var session = session
                session.expiration = min(session.expiration, date)
                return session
            }
        }
    }
}
