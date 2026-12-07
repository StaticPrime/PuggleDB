import Foundation

/// What a federated sign-in asks AWS for: a temporary password for the database user, with GetClusterCredentials on a
/// provisioned cluster or GetCredentials on a Serverless workgroup.
struct RedshiftDatabaseLoginRequest: Hashable, Sendable {
    var target: RedshiftSignInTarget
    /// The database user (`DbUser`), for a provisioned cluster; nil leaves it to AWS (Serverless always does).
    var dbUser: String?
    /// The groups the user joins for the session (`DbGroups`), for a provisioned cluster.
    var dbGroups: [String]
    /// Whether a user that doesn't exist yet is created (`AutoCreate`); nil leaves AWS's default, no.
    var autoCreate: Bool?
    /// How long the password lasts, in seconds (900 to 3600).
    var durationSeconds: Int?
}

/// Gets a database user's temporary password with AWS credentials: GetClusterCredentials for a provisioned cluster,
/// GetCredentials for a Serverless workgroup. AWS's client for Redshift does it in the app; tests script it.
protocol RedshiftDatabaseLoginIssuer: Sendable {
    /// The user and password to sign in with. Throws AWS's refusal (`AWSServiceError`), or a sentence.
    func databaseLogin(_ request: RedshiftDatabaseLoginRequest, using credentials: AWSCredentials) async throws -> RedshiftPasswordCredential
}

/// Gets the password with AWS's client for Amazon Redshift, signed with the role's temporary credentials:
/// GetClusterCredentials for a cluster's database user, GetCredentials for a Serverless workgroup. When AWS refuses
/// because the cluster or workgroup can't take connections now (paused, resizing) or isn't there, says so in AWS's
/// words, when the role may ask.
struct RedshiftSignInDatabaseLogins: RedshiftDatabaseLoginIssuer {
    /// Sends the requests (tests shorten its waits).
    var http = AWSHTTPClient()

    func databaseLogin(_ request: RedshiftDatabaseLoginRequest, using credentials: AWSCredentials) async throws -> RedshiftPasswordCredential {
        var client = RedshiftAWSClient(region: request.target.region, credentials: credentials)
        client.http = http
        do {
            let given = try await client.databaseCredentials(for: request.awsTarget, as: request.awsRequest, durationSeconds: request.durationSeconds)
            return RedshiftPasswordCredential(user: given.user, password: given.password, expiration: given.expiration)
        } catch let error as AWSServiceError where !error.isAccessDenied && !error.isCredentialFailure && !error.isThrottled {
            guard let why = await client.unavailability(of: request.awsTarget) else { throw error }
            throw RedshiftSignInError(error.isNotFound ? .configuration : .unreachable, why, detail: error.errorDescription)
        }
    }
}

/// An IAM role's temporary credentials from an identity provider's sign-in, with what they're for: the database user's
/// temporary password.
struct RedshiftSignInFederation: Hashable, Sendable {
    var credentials: AWSTemporaryCredentials
    /// What GetClusterCredentials or GetCredentials is asked for with them.
    var request: RedshiftDatabaseLoginRequest
    /// The role, by ARN: "arn:aws:iam::123456789012:role/Analyst".
    var roleARN: String
}

extension RedshiftDatabaseLoginRequest {
    /// The shortest and longest a temporary database password may last, in seconds.
    static let durations = 900...3600

    /// What a federated sign-in asks for, from the connection's settings and what the identity provider said (a SAML
    /// response's attributes, or the person an ID token names):
    /// - the database user: the connection's, else the identity provider's; the identity provider's first when the
    ///   connection prefers it or the SAML response allows it (`AllowDbUserOverride`);
    /// - the groups: the connection's, else the SAML response's, lowercased when either says so (`ForceLowercase`);
    /// - whether to create the user: the connection's choice, else the SAML response's (`AutoCreate`).
    /// A Serverless workgroup takes none of these: AWS names the user after the IAM role.
    init(target: RedshiftSignInTarget, settings: RedshiftSSOSettings, saml: RedshiftSAMLResponse?, tokenUser: String?) throws {
        let duration = min(max(settings.durationSeconds, Self.durations.lowerBound), Self.durations.upperBound)
        guard !target.isServerless else {
            self.init(target: target, dbUser: nil, dbGroups: [], autoCreate: nil, durationSeconds: duration)
            return
        }
        func cleaned(_ text: String?) -> String? {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }
        let connectionUser = cleaned(target.user)
        let providerUser = cleaned(saml?.dbUser) ?? cleaned(tokenUser)
        let providerFirst = settings.prefersIdentityProviderUser || saml?.allowsDbUserOverride == true
        guard let user = providerFirst ? providerUser ?? connectionUser : connectionUser ?? providerUser else {
            throw RedshiftSignInError.configuration("Enter the database user to sign in as. The identity provider didn’t name one.")
        }
        var groups = settings.dbGroups.compactMap(cleaned)
        if groups.isEmpty { groups = saml?.dbGroups ?? [] }
        if settings.forceLowercase || saml?.forceLowercase == true { groups = groups.map { $0.lowercased() } }
        self.init(target: target, dbUser: user, dbGroups: groups, autoCreate: settings.autoCreate ?? saml?.autoCreate, durationSeconds: duration)
    }

    /// The cluster or workgroup, as AWS's client names it.
    var awsTarget: RedshiftAWSTarget {
        switch target.deployment {
        case .cluster(let identifier): .cluster(identifier, customDomain: target.customDomainName)
        case .workgroup(let name): .workgroup(name, customDomain: target.customDomainName)
        }
    }

    /// Who the password is for: a cluster's database user, made when it doesn't exist if the request says so and
    /// joining its groups (GetClusterCredentials); for a Serverless workgroup, the user AWS names after the IAM role
    /// (GetCredentials).
    var awsRequest: RedshiftAWSCredentialRequest {
        guard !target.isServerless, let dbUser else { return .iamIdentity }
        return .databaseUser(dbUser, autoCreate: autoCreate ?? false, groups: dbGroups)
    }

    /// The call that gets the password, as IAM policies name it.
    var action: String {
        target.isServerless ? "redshift-serverless:GetCredentials" : "redshift:GetClusterCredentials"
    }

    /// The call that finds the cluster's or workgroup's endpoint, as IAM policies name it.
    var lookupAction: String {
        target.isServerless ? "redshift-serverless:GetWorkgroup" : "redshift:DescribeClusters"
    }

    /// AWS's refusal to look the endpoint up with a role's credentials from an identity provider, in a sentence for
    /// someone who has no AWS keys of their own.
    func lookupRefusal(_ error: AWSServiceError, role: String) -> RedshiftSignInError {
        let roleName = RedshiftSAMLRole(roleARN: role, principalARN: "").name
        let said = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
        let thing = target.isServerless ? "workgroup" : "cluster"
        return RedshiftSignInError(.refused, "The IAM role \(roleName) isn’t allowed to call \(lookupAction), which finds the \(thing)’s endpoint. Enter the endpoint’s host in the connection’s settings, or ask whoever manages the AWS account to allow it.",
                                   detail: said.isEmpty ? nil : "AWS said: " + said + " (\(error.code))")
    }

    /// AWS's refusal of the password with a role's credentials from an identity provider, in a sentence for someone
    /// who has no AWS keys of their own; other errors as they are.
    func refusal(_ error: any Error, role: String) -> any Error {
        guard let error = error as? AWSServiceError, error.isAccessDenied || error.isNotFound else { return error }
        let roleName = RedshiftSAMLRole(roleARN: role, principalARN: "").name
        let said = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = said.isEmpty ? nil : "AWS said: " + said + " (\(error.code))"
        if error.isAccessDenied {
            var needs = action
            if !target.isServerless {
                if !dbGroups.isEmpty { needs += " and redshift:JoinGroup" }
                if autoCreate == true { needs += " and redshift:CreateClusterUser" }
            }
            let place = target.isServerless ? "workgroup" : "cluster and user"
            return RedshiftSignInError(.refused, "The IAM role \(roleName) isn’t allowed to call \(needs) for this \(place). Ask whoever manages the AWS account to allow it.",
                                       detail: detail)
        }
        let place = target.region.isEmpty ? "" : " in \(target.region)"
        switch target.deployment {
        case .cluster(let identifier):
            let named = identifier.isEmpty ? "at " + target.host : "“\(identifier)”"
            return RedshiftSignInError(.configuration, "AWS has no Redshift cluster \(named)\(place) that the IAM role \(roleName) can see. Check the cluster’s identifier and region in the connection’s settings.",
                                       detail: detail)
        case .workgroup(let name):
            let named = name.isEmpty ? "at " + target.host : "“\(name)”"
            return RedshiftSignInError(.configuration, "AWS has no Redshift Serverless workgroup \(named)\(place) that the IAM role \(roleName) can see. Check the workgroup’s name and region in the connection’s settings.",
                                       detail: detail)
        }
    }
}
