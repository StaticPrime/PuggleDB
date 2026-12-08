import Foundation

/// What Test Connection found on a DynamoDB connection.
public struct DynamoDBTestResult: Hashable, Sendable {
    /// Where requests went: "Amazon DynamoDB in us-east-1", "DynamoDB local at localhost:8000".
    public var server: String
    /// The keys AWS took: "an access key", "the role Analyst", with the account when it's known.
    public var keys: String
    /// The account the keys belong to, when their source says.
    public var accountID: String?
    /// The first tables ListTables gave, at most 100.
    public var tables: [String]
    /// Whether there are more tables than `tables`.
    public var hasMoreTables: Bool
    /// Whether the DAX cluster took the connection too.
    public var usesDAX: Bool

    public init(server: String, keys: String, accountID: String?, tables: [String], hasMoreTables: Bool, usesDAX: Bool = false) {
        self.server = server
        self.keys = keys
        self.accountID = accountID
        self.tables = tables
        self.hasMoreTables = hasMoreTables
        self.usesDAX = usesDAX
    }

    /// "Amazon DynamoDB in us-east-1, 12 tables", "…, 100 tables or more".
    public var summary: String {
        let count = hasMoreTables ? "\(tables.count) tables or more" : tables.count == 1 ? "1 table" : "\(tables.count) tables"
        return server + ", " + count
    }
}

extension DynamoDBConnector {
    /// Test Connection, step by step: the SSH tunnel (when the connection uses one), the AWS keys (signing in as the AWS
    /// settings say, asking the person through `interaction`), reaching the endpoint, AWS taking the keys, the tables,
    /// and the DAX cluster taking a connection. Each step is reported as it starts and ends (`progress`); the first that fails throws
    /// its sentence, in AWS's words where AWS gave them.
    public func test(profile: DynamoDBProfile, secrets: ConnectionSecrets, interaction: (any DynamoDBSignInInteraction)?,
                     progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> DynamoDBTestResult {
        let usesTunnel = profile.usesSSH
        let first: ConnectionTestStep.Kind = usesTunnel ? .tunneling : .awsCredentials
        progress(ConnectionTestStep(kind: first, outcome: .running, detail: ""))
        let client: DynamoDBClient
        do {
            client = try await self.client(profile: profile, secrets: secrets, interaction: interaction)
        } catch {
            progress(ConnectionTestStep(kind: first, outcome: .failed, detail: Self.sentence(error)))
            throw error
        }
        defer { client.transport.close() }
        if usesTunnel {
            progress(ConnectionTestStep(kind: .tunneling, outcome: .succeeded, detail: "Through \(profile.ssh?.host ?? "the SSH server")"))
            progress(ConnectionTestStep(kind: .awsCredentials, outcome: .running, detail: ""))
        }
        let keysDetail: String
        do {
            let keys = try await client.credentials.credentials()
            keysDetail = Self.describe(keys, profile: profile, secrets: secrets)
            progress(ConnectionTestStep(kind: .awsCredentials, outcome: .succeeded, detail: keysDetail))
        } catch {
            progress(ConnectionTestStep(kind: .awsCredentials, outcome: .failed, detail: Self.sentence(error)))
            throw error
        }

        let server = Self.server(of: profile)
        progress(ConnectionTestStep(kind: .connecting, outcome: .running, detail: ""))
        let page: DynamoDBListTablesReply
        do {
            page = try await client.send(DynamoDBListTablesRequest(limit: 100))
            progress(ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: server))
            progress(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "AWS took the keys."))
        } catch let error as DynamoDBError where !error.code.hasPrefix(DynamoDBError.ownPrefix) {
            progress(ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: server))
            if error.isCredentialFailure {
                progress(ConnectionTestStep(kind: .authenticating, outcome: .failed, detail: error.localizedDescription))
                throw error
            }
            progress(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "AWS took the keys."))
            progress(ConnectionTestStep(kind: .listingDatabases, outcome: .failed, detail: error.localizedDescription))
            throw error
        } catch {
            progress(ConnectionTestStep(kind: .connecting, outcome: .failed, detail: Self.sentence(error)))
            progress(ConnectionTestStep(kind: .authenticating, outcome: .skipped, detail: ""))
            throw error
        }
        let more = page.lastEvaluatedTableName != nil
        progress(ConnectionTestStep(kind: .listingDatabases, outcome: .succeeded,
                                    detail: more ? "\(page.tableNames.count) tables or more" : page.tableNames.count == 1 ? "1 table" : "\(page.tableNames.count) tables"))
        let accountID = await client.credentials.accountID()
        var result = DynamoDBTestResult(server: server, keys: keysDetail, accountID: accountID, tables: page.tableNames, hasMoreTables: more)

        guard profile.deployment == .dax else { return result }
        progress(ConnectionTestStep(kind: .discovering, outcome: .running, detail: ""))
        do {
            let session = try await connect(profile: profile, secrets: secrets, interaction: interaction)
            await session.close()
            result.usesDAX = true
            progress(ConnectionTestStep(kind: .discovering, outcome: .succeeded, detail: profile.dax?.endpoint?.host ?? ""))
        } catch {
            progress(ConnectionTestStep(kind: .discovering, outcome: .failed, detail: Self.sentence(error)))
            throw error
        }
        return result
    }

    /// Where requests go, as Test Connection says it.
    static func server(of profile: DynamoDBProfile) -> String {
        switch profile.deployment {
        case .aws: "Amazon DynamoDB in \(profile.serverDescription)"
        case .local: "DynamoDB local at \(profile.serverDescription)"
        case .customEndpoint: "Amazon DynamoDB at \(profile.serverDescription)"
        case .dax: "Amazon DynamoDB in \(profile.effectiveRegion), with the DAX cluster \(profile.dax?.effectiveClusterName ?? "")"
        }
    }

    /// The keys as Test Connection names them, without their secret: with the IAM role they're for when the settings
    /// or the person's choice in this run say which.
    static func describe(_ keys: AWSCredentials, profile: DynamoDBProfile, secrets: ConnectionSecrets) -> String {
        let id = String(keys.accessKeyID.prefix(4)) + "…" + String(keys.accessKeyID.suffix(4))
        if let layer = profile.aws.assumeRole, DynamoDBSignInFlow.isUsed(layer) {
            let name = DynamoDBMFARequest(serial: "", roleARN: layer.roleARN).roleName
            return "The role \(name)’s temporary keys (\(id))"
        }
        switch profile.aws.keys {
        case .accessKey: return "The access key \(id)"
        case .environment: return "The access key \(id) from PuggleDB’s environment"
        case .profile(let name): return "The AWS profile “\(name)”’s keys (\(id))"
        case .identityCenter(let settings):
            let named = DynamoDBSignInFlow.cleaned(settings.accountID).flatMap { account in
                DynamoDBSignInFlow.cleaned(settings.roleName).map { AWSIdentityCenterAssignment(accountID: account, roleName: $0) }
            }
            guard let taken = named ?? DynamoDBSignInMemory(profile: profile, secrets: secrets).assignment else {
                return "IAM Identity Center’s temporary keys (\(id))"
            }
            return "IAM Identity Center’s temporary keys for the role \(taken.roleName) in \(taken.accountTitle) (\(id))"
        case .saml:
            guard let role = DynamoDBSignInMemory(profile: profile, secrets: secrets).samlRole else {
                return "The identity provider’s role’s temporary keys (\(id))"
            }
            return "The role \(role.name)’s temporary keys from the identity provider (\(id))"
        case .webIdentity(let settings):
            let name = DynamoDBMFARequest(serial: "", roleARN: settings.roleARN).roleName
            return "The role \(name)’s temporary keys from the identity provider (\(id))"
        case .localPlaceholder(let accessKeyID): return "The placeholder key \(accessKeyID)"
        }
    }

    /// An error as a step's sentence.
    static func sentence(_ error: any Error) -> String {
        if error is CancellationError { return "Stopped." }
        return (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
