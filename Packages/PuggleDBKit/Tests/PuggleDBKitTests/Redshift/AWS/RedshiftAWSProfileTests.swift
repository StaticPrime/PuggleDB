import Foundation
import Testing
@testable import PuggleDBKit

/// Named AWS profiles for Amazon Redshift connections: the AWS folder's files read as AWS's tools read them, through
/// the files the app hands over, and each way a profile gives keys (its own access keys, a role, IAM Identity Center),
/// with a sentence for each it can't. The folders are temporary, and every request goes to a scripted AWS endpoint on
/// 127.0.0.1.
@Suite("Redshift AWS profiles", .timeLimit(.minutes(1)))
struct RedshiftAWSProfileTests {
    typealias Support = RedshiftAWSTestSupport

    /// The source keys every profile here starts from: the ones the scripted endpoint takes.
    static let baseKeys = """
        [base]
        aws_access_key_id = AKIAPUGGLEDBTEST0001
        aws_secret_access_key = PuggleDBTestSecretAccessKey0000000000001
        """

    /// The temporary keys AWS STS and IAM Identity Center hand out here, which the scripted endpoint takes too.
    static let temporary = AuroraTestSupport.temporaryCredentials

    /// A temporary AWS folder holding `config`, `credentials` and `sso/cache` files, removed when `body` ends.
    @discardableResult
    static func withFolder<T: Sendable>(config: String? = nil, credentials: String? = nil, ssoCache: [String: String] = [:],
                                        _ body: (RedshiftAWSProfileFolder) async throws -> T) async throws -> T {
        let url = FileManager.default.temporaryDirectory.appending(path: "PuggleDBTests-aws-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        if let config { try Data(config.utf8).write(to: url.appending(path: "config")) }
        if let credentials { try Data(credentials.utf8).write(to: url.appending(path: "credentials")) }
        if !ssoCache.isEmpty {
            let cache = url.appending(path: "sso/cache", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            for (name, text) in ssoCache { try Data(text.utf8).write(to: cache.appending(path: name)) }
        }
        return try await body(RedshiftAWSProfileFolder(url: url))
    }

    /// A connection to the cluster "examplecluster" through `host`, whose AWS keys come from the profile `name`.
    static func context(profile name: String, host: String = "127.0.0.1", region: String = "", files: (any RedshiftAWSProfileFiles)?,
                        environment: [String: String] = [:]) -> RedshiftSignInContext {
        let profile = RedshiftProfile(host: host, clusterIdentifier: "examplecluster", region: region,
                                      aws: RedshiftAWSSettings(credentials: .profile(name: name)))
        return RedshiftSignInContext(profile: profile, secrets: ConnectionSecrets(), environment: environment, awsProfileFiles: files)
    }

    /// The client the context's AWS settings make, sending to the scripted endpoint without waiting, with keys kept in
    /// `cache`.
    static func client(_ context: RedshiftSignInContext, cache: RedshiftAWSKeyCache = RedshiftAWSKeyCache()) async throws -> RedshiftAWSClient {
        try await (context.profile.aws ?? RedshiftAWSSettings()).client(in: context, regionHint: nil, http: AuroraTestSupport.http, keyCache: cache)
    }

    /// AWS STS's `AssumeRole` reply with the temporary keys, lasting an hour from now.
    static func assumedRole(_ session: String = "PuggleDB") -> TestHTTPServer.Response {
        let result = """
            <Credentials><AccessKeyId>\(temporary.accessKeyID)</AccessKeyId><SecretAccessKey>\(temporary.secretAccessKey)</SecretAccessKey>
            <SessionToken>\(temporary.sessionToken ?? "")</SessionToken><Expiration>\(AWSTimestamp.text(Date().addingTimeInterval(3600)))</Expiration></Credentials>
            <AssumedRoleUser><Arn>arn:aws:sts::123456789012:assumed-role/Analyst/\(session)</Arn><AssumedRoleId>AROAEXAMPLE:\(session)</AssumedRoleId></AssumedRoleUser>
            """
        return AWSReplies.query("AssumeRole", result, namespace: "https://sts.amazonaws.com/doc/2011-06-15/")
    }

    /// IAM Identity Center's `GetRoleCredentials` reply with the temporary keys, lasting an hour from now.
    static var roleCredentials: TestHTTPServer.Response {
        let expiration = Int64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000)
        return AWSReplies.json(#"{"roleCredentials": {"accessKeyId": "\#(temporary.accessKeyID)", "secretAccessKey": "\#(temporary.secretAccessKey)", "#
            + #""sessionToken": "\#(temporary.sessionToken ?? "")", "expiration": \#(expiration)}}"#)
    }

    /// Replies to AssumeRole, GetRoleCredentials and DescribeClusters.
    static func respond(_ call: ScriptedAWSEndpoint.Call) -> TestHTTPServer.Response {
        switch call.action {
        case "AssumeRole": assumedRole(call.form["RoleSessionName"] ?? "PuggleDB")
        case "/federation/credentials": roleCredentials
        default: Support.clusters([Support.cluster("examplecluster")])
        }
    }

    /// A kept IAM Identity Center sign-in expiring `expiresAt`.
    static func ssoSignIn(token: String = "aoaAAAAAGexample", expiresAt: String) -> String {
        #"{"startUrl": "https://corp.awsapps.com/start", "region": "us-east-2", "accessToken": "\#(token)", "expiresAt": "\#(expiresAt)"}"#
    }

    /// An hour from now, as AWS's tools write `expiresAt`.
    static var inAnHour: String { AWSTimestamp.text(Date().addingTimeInterval(3600)) }

    // MARK: Reading the files

    @Test("The config and credentials files are read as AWS's tools read them: catches comments, nested blocks, [profile default] or a ':' setting read wrong")
    func readsFiles() {
        let config = """
            \u{FEFF}# Written by hand
            [default]
            region = us-east-1
            [profile default]
            region = us-west-2 ; the one that counts
            [profile analytics]
            Region=eu-west-1   # inline comment
            s3 =
                max_concurrent_requests = 20
                region = never-this
            output: json
            [sso-session corp]
            sso_start_url = https://corp.awsapps.com/start#/
            sso_region = us-east-1
            [services shared]
            region = not-a-profile
            [profile spaced name]
            region = not-a-profile
            [profile "quoted"]
            region = ap-southeast-2
            [unprefixed]
            region = not-a-profile
            [profile broken
            region = belongs-to-nothing
            """
        let credentials = """
            ; keys
            [default]
            aws_access_key_id = AKIADEFAULT
            [analytics]
            aws_access_key_id=AKIAANALYTICS
            aws_secret_access_key = secret#with/hash+
            [only-credentials]
            aws_access_key_id = AKIAONLY
            """
        let files = RedshiftAWSSharedConfig(config: config, credentials: credentials)
        #expect(files.profileNames == ["default", "analytics", "only-credentials", "quoted"])
        #expect(files.properties(of: "default") == ["region": "us-west-2", "aws_access_key_id": "AKIADEFAULT"])
        #expect(files.properties(of: "analytics") == ["region": "eu-west-1", "s3": "", "output": "json", "aws_access_key_id": "AKIAANALYTICS",
                                                       "aws_secret_access_key": "secret#with/hash+"])
        #expect(files.ssoSessions == ["corp": ["sso_start_url": "https://corp.awsapps.com/start#/", "sso_region": "us-east-1"]])
        #expect(files.properties(of: "quoted") == ["region": "ap-southeast-2"])
        #expect(files.properties(of: "unprefixed") == nil && files.properties(of: "spaced name") == nil && files.properties(of: "broken") == nil)
        #expect(files.hasFiles && !RedshiftAWSSharedConfig().hasFiles && RedshiftAWSSharedConfig().profileNames.isEmpty)
    }

    @Test("The folder the app hands over is read in place, a missing file is nil, and nothing outside sso/cache is read as a sign-in: catches a missing credentials file failing the profile")
    func readsFolder() async throws {
        try await Self.withFolder(config: "[profile a]\nregion = us-west-2\n", ssoCache: ["abc.json": "{}"]) { folder in
            let config = try folder.configFile()
            #expect(config.map { String(decoding: $0, as: UTF8.self) } == "[profile a]\nregion = us-west-2\n")
            let credentials = try folder.credentialsFile()
            #expect(credentials == nil)
            let caches = try ["abc.json", "missing.json", "../../config", ".."].map { try folder.ssoCacheFile(named: $0) }
            #expect(caches == [Data("{}".utf8), nil, nil, nil])
            let names = try await RedshiftAWSSettings.profileNames(in: folder)
            #expect(names == ["a"])
        }
    }

    // MARK: Keys

    @Test("A profile's own keys and session token sign the calls, in the region the profile names when the connection names none: catches temporary keys sent without their token")
    func ownKeys() async throws {
        let credentials = """
            [pug]
            aws_access_key_id = \(Self.temporary.accessKeyID)
            aws_secret_access_key = \(Self.temporary.secretAccessKey)
            aws_session_token = \(Self.temporary.sessionToken ?? "")
            """
        let calls = try await Self.withFolder(config: "[profile pug]\nregion = us-west-2\n", credentials: credentials) { folder in
            try await ScriptedAWSEndpoint.with({ Self.respond($0) }) { endpoint in
                let client = try await Self.client(Self.context(profile: "pug", files: folder))
                #expect(client.region == "us-west-2" && client.credentials == Self.temporary)
                _ = try await client.cluster("examplecluster")
                // The connection's own region wins over the profile's.
                let elsewhere = try await Self.client(Self.context(profile: "pug", region: "eu-west-1", files: folder))
                #expect(elsewhere.region == "eu-west-1")
                return endpoint.calls
            }
        }
        let call = try #require(calls.first)
        #expect(calls.count == 1 && call.service == "redshift" && call.region == "us-west-2" && call.accessKeyID == Self.temporary.accessKeyID)
        #expect(call.signatureMatches && call.headers["x-amz-security-token"] == Self.temporary.sessionToken)
    }

    @Test("A role takes the source profile's keys to AWS STS with its external ID, session name and duration, and its keys are kept: catches AssumeRole signed with the wrong keys or asked again for every call")
    func roleThroughSourceProfile() async throws {
        let config = """
            [profile analyst]
            role_arn = arn:aws:iam::123456789012:role/Analyst
            source_profile = base
            external_id = ext-42
            role_session_name = pug session
            duration_seconds = 1800
            region = us-west-2
            [profile base]
            region = us-east-1
            """
        let calls = try await Self.withFolder(config: config, credentials: Self.baseKeys) { folder in
            try await ScriptedAWSEndpoint.with({ Self.respond($0) }) { endpoint in
                let cache = RedshiftAWSKeyCache()
                let client = try await Self.client(Self.context(profile: "analyst", files: folder), cache: cache)
                #expect(client.region == "us-west-2" && client.credentials == Self.temporary)
                _ = try await client.cluster("examplecluster")
                let again = try await Self.client(Self.context(profile: "analyst", files: folder), cache: cache)
                #expect(again.credentials == Self.temporary)
                return endpoint.calls
            }
        }
        #expect(calls.map(\.action) == ["AssumeRole", "DescribeClusters"])
        let assume = calls[0]
        #expect(assume.service == "sts" && assume.region == "us-west-2" && assume.accessKeyID == "AKIAPUGGLEDBTEST0001" && assume.signatureMatches)
        #expect(assume.form == ["Action": "AssumeRole", "Version": "2011-06-15", "RoleArn": "arn:aws:iam::123456789012:role/Analyst",
                                "RoleSessionName": "pug-session", "ExternalId": "ext-42", "DurationSeconds": "1800"])
        #expect(calls[1].accessKeyID == Self.temporary.accessKeyID && calls[1].signatureMatches)
    }

    @Test("Roles chain through profiles, a profile may take on its role with its own keys, and credential_source = Environment uses the environment's: catches a profile sourcing itself refused as a loop")
    func roleChains() async throws {
        let config = """
            [profile top]
            role_arn = arn:aws:iam::123456789012:role/Top
            source_profile = middle
            [profile middle]
            role_arn = arn:aws:iam::123456789012:role/Middle
            source_profile = base
            [profile self]
            role_arn = arn:aws:iam::123456789012:role/Self
            source_profile = self
            [profile env]
            role_arn = arn:aws:iam::123456789012:role/Env
            credential_source = Environment
            """
        let credentials = Self.baseKeys + "\n[self]\naws_access_key_id = AKIAPUGGLEDBTEST0001\naws_secret_access_key = PuggleDBTestSecretAccessKey0000000000001\n"
        let environment = ["AWS_ACCESS_KEY_ID": "AKIAPUGGLEDBTEST0001", "AWS_SECRET_ACCESS_KEY": "PuggleDBTestSecretAccessKey0000000000001"]
        let calls = try await Self.withFolder(config: config, credentials: credentials) { folder in
            try await ScriptedAWSEndpoint.with({ Self.respond($0) }) { endpoint in
                for name in ["top", "self", "env"] {
                    let client = try await Self.client(Self.context(profile: name, region: "us-east-1", files: folder, environment: environment))
                    #expect(client.credentials == Self.temporary)
                }
                return endpoint.calls
            }
        }
        #expect(calls.map { $0.form["RoleArn"] ?? "" } == ["arn:aws:iam::123456789012:role/Middle", "arn:aws:iam::123456789012:role/Top",
                                                           "arn:aws:iam::123456789012:role/Self", "arn:aws:iam::123456789012:role/Env"])
        #expect(calls.map(\.accessKeyID) == ["AKIAPUGGLEDBTEST0001", Self.temporary.accessKeyID, "AKIAPUGGLEDBTEST0001", "AKIAPUGGLEDBTEST0001"])
        #expect(calls.allSatisfy { $0.signatureMatches && $0.form["RoleSessionName"]?.hasPrefix("PuggleDB-") == true })
    }

    @Test("An IAM Identity Center profile turns the sign-in kept in sso/cache into its role's keys, for an sso-session and the older form: catches the wrong cache file or the token left out")
    func identityCenter() async throws {
        let config = """
            [profile sso]
            sso_session = corp
            sso_account_id = 111122223333
            sso_role_name = ReadOnly
            region = eu-central-1
            [sso-session corp]
            sso_start_url = https://corp.awsapps.com/start
            sso_region = us-east-2
            [profile legacy]
            sso_start_url = https://corp.awsapps.com/start
            sso_region = us-east-2
            sso_account_id = 444455556666
            sso_role_name = Admin
            """
        // The file names are the SHA-1 of the session's name and of the older form's start URL.
        let cache = ["ee0bfd2552fbd840c02cc48b6e823320543c450f.json": Self.ssoSignIn(token: "session-token", expiresAt: Self.inAnHour),
                     "a51746d4aa793ae07b25e90c3a5db96fc7832bd7.json": Self.ssoSignIn(token: "legacy-token",
                                                                                      expiresAt: String(Self.inAnHour.dropLast()) + "UTC")]
        let calls = try await Self.withFolder(config: config, ssoCache: cache) { folder in
            try await ScriptedAWSEndpoint.with({ Self.respond($0) }) { endpoint in
                let keyCache = RedshiftAWSKeyCache()
                let client = try await Self.client(Self.context(profile: "sso", files: folder), cache: keyCache)
                #expect(client.region == "eu-central-1" && client.credentials == Self.temporary)
                _ = try await client.cluster("examplecluster")
                _ = try await Self.client(Self.context(profile: "sso", files: folder), cache: keyCache)
                let legacy = try await Self.client(Self.context(profile: "legacy", region: "us-east-1", files: folder), cache: keyCache)
                #expect(legacy.credentials == Self.temporary)
                return endpoint.calls
            }
        }
        #expect(calls.map(\.action) == ["/federation/credentials", "DescribeClusters", "/federation/credentials"])
        let portal = calls[0]
        #expect(!portal.isSigned && portal.method == "GET" && portal.query == ["account_id": "111122223333", "role_name": "ReadOnly"])
        #expect(portal.headers["x-amz-sso_bearer_token"] == "session-token")
        #expect(calls[1].region == "eu-central-1" && calls[1].accessKeyID == Self.temporary.accessKeyID && calls[1].signatureMatches)
        #expect(calls[2].query == ["account_id": "444455556666", "role_name": "Admin"] && calls[2].headers["x-amz-sso_bearer_token"] == "legacy-token")
    }

    @Test("An IAM Identity Center sign-in that's missing, expired, unreadable or refused says so and that signing in again refreshes it: catches an expired sign-in sent to AWS")
    func identityCenterSignInProblems() async throws {
        let config = """
            [profile sso]
            sso_session = corp
            sso_account_id = 111122223333
            sso_role_name = ReadOnly
            region = us-east-1
            [sso-session corp]
            sso_start_url = https://corp.awsapps.com/start
            sso_region = us-east-1
            """
        let name = "ee0bfd2552fbd840c02cc48b6e823320543c450f.json"
        let again = "Sign in to IAM Identity Center again with this profile: that refreshes it."
        let cases: [(cache: [String: String], sentence: String)] = [
            ([:], "There’s no IAM Identity Center sign-in for the AWS profile “sso” in the AWS folder. " + again),
            ([name: Self.ssoSignIn(expiresAt: "2026-01-01T00:00:00Z")], "The IAM Identity Center sign-in for the AWS profile “sso” has expired. " + again),
            ([name: "{\"accessToken\": \"x\"}"], "PuggleDB can’t read the IAM Identity Center sign-in for the AWS profile “sso” in the AWS folder. " + again),
            ([name: Self.ssoSignIn(token: "revoked", expiresAt: Self.inAnHour)], "IAM Identity Center no longer takes the sign-in for the AWS profile “sso”. " + again),
            ([name: Self.ssoSignIn(token: "unassigned", expiresAt: Self.inAnHour)],
             "IAM Identity Center doesn’t give this sign-in the role “ReadOnly” in the AWS account 111122223333, which the AWS profile “sso” asks for. "
                + "Check sso_account_id and sso_role_name, or ask whoever manages IAM Identity Center to assign you the role."),
        ]
        for (cache, sentence) in cases {
            let calls = try await Self.withFolder(config: config, ssoCache: cache) { folder in
                try await ScriptedAWSEndpoint.with({ call in
                    call.headers["x-amz-sso_bearer_token"] == "revoked"
                        ? AWSReplies.jsonError("UnauthorizedException", "Session token not found or invalid", status: 401)
                        : AWSReplies.jsonError("ForbiddenException", "No access", status: 403)
                }) { endpoint in
                    await #expect(throws: DatabaseError.configuration(message: sentence)) {
                        try await Self.client(Self.context(profile: "sso", files: folder))
                    }
                    return endpoint.calls
                }
            }
            #expect(calls.count == (sentence.contains("no longer") || sentence.contains("doesn’t give") ? 1 : 0))
        }
    }

    @Test("Profiles PuggleDB can't use say why, at sign-in and in the editor's check alike, and nothing is sent to AWS: catches credential_process or an MFA role failing without a word")
    func unusableProfiles() async throws {
        let config = """
            [profile process]
            credential_process = /usr/local/bin/get-keys --profile process
            [profile mfa]
            role_arn = arn:aws:iam::123456789012:role/Admin
            source_profile = base
            mfa_serial = arn:aws:iam::123456789012:mfa/alice
            [profile web]
            role_arn = arn:aws:iam::123456789012:role/Web
            web_identity_token_file = /var/run/token
            [profile orphan]
            role_arn = arn:aws:iam::123456789012:role/Orphan
            [profile both]
            role_arn = arn:aws:iam::123456789012:role/Both
            source_profile = base
            credential_source = Environment
            [profile metadata]
            role_arn = arn:aws:iam::123456789012:role/Metadata
            credential_source = Ec2InstanceMetadata
            [profile dangling]
            role_arn = arn:aws:iam::123456789012:role/Dangling
            source_profile = nowhere
            [profile ping]
            role_arn = arn:aws:iam::123456789012:role/Ping
            source_profile = pong
            [profile pong]
            role_arn = arn:aws:iam::123456789012:role/Pong
            source_profile = ping
            [profile empty]
            region = us-west-2
            [profile half]
            aws_access_key_id = AKIAHALF
            [profile hours]
            role_arn = arn:aws:iam::123456789012:role/Hours
            source_profile = base
            duration_seconds = an hour
            [profile lost]
            sso_session = nowhere
            sso_account_id = 111122223333
            sso_role_name = ReadOnly
            """
        let sentences: [(profile: String, sentence: String)] = [
            ("process", "PuggleDB can’t use the AWS profile “process”: it gets its keys by running a program (credential_process), and the macOS "
                + "app sandbox PuggleDB runs in doesn’t let it run other programs. Use a profile with access keys, a role or IAM Identity Center instead."),
            ("mfa", "PuggleDB can’t take on the role of the AWS profile “mfa”: the profile asks for an MFA code (mfa_serial), which PuggleDB doesn’t "
                + "ask for. Use a profile without mfa_serial, or one that signs in through IAM Identity Center."),
            ("web", "PuggleDB can’t use the AWS profile “web”: it takes on its role with a web identity token read from a file "
                + "(web_identity_token_file), and the macOS app sandbox PuggleDB runs in doesn’t let it open that file. Use a profile with access "
                + "keys, a role or IAM Identity Center instead."),
            ("orphan", "The AWS profile “orphan” has a role to take on (role_arn) but no keys to take it on with. Add a source_profile to it in the "
                + "AWS folder’s config file."),
            ("both", "The AWS profile “both” has both a source_profile and a credential_source. Keep only one of them."),
            ("metadata", "PuggleDB can’t use the AWS profile “metadata”: its credential_source, “Ec2InstanceMetadata”, gives keys only to programs "
                + "running in AWS. Give the profile a source_profile instead."),
            ("dangling", "The AWS profile “dangling” takes its keys from the profile “nowhere” (source_profile), but the AWS folder’s config and "
                + "credentials files have no profile “nowhere”."),
            ("ping", "The AWS profiles “ping” → “pong” → “ping” take their keys from each other in a loop (source_profile), so none of them has "
                + "keys to start from."),
            ("empty", "The AWS profile “empty” has no keys PuggleDB can use: no access keys, no role to take on and no IAM Identity Center sign-in."),
            ("half", "The AWS profile “half” has an access key ID but no secret access key (aws_secret_access_key)."),
            ("hours", "The AWS profile “hours” has a duration_seconds that isn’t a number of seconds: “an hour”."),
            ("missing", "The AWS folder’s config and credentials files have no AWS profile “missing”. Check the profile’s name in the connection’s "
                + "AWS settings."),
            ("lost", "The AWS profile “lost” signs in with the IAM Identity Center session “nowhere” (sso_session), but the AWS folder’s config "
                + "file has no [sso-session nowhere] section."),
        ]
        let calls = try await Self.withFolder(config: config, credentials: Self.baseKeys) { folder in
            try await ScriptedAWSEndpoint.with({ Self.respond($0) }) { endpoint in
                for (profile, sentence) in sentences {
                    await #expect(throws: DatabaseError.configuration(message: sentence)) {
                        try await Self.client(Self.context(profile: profile, region: "us-east-1", files: folder))
                    }
                    // The editor's check of the profile says the same.
                    let problem = await RedshiftAWSSettings.profileProblem(named: " " + profile + " ", in: folder)
                    #expect(problem == sentence)
                }
                return endpoint.calls
            }
        }
        #expect(calls.isEmpty)
    }

    @Test("The editor's check passes profiles that may work without asking AWS or reading a sign-in, and gives the folder's own sentences: catches choosing a role profile calling AWS STS")
    func profileCheck() async throws {
        let config = """
            [profile analyst]
            role_arn = arn:aws:iam::123456789012:role/Analyst
            source_profile = base
            [profile env]
            role_arn = arn:aws:iam::123456789012:role/Env
            credential_source = Environment
            [profile sso]
            sso_session = corp
            sso_account_id = 111122223333
            sso_role_name = ReadOnly
            [sso-session corp]
            sso_start_url = https://corp.awsapps.com/start
            sso_region = us-east-1
            """
        struct Refusing: RedshiftAWSProfileFiles {
            func configFile() throws -> Data? { throw DatabaseError.configuration(message: "PuggleDB isn’t allowed to read the AWS folder.") }
            func credentialsFile() -> Data? { nil }
            func ssoCacheFile(named name: String) -> Data? { nil }
        }
        let calls = try await ScriptedAWSEndpoint.with({ Self.respond($0) }) { endpoint in
            try await Self.withFolder(config: config, credentials: Self.baseKeys) { folder in
                // No sign-in is kept for "sso", and the environment has no keys for "env": a sign-in finds that out, not the check.
                for name in ["base", "analyst", "env", "sso"] {
                    let problem = await RedshiftAWSSettings.profileProblem(named: name, in: folder)
                    #expect(problem == nil, "\(name)")
                }
                let unnamed = await RedshiftAWSSettings.profileProblem(named: "  ", in: folder)
                #expect(unnamed == "Choose the AWS profile to use in the connection’s AWS settings.")
            }
            try await Self.withFolder { folder in
                let empty = await RedshiftAWSSettings.profileProblem(named: "analyst", in: folder)
                #expect(empty == "The AWS folder PuggleDB may read has no config or credentials file, so it has no AWS profile “analyst”. Check "
                    + "that it’s the AWS folder (.aws in your home folder).")
            }
            let refused = await RedshiftAWSSettings.profileProblem(named: "analyst", in: Refusing())
            #expect(refused == "PuggleDB isn’t allowed to read the AWS folder.")
            return endpoint.calls
        }
        #expect(calls.isEmpty)
    }

    @Test("Without the AWS folder, an empty one, a profile name or a region, the sentence says what to do: catches a named profile failing silently before access to the folder is allowed")
    func missingFolderOrRegion() async throws {
        let calls = try await ScriptedAWSEndpoint.with({ Self.respond($0) }) { endpoint in
            await #expect(throws: DatabaseError.configuration(message: "To use the AWS profile “analyst”, allow PuggleDB to read the AWS folder: choose "
                + "Allow Access to the AWS Folder… in the connection’s AWS settings.")) {
                try await Self.client(Self.context(profile: "analyst", region: "us-east-1", files: nil))
            }
            await #expect(throws: DatabaseError.configuration(message: "Choose the AWS profile to use in the connection’s AWS settings.")) {
                try await Self.client(Self.context(profile: " ", region: "us-east-1", files: nil))
            }
            try await Self.withFolder { folder in
                await #expect(throws: DatabaseError.configuration(message: "The AWS folder PuggleDB may read has no config or credentials file, so it "
                    + "has no AWS profile “analyst”. Check that it’s the AWS folder (.aws in your home folder).")) {
                    try await Self.client(Self.context(profile: "analyst", region: "us-east-1", files: folder))
                }
            }
            try await Self.withFolder(credentials: Self.baseKeys) { folder in
                await #expect(throws: DatabaseError.configuration(message: "Enter the AWS Region in the connection’s settings, or add a region to the "
                    + "AWS profile “base”: the host name doesn’t say which region the cluster is in.")) {
                    try await Self.client(Self.context(profile: "base", files: folder))
                }
            }
            let accessKey = RedshiftSignInContext(profile: RedshiftProfile(deployment: .serverless, host: "warehouse.example.com",
                                                                          aws: RedshiftAWSSettings(credentials: .accessKey(accessKeyID: "AKIAPUGGLEDBTEST0001"))),
                                                  secrets: ConnectionSecrets(awsSecretAccessKey: "secret"))
            await #expect(throws: DatabaseError.configuration(message: "Enter the AWS Region in the connection’s settings: the host name doesn’t say "
                + "which region the workgroup is in.")) {
                try await Self.client(accessKey)
            }
            return endpoint.calls
        }
        #expect(calls.isEmpty)
    }

    @Test("Errors the app's files throw reach the person as they are: catches a folder PuggleDB may no longer read reported as a missing profile")
    func filesThatThrow() async throws {
        struct Refusing: RedshiftAWSProfileFiles {
            func configFile() throws -> Data? { throw DatabaseError.configuration(message: "PuggleDB isn’t allowed to read the AWS folder.") }
            func credentialsFile() -> Data? { nil }
            func ssoCacheFile(named name: String) -> Data? { nil }
        }
        let calls = try await ScriptedAWSEndpoint.with({ Self.respond($0) }) { endpoint in
            await #expect(throws: DatabaseError.configuration(message: "PuggleDB isn’t allowed to read the AWS folder.")) {
                try await RedshiftAWSSettings.profileNames(in: Refusing())
            }
            await #expect(throws: DatabaseError.configuration(message: "PuggleDB isn’t allowed to read the AWS folder.")) {
                try await Self.client(Self.context(profile: "base", region: "us-east-1", files: Refusing()))
            }
            return endpoint.calls
        }
        #expect(calls.isEmpty)
    }
}
