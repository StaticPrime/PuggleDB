import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// Amazon Redshift's AWS side against the local Redshift stand-in's fake AWS endpoint, as PuggleDB's AWS client, its
/// sign-ins and its connections use it: named AWS profiles read from an AWS folder (a role's keys from AWS STS, a kept
/// IAM Identity Center sign-in's from its portal); AWS Secrets Manager's secrets; IAM's temporary database credentials
/// and how long they're kept; endpoints by custom domain; why a failed connection failed as the cluster's state really
/// moves; the reads the cluster tools make; and AWS's refusals in AWS's words. What the client and cluster tools' live
/// suites already cover (endpoints looked up by identifier and name, a cluster's IAM sign-in as a database user and the
/// workgroup's as the IAM identity, the tools' changes followed to the end) isn't done again.
///
/// Everything goes to 127.0.0.1. Before and after each test, the address of every AWS service, the test's own client's
/// and every endpoint name connections use must be on 127.0.0.1, and other AWS names must be refused; a client given an
/// endpoint anywhere else fails the test and sends to a closed port on this Mac instead; each request the test signs is
/// checked as it's signed; and the stand-in must have seen at least every request the test signed. Tests
/// that change the stand-in (custom domains, passwords and keys that expire, a rotated secret, states that move) start
/// one of their own in the test process over the run's PostgreSQL server; the rest use the run's, changing nothing in it.
///
/// Runs only when `PUGGLEDB_LIVE_REDSHIFT_AWS` is set, from Packages/PuggleDBKit:
/// `../../../rs-run.sh -- ../../../slot.sh swift test -j 4 --skip-build --scratch-path ../../../.build-<worktree> --filter RedshiftAWSLive`.
@Suite("Live: Redshift AWS", .enabled(if: RedshiftAWSLive.isEnabled), .serialized, .timeLimit(.minutes(3)))
struct RedshiftAWSLiveTests {
    typealias Live = RedshiftAWSLive
    typealias Own = RedshiftAWSLiveStandIn
    typealias Steps = RedshiftClientTests.Steps
    typealias Support = RedshiftStandInAWSTestSupport

    /// Against the stand-in `rs-run.sh` started, which every live suite shares: nothing here changes it.
    @Suite("Against the run's stand-in")
    struct RunStandIn {
        @Test("Every AWS request goes to the fake AWS endpoint on 127.0.0.1 and the stand-in sees it, every endpoint name connections use is mapped there, other AWS names are refused, and a client bound for AWS itself fails the check before it sends anything: catches a request or a connection that would leave this Mac")
        func localOnly() async throws {
            try await Live.run("local only") { run in
                let clusters = try await run.client().clusters()
                #expect(Set(clusters.map(\.identifier)).isSuperset(of: ["puggledb-test", "puggledb-paused"]))
                #expect(run.sent.value == 1)
                for host in [Live.clusterHost, Live.workgroupHost, Live.pausedHost] {
                    #expect(NetworkHostOverrides.lookup(host, port: 5439)?.host == "127.0.0.1", "\(host)")
                }
                #expect(NetworkHostOverrides.refusal(for: "redshift.\(run.region).amazonaws.com") != nil)
                #expect(NetworkHostOverrides.refusal(for: "puggledb-test.elsewhere.\(run.region).redshift.amazonaws.com") != nil)

                // A client bound for AWS itself fails the check; nothing is sent with it.
                #expect(Live.departures(run.http).isEmpty)
                var bound = AWSHTTPClient()
                let aws = AWSServiceEndpoints.realURL(service: "redshift", region: run.region)
                bound.endpoint = aws
                #expect(!Live.isLocal(aws) && Live.departures(bound) == ["the client's own endpoint is \(aws.absoluteString)"])
            }
        }

        @Test("Named AWS profiles from an AWS folder: a profile's own keys; a role taken on with its source profile's keys, external ID, session name and duration; a kept IAM Identity Center sign-in turned into its role's keys. Each signs as its own identity and gets database credentials as it; an external ID or a duration AWS STS refuses comes back in AWS's words; Test Connection signs in with a role's keys as the role: catches keys from the wrong profile, a role's settings not sent, or a kept sign-in not used")
        func profiles() async throws {
            try await Live.run("profiles") { run in
                let aws = try #require(RedshiftLive.aws, "The run has no fake AWS endpoint.")
                let token = try await Live.identityCenterToken()
                let config = Live.configFile(region: run.region, account: run.account, startURL: aws.identityCenterIssuerURL,
                                             ssoRole: aws.identityCenterRoleName)
                let ssoCache = try Live.ssoCacheFile(token: token, startURL: aws.identityCenterIssuerURL, region: run.region,
                                                     expiresAt: Date().addingTimeInterval(3600))
                try await Live.withAWSFolder(config: config, credentials: Live.credentialsFile(run.keys), ssoCache: ssoCache) { files in
                    let names = try await RedshiftAWSSettings.profileNames(in: files)
                    #expect(names == ["default", "standin-copy", "standin-keys", "standin-role", "standin-short-id", "standin-sso", "standin-too-long"])
                    let noKeys = "The AWS profile “default” has no keys PuggleDB can use: no access keys, no role to take on and no IAM Identity "
                        + "Center sign-in."
                    #expect(await RedshiftAWSSettings.profileProblem(named: "default", in: files) == noKeys)
                    for name in names.dropFirst() {
                        #expect(await RedshiftAWSSettings.profileProblem(named: name, in: files) == nil, "\(name)")
                    }

                    let resolver = RedshiftAWSProfileResolver(config: try await RedshiftAWSSharedConfig.read(files), files: files, environment: [:],
                                                              http: run.http, keyCache: RedshiftAWSKeyCache())
                    let own = try await resolver.keys(ofProfile: "standin-keys", region: run.region)
                    #expect(own.credentials == run.keys && own.expiration == .distantFuture)
                    let ownIdentity = try await run.sts.callerIdentity(region: run.region, credentials: own.credentials)
                    #expect(ownIdentity.account == run.account)
                    #expect(ownIdentity.arn == "arn:aws:iam::\(run.account):user/\(RedshiftStandInAWSNames.testUserName)")

                    let role = try await resolver.keys(ofProfile: "standin-role", region: run.region)
                    #expect(role.credentials.accessKeyID.hasPrefix("ASIA") && role.credentials.sessionToken?.isEmpty == false)
                    #expect(role.assumedRoleARN == "arn:aws:sts::\(run.account):assumed-role/puggledb-saml/puggledb-live")
                    #expect(abs(role.expiration.timeIntervalSinceNow - 900) < 60, "\(role.expiration)")
                    let roleIdentity = try await run.sts.callerIdentity(region: run.region, credentials: role.credentials)
                    #expect(roleIdentity.arn == role.assumedRoleARN)

                    let shortID = await Support.awsError { try await resolver.keys(ofProfile: "standin-short-id", region: run.region) }
                    #expect(shortID?.code == "ValidationError" && shortID?.message.contains("'externalId'") == true, "\(String(describing: shortID))")
                    let said = shortID?.message ?? ""
                    #expect(shortID?.errorDescription == "AWS refused the request: " + said + (said.hasSuffix(".") ? "" : "."))
                    let tooLong = await Support.awsError { try await resolver.keys(ofProfile: "standin-too-long", region: run.region) }
                    #expect(tooLong?.code == "ValidationError")
                    #expect(tooLong?.errorDescription == "AWS refused the request: The requested DurationSeconds exceeds the MaxSessionDuration set for "
                        + "this role.")

                    let sso = try await resolver.keys(ofProfile: "standin-sso", region: run.region)
                    #expect(sso.credentials.accessKeyID.hasPrefix("ASIA") && sso.credentials.sessionToken?.isEmpty == false)
                    #expect(abs(sso.expiration.timeIntervalSinceNow - 3600) < 60, "\(sso.expiration)")
                    let ssoIdentity = try await run.sts.callerIdentity(region: run.region, credentials: sso.credentials)
                    #expect(ssoIdentity.arn.hasPrefix("arn:aws:sts::\(run.account):assumed-role/AWSReservedSSO_\(aws.identityCenterRoleName)_")
                                && ssoIdentity.arn.hasSuffix("/bob@puggledb.test"), "\(ssoIdentity.arn)")

                    // Database credentials as each identity.
                    var users: [String] = []
                    for keys in [own.credentials, role.credentials, sso.credentials] {
                        users.append(try await run.client(keys).databaseCredentials(for: .cluster("puggledb-test"), as: .iamIdentity).user)
                    }
                    #expect(users.count == 3 && users[0] == "IAM:\(RedshiftStandInAWSNames.testUserName)" && users[1] == "IAMR:puggledb-saml"
                                && users[2].hasPrefix("IAMR:AWSReservedSSO_\(aws.identityCenterRoleName)_"), "\(users)")

                    // Test Connection with the role's keys, as the role.
                    let profile = try Live.runProfile(Live.clusterHost, user: "") { profile in
                        profile.authentication = .iam(RedshiftIAMSettings(usesIAMIdentity: true))
                        profile.aws = RedshiftAWSSettings(credentials: .profile(name: "standin-role"))
                    }
                    let tested = await Live.testSteps(Live.connector(http: run.http, files: files), profile, secrets: ConnectionSecrets())
                    #expect(tested.error == nil, "\(String(describing: tested.error))")
                    #expect(tested.steps[.awsCredentials]?.detail
                        == "Using the access key ASIA… from the AWS profile “standin-role”, in \(run.region).")
                    #expect(tested.steps[.iamToken]?.detail.hasPrefix("Got temporary credentials for IAMR:puggledb-saml, good until ") == true,
                            "\(tested.steps[.iamToken]?.detail ?? "")")
                    #expect(tested.steps[.authenticating]?.detail == "Signed in as IAMR:puggledb-saml with an MD5-hashed password.")
                }
            }
        }

        @Test("AWS Secrets Manager: the cluster's and the workgroup's secret for puggle, and the admin secrets Redshift keeps, by the ARNs AWS gives; a secret that isn't there in AWS's words; Test Connection signs in with each secret, and with one named by its ARN when neither the host nor the connection names a region; a secret is read again only after five minutes or a refused password: catches a secret read in no region, or read for every connection")
        func secrets() async throws {
            try await Live.run("secrets") { run in
                let aws = try #require(RedshiftLive.aws, "The run has no fake AWS endpoint.")
                let client = run.client()
                let cluster = try await client.secret(aws.secretName)
                #expect(cluster.username == "puggle" && cluster.password == RedshiftLive.password(of: "puggle"))
                #expect(cluster.engine == "redshift" && cluster.host == Live.clusterHost && cluster.port == 5439 && cluster.databaseName == "dev"
                            && cluster.clusterIdentifier == "puggledb-test")
                let serverless = try await client.secret(aws.serverlessSecretName)
                #expect(serverless.username == "puggle" && serverless.host == Live.workgroupHost && serverless.namespaceName == "puggledb-ns")

                let described = try await client.cluster("puggledb-test")
                let clusterAdminARN = try #require(described.adminPasswordSecretARN)
                #expect(clusterAdminARN.hasPrefix("arn:aws:secretsmanager:\(run.region):\(run.account):secret:redshift!puggledb-test-puggle_admin-"))
                let clusterAdmin = try await client.secret(clusterAdminARN)
                #expect(clusterAdmin.username == "puggle_admin" && clusterAdmin.password == RedshiftLive.password(of: "puggle_admin"))
                let namespace = try await client.namespace("puggledb-ns")
                let namespaceAdminARN = try #require(namespace.adminPasswordSecretARN)
                #expect(namespaceAdminARN.hasPrefix("arn:aws:secretsmanager:\(run.region):\(run.account):secret:redshift!puggledb-ns-puggle_admin-"))
                let namespaceAdmin = try await client.secret(namespaceAdminARN)
                #expect(namespaceAdmin.username == "puggle_admin")

                let missing = await Support.awsError { try await client.secret("puggledb/no-such-secret") }
                #expect(missing?.code == "ResourceNotFoundException")
                #expect(missing?.errorDescription == "AWS Secrets Manager has no secret “puggledb/no-such-secret” in \(run.region). Check its name "
                    + "or ARN and the region; a secret in another AWS account needs its full ARN.")

                // Test Connection with each secret.
                for (host, secret) in [(Live.clusterHost, aws.secretName), (Live.workgroupHost, aws.serverlessSecretName)] {
                    let profile = try Live.runProfile(host) { profile in
                        profile.authentication = .secretsManager(RedshiftSecretsManagerSettings(secretID: secret))
                        profile.aws = run.accessKey
                    }
                    let tested = await Live.testSteps(Live.connector(http: run.http), profile, secrets: run.awsSecrets)
                    #expect(tested.error == nil, "\(host): \(String(describing: tested.error))")
                    #expect(tested.steps[.awsSecret]?.detail == "Read the user puggle from the secret.", "\(host)")
                    #expect(tested.steps[.authenticating]?.detail == "Signed in as puggle with an MD5-hashed password.", "\(host)")
                }

                // The cluster's front by its address and no region anywhere: the secret's ARN names it.
                let front = try #require(RedshiftLive.address(of: Live.clusterHost))
                let arn = RedshiftStandInAWSNames(region: run.region, account: run.account).secretARN(aws.secretName)
                let byARN = try Live.runProfile(Live.clusterHost) { profile in
                    profile.host = front.host
                    profile.port = front.port
                    profile.clusterIdentifier = "puggledb-test"
                    profile.region = ""
                    profile.sslMode = .verifyCA
                    profile.authentication = .secretsManager(RedshiftSecretsManagerSettings(secretID: arn))
                    profile.aws = run.accessKey
                }
                #expect(byARN.effectiveRegion.isEmpty)
                let testedByARN = await Live.testSteps(Live.connector(http: run.http), byARN, secrets: run.awsSecrets)
                #expect(testedByARN.error == nil, "\(String(describing: testedByARN.error))")
                #expect(testedByARN.steps[.awsCredentials]?.detail == "Using the access key \(run.keys.shortAccessKeyID), in \(run.region).")
                #expect(testedByARN.steps[.awsSecret]?.detail == "Read the user puggle from the secret.")

                // Kept for five minutes, and read again after a refused password.
                let clock = LockedValue(Date())
                let settings = RedshiftSecretsManagerSettings(secretID: aws.secretName)
                let context = RedshiftSignInContext(profile: try Live.runProfile(Live.clusterHost) { profile in
                    profile.authentication = .secretsManager(settings)
                    profile.aws = run.accessKey
                }, secrets: run.awsSecrets, environment: [:])
                let provider = try RedshiftAWSSecretCredentialProvider(settings: settings, context: context, http: run.http,
                                                                       keyCache: RedshiftAWSKeyCache(), now: { clock.value })
                let start = run.sent.value
                let first = try await provider.credential(for: "dev")
                #expect(run.sent.value == start + 1)
                clock.withLock { $0 += 299 }
                let kept = try await provider.credential(for: "dev")
                #expect(kept == first && run.sent.value == start + 1)
                clock.withLock { $0 += 2 }
                _ = try await provider.credential(for: "dev")
                #expect(run.sent.value == start + 2)
                await provider.credentialRefused()
                _ = try await provider.credential(for: "dev")
                #expect(run.sent.value == start + 3)
            }
        }

        @Test("IAM's temporary database credentials: a new database user made with its group (AutoCreate, DbGroups) for the duration asked, and signed in to; the IAM identity's with AWS's NextRefreshTime; a Serverless database user's through the cluster API's redshift-serverless- name, signed in to; and credentials kept until a minute before they expire, or until AWS's NextRefreshTime: catches a group not joined, a Serverless database user refused, or credentials asked for on every connection")
        func iamCredentials() async throws {
            try await Live.run("IAM credentials") { run in
                let user = "puggledb_t_aws_" + String(UInt32.random(in: 1 ... .max), radix: 36)
                let made = try Live.runProfile(Live.clusterHost, user: user) { profile in
                    profile.authentication = .iam(RedshiftIAMSettings(autoCreate: true, databaseGroups: ["puggle_readers"], durationSeconds: 1800))
                    profile.aws = run.accessKey
                }
                let connector = Live.connector(http: run.http)
                let tested = await Live.testSteps(connector, made, secrets: run.awsSecrets)
                #expect(tested.error == nil, "\(String(describing: tested.error))")
                #expect(tested.steps[.iamToken]?.detail.hasPrefix("Got temporary credentials for IAMA:\(user), good until ") == true,
                        "\(tested.steps[.iamToken]?.detail ?? "")")
                #expect(tested.steps[.authenticating]?.detail == "Signed in as IAMA:\(user) with an MD5-hashed password.")
                let groups = try await Live.withSession(connector, made, secrets: run.awsSecrets) { session in
                    try await session.query("SELECT u.usename, g.groname FROM pg_user u, pg_group g WHERE u.usename = current_user "
                        + "AND u.usesysid = ANY(g.grolist)", in: "dev").rows
                }
                #expect(groups == [[user, "puggle_readers"]])

                let client = run.client()
                let autoCreated = try await client.databaseCredentials(for: .cluster("puggledb-test"),
                                                                       as: .databaseUser(user, autoCreate: true, groups: ["puggle_readers"]),
                                                                       durationSeconds: 1800)
                #expect(autoCreated.user == "IAMA:\(user)" && autoCreated.nextRefresh == nil)
                #expect(abs(autoCreated.expiration.timeIntervalSinceNow - 1800) < 60, "\(autoCreated.expiration)")
                let identity = try await client.databaseCredentials(for: .cluster("puggledb-test"), as: .iamIdentity)
                #expect(identity.user == "IAM:\(RedshiftStandInAWSNames.testUserName)")
                let refresh = try #require(identity.nextRefresh, "GetClusterCredentialsWithIAM gives a NextRefreshTime.")
                #expect(refresh < identity.expiration)
                let serverlessUser = try await client.databaseCredentials(for: .workgroup("puggledb-wg"), as: .databaseUser("puggle_iam"))
                #expect(serverlessUser.user == "IAM:puggle_iam")

                // A Serverless database user signs in to the workgroup.
                let serverless = try Live.runProfile(Live.workgroupHost, user: "puggle_iam") { profile in
                    profile.authentication = .iam(RedshiftIAMSettings())
                    profile.aws = run.accessKey
                }
                let serverlessSessionUser = try await Live.currentUser(connector, serverless, secrets: run.awsSecrets)
                #expect(serverlessSessionUser == "puggle_iam")

                // Kept until a minute before they expire.
                let clock = LockedValue(Date())
                let serverlessContext = RedshiftSignInContext(profile: serverless, secrets: run.awsSecrets, environment: [:])
                let provider = try RedshiftAWSIAMCredentialProvider(settings: RedshiftIAMSettings(), context: serverlessContext, http: run.http,
                                                                    keyCache: RedshiftAWSKeyCache(), now: { clock.value })
                let start = run.sent.value
                let first = try await provider.credential(for: "dev")
                let expiration = try #require(first.expiration)
                #expect(run.sent.value == start + 1)
                clock.set(expiration.addingTimeInterval(-61))
                let kept = try await provider.credential(for: "dev")
                #expect(kept == first && run.sent.value == start + 1)
                clock.set(expiration.addingTimeInterval(-59))
                let renewed = try await provider.credential(for: "dev")
                #expect(renewed != first && run.sent.value == start + 2)

                // The IAM identity's are kept until AWS's NextRefreshTime, which comes before that.
                let gap = identity.expiration.timeIntervalSince(refresh)
                #expect(gap > 61, "\(gap)")
                clock.set(Date())
                let identityContext = RedshiftSignInContext(profile: try Live.runProfile(Live.clusterHost, user: "") { $0.aws = run.accessKey },
                                                            secrets: run.awsSecrets, environment: [:])
                let identityProvider = try RedshiftAWSIAMCredentialProvider(settings: RedshiftIAMSettings(usesIAMIdentity: true),
                                                                            context: identityContext, http: run.http, keyCache: RedshiftAWSKeyCache(),
                                                                            now: { clock.value })
                let identityStart = run.sent.value
                let identityFirst = try await identityProvider.credential(for: "dev")
                let identityExpiration = try #require(identityFirst.expiration)
                #expect(run.sent.value == identityStart + 1)
                clock.set(identityExpiration.addingTimeInterval(-gap - 1))
                _ = try await identityProvider.credential(for: "dev")
                #expect(run.sent.value == identityStart + 1)
                clock.set(identityExpiration.addingTimeInterval(-gap + 1))
                _ = try await identityProvider.credential(for: "dev")
                #expect(run.sent.value == identityStart + 2)
            }
        }

        @Test("Why a connection failed: the paused cluster's state from AWS with the connection's own keys after the stand-in turned it away; a cluster and a workgroup that aren't there in AWS's words, and nothing when they're available: catches a paused cluster reported as a network problem")
        func endpoints() async throws {
            try await Live.run("endpoints") { run in
                let client = run.client()
                let paused = "The Amazon Redshift cluster “puggledb-paused” is paused, so it takes no connections. Resume it, then connect again."
                let available = await client.unavailability(of: .cluster("puggledb-test"))
                #expect(available == nil)
                #expect(await client.unavailability(of: .workgroup("puggledb-wg")) == nil)
                #expect(await client.unavailability(of: .cluster("puggledb-paused")) == paused)

                let missingCluster = await Support.awsError { try await client.endpoint(of: .cluster("puggledb-missing")) }
                #expect(missingCluster?.code == "ClusterNotFound" && missingCluster?.status == 404)
                let noCluster = "There’s no Amazon Redshift cluster “puggledb-missing” in \(run.region). Check the cluster’s identifier and the "
                    + "region."
                #expect(missingCluster?.errorDescription == noCluster)
                #expect(await client.unavailability(of: .cluster("puggledb-missing")) == noCluster)
                let missingWorkgroup = await Support.awsError { try await client.endpoint(of: .workgroup("puggledb-missing")) }
                #expect(missingWorkgroup?.code == "ResourceNotFoundException")
                #expect(missingWorkgroup?.errorDescription == "There’s no Redshift Serverless workgroup “puggledb-missing” in \(run.region). "
                    + "Check the workgroup’s name and the region.")

                // A connection to the paused cluster, whose AWS settings let PuggleDB ask AWS why it failed.
                let refusedBefore = RedshiftLive.events(named: "refused").count
                let profile = try Live.runProfile(Live.pausedHost) { $0.aws = run.accessKey }
                let secrets = ConnectionSecrets(password: RedshiftLive.password(of: "puggle"), awsSecretAccessKey: run.keys.secretAccessKey)
                let sentence = await Live.failure(Live.connector(http: run.http), profile, secrets: secrets)
                #expect(sentence.hasSuffix(" " + paused), "\(sentence)")
                #expect(await Live.waitForEvent(named: "refused", after: refusedBefore) { event in
                    event["endpoint"] == Live.pausedHost && event["reason"] == "the cluster is paused"
                })
            }
        }

        @Test("AWS's refusals in AWS's words: an access key ID AWS doesn't know and a secret access key that doesn't match it, from Amazon Redshift, Redshift Serverless and AWS Secrets Manager; the keys of a role that may call none of them (puggledb-copy), and Test Connection with them naming the permission it lacks; a reboot and a resize of a paused cluster, which change nothing: catches a refusal said as something else, or a sign-in that hides which permission is missing")
        func refusals() async throws {
            try await Live.run("refusals") { run in
                let aws = try #require(RedshiftLive.aws, "The run has no fake AWS endpoint.")
                let unknown = AWSCredentials(accessKeyID: "AKIAPUGGLEDBUNKNOWN1", secretAccessKey: run.keys.secretAccessKey)
                let wrong = AWSCredentials(accessKeyID: run.keys.accessKeyID, secretAccessKey: String(run.keys.secretAccessKey.reversed()))
                let cases = [
                    (unknown, ["InvalidClientTokenId", "UnrecognizedClientException", "UnrecognizedClientException"], Live.unknownKey(run.region)),
                    (wrong, ["SignatureDoesNotMatch", "InvalidSignatureException", "InvalidSignatureException"], Live.wrongSignature),
                ]
                for (keys, codes, sentence) in cases {
                    let client = run.client(keys)
                    let refusals = [await Support.awsError { try await client.cluster("puggledb-test") },
                                    await Support.awsError { try await client.workgroup("puggledb-wg") },
                                    await Support.awsError { try await client.secret(aws.secretName) }]
                    #expect(refusals.map { $0?.code ?? "none" } == codes)
                    for refusal in refusals {
                        #expect(refusal?.isCredentialFailure == true && refusal?.errorDescription == sentence, "\(String(describing: refusal))")
                    }
                }

                // A role whose keys may call none of them.
                let copyRole = try #require(RedshiftLive.aws?.copyRoleARN)
                try #require(!copyRole.isEmpty, "The run has no role for COPY.")
                let copy = try await run.sts.assumeRole(roleARN: copyRole, sessionName: "puggledb-live-copy", region: run.region, credentials: run.keys)
                let copyClient = run.client(copy.credentials)
                let describe = await Support.awsError { try await copyClient.cluster("puggledb-test") }
                #expect(describe?.code == "AccessDenied" && describe?.status == 403)
                #expect(describe?.errorDescription == Live.denied("redshift:DescribeClusters"))
                let credentials = await Support.awsError {
                    try await copyClient.databaseCredentials(for: .cluster("puggledb-test"), as: .databaseUser("puggle_iam"))
                }
                #expect(credentials?.code == "AccessDenied" && credentials?.errorDescription == Live.denied("redshift:GetClusterCredentials"))
                let workgroups = await Support.awsError { try await copyClient.workgroups() }
                #expect(workgroups?.code == "AccessDeniedException" && workgroups?.errorDescription == Live.denied("redshift-serverless:ListWorkgroups"))
                let secret = await Support.awsError { try await copyClient.secret(aws.secretName) }
                #expect(secret?.code == "AccessDeniedException" && secret?.errorDescription == Live.denied("secretsmanager:GetSecretValue"))

                let signIn = try Live.runProfile(Live.clusterHost, user: "puggle_iam") { profile in
                    profile.authentication = .iam(RedshiftIAMSettings())
                    profile.aws = RedshiftAWSSettings(credentials: .accessKey(accessKeyID: copy.credentials.accessKeyID))
                }
                let copySecrets = ConnectionSecrets(awsSessionToken: copy.credentials.sessionToken, awsSecretAccessKey: copy.credentials.secretAccessKey)
                let tested = await Live.testSteps(Live.connector(http: run.http), signIn, secrets: copySecrets)
                #expect((tested.error as? AWSServiceError)?.code == "AccessDenied", "\(String(describing: tested.error))")
                #expect(tested.steps[.iamToken]?.outcome == .failed && tested.steps[.iamToken]?.detail == Live.denied("redshift:GetClusterCredentials"))

                // A paused cluster can't be rebooted or resized, and stays as it was.
                let before = try await run.client().cluster("puggledb-paused")
                try #require(before.isPaused, "The run's puggledb-paused is \(before.status).")
                let reboot = await Support.awsError { try await run.client().rebootCluster("puggledb-paused") }
                let resize = await Support.awsError {
                    try await run.client().resizeCluster("puggledb-paused",
                                                         to: RedshiftAWSResize(numberOfNodes: before.numberOfNodes + 1, isClassic: true))
                }
                for refusal in [reboot, resize] {
                    #expect(refusal?.code == "InvalidClusterState", "\(String(describing: refusal))")
                    let said = refusal?.message ?? ""
                    #expect(refusal?.errorDescription == "The cluster isn’t ready for that right now (AWS said: “\(said)”). Wait until its status "
                        + "is “available”, then try again.")
                }
                let after = try await run.client().cluster("puggledb-paused")
                #expect(after.isPaused && after.numberOfNodes == before.numberOfNodes && after.nodeType == before.nodeType)
            }
        }

        @Test("What the cluster tools read: the cluster's automated snapshots and all its snapshots newest first; every workgroup with its namespace, endpoint and capacities; every namespace with its admin user and database; and the namespace's snapshots: catches a tool that shows nothing for an account that has them")
        func toolReads() async throws {
            try await Live.run("tool reads") { run in
                let client = run.client()
                let automated = try await client.clusterSnapshots("puggledb-test", type: "automated")
                #expect(!automated.isEmpty && automated.allSatisfy { $0.type == "automated" && $0.clusterIdentifier == "puggledb-test" && !$0.isManual })
                let all = try await client.clusterSnapshots("puggledb-test")
                let dates = all.compactMap(\.createdAt)
                #expect(dates == dates.sorted(by: >) && Set(automated.map(\.identifier)).isSubset(of: Set(all.map(\.identifier))))

                let workgroups = try await client.workgroups()
                let workgroup = try #require(workgroups.first { $0.name == "puggledb-wg" })
                #expect(workgroup.namespaceName == "puggledb-ns" && workgroup.address == Live.workgroupHost && workgroup.port == 5439)
                let base = try #require(workgroup.baseCapacity)
                let maximum = try #require(workgroup.maxCapacity)
                #expect(RedshiftAWSClient.baseCapacityChoices(in: run.region).contains(base) && base <= maximum, "\(base)/\(maximum)")

                let namespaces = try await client.namespaces()
                let namespace = try #require(namespaces.first { $0.name == "puggledb-ns" })
                #expect(namespace.adminUser == "puggle_admin" && namespace.databaseName == "dev")
                let snapshots = try await client.serverlessSnapshots(of: "puggledb-ns")
                #expect(snapshots.contains { $0.name == "puggledb-ns-first" && $0.namespaceName == "puggledb-ns" }, "\(snapshots.map(\.name))")
            }
        }
    }

    /// Against a stand-in each test starts for itself, so it can change what the stand-in does.
    @Suite("Against a stand-in of the suite's own", .enabled(if: RedshiftAWSLive.canStartOwnStandIn))
    struct OwnStandIn {
        @Test("Custom domains: a cluster's and a workgroup's found by their domain in any case, their endpoints and credentials asked for by the domain, and Test Connection to each domain signing in with IAM; a domain nothing uses in AWS's words: catches a custom domain sent where AWS wants an identifier, or a sign-in to one that can't find its cluster")
        func customDomains() async throws {
            try await Own.run("custom domains") { own in
                await own.state.withControlPlane { plane in
                    if let index = plane.clusters.firstIndex(where: { $0.identifier == "puggledb-test" }) {
                        plane.clusters[index].customDomainName = "warehouse.puggledb.test"
                    }
                    if let index = plane.workgroups.firstIndex(where: { $0.name == "puggledb-wg" }) {
                        plane.workgroups[index].customDomainName = "lake.puggledb.test"
                    }
                }
                let client = own.client()
                let clusterID = try await client.clusterIdentifier(forCustomDomain: "Warehouse.PuggleDB.test")
                let workgroupName = try await client.workgroupName(forCustomDomain: "LAKE.puggledb.test.")
                #expect(clusterID == "puggledb-test" && workgroupName == "puggledb-wg")
                let clusterEndpoint = try await client.endpoint(of: .cluster("", customDomain: "warehouse.puggledb.test"))
                #expect(clusterEndpoint.host == own.configuration.host(ofCluster: "puggledb-test") && clusterEndpoint.port == 5439)
                let workgroupEndpoint = try await client.endpoint(of: .workgroup("", customDomain: "lake.puggledb.test"))
                #expect(workgroupEndpoint.host == own.configuration.host(ofWorkgroup: "puggledb-wg") && workgroupEndpoint.port == 5439)
                let clusterCredentials = try await client.databaseCredentials(for: .cluster("", customDomain: "warehouse.puggledb.test"),
                                                                              as: .databaseUser("puggle_iam"))
                #expect(clusterCredentials.user == "IAM:puggle_iam")
                let workgroupCredentials = try await client.databaseCredentials(for: .workgroup("", customDomain: "lake.puggledb.test"),
                                                                                as: .iamIdentity)
                #expect(workgroupCredentials.user == "IAM:\(RedshiftStandInAWSNames.testUserName)")

                let nowhereCluster = await Support.awsError { try await client.clusterIdentifier(forCustomDomain: "nowhere.puggledb.test") }
                let noCluster = "No Amazon Redshift cluster in \(own.region) uses the custom domain “nowhere.puggledb.test”. Check the host name "
                    + "and the region."
                #expect(nowhereCluster?.code == "CustomDomainAssociationNotFoundFault" && nowhereCluster?.errorDescription == noCluster)
                #expect(await client.unavailability(of: .cluster("", customDomain: "nowhere.puggledb.test")) == noCluster)
                #expect(await client.unavailability(of: .workgroup("", customDomain: "nowhere.puggledb.test"))
                    == "No Redshift Serverless workgroup in \(own.region) uses the custom domain “nowhere.puggledb.test”. Check the host name and "
                    + "the region.")

                // Test Connection to each domain, which the name map sends to this stand-in's fronts: names the test adds to the
                // run's map it shares, so the other suites sharing it keep theirs.
                let domains = ["warehouse.puggledb.test": (host: "127.0.0.1", port: try own.port(ofCluster: "puggledb-test")),
                               "lake.puggledb.test": (host: "127.0.0.1", port: try own.port(ofWorkgroup: "puggledb-wg"))]
                try await AWSTestHooks.withSharedHosts(domains) {
                    for domain in ["warehouse.puggledb.test", "lake.puggledb.test"] {
                        try #require(NetworkHostOverrides.lookup(domain, port: 5439)?.host == "127.0.0.1", "\(domain)")
                    }
                    let clusterProfile = try own.profile(cluster: "puggledb-test", user: "puggle_iam") { profile in
                        profile.host = "warehouse.puggledb.test"
                        profile.port = 5439
                        profile.clusterIdentifier = ""
                        profile.authentication = .iam(RedshiftIAMSettings())
                        profile.aws = own.accessKey
                    }
                    #expect(clusterProfile.awsTarget == .cluster("", customDomain: "warehouse.puggledb.test"))
                    let clusterUser = try await Live.currentUser(own.connector(), clusterProfile, secrets: own.awsSecrets)
                    #expect(clusterUser == "puggle_iam")
                    let workgroupProfile = try own.profile(workgroup: "puggledb-wg", user: "") { profile in
                        profile.host = "lake.puggledb.test"
                        profile.port = 5439
                        profile.workgroupName = ""
                        profile.authentication = .iam(RedshiftIAMSettings(usesIAMIdentity: true))
                        profile.aws = own.accessKey
                    }
                    #expect(workgroupProfile.awsTarget == .workgroup("", customDomain: "lake.puggledb.test"))
                    let workgroupUser = try await Live.currentUser(own.connector(), workgroupProfile, secrets: own.awsSecrets)
                    #expect(workgroupUser == "IAM:\(RedshiftStandInAWSNames.testUserName)")
                }
            }
        }

        @Test("Temporary passwords that expire under a session's provider: the next connection is refused, the provider asks AWS again and signs in, with one GetClusterCredentials for each: catches a session that can't connect again once its first credentials expire")
        func expiredPasswords() async throws {
            try await Own.run("expired passwords") { own in
                let profile = try own.profile(cluster: "puggledb-test", user: "puggle_iam") { profile in
                    profile.authentication = .iam(RedshiftIAMSettings())
                    profile.aws = own.accessKey
                }
                let context = RedshiftSignInContext(profile: profile, secrets: own.awsSecrets, environment: [:])
                let provider = try RedshiftAWSIAMCredentialProvider(settings: RedshiftIAMSettings(), context: context, http: own.http,
                                                                    keyCache: RedshiftAWSKeyCache())
                let connector = own.connector(provider: provider)
                let first = try await Live.currentUser(connector, profile, secrets: own.awsSecrets)
                #expect(first == "puggle_iam")
                await own.state.expireCredentials()
                let second = try await Live.currentUser(connector, profile, secrets: own.awsSecrets)
                #expect(second == "puggle_iam")
                let asked = await own.requests().filter { $0.hasPrefix("redshift GetClusterCredentials") }
                #expect(asked == ["redshift GetClusterCredentials 200", "redshift GetClusterCredentials 200"])
                #expect(await own.signIns(of: "IAM:puggle_iam") == ["ok", "no good temporary password", "ok"])
            }
        }

        @Test("AWS keys that expire: a role's from AWS STS and an IAM Identity Center sign-in's are refused with ExpiredToken in AWS's words; the role is taken on again with its source profile's keys and works, while an IAM Identity Center sign-in that has expired says to sign in again: catches expired keys kept, or a refusal that doesn't say what to do")
        func expiredKeys() async throws {
            try await Own.run("expired keys") { own in
                let token = own.standIn.identityProviders.identityCenterAccessToken(for: .bob, lifetime: 3600)
                let startURL = own.aws.endpoints.identityCenterIssuerURL
                let config = Live.configFile(region: own.region, account: own.configuration.account, startURL: startURL,
                                             ssoRole: own.aws.endpoints.identityCenterRoleName)
                let ssoCache = try Live.ssoCacheFile(token: token, startURL: startURL, region: own.region, expiresAt: Date().addingTimeInterval(3600))
                try await Live.withAWSFolder(config: config, credentials: Live.credentialsFile(own.keys), ssoCache: ssoCache) { files in
                    let profile = try own.profile(cluster: "puggledb-test", user: "puggle_iam") { profile in
                        profile.authentication = .iam(RedshiftIAMSettings())
                        profile.aws = RedshiftAWSSettings(credentials: .profile(name: "standin-role"))
                    }
                    let keyCache = RedshiftAWSKeyCache()
                    let context = RedshiftSignInContext(profile: profile, secrets: ConnectionSecrets(), environment: [:], awsProfileFiles: files)
                    let provider = try RedshiftAWSIAMCredentialProvider(settings: RedshiftIAMSettings(), context: context, http: own.http,
                                                                        keyCache: keyCache)
                    _ = try await provider.credential(for: "dev")
                    let config = try await RedshiftAWSSharedConfig.read(files)
                    let resolver = RedshiftAWSProfileResolver(config: config, files: files, environment: [:], http: own.http, keyCache: keyCache)
                    let sso = try await resolver.keys(ofProfile: "standin-sso", region: own.region)
                    _ = try await own.client(sso.credentials).cluster("puggledb-test")

                    own.aws.expireEverything()
                    await provider.credentialRefused()
                    let expired = await Support.awsError { try await provider.credential(for: "dev") }
                    #expect(expired?.code == "ExpiredToken" && expired?.errorDescription == Live.expiredKeys, "\(String(describing: expired))")
                    let renewed = try await provider.credential(for: "dev")
                    #expect(renewed.expiration.map { $0 > Date() } == true)
                    let ssoExpired = await Support.awsError { try await own.client(sso.credentials).cluster("puggledb-test") }
                    #expect(ssoExpired?.code == "ExpiredToken" && ssoExpired?.errorDescription == Live.expiredKeys, "\(String(describing: ssoExpired))")
                    let again = RedshiftAWSProfileResolver(config: config, files: files, environment: [:], http: own.http, keyCache: RedshiftAWSKeyCache())
                    let signIn = await Live.error { try await again.keys(ofProfile: "standin-sso", region: own.region) }
                    let signInAgain = "IAM Identity Center no longer takes the sign-in for the AWS profile “standin-sso”. Sign in to IAM Identity "
                        + "Center again with this profile: that refreshes it."
                    #expect(signIn as? DatabaseError == .configuration(message: signInAgain), "\(String(describing: signIn))")
                }
                #expect(await own.requests() == [
                    "sts AssumeRole 200", "redshift GetClusterCredentials 200", "portal.sso GetRoleCredentials 200", "redshift DescribeClusters 200",
                    "redshift GetClusterCredentials 403", "sts AssumeRole 200", "redshift GetClusterCredentials 200", "redshift DescribeClusters 403",
                    "portal.sso GetRoleCredentials 401",
                ])
            }
        }

        @Test("A secret rotated under a session's provider: Redshift refuses the old password, the provider reads the secret again and signs in with the new one, on the cluster and the workgroup; a secret that isn't there can't be rotated: catches a rotated password kept after Redshift refused it")
        func rotatedSecret() async throws {
            try await Own.run("rotated secret") { own in
                let names = own.aws.endpoints
                let clusterProfile = try own.profile(cluster: "puggledb-test") { profile in
                    profile.authentication = .secretsManager(RedshiftSecretsManagerSettings(secretID: names.secretName))
                    profile.aws = own.accessKey
                }
                let workgroupProfile = try own.profile(workgroup: "puggledb-wg") { profile in
                    profile.authentication = .secretsManager(RedshiftSecretsManagerSettings(secretID: names.serverlessSecretName))
                    profile.aws = own.accessKey
                }
                var providers: [any RedshiftCredentialProvider] = []
                for profile in [clusterProfile, workgroupProfile] {
                    let context = RedshiftSignInContext(profile: profile, secrets: own.awsSecrets, environment: [:])
                    providers.append(try Live.provider(for: context, http: own.http))
                }
                var users: [String?] = []
                for (profile, provider) in zip([clusterProfile, workgroupProfile], providers) {
                    users.append(try await Live.currentUser(own.connector(provider: provider), profile, secrets: own.awsSecrets))
                }
                #expect(users == ["puggle", "puggle"])

                let rotated = "Puggle-Rotated-" + String(UInt32.random(in: 1 ... .max), radix: 36)
                #expect(own.aws.rotateSecret(named: names.secretName, to: rotated))
                #expect(own.aws.rotateSecret(named: names.serverlessSecretName, to: rotated))
                #expect(!own.aws.rotateSecret(named: "puggledb/no-such-secret", to: rotated))
                await own.state.setPassword(.md5(password: rotated, user: "puggle"), ofUser: "puggle")
                users = []
                for (profile, provider) in zip([clusterProfile, workgroupProfile], providers) {
                    users.append(try await Live.currentUser(own.connector(provider: provider), profile, secrets: own.awsSecrets))
                }
                #expect(users == ["puggle", "puggle"])
                #expect(await own.signIns(of: "puggle") == ["ok", "ok", "wrong password", "ok", "wrong password", "ok"])
                let reads = await own.requests().filter { $0.hasPrefix("secretsmanager ") }
                #expect(reads == Array(repeating: "secretsmanager GetSecretValue 200", count: 4))
            }
        }

        @Test("Why a connection failed while a cluster's state really moves: paused, resuming, rebooting, an elastic resize, a classic resize's cancel and pausing each turn connections away, and AWS says that state; a classic resize lets them in, read-only; a workgroup being changed still takes them, and AWS says so; a resize that isn't there in AWS's words: catches a state said as a network problem, or connections refused while Redshift takes them")
        func statesMove() async throws {
            try await Own.run("states", configure: { configuration in
                let paused = RedshiftStandInConfiguration.Cluster(identifier: "puggledb-paused", isPaused: true, nodeType: "ra3.xlplus", numberOfNodes: 2)
                configuration.clusters = [.puggleDBTest, paused]
            }) { own in
                // Each change lasts until the test ends it, as if AWS took its time.
                await own.state.withControlPlane { plane in
                    plane.delays.held = ["pausing", "resuming", "rebooting", "resizing", "cancelling-resize", "MODIFYING"]
                }
                let id = "puggledb-paused"
                let phrase = "The Amazon Redshift cluster “\(id)”"
                /// AWS's sentence for a resize whose status is `status`.
                func resized(_ status: String) -> String {
                    "\(phrase) is being resized (AWS says “\(status)”), so connections may be refused or dropped until the resize is done."
                }
                let client = own.client()
                let host = own.configuration.host(ofCluster: id)
                let profile = try own.profile(cluster: id)
                let connector = own.connector()
                let secrets = ConnectionSecrets(password: own.configuration.user(named: "puggle")?.password)

                /// A connection now is turned away before it signs in, for the cluster being `status`, and AWS says `sentence`.
                func turnedAway(_ status: String, _ sentence: String) async {
                    let before = await own.refusals(at: host).count
                    let failure = await Live.failure(connector, profile, secrets: secrets)
                    #expect(failure.hasSuffix(" " + Live.clusterAdvice), "\(status): \(failure)")
                    let refusals = await own.refusals(at: host)
                    #expect(Array(refusals.dropFirst(before)) == ["the cluster is \(status)"], "\(status): \(refusals)")
                    #expect(await client.unavailability(of: .cluster(id)) == sentence, "\(status)")
                }

                let noResize = try await client.resizeProgress(id)
                #expect(noResize == nil)
                let noCancel = await Support.awsError { try await client.cancelResize(id) }
                #expect(noCancel?.code == "ResizeNotFound" && noCancel?.errorDescription == "\(phrase) has no resize to show or cancel.")
                await turnedAway("paused", "\(phrase) is paused, so it takes no connections. Resume it, then connect again.")

                _ = try await client.resumeCluster(id)
                await turnedAway("resuming", "\(phrase) is resuming. It takes connections again in a few minutes.")
                await own.finishChange(ofCluster: id)
                _ = try await own.cluster(id) { $0.isAvailable }
                #expect(await Live.failure(connector, profile, secrets: secrets) == "connected")

                _ = try await client.rebootCluster(id)
                await turnedAway("rebooting", "\(phrase) is rebooting. Connect again in a minute or two.")
                await own.finishChange(ofCluster: id)
                _ = try await own.cluster(id) { $0.isAvailable }

                // An elastic resize turns connections away until it's done.
                _ = try await client.resizeCluster(id, to: RedshiftAWSResize(numberOfNodes: 4))
                await turnedAway("resizing", resized("resizing"))
                await own.finishChange(ofCluster: id)
                let grown = try await own.cluster(id) { $0.isAvailable }
                #expect(grown.numberOfNodes == 4)

                // A classic resize lets them in, read-only, and its cancel turns them away.
                _ = try await client.resizeCluster(id, to: RedshiftAWSResize(numberOfNodes: 2, isClassic: true))
                let readOnly = try await Live.withSession(connector, profile, secrets: secrets) { session in
                    try await session.query("SELECT current_setting('transaction_read_only')", in: "dev").rows.first?.first ?? nil
                }
                #expect(readOnly == "on")
                #expect(await client.unavailability(of: .cluster(id)) == resized("resizing"))
                _ = try await client.cancelResize(id)
                await turnedAway("cancelling-resize", resized("cancelling-resize"))
                await own.finishChange(ofCluster: id)
                _ = try await own.cluster(id) { $0.isAvailable }

                _ = try await client.pauseCluster(id)
                await turnedAway("pausing", "\(phrase) is pausing, so it takes no connections. Once it’s paused, resume it to connect again.")
                await own.finishChange(ofCluster: id)
                _ = try await own.cluster(id) { $0.isPaused }
                await turnedAway("paused", "\(phrase) is paused, so it takes no connections. Resume it, then connect again.")

                // A workgroup being changed still takes connections.
                let workgroup = try await client.workgroup("puggledb-wg")
                let maximum = try #require(workgroup.maxCapacity)
                _ = try await client.setMaxCapacity(of: "puggledb-wg", to: maximum + 8)
                #expect(await client.unavailability(of: .workgroup("puggledb-wg"))
                    == "The Redshift Serverless workgroup “puggledb-wg” is being changed, so it may refuse connections for a few minutes.")
                #expect(await Live.failure(connector, try own.profile(workgroup: "puggledb-wg"), secrets: secrets) == "connected")
                await own.finishChange(ofWorkgroup: "puggledb-wg")
                let changed = try await own.workgroup("puggledb-wg") { $0.isAvailable }
                #expect(changed.maxCapacity == maximum + 8)
            }
        }
    }
}

// MARK: - The suite's helpers

/// What the live suite runs against, and the checks that keep everything it sends on this Mac.
enum RedshiftAWSLive {
    /// The run's region and AWS account.
    static var region: String { RedshiftLive.standIn?.region ?? "us-east-1" }
    static var account: String { RedshiftLive.standIn?.account ?? "123456789012" }

    /// The fake AWS endpoint runs on 127.0.0.1 (`PUGGLEDB_LIVE_REDSHIFT_AWS`), with the run's endpoints and test keys.
    static var isEnabled: Bool {
        guard let text = RedshiftLive.awsURL, let url = URL(string: text) else { return false }
        return isLocal(url) && RedshiftLive.isAvailable && RedshiftLive.credentials != nil
    }

    /// The PostgreSQL server under the run's stand-in and the fronts' TLS identity are there, for stand-ins of the
    /// suite's own.
    static var canStartOwnStandIn: Bool { RedshiftLive.hasBackend && RedshiftLive.identityPath != nil }

    /// Whether `url` goes to 127.0.0.1, the only place the suite sends anything.
    static func isLocal(_ url: URL) -> Bool { url.host == "127.0.0.1" }

    /// The run's endpoint names: the cluster's, the workgroup's and the paused cluster's.
    static var clusterHost: String { RedshiftLive.parts()?.host ?? "" }
    static var workgroupHost: String { RedshiftLive.parts(of: RedshiftLive.serverlessURL)?.host ?? "" }
    static var pausedHost: String { RedshiftLive.standIn?.endpoints.first { $0.target == "puggledb-paused" }?.host ?? "" }

    /// What a provisioned cluster's failed connection ends with when no AWS settings can say why.
    static let clusterAdvice = "A paused cluster takes no connections until it’s resumed, and one that takes connections only from its VPC needs an SSH "
        + "tunnel or a VPN."

    // MARK: Staying on this Mac

    /// What would take a request or a connection off this Mac, in sentences; empty when nothing would. It checks where
    /// clients without an endpoint of their own send each service's requests and the calls AWS takes unsigned (the
    /// override), `http`'s own endpoint when it has one, and the name map connections use, which must send the run's
    /// names to 127.0.0.1 and refuse other AWS names.
    static func departures(_ http: AWSHTTPClient) -> [String] {
        var found: [String] = []
        if AWSServiceEndpoints.override == nil {
            found.append("there's no override, so AWS requests go to AWS")
        } else {
            for service in ["redshift", "redshift-serverless", "sts", "secretsmanager"] {
                let url = AWSServiceEndpoints.url(service: service, region: region)
                if !isLocal(url) { found.append("\(service) requests go to \(url.absoluteString)") }
            }
            for prefix in ["sts", "oidc", "portal.sso"] {
                let url = AWSServiceEndpoints.url(prefix: prefix, region: region)
                if !isLocal(url) { found.append("unsigned \(prefix) calls go to \(url.absoluteString)") }
            }
        }
        if let endpoint = http.endpoint, !isLocal(endpoint) {
            found.append("the client's own endpoint is \(endpoint.absoluteString)")
        }
        if !NetworkHostOverrides.isActive {
            found.append("there's no name map, so connections go where the names say")
        }
        for name in RedshiftLive.hosts.keys.sorted() where NetworkHostOverrides.lookup(name, port: 5439)?.host != "127.0.0.1" {
            found.append("\(name) isn't mapped to 127.0.0.1")
        }
        if NetworkHostOverrides.refusal(for: "puggledb-elsewhere.c0ffee123abc.\(region).redshift.amazonaws.com") == nil {
            found.append("an AWS name the map doesn't have isn't refused")
        }
        return found
    }

    /// Fails the test unless nothing would take a request or a connection off this Mac (`departures(_:)`).
    static func requireLocal(_ http: AWSHTTPClient) throws {
        let found = departures(http)
        try #require(found.isEmpty, "Something would leave this Mac: \(found.joined(separator: "; ")).")
    }

    /// A closed port on this Mac, where requests bound elsewhere are sent instead.
    static let nowhere = URL(string: "http://127.0.0.1:9")!

    /// An HTTP client for the suite: one quick try again, a short wait for each reply, requests sent to `endpoint` when
    /// one is given (else to the override), and each signed request counted in `sent` and checked as it's signed. An
    /// endpoint anywhere but 127.0.0.1 fails the test, and the client sends to a closed port on this Mac instead; a
    /// request bound for an override anywhere else fails it too, and the override is moved to that closed port before
    /// the request is made. Either way nothing leaves this Mac.
    static func http(endpoint: URL? = nil, sent: LockedValue<Int>) -> AWSHTTPClient {
        var http = AWSHTTPClient()
        http.retryDelays = [.milliseconds(100)]
        http.timeout = 15
        if let endpoint, !isLocal(endpoint) {
            Issue.record("A client was given the endpoint \(endpoint.absoluteString), so it sends to a closed port on this Mac instead.")
            http.endpoint = nowhere
        } else {
            http.endpoint = endpoint
        }
        let own = http.endpoint
        http.now = {
            sent.withLock { $0 += 1 }
            let destination = own ?? AWSServiceEndpoints.override
            if destination.map(isLocal) != true {
                Issue.record("An AWS request was bound for \(destination?.absoluteString ?? "AWS itself").")
                AWSServiceEndpoints.override = nowhere
            }
            return Date()
        }
        return http
    }

    // MARK: AWS profiles

    /// An IAM Identity Center access token for the test person `user` from the run's identity providers, as a sign-in to
    /// IAM Identity Center keeps it.
    static func identityCenterToken(user: String = "bob", lifetime: Int = 3600) async throws -> String {
        let base = try #require(RedshiftLive.identityProviderURL.flatMap(URL.init(string:)), "The run has no identity providers.")
        try #require(isLocal(base), "\(base)")
        let reply = try await RedshiftStandInAWSTestSupport.send(base.absoluteString + "/standin/token?kind=idc&user=\(user)&lifetime=\(lifetime)")
        try #require(reply.status == 200, "\(reply.text)")
        return reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// An AWS config file with a profile of each kind the suite signs in with, all in `region`: the access keys of
    /// standin-keys; the role puggledb-saml taken on with them (standin-role), with an external ID AWS STS refuses
    /// (standin-short-id) and a duration longer than the role allows (standin-too-long); the role puggledb-copy
    /// (standin-copy); IAM Identity Center's role `ssoRole` (standin-sso); and a default with only the region.
    static func configFile(region: String, account: String, startURL: String, ssoRole: String) -> String {
        """
        [default]
        region = \(region)

        [profile standin-keys]
        region = \(region)

        [profile standin-role]
        role_arn = arn:aws:iam::\(account):role/puggledb-saml
        source_profile = standin-keys
        external_id = puggledb-live-check
        role_session_name = puggledb-live
        duration_seconds = 900
        region = \(region)

        [profile standin-short-id]
        role_arn = arn:aws:iam::\(account):role/puggledb-saml
        source_profile = standin-keys
        external_id = x
        region = \(region)

        [profile standin-too-long]
        role_arn = arn:aws:iam::\(account):role/puggledb-saml
        source_profile = standin-keys
        duration_seconds = 7200
        region = \(region)

        [profile standin-copy]
        role_arn = arn:aws:iam::\(account):role/puggledb-copy
        source_profile = standin-keys
        region = \(region)

        [profile standin-sso]
        sso_session = corp
        sso_account_id = \(account)
        sso_role_name = \(ssoRole)
        region = \(region)

        [sso-session corp]
        sso_start_url = \(startURL)
        sso_region = \(region)
        sso_registration_scopes = sso:account:access

        """
    }

    /// A credentials file with `keys` as the profile standin-keys.
    static func credentialsFile(_ keys: AWSCredentials) -> String {
        "[standin-keys]\naws_access_key_id = \(keys.accessKeyID)\naws_secret_access_key = \(keys.secretAccessKey)\n"
    }

    /// The IAM Identity Center sign-in kept in sso/cache for the session "corp".
    static func ssoCacheFile(token: String, startURL: String, region: String, expiresAt: Date) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["startUrl": startURL, "region": region, "accessToken": token,
                                                    "expiresAt": ISO8601DateFormatter().string(from: expiresAt)], options: [.sortedKeys])
    }

    /// Runs `body` with an AWS folder holding `config`, `credentials` and `ssoCache` as the session "corp"'s kept
    /// sign-in, in a temporary folder that's removed afterwards.
    static func withAWSFolder<T>(config: String, credentials: String, ssoCache: Data,
                                 _ body: (RedshiftAWSProfileFolder) async throws -> T) async throws -> T {
        let folder = FileManager.default.temporaryDirectory.appending(path: "PuggleDBTests-aws-live-\(UUID().uuidString)", directoryHint: .isDirectory)
        let cache = folder.appending(path: "sso/cache", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(config.utf8).write(to: folder.appending(path: "config"))
        try Data(credentials.utf8).write(to: folder.appending(path: "credentials"))
        try ssoCache.write(to: cache.appending(path: RedshiftAWSProfileResolver.ssoCacheFileName(for: "corp")))
        return try await body(RedshiftAWSProfileFolder(url: folder))
    }

    // MARK: Connecting

    /// A connector that reads no AWS keys from the environment and named profiles from `files`, whose IAM and Secrets
    /// Manager sign-ins ask AWS through `http`.
    static func connector(http: AWSHTTPClient, files: (any RedshiftAWSProfileFiles)? = nil) -> RedshiftConnector {
        var connector = RedshiftConnector(appVersion: "test", awsProfileFiles: files)
        connector.environment = { [:] }
        connector.credentialProvider = { context in try provider(for: context, http: http) }
        return connector
    }

    /// The provider a sign-in gets, asking AWS through `http`.
    static func provider(for context: RedshiftSignInContext, http: AWSHTTPClient) throws -> any RedshiftCredentialProvider {
        switch context.profile.authentication {
        case .iam(let settings):
            return try RedshiftAWSIAMCredentialProvider(settings: settings, context: context, http: http)
        case .secretsManager(let settings):
            return try RedshiftAWSSecretCredentialProvider(settings: settings, context: context, http: http)
        default:
            return try context.profile.authentication.credentialProvider(in: context)
        }
    }

    /// A profile for one of the run's endpoints by its name, as `user` in the run's region, over TLS checked against the
    /// endpoint's name and the run's certificate authority.
    static func runProfile(_ host: String, user: String = "puggle", _ configure: (inout RedshiftProfile) -> Void = { _ in }) throws -> RedshiftProfile {
        let ca = try #require(RedshiftLive.caPEM, "The run has no certificate authority.")
        var profile = RedshiftProfile(name: "Live AWS", deployment: host == workgroupHost ? .serverless : .provisioned, host: host, database: "dev",
                                      user: user, region: region, sslMode: .verifyFull,
                                      tls: TLSSettings(caCertificate: CACertificate(fileName: "redshift-standin-ca.pem", pem: ca)))
        configure(&profile)
        return profile
    }

    /// A session for `body`, signed out afterwards whatever happens.
    static func withSession<T: Sendable>(_ connector: RedshiftConnector, _ profile: RedshiftProfile, secrets: ConnectionSecrets,
                                         _ body: (RedshiftClientSession) async throws -> T) async throws -> T {
        let opened = try await connector.open(profile, secrets: secrets)
        guard let session = opened as? RedshiftClientSession else {
            await opened.disconnect()
            throw DatabaseError.configuration(message: "The connector didn’t open a client session.")
        }
        do {
            let value = try await body(session)
            await session.disconnect()
            return value
        } catch {
            await session.disconnect()
            throw error
        }
    }

    /// The database user a session for `profile` runs as.
    static func currentUser(_ connector: RedshiftConnector, _ profile: RedshiftProfile, secrets: ConnectionSecrets) async throws -> String? {
        try await withSession(connector, profile, secrets: secrets) { session in
            try await session.query("SELECT current_user", in: "dev").rows.first?.first ?? nil
        }
    }

    /// The sentence opening a session fails with, or "connected".
    static func failure(_ connector: RedshiftConnector, _ profile: RedshiftProfile, secrets: ConnectionSecrets) async -> String {
        do {
            let session = try await connector.open(profile, secrets: secrets)
            await session.disconnect()
            return "connected"
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    /// Test Connection's steps for `profile`, and the error it ended with (nil when it connected).
    static func testSteps(_ connector: RedshiftConnector, _ profile: RedshiftProfile, secrets: ConnectionSecrets) async
        -> (steps: RedshiftClientTests.Steps, error: (any Error)?) {
        let steps = RedshiftClientTests.Steps()
        do {
            _ = try await connector.test(profile, secrets: secrets) { steps.record($0) }
            return (steps, nil)
        } catch {
            return (steps, error)
        }
    }

    /// The error `body` throws; nil when it throws none.
    static func error(_ body: () async throws -> some Any) async -> (any Error)? {
        do {
            _ = try await body()
            return nil
        } catch {
            return error
        }
    }

    /// Waits up to five seconds for an event named `name`, after the first `count` of them, that `predicate` accepts.
    static func waitForEvent(named name: String, after count: Int, where predicate: ([String: String]) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while true {
            if RedshiftLive.events(named: name).dropFirst(count).contains(where: predicate) { return true }
            guard Date() < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    // MARK: Sentences

    /// PuggleDB's sentence for an access key ID AWS doesn't know.
    static func unknownKey(_ region: String) -> String {
        "AWS doesn’t recognize the access key ID. Check that it’s typed correctly and still active, and that the AWS account has the region \(region) "
            + "turned on."
    }

    /// PuggleDB's sentence for a secret access key that doesn't belong to its access key ID.
    static let wrongSignature = "AWS refused the request’s signature: the secret access key doesn’t belong to the access key ID. Enter the secret access "
        + "key again."

    /// PuggleDB's sentence for temporary keys that have expired.
    static let expiredKeys = "The temporary AWS credentials have expired, so AWS refused them. Get new ones (an access key ID, secret access key and "
        + "session token) and enter them in the connection’s settings."

    /// PuggleDB's sentence for keys that may not call `action`.
    static func denied(_ action: String) -> String {
        "These AWS keys aren’t allowed to call \(action). Ask whoever manages the AWS account to allow \(action) for the user or role the keys belong to."
    }

    // MARK: Running a test

    /// What a test against the run's stand-in signs with: the run's test keys, region and account, and an HTTP client
    /// that counts what it signs.
    struct Run: Sendable {
        let keys: AWSCredentials
        let region: String
        let account: String
        let http: AWSHTTPClient
        let sent: LockedValue<Int>

        /// PuggleDB's Amazon Redshift client in the run's region, with the test keys unless `credentials` says.
        func client(_ credentials: AWSCredentials? = nil) -> RedshiftAWSClient {
            var client = RedshiftAWSClient(region: region, credentials: credentials ?? keys)
            client.http = http
            return client
        }

        /// AWS STS, sending through the counted client.
        var sts: AWSSecurityTokenService {
            var sts = AWSSecurityTokenService()
            sts.http = http
            return sts
        }

        /// The test keys' secret access key, as a connection keeps it.
        var awsSecrets: ConnectionSecrets { ConnectionSecrets(awsSecretAccessKey: keys.secretAccessKey) }
        /// The test access key, as a connection's AWS settings name it.
        var accessKey: RedshiftAWSSettings { RedshiftAWSSettings(credentials: .accessKey(accessKeyID: keys.accessKeyID)) }
    }

    /// Runs `body` against the run's stand-in, its names mapped and AWS's requests sent to its fake endpoint, with no
    /// AWS keys kept from before, and everything checked to stay on this Mac before and after; prints the AWS requests
    /// the stand-in saw.
    static func run(_ name: String, _ body: (Run) async throws -> Void) async throws {
        try await RedshiftLive.withOverrides {
            RedshiftAWSKeyCache.shared.forgetAll()
            let keys = try #require(RedshiftLive.credentials, "The run has no test keys.")
            let sent = LockedValue(0)
            let run = Run(keys: keys, region: region, account: account, http: http(sent: sent), sent: sent)
            try requireLocal(run.http)
            let before = runRequests().count
            var failure: (any Error)?
            do {
                try await body(run)
            } catch {
                failure = error
            }
            try requireLocal(run.http)
            // The stand-in writes its events a moment after it answers.
            var requests = Array(runRequests().dropFirst(before))
            let deadline = Date().addingTimeInterval(5)
            while requests.count < sent.value, Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
                requests = Array(runRequests().dropFirst(before))
            }
            #expect(requests.count >= sent.value, "The test signed \(sent.value) AWS requests, and the stand-in saw \(requests.count).")
            note("run's stand-in", name, requests)
            if let failure { throw failure }
        }
    }

    /// Every AWS request the run's stand-in has seen so far: "service action status".
    static func runRequests() -> [String] {
        RedshiftLive.events(named: "awsRequest").map { "\($0["service"] ?? "") \($0["action"] ?? "") \($0["status"] ?? "")" }
    }

    /// Prints the AWS requests a test made, with a run of the same one counted: what the suite's report lists.
    static func note(_ half: String, _ test: String, _ requests: [String]) {
        var runs: [(request: String, count: Int)] = []
        for request in requests {
            if let last = runs.last, last.request == request {
                runs[runs.count - 1].count += 1
            } else {
                runs.append((request, 1))
            }
        }
        let text = runs.map { $0.count > 1 ? "\($0.request) ×\($0.count)" : $0.request }.joined(separator: ", ")
        print("Redshift AWS, live, \(half): \(test): \(requests.count) AWS request\(requests.count == 1 ? "" : "s"): \(text)")
    }
}

/// A stand-in of a test's own, started in the test process over the run's PostgreSQL server with the run's TLS identity.
/// Its fake AWS endpoint is reached through the test's own HTTP client, so the override other suites share stays where
/// it is, and its fronts listen on ports of their own on 127.0.0.1.
struct RedshiftAWSLiveStandIn: Sendable {
    let standIn: RedshiftStandIn
    let aws: RedshiftStandInAWS
    /// Sends to this stand-in's fake AWS endpoint, counting what it signs.
    let http: AWSHTTPClient
    let sent: LockedValue<Int>

    var configuration: RedshiftStandInConfiguration { standIn.configuration }
    var state: RedshiftStandInState { standIn.state }
    var keys: AWSCredentials { configuration.credentials }
    var region: String { configuration.region }
    /// The test keys' secret access key, as a connection keeps it.
    var awsSecrets: ConnectionSecrets { ConnectionSecrets(awsSecretAccessKey: keys.secretAccessKey) }
    /// The test access key, as a connection's AWS settings name it.
    var accessKey: RedshiftAWSSettings { RedshiftAWSSettings(credentials: .accessKey(accessKeyID: keys.accessKeyID)) }

    /// Starts a stand-in for the run's configuration as `configure` changes it, runs `body` with it while the run's names
    /// stay mapped and everything is checked to stay on this Mac, then stops it; prints the AWS requests it saw.
    static func run(_ name: String, configure: (inout RedshiftStandInConfiguration) -> Void = { _ in },
                    _ body: (RedshiftAWSLiveStandIn) async throws -> Void) async throws {
        try await RedshiftLive.withOverrides {
            RedshiftAWSKeyCache.shared.forgetAll()
            var configuration = try #require(RedshiftLive.standInConfiguration(), "The run has no PostgreSQL server for a stand-in of the suite's own.")
            configure(&configuration)
            let standIn = try await RedshiftStandIn.start(configuration: configuration)
            let aws: RedshiftStandInAWS
            do {
                aws = try await RedshiftStandInAWS(configuration: configuration, host: standIn.state, identityProviders: standIn.identityProviders,
                                                   tickInterval: .milliseconds(100))
            } catch {
                await standIn.stop()
                throw error
            }
            let sent = LockedValue(0)
            let http = RedshiftAWSLive.http(endpoint: URL(string: aws.endpoints.awsURL), sent: sent)
            let own = RedshiftAWSLiveStandIn(standIn: standIn, aws: aws, http: http, sent: sent)
            var failure: (any Error)?
            do {
                try #require(own.http.endpoint != nil, "\(aws.endpoints.awsURL)")
                try RedshiftAWSLive.requireLocal(own.http)
                try await body(own)
                try RedshiftAWSLive.requireLocal(own.http)
            } catch {
                failure = error
            }
            let requests = await own.requests()
            #expect(requests.count >= sent.value, "The test signed \(sent.value) AWS requests, and the stand-in saw \(requests.count).")
            RedshiftAWSLive.note("own stand-in", name, requests)
            aws.stop()
            await standIn.stop()
            if let failure { throw failure }
        }
    }

    /// PuggleDB's Amazon Redshift client for this stand-in, with the test keys unless `credentials` says.
    func client(_ credentials: AWSCredentials? = nil) -> RedshiftAWSClient {
        var client = RedshiftAWSClient(region: region, credentials: credentials ?? keys)
        client.http = http
        return client
    }

    /// A connector whose IAM and Secrets Manager sign-ins ask this stand-in's fake AWS endpoint, or that hands every
    /// session `provider` when one is given, as a session's pooled connections share one.
    func connector(provider: (any RedshiftCredentialProvider)? = nil) -> RedshiftConnector {
        var connector = RedshiftAWSLive.connector(http: http)
        if let provider {
            connector.credentialProvider = { _ in provider }
        }
        return connector
    }

    /// The port of the front for the cluster `identifier`.
    func port(ofCluster identifier: String) throws -> Int {
        try #require(standIn.port(of: configuration.host(ofCluster: identifier)), "No front for \(identifier).")
    }

    /// The port of the front for the workgroup `name`.
    func port(ofWorkgroup name: String) throws -> Int {
        try #require(standIn.port(of: configuration.host(ofWorkgroup: name)), "No front for \(name).")
    }

    /// TLS checked against the run's certificate authority. The name isn't checked: the fronts' certificate names the
    /// endpoints, whose names the run maps to its own fronts.
    var tls: TLSSettings { TLSSettings(caCertificate: CACertificate(fileName: "redshift-standin-ca.pem", pem: standIn.caPEM)) }

    /// A profile for this stand-in's cluster `identifier` at 127.0.0.1 on its front's port, as `user`.
    func profile(cluster identifier: String, user: String = "puggle", _ configure: (inout RedshiftProfile) -> Void = { _ in }) throws -> RedshiftProfile {
        let frontPort = try port(ofCluster: identifier)
        var profile = RedshiftProfile(name: "Live AWS, own stand-in", deployment: .provisioned, host: "127.0.0.1", port: frontPort, database: "dev",
                                      user: user, clusterIdentifier: identifier, region: region, sslMode: .verifyCA, tls: tls)
        configure(&profile)
        return profile
    }

    /// A profile for this stand-in's workgroup `name` at 127.0.0.1 on its front's port, as `user`.
    func profile(workgroup name: String, user: String = "puggle", _ configure: (inout RedshiftProfile) -> Void = { _ in }) throws -> RedshiftProfile {
        let frontPort = try port(ofWorkgroup: name)
        var profile = RedshiftProfile(name: "Live AWS, own stand-in", deployment: .serverless, host: "127.0.0.1", port: frontPort, database: "dev",
                                      user: user, workgroupName: name, region: region, sslMode: .verifyCA, tls: tls)
        configure(&profile)
        return profile
    }

    /// Every AWS request this stand-in has seen: "service action status".
    func requests() async -> [String] {
        await state.recordedEvents.compactMap { event in
            if case .awsRequest(let service, let action, let status) = event { return "\(service) \(action) \(status)" }
            return nil
        }
    }

    /// How each sign-in as `user` at this stand-in's fronts went: "ok", or why it was refused.
    func signIns(of user: String) async -> [String] {
        await state.recordedEvents.compactMap { event in
            if case .signIn(_, let name, _, let outcome) = event, name == user { return outcome }
            return nil
        }
    }

    /// Why each connection to the endpoint `host` was turned away before it signed in.
    func refusals(at host: String) async -> [String] {
        await state.recordedEvents.compactMap { event in
            if case .refused(let endpoint, let reason) = event, endpoint == host { return reason }
            return nil
        }
    }

    /// Ends the change under way on the cluster `identifier` now, as AWS finishing it would.
    func finishChange(ofCluster identifier: String) async {
        await state.withControlPlane { plane in
            guard let index = plane.clusters.firstIndex(where: { $0.identifier == identifier }) else { return }
            plane.clusters[index].change?.endsAt = Date()
        }
    }

    /// Ends the change under way on the workgroup `name` now.
    func finishChange(ofWorkgroup name: String) async {
        await state.withControlPlane { plane in
            guard let index = plane.workgroups.firstIndex(where: { $0.name == name }) else { return }
            plane.workgroups[index].change?.endsAt = Date()
        }
    }

    /// The cluster once `done` holds, asked every quarter second for at most `seconds`; records an issue when it never does.
    func cluster(_ identifier: String, seconds: Double = 30, until done: (RedshiftAWSCluster) -> Bool) async throws -> RedshiftAWSCluster {
        let client = client()
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let cluster = try await client.cluster(identifier)
            if done(cluster) { return cluster }
            guard Date() < deadline else {
                Issue.record("“\(identifier)” stayed \(cluster.status).")
                return cluster
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// The workgroup once `done` holds, asked every quarter second for at most `seconds`; records an issue when it never does.
    func workgroup(_ name: String, seconds: Double = 30, until done: (RedshiftAWSWorkgroup) -> Bool) async throws -> RedshiftAWSWorkgroup {
        let client = client()
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let workgroup = try await client.workgroup(name)
            if done(workgroup) { return workgroup }
            guard Date() < deadline else {
                Issue.record("“\(name)” stayed \(workgroup.status).")
                return workgroup
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }
}
