import Foundation
import PuggleDBKit

// MARK: - What the loader gives back

/// What a COPY or UNLOAD that ran gives the client: its INFO notices, then CommandComplete with `commandTag` ("COPY" or
/// "UNLOAD", with no count, as Redshift sends them), and the count `pg_last_copy_count()` or `pg_last_unload_count()`
/// reports after it.
struct RedshiftStandInLoadResult: Sendable, Equatable {
    var commandTag: String
    var notices: [RedshiftStandInNotice]
    var rowCount: Int64
}

/// Why the loader refuses a statement, before it becomes the client's refusal: Redshift's SQLSTATE and words, or the
/// stand-in's own sentence for what Redshift does and the stand-in can't play.
struct RedshiftStandInLoadProblem: Error, Sendable, Equatable {
    var code: String
    var message: String
    var detail: String?
    var isGap = false

    init(code: String, message: String, detail: String? = nil, isGap: Bool = false) {
        self.code = code
        self.message = message
        self.detail = detail
        self.isGap = isGap
    }

    /// "The local Redshift stand-in doesn't support …", the stand-in's own sentence, which no test can take for Redshift's.
    static func gap(_ what: String) -> Self {
        Self(code: "0A000", message: "The local Redshift stand-in doesn't support \(what).", isGap: true)
    }
}

// MARK: - The loader

/// The stand-in's COPY from Amazon S3 and UNLOAD to it, run against its own S3 (`RedshiftStandInS3Store`) and the
/// session's server connection:
/// - COPY reads the objects at a prefix or in a manifest, parses their rows itself (text, CSV, fixed-width or JSON,
///   GZIP or not), checks each value as Redshift's loader does, and inserts the good rows on the session's connection,
///   in its transaction, so a ROLLBACK undoes them. The rows it can't load go to STL_LOAD_ERRORS and
///   SYS_LOAD_ERROR_DETAIL; as many as MAXERROR allows or more fail the COPY in Redshift's words.
/// - UNLOAD runs its query on the session's connection and writes the rows to objects named as Redshift names them,
///   refusing when objects are there already unless ALLOWOVERWRITE, with a manifest when asked.
/// - Each COPY and UNLOAD is recorded in the load and unload history, written as the server's superuser outside the
///   session's transaction, so the history outlives a ROLLBACK as Redshift's system tables do.
///
/// The IAM roles a statement names must be attached to its cluster or namespace in the control plane; the COPY role
/// (`…/puggledb-copy`) and the test keys reach the test bucket, and nobody reaches the private one.
struct RedshiftStandInLoader: Sendable {
    let configuration: RedshiftStandInConfiguration
    let host: any RedshiftStandInAWSHost
    let now: @Sendable () -> Date

    init(configuration: RedshiftStandInConfiguration, host: any RedshiftStandInAWSHost, now: @escaping @Sendable () -> Date = { Date() }) {
        self.configuration = configuration
        self.host = host
        self.now = now
    }

    /// The session a statement runs in, and how the loader reaches the server.
    struct Context: Sendable {
        var session: RedshiftStandInSQLSession
        /// The cluster's identifier or the workgroup's name the session is on.
        var target: String
        /// The statement's query ID, which `pg_last_copy_id()` and the system tables report.
        var queryID: Int64
        /// Runs SQL as one simple Query on the session's own server connection, in its transaction, and returns each
        /// statement's rows; throws `RedshiftStandInBackendRefusal` with the server's error.
        var connection: @Sendable (String) async throws -> [RedshiftStandInRows]
        /// Runs SQL as the server's superuser in the session's database, outside the session's transaction: the load
        /// and unload history.
        var superuser: @Sendable (String) async throws -> [RedshiftStandInRows]
        /// The session's transaction status as the last reply on `connection` left it, when the front keeps it. The
        /// loader then reads it after a statement of its own, which the statements the client sent before reach the
        /// server ahead of: an extended-protocol batch's BEGIN, not yet answered when the session's status was taken.
        var transactionStatus: (@Sendable () -> UInt8)?

        init(session: RedshiftStandInSQLSession, target: String, queryID: Int64,
             connection: @escaping @Sendable (String) async throws -> [RedshiftStandInRows],
             superuser: @escaping @Sendable (String) async throws -> [RedshiftStandInRows],
             transactionStatus: (@Sendable () -> UInt8)? = nil) {
            self.session = session
            self.target = target
            self.queryID = queryID
            self.connection = connection
            self.superuser = superuser
            self.transactionStatus = transactionStatus
        }
    }

    /// Runs a COPY or an UNLOAD. Throws `RedshiftStandInRefusal`: Redshift's words (or the stand-in's own sentence) for
    /// what the loader refuses, after failing the session's transaction block on the server when it's in one, and the
    /// server's own words when the server refuses what the loader sends. Other errors are the connection's.
    func run(_ statement: RedshiftStandInLoadStatement, in context: Context) async throws -> RedshiftStandInLoadResult {
        var context = context
        do {
            if let status = context.transactionStatus {
                // What the client sent before reaches the server first, so the session's status is the server's own; a
                // failed block takes nothing more, and the server says so in its own words.
                _ = try await context.connection("SELECT 1")
                context.session.transactionStatus = status()
            } else if context.session.transactionStatus == UInt8(ascii: "E") {
                _ = try await context.connection("SELECT 1")
            }
            switch statement.kind {
            case .copy: return try await copy(statement, in: context)
            case .unload: return try await unload(statement, in: context)
            }
        } catch let problem as RedshiftStandInLoadProblem {
            throw await refusal(problem, statement, in: context)
        } catch let server as RedshiftStandInBackendRefusal {
            // The server refused what the loader sent (an UNLOAD's query, a row a constraint refuses): its words, and
            // the block it failed stays failed.
            throw RedshiftStandInRefusal(code: server.notice.sqlState, message: server.notice.message, detail: server.notice.value("D"),
                                         hint: server.notice.value("H"), rule: statement.kind.rule.id, logText: statement.logText)
        }
    }

    /// Runs a COPY or an UNLOAD for a front: `connection` runs SQL on the session's own server connection,
    /// `transactionStatus` is the status its last reply left, and the history is written on the backend's superuser
    /// links to the session's database.
    func run(_ statement: RedshiftStandInLoadStatement, session: RedshiftStandInSQLSession, target: String, queryID: Int64,
             backend: RedshiftStandInBackend, connection: @escaping @Sendable (String) async throws -> [RedshiftStandInRows],
             transactionStatus: (@Sendable () -> UInt8)? = nil) async throws -> RedshiftStandInLoadResult {
        let database = session.database
        let context = Context(session: session, target: target, queryID: queryID, connection: connection, superuser: { sql in
            try await backend.withLink(to: database) { try await $0.run(sql) }
        }, transactionStatus: transactionStatus)
        return try await run(statement, in: context)
    }

    /// The client's refusal for `problem`. Inside a transaction block the block fails on the server too, as any error
    /// fails it on Redshift.
    func refusal(_ problem: RedshiftStandInLoadProblem, _ statement: RedshiftStandInLoadStatement, in context: Context) async -> RedshiftStandInRefusal {
        let refusal = RedshiftStandInRefusal(code: problem.code, message: problem.message, detail: problem.detail, isGap: problem.isGap,
                                             rule: statement.kind.rule.id, logText: statement.logText)
        if context.session.isInTransactionBlock {
            _ = try? await context.connection(refusal.backendSQL)
        }
        return refusal
    }

    // MARK: Who reads and writes Amazon S3

    /// Who a statement reads or writes Amazon S3 as, from its authorization.
    struct Access: Sendable, Equatable {
        var principal: RedshiftStandInS3Store.Principal
        /// The IAM role (the last of a chain) taken on; nil for access keys.
        var roleARN: String?
    }

    /// Who `statement` reads or writes Amazon S3 as: an IAM role attached to the session's cluster or namespace
    /// (`IAM_ROLE default` is the first attached), a chain of roles starting with one, or the test keys. Throws a
    /// problem in Redshift's words for a role that isn't attached and keys that aren't the account's.
    func access(for statement: RedshiftStandInLoadStatement, in context: Context) async throws -> Access {
        var roles: [String] = []
        var keyID: String?
        var secret: String?
        var token: String?
        var seen: Set<String> = []
        for option in statement.authorization {
            let name = option.name.uppercased()
            guard seen.insert(name).inserted else { throw RedshiftStandInLoadSentences.redundantOptions }
            let value = option.value ?? ""
            switch name {
            case "IAM_ROLE":
                if value.uppercased() == "SESSION" { throw RedshiftStandInLoadProblem.gap("\(statement.kind.rawValue) with IAM_ROLE 'SESSION'") }
                roles = value.lowercased() == "default" ? ["default"] : value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            case "ACCESS_KEY_ID": keyID = value
            case "SECRET_ACCESS_KEY": secret = value
            case "SESSION_TOKEN": token = value
            case "CREDENTIALS":
                for part in value.split(separator: ";") {
                    let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    guard pair.count == 2 else { throw RedshiftStandInLoadSentences.invalidCredentials }
                    switch pair[0].lowercased() {
                    case "aws_iam_role": roles = pair[1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    case "aws_access_key_id": keyID = pair[1]
                    case "aws_secret_access_key": secret = pair[1]
                    case "token": token = pair[1]
                    default: throw RedshiftStandInLoadSentences.invalidCredentials
                    }
                }
                guard !roles.isEmpty || (keyID != nil && secret != nil) else { throw RedshiftStandInLoadSentences.invalidCredentials }
            default:
                throw RedshiftStandInLoadProblem.gap("\(statement.kind.rawValue) with \(name)")
            }
        }
        if !roles.isEmpty {
            guard keyID == nil, secret == nil, token == nil else { throw RedshiftStandInLoadSentences.redundantOptions }
            return try await roleAccess(roles, statement: statement, in: context)
        }
        guard let keyID, let secret else {
            if keyID != nil || secret != nil { throw RedshiftStandInLoadSentences.invalidCredentials }
            throw RedshiftStandInLoadProblem.gap("\(statement.kind.rawValue) without IAM_ROLE, CREDENTIALS or access keys")
        }
        guard keyID == configuration.accessKeyID else {
            if token != nil { throw RedshiftStandInLoadProblem.gap("\(statement.kind.rawValue) with temporary access keys") }
            throw RedshiftStandInLoadSentences.s3Exception(.invalidAccessKeyID, context: "", queryID: context.queryID)
        }
        guard secret == configuration.secretAccessKey else {
            throw RedshiftStandInLoadSentences.s3Exception(.signatureDoesNotMatch, context: "", queryID: context.queryID)
        }
        return Access(principal: .testUser, roleARN: nil)
    }

    /// The access a chain of roles gives: the first must be attached to the session's cluster or namespace, and each
    /// one after it must be one of the account's roles.
    private func roleAccess(_ roles: [String], statement: RedshiftStandInLoadStatement, in context: Context) async throws -> Access {
        let deployment = context.session.deployment
        let target = context.target
        let attached = await host.withControlPlane { plane -> [String] in
            if deployment == .serverless {
                guard let workgroup = plane.workgroup(target) else { return [] }
                return plane.namespace(workgroup.namespaceName)?.iamRoles ?? []
            }
            return plane.cluster(target)?.iamRoles ?? []
        }
        var chain = roles
        if chain == ["default"] {
            guard let first = attached.first else { throw RedshiftStandInLoadSentences.noDefaultRole }
            chain = [first]
        }
        for arn in chain where RedshiftStandInLoadSentences.roleName(arn) == nil {
            throw RedshiftStandInLoadSentences.invalidRole(arn)
        }
        let user = RedshiftStandInLoadSentences.databaseUserARN(region: configuration.region, account: configuration.account, target: target,
                                                                user: context.session.user, deployment: deployment)
        guard let first = chain.first, attached.contains(first) else {
            throw RedshiftStandInLoadSentences.notAuthorized(user, role: chain.first ?? "", queryID: context.queryID)
        }
        for (previous, next) in zip(chain, chain.dropFirst()) where !configuration.iamRoles.contains(next) {
            throw RedshiftStandInLoadSentences.notAuthorized(previous, role: next, queryID: context.queryID)
        }
        let last = chain.last ?? first
        return Access(principal: .role(RedshiftStandInLoadSentences.roleName(last) ?? ""), roleARN: last)
    }

    /// Checks that `access` reaches `bucket` from REGION `region` (nil for the cluster's own): the bucket is in the
    /// account's region, exists, and lets the principal in. `context` is what S3's errors say was being done.
    func check(bucket: String, access: Access, region: String?, doing what: String, in context: Context) throws {
        if let region, region.lowercased() != configuration.region.lowercased() {
            throw RedshiftStandInLoadSentences.s3Exception(.permanentRedirect, context: what, queryID: context.queryID)
        }
        guard host.objectStore.hasBucket(bucket) else {
            throw RedshiftStandInLoadSentences.s3Exception(.noSuchBucket, context: what, queryID: context.queryID)
        }
        guard RedshiftStandInS3Store.allows(access.principal, bucket: bucket) else {
            throw RedshiftStandInLoadSentences.s3Exception(.accessDenied, context: what, queryID: context.queryID)
        }
    }

    // MARK: The history

    /// Writes the history SQL as the server's superuser; a history that can't be written doesn't fail the statement.
    func record(_ sql: [String], in context: Context) async {
        guard !sql.isEmpty else { return }
        _ = try? await context.superuser(sql.joined(separator: ";\n"))
    }
}

extension RedshiftStandInLoadStatement.Kind {
    /// The rule the statement runs under, which its refusals name.
    var rule: RedshiftStandInRule {
        self == .copy ? RedshiftStandInRules.copy : RedshiftStandInRules.unload
    }
}

extension RedshiftStandInState {
    /// The stand-in's COPY and UNLOAD, against its Amazon S3 and control plane.
    nonisolated var loader: RedshiftStandInLoader {
        RedshiftStandInLoader(configuration: configuration, host: self)
    }
}

// MARK: - SQL the loader writes

/// Literals and names in the SQL the loader sends the server.
enum RedshiftStandInLoadSQL {
    /// `text` as an escape string (`E'…'`), right whatever `standard_conforming_strings` says.
    static func literal(_ text: String) -> String {
        "E'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// `text` as an escape string, or NULL.
    static func literal(_ text: String?) -> String {
        text.map(literal) ?? "NULL"
    }

    /// `date` as a `timestamp` literal in UTC, to the microsecond.
    static func timestamp(_ date: Date) -> String {
        literal(RedshiftStandInDateTime.text(of: date)) + "::timestamp"
    }

    /// Runs `body` only when the table `table` exists: the history tables a newer setup adds.
    static func ifTableExists(_ table: String, _ body: String) -> String {
        "DO " + RedshiftStandInSQLText.dollarQuoted("BEGIN IF pg_catalog.to_regclass(\(literal(table))) IS NOT NULL THEN \(body); END IF; END")
    }
}

// MARK: - Redshift's words

/// Every sentence the loader says, in one place, so a live round against real Redshift can correct them together.
/// Sentences known from Redshift's documentation or its replies are marked so; the others are the stand-in's best
/// reading of Redshift's style, and refuse what Redshift refuses even where its words may differ.
enum RedshiftStandInLoadSentences {
    /// A rule line of Redshift's error DETAIL block.
    static let rule = "  " + String(repeating: "-", count: 47)

    /// Redshift's DETAIL block for a load or Amazon S3 error: the error again, its code, its context and the query.
    static func detail(error: String, code: Int, context: String, queryID: Int64) -> String {
        "\n" + [rule, "  error:  \(error)", "  code:      \(code)", "  context:   \(context)", "  query:     \(queryID)", rule].joined(separator: "\n") + "\n"
    }

    /// An error with Redshift's DETAIL block, SQLSTATE XX000.
    static func internalError(_ message: String, code: Int, context: String = "", queryID: Int64) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "XX000", message: message, detail: detail(error: message, code: code, context: context, queryID: queryID))
    }

    // MARK: Loads (known)

    /// INFO after a COPY: "Load into table 'sales' completed, 3 record(s) loaded successfully."
    static func loaded(_ table: String, rows: Int) -> String {
        "Load into table '\(table)' completed, \(rows) record(s) loaded successfully."
    }

    /// INFO after a COPY that left rows out under MAXERROR; Serverless names SYS_LOAD_ERROR_DETAIL.
    static func notLoaded(_ table: String, rows: Int, deployment: RedshiftDeployment) -> String {
        "Load into table '\(table)' completed, \(rows) record(s) could not be loaded.  Check '\(errorTable(deployment))' system table for details."
    }

    /// The COPY that failed on its data: "Load into table 'sales' failed.  Check 'stl_load_errors' system table for details."
    static func loadFailed(_ table: String, deployment: RedshiftDeployment) -> String {
        "Load into table '\(table)' failed.  Check '\(errorTable(deployment))' system table for details."
    }

    /// The system table a load's errors are in: STL_LOAD_ERRORS, or on Serverless SYS_LOAD_ERROR_DETAIL.
    static func errorTable(_ deployment: RedshiftDeployment) -> String {
        deployment == .serverless ? "sys_load_error_detail" : "stl_load_errors"
    }

    /// UNCONFIRMED: INFO after a COPY whose rows had invalid UTF-8 replaced (ACCEPTINVCHARS).
    static func replaced(_ table: String, rows: Int) -> String {
        "Load into table '\(table)' completed, \(rows) record(s) were loaded with replacements made for ACCEPTINVCHARS. Check 'stl_replacements' system table for details."
    }

    /// INFO after an UNLOAD: "UNLOAD completed, 3 record(s) unloaded successfully."
    static func unloaded(rows: Int) -> String {
        "UNLOAD completed, \(rows) record(s) unloaded successfully."
    }

    /// COPY into a table that isn't there.
    static func noTable(_ name: String) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "42P01", message: "Cannot COPY into nonexistent table \(name)")
    }

    /// COPY by a user who may not insert into the table (PostgreSQL 8's words, which Redshift keeps).
    static func noInsert(_ table: String) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "42501", message: "permission denied for relation \(table)")
    }

    /// The same option twice, or authorizations that don't go together (PostgreSQL 8's words).
    static let redundantOptions = RedshiftStandInLoadProblem(code: "42601", message: "conflicting or redundant options")

    /// CREDENTIALS that aren't a role or a pair of keys.
    static let invalidCredentials = RedshiftStandInLoadProblem(
        code: "XX000",
        message: "Invalid credentials. Must be of the format: credentials 'aws_iam_role=...' or 'aws_access_key_id=...;aws_secret_access_key=...[;token=...]'")

    /// A role the session's cluster or namespace may not take on (8001).
    static func notAuthorized(_ who: String, role: String, queryID: Int64) -> RedshiftStandInLoadProblem {
        let message = "User \(who) is not authorized to assume IAM Role \(role)"
        return RedshiftStandInLoadProblem(code: "XX000", message: message,
                                          detail: detail(error: message, code: 8001, context: "IAM Role=\(role)", queryID: queryID))
    }

    /// The database user's ARN in "is not authorized to assume IAM Role": `arn:aws:redshift:<region>:<account>:dbuser:<cluster>/<user>`.
    static func databaseUserARN(region: String, account: String, target: String, user: String, deployment: RedshiftDeployment) -> String {
        "arn:aws:redshift:\(region):\(account):dbuser:\(target)/\(user)"
    }

    /// The role name of an IAM role ARN (`arn:aws:iam::<12 digits>:role/[path/]name`); nil for anything else.
    static func roleName(_ arn: String) -> String? {
        let parts = arn.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
        guard parts.count == 6, parts[0] == "arn", parts[1].hasPrefix("aws"), parts[2] == "iam", parts[3].isEmpty, parts[4].count == 12,
              parts[4].allSatisfy(\.isNumber), parts[5].hasPrefix("role/") else { return nil }
        let name = parts[5].split(separator: "/").last.map(String.init) ?? ""
        return parts[5].count > 5 && !name.isEmpty ? name : nil
    }

    /// An Amazon S3 error as Redshift reports it: "S3ServiceException:Access Denied,Status 403,Error AccessDenied,Rid …,ExtRid …,CanRetry 1".
    struct S3Error: Sendable {
        var message: String
        var status: Int
        var code: String

        static let accessDenied = S3Error(message: "Access Denied", status: 403, code: "AccessDenied")
        static let noSuchBucket = S3Error(message: "The specified bucket does not exist", status: 404, code: "NoSuchBucket")
        static let noSuchKey = S3Error(message: "The specified key does not exist.", status: 404, code: "NoSuchKey")
        static let permanentRedirect = S3Error(
            message: "The bucket you are attempting to access must be addressed using the specified endpoint. Please send all future requests to this endpoint.",
            status: 301, code: "PermanentRedirect")
        static let invalidAccessKeyID = S3Error(message: "The AWS Access Key Id you provided does not exist in our records.", status: 403,
                                                code: "InvalidAccessKeyId")
        static let signatureDoesNotMatch = S3Error(
            message: "The request signature we calculated does not match the signature you provided. Check your key and signing method.", status: 403,
            code: "SignatureDoesNotMatch")
    }

    static func s3Exception(_ error: S3Error, context: String, queryID: Int64) -> RedshiftStandInLoadProblem {
        let request = UUID().uuidString
        let message = "S3ServiceException:\(error.message),Status \(error.status),Error \(error.code),Rid \(RedshiftStandInS3API.shortID(request)),"
            + "ExtRid \(RedshiftStandInS3API.hostID(request)),CanRetry 1"
        return internalError(message, code: 8001, context: context, queryID: queryID)
    }

    /// COPY from a prefix that names no object.
    static func noPrefix(_ prefix: String, queryID: Int64) -> RedshiftStandInLoadProblem {
        internalError("The specified S3 prefix '\(prefix)' does not exist", code: 8001, queryID: queryID)
    }

    /// COPY with MANIFEST naming a prefix rather than the manifest itself (load error 8001).
    static func manifestNeedsObject(queryID: Int64) -> RedshiftStandInLoadProblem {
        internalError("COPY with MANIFEST parameter requires full path of an Amazon S3 object.", code: 8001, queryID: queryID)
    }

    /// A manifest that isn't JSON with an `entries` array of `url`s.
    static func manifestNotJSON(_ url: String, queryID: Int64) -> RedshiftStandInLoadProblem {
        internalError("Manifest file is not in correct json format", code: 8001, context: url, queryID: queryID)
    }

    /// UNLOAD to a prefix with objects under it, without ALLOWOVERWRITE.
    static func destinationNotEmpty(queryID: Int64) -> RedshiftStandInLoadProblem {
        internalError("Specified unload destination on S3 is not empty. Consider using a different bucket / prefix, manifest file, cleaning existing files, "
                      + "or using the ALLOWOVERWRITE option.", code: 8001, queryID: queryID)
    }

    // MARK: Loads (UNCONFIRMED)

    /// UNCONFIRMED: IAM_ROLE default with no role attached.
    static let noDefaultRole = RedshiftStandInLoadProblem(code: "XX000", message: "Default IAM role is not set for this cluster or namespace.")

    /// UNCONFIRMED: an IAM_ROLE that isn't a role ARN.
    static func invalidRole(_ arn: String) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "XX000", message: "Invalid IAM Role ARN: \(arn)")
    }

    /// UNCONFIRMED: a location that isn't `s3://bucket/…`.
    static func invalidLocation(_ location: String) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "XX000", message: "Invalid Amazon S3 location: '\(location)'")
    }

    /// UNCONFIRMED: two options that don't go together, as Redshift's reference lists them.
    static func incompatible(_ first: String, _ second: String) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "42601", message: "\(first) can't be used with \(second)")
    }

    /// UNCONFIRMED: an option's argument out of its range or form.
    static func invalidArgument(_ option: String, _ value: String, _ why: String) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "42601", message: "Invalid \(option) argument '\(value)': \(why)")
    }

    /// UNCONFIRMED: an option that needs another.
    static func needs(_ option: String, _ other: String) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "42601", message: "\(option) can be used only with \(other)")
    }

    /// UNCONFIRMED: a manifest's mandatory file that isn't there (load error 1212).
    static func mandatoryMissing(_ url: String, queryID: Int64) -> RedshiftStandInLoadProblem {
        internalError("Manifest file entry '\(url)' is mandatory and was not found", code: 1212, context: url, queryID: queryID)
    }

    /// UNCONFIRMED: a manifest none of whose files are there.
    static func manifestEmpty(_ url: String, queryID: Int64) -> RedshiftStandInLoadProblem {
        internalError("No files found to load from manifest '\(url)'", code: 1212, context: url, queryID: queryID)
    }

    /// UNCONFIRMED: a GZIP file that isn't one.
    static func notGzip(_ url: String, queryID: Int64) -> RedshiftStandInLoadProblem {
        internalError("gzip: invalid compressed data--format violated", code: 1216, context: url, queryID: queryID)
    }

    /// UNCONFIRMED: a column list that names a column twice, or one the table doesn't have (PostgreSQL 8's words).
    static func duplicateColumn(_ column: String) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "42701", message: "column \"\(column)\" specified more than once")
    }

    static func noColumn(_ column: String, table: String) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "42703", message: "column \"\(column)\" of relation \"\(table)\" does not exist")
    }

    /// UNCONFIRMED: an IDENTITY column in the column list without EXPLICIT_IDS, or EXPLICIT_IDS without it.
    static func identityColumn(_ column: String) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "0A000", message: "cannot set an identity column to a value: \"\(column)\" needs EXPLICIT_IDS")
    }

    static func explicitIDsNeedColumn(_ column: String) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "42601", message: "EXPLICIT_IDS needs the IDENTITY column \"\(column)\" in the column list")
    }

    /// UNCONFIRMED: COPY into another database, or into something that isn't a table (PostgreSQL 8's words).
    static func crossDatabase(_ name: String) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "0A000", message: "cross-database references are not implemented: \(name)")
    }

    static func notATable(_ name: String) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "42809", message: "cannot copy to non-table relation \"\(name)\"")
    }

    /// UNCONFIRMED: UNLOAD of a query whose outer SELECT has a LIMIT, which Redshift's reference rules out.
    static let unloadLimit = RedshiftStandInLoadProblem(code: "0A000", message: "Limit clause is not supported in the outer select of an UNLOAD query")

    /// UNCONFIRMED: UNLOAD of something other than a SELECT.
    static let unloadNeedsSelect = RedshiftStandInLoadProblem(code: "42601", message: "UNLOAD needs a SELECT query")

    /// UNCONFIRMED: FIXEDWIDTH UNLOAD of a value wider than its column (Redshift's reference says FIXEDWIDTH doesn't
    /// truncate).
    static func tooWide(_ column: String, width: Int) -> RedshiftStandInLoadProblem {
        RedshiftStandInLoadProblem(code: "XX000", message: "Value of column \"\(column)\" is wider than its FIXEDWIDTH width \(width)")
    }

    // MARK: Load errors (STL_LOAD_ERRORS' err_reason)

    /// 1213 (known): an empty field for a NOT NULL column.
    static let missingNotNull = "Missing data for not-null field"

    /// 1202 (known): more fields than columns.
    static let extraColumns = "Extra column(s) found"

    /// 1214 (known): fewer fields than columns, without FILLRECORD.
    static let delimiterNotFound = "Delimiter not found"

    /// 1204 (known): a VARCHAR value longer, in bytes, than the column.
    static let stringTooLong = "String length exceeds DDL length"

    /// 1204: a CHAR value longer than the column.
    static let charTooLong = "Char length exceeds DDL length"

    /// 1215: a multibyte character in a CHAR column, its bytes in hex.
    static func multibyteChar(_ hex: String) -> String {
        "Multibyte character not supported for CHAR (Hint: try using VARCHAR). Invalid char: \(hex)"
    }

    /// 1220 (known start): bytes that aren't UTF-8, in hex.
    static func invalidUTF8(_ hex: String) -> String {
        "String contains invalid or unsupported UTF8 codepoints. Bad UTF8 hex sequence: \(hex)"
    }

    /// 1207 (Redshift's style, UNCONFIRMED words): a character that doesn't belong in a number.
    static func invalidDigit(_ character: String, position: Int, type: String) -> String {
        "Invalid digit, Value '\(character)', Pos \(position), Type: \(type)"
    }

    /// UNCONFIRMED 1222: an integer past its type's range.
    static func overflow(_ type: String, range: ClosedRange<Int64>) -> String {
        "Overflow (\(type) valid range \(range.lowerBound) to \(range.upperBound))"
    }

    /// UNCONFIRMED 1204: a decimal with more whole digits than its precision leaves.
    static let numericOverflow = "Numeric data overflow (result precision)"

    /// UNCONFIRMED 1204: a REAL or DOUBLE PRECISION past its range.
    static func floatOverflow(_ type: String) -> String {
        "Overflow for \(type)"
    }

    /// UNCONFIRMED 1210: a BOOLEAN that isn't one of its literals.
    static let invalidBoolean = "Invalid boolean value"

    /// UNCONFIRMED 1207: VARBYTE hex digits that don't make whole bytes.
    static let oddHex = "Odd number of hexadecimal digits"

    /// UNCONFIRMED 1204: a VARBYTE value longer than the column.
    static let varbyteTooLong = "Varbyte length exceeds DDL length"

    /// 1205: a date that doesn't match DATEFORMAT, shown in strftime's terms ("%Y-%m-%d").
    static func dateError(_ format: String) -> String {
        "Error in Date value or format [\(format)]"
    }

    /// 1206 (known): a timestamp that doesn't match TIMEFORMAT ("%Y-%m-%d %H:%M:%S").
    static func timestampError(_ format: String) -> String {
        "Error in Timestamp value or format [\(format)]"
    }

    /// UNCONFIRMED 1206: a TIME the server doesn't take.
    static let timeError = "Error in Time value or format [%H:%M:%S]"

    /// UNCONFIRMED 1200: a value of another type the server doesn't take.
    static func invalidValue(_ type: String) -> String {
        "Invalid input for type \(type)"
    }

    /// UNCONFIRMED 1224: a SUPER field that isn't JSON.
    static let invalidSuper = "Invalid JSON format for super data type"

    /// UNCONFIRMED 1216: a CSV quote that doesn't close, or is followed by something other than a delimiter.
    static let invalidCSVQuote = "Invalid quote formatting for CSV"

    /// UNCONFIRMED 1216: a REMOVEQUOTES field whose quote doesn't close.
    static let unclosedQuote = "Missing closing quote for REMOVEQUOTES"

    /// UNCONFIRMED 1216: a JSON 'auto' row that isn't an object, or isn't JSON.
    static let invalidJSON = "Invalid JSON object"
}
