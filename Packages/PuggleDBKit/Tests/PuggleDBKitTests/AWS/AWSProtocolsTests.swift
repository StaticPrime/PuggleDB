import Foundation
import Testing
@testable import PuggleDBKit

/// The shared AWS layer’s protocols beyond the RDS API: requests AWS takes unsigned, AWS STS, the Query protocol’s and
/// JSON 1.1’s helpers, OAuth-shaped errors, and the sentences for Amazon Redshift’s and federation’s refusals. Every
/// request goes to a scripted endpoint on 127.0.0.1.
@Suite("AWS protocols and unsigned calls", .timeLimit(.minutes(1)))
struct AWSProtocolsTests {
    static let stsNamespace = "https://sts.amazonaws.com/doc/2011-06-15/"

    /// AWS STS with the shared test client.
    static var sts: AWSSecurityTokenService {
        var service = AWSSecurityTokenService()
        service.http = AuroraTestSupport.http
        return service
    }

    /// An `AssumeRole…` result’s credentials.
    static func assumed(_ action: String, accessKeyID: String = "ASIAPUGGLEDBROLE0003") -> TestHTTPServer.Response {
        AWSReplies.query(action, """
            <Credentials>
              <AccessKeyId>\(accessKeyID)</AccessKeyId>
              <SecretAccessKey>PuggleDBRoleSecret/0000+0000000000000003</SecretAccessKey>
              <SessionToken>FwoGZXIvYXdzEJr//////////wEaDpug+token==</SessionToken>
              <Expiration>2026-12-01T13:00:00Z</Expiration>
            </Credentials>
            <AssumedRoleUser><AssumedRoleId>AROAPUGGLE:alice</AssumedRoleId><Arn>arn:aws:sts::123456789012:assumed-role/Analyst/alice</Arn></AssumedRoleUser>
            """, namespace: stsNamespace)
    }

    // MARK: Unsigned requests

    @Test("An unsigned request carries no signature, date or session token, and keeps its headers, path and query: catches a federated sign-in refused for half a signature")
    func unsignedRequest() async throws {
        let calls = try await ScriptedAWSEndpoint.with({ _ in TestHTTPServer.Response.json(#"{"roleCredentials":{}}"#) }) { endpoint in
            let reply = try await AuroraTestSupport.http.sendUnsigned(endpoint: "portal.sso", region: "us-east-1", method: "GET",
                                                                      path: "/federation/credentials",
                                                                      query: [("role_name", "Analyst"), ("account_id", "123456789012")],
                                                                      headers: [("x-amz-sso_bearer_token", "aoa-token/+=")], action: "sso:GetRoleCredentials")
            #expect(reply.status == 200)
            return endpoint.calls
        }
        let call = try #require(calls.first)
        #expect(calls.count == 1 && !call.isSigned && call.method == "GET" && call.path == "/federation/credentials")
        #expect(call.query == ["role_name": "Analyst", "account_id": "123456789012"])
        #expect(call.headers["x-amz-sso_bearer_token"] == "aoa-token/+=" && call.headers["user-agent"] == "PuggleDB")
        #expect(call.headers["x-amz-date"] == nil && call.headers["x-amz-security-token"] == nil && call.headers["authorization"] == nil)
    }

    @Test("An unsigned request goes to its own endpoint, hosts of several labels and China’s included, or to the override: catches IAM Identity Center’s portal sent to portalsso")
    func unsignedURLs() async throws {
        let real = try await AWSTestHooks.exclusive {
            [AWSHTTPClient.url(endpoint: "portal.sso", region: "us-east-1", path: "/federation/credentials", query: [("role_name", "a b")]),
             AWSHTTPClient.url(endpoint: "oidc", region: "cn-north-1", path: "/token", query: []),
             AWSHTTPClient.url(endpoint: "sts", region: " EU-West-1 ", path: "/", query: [])]
        }
        #expect(real.map(\.absoluteString) == ["https://portal.sso.us-east-1.amazonaws.com/federation/credentials?role_name=a%20b",
                                               "https://oidc.cn-north-1.amazonaws.com.cn/token", "https://sts.eu-west-1.amazonaws.com/"])
        #expect(AWSServiceEndpoints.realHost(prefix: "portal..sso/x", region: "us-east-1") == "portal.ssox.us-east-1.amazonaws.com")
        #expect(AWSServiceEndpoints.realHost(prefix: "sts", region: "us-west-2") == AWSServiceEndpoints.realHost(service: "sts", region: "us-west-2"))
        let base = try #require(URL(string: "http://127.0.0.1:4566"))
        let overridden = try await AWSTestHooks.withOverrides(aws: base) {
            (AWSHTTPClient.url(endpoint: "oidc", region: "us-east-1", path: "/client/register", query: []),
             AWSServiceEndpoints.url(prefix: "oidc", region: "us-east-1"), AWSServiceEndpoints.realURL(prefix: "oidc", region: "us-east-1"))
        }
        #expect(overridden.0.absoluteString == "http://127.0.0.1:4566/client/register" && overridden.1 == base)
        #expect(overridden.2.absoluteString == "https://oidc.us-east-1.amazonaws.com")
    }

    @Test("Unsigned requests are tried again after throttling and server errors, and refusals are thrown at once: catches a sign-in failing on AWS’s first 503")
    func unsignedRetries() async throws {
        let replies = LockedValue([AWSReplies.xmlError("Throttling", "Rate exceeded", status: 400), TestHTTPServer.Response(status: 503)])
        let calls = try await ScriptedAWSEndpoint.with({ _ in
            replies.withLock { $0.isEmpty ? AWSReplies.query("AssumeRoleWithSAML", "", namespace: Self.stsNamespace) : $0.removeFirst() }
        }) { endpoint in
            _ = try await AuroraTestSupport.http.sendUnsigned(endpoint: "sts", region: "us-east-1", body: Data("Action=AssumeRoleWithSAML".utf8))
            return endpoint.calls
        }
        #expect(calls.count == 3)
        let refused = try await ScriptedAWSEndpoint.with({ _ in AWSReplies.xmlError("InvalidIdentityToken", "Invalid token.", status: 400) }) { endpoint in
            await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.http.sendUnsigned(endpoint: "sts", region: "us-east-1", action: "sts:AssumeRoleWithWebIdentity")
            }
            return endpoint.calls
        }
        #expect(refused.count == 1)
    }

    @Test("OAuth-shaped errors give their type from the header, else their own code, with the description as the message: catches “HTTP400” for an expired sign-in")
    func oauthErrors() {
        let body = Data(#"{"error":"authorization_pending","error_description":"Authorization is pending."}"#.utf8)
        let withHeader = AWSServiceError(status: 400, headers: ["x-amzn-errortype": "AuthorizationPendingException:http://internal.amazon.com/"], body: body,
                                         action: "sso-oauth:CreateToken", region: "us-east-1")
        #expect(withHeader.code == "AuthorizationPendingException" && withHeader.message == "Authorization is pending.")
        let bare = AWSServiceError(status: 400, headers: [:], body: Data(#"{"error":"invalid_grant","error_description":"Grant expired."}"#.utf8),
                                   action: "sso-oauth:CreateToken", region: "us-east-1")
        #expect(bare.code == "invalid_grant" && bare.errorDescription == "The IAM Identity Center sign-in has expired. Sign in again.")
        let typed = AWSServiceError(status: 400, headers: [:], body: Data(#"{"__type":"ValidationException","message":"Bad.","error":"x"}"#.utf8),
                                    action: nil, region: nil)
        #expect(typed.code == "ValidationException" && typed.message == "Bad.")
    }

    // MARK: AWS STS

    @Test("AssumeRoleWithSAML posts the role, provider and assertion unsigned to STS and reads the credentials: catches an assertion mangled by encoding or a signature sent without keys")
    func assumeRoleWithSAML() async throws {
        let assertion = "PHNhbWxwOlJlc3BvbnNlIHhtbG5zOnNhbWxwPSJ1cm46b2FzaXM6bmFtZXM+/=="
        let (calls, credentials) = try await ScriptedAWSEndpoint.with({ _ in Self.assumed("AssumeRoleWithSAML") }) { endpoint in
            let credentials = try await Self.sts.assumeRoleWithSAML(roleARN: "arn:aws:iam::123456789012:role/Analyst",
                                                                    principalARN: "arn:aws:iam::123456789012:saml-provider/Corp", assertion: assertion,
                                                                    durationSeconds: 3600, region: "us-west-2")
            return (endpoint.calls, credentials)
        }
        let call = try #require(calls.first)
        #expect(!call.isSigned && call.action == "AssumeRoleWithSAML" && call.form["Version"] == "2011-06-15")
        #expect(call.form["RoleArn"] == "arn:aws:iam::123456789012:role/Analyst" && call.form["PrincipalArn"] == "arn:aws:iam::123456789012:saml-provider/Corp")
        #expect(call.form["SAMLAssertion"] == assertion && call.form["DurationSeconds"] == "3600")
        #expect(credentials.credentials == AWSCredentials(accessKeyID: "ASIAPUGGLEDBROLE0003", secretAccessKey: "PuggleDBRoleSecret/0000+0000000000000003",
                                                          sessionToken: "FwoGZXIvYXdzEJr//////////wEaDpug+token=="))
        #expect(credentials.expiration == Date(timeIntervalSince1970: 1_796_130_000))
        #expect(credentials.assumedRoleARN == "arn:aws:sts::123456789012:assumed-role/Analyst/alice")
        #expect(credentials.isFresh(at: AuroraTestSupport.date) && !credentials.isFresh(at: AuroraTestSupport.date.addingTimeInterval(3_400)))
    }

    @Test("AssumeRoleWithWebIdentity sends the token unsigned with a session name AWS takes: catches a name with spaces refused")
    func assumeRoleWithWebIdentity() async throws {
        let calls = try await ScriptedAWSEndpoint.with({ _ in Self.assumed("AssumeRoleWithWebIdentity") }) { endpoint in
            _ = try await Self.sts.assumeRoleWithWebIdentity(roleARN: "arn:aws:iam::123456789012:role/Analyst", sessionName: "alice smith",
                                                             token: "eyJhbGciOi.payload.sig", region: "us-east-1")
            return endpoint.calls
        }
        let call = try #require(calls.first)
        #expect(!call.isSigned && call.form["RoleSessionName"] == "alice-smith" && call.form["WebIdentityToken"] == "eyJhbGciOi.payload.sig")
        #expect(call.form["DurationSeconds"] == nil)
        #expect(AWSSecurityTokenService.sessionName("x") == "PuggleDB" && AWSSecurityTokenService.sessionName(String(repeating: "a", count: 80)).count == 64)
    }

    @Test("AssumeRole and GetCallerIdentity are signed for sts in the region: catches a profile’s role asked for with an unsigned or misscoped request")
    func signedSTS() async throws {
        let (calls, identity) = try await ScriptedAWSEndpoint.with({ call in
            call.action == "GetCallerIdentity"
                ? AWSReplies.query("GetCallerIdentity", "<Arn>arn:aws:iam::123456789012:user/puggle</Arn><UserId>AIDAPUGGLE</UserId><Account>123456789012</Account>",
                                   namespace: Self.stsNamespace)
                : Self.assumed("AssumeRole")
        }) { endpoint in
            _ = try await Self.sts.assumeRole(roleARN: "arn:aws:iam::123456789012:role/Admin", sessionName: "PuggleDB", externalID: "ext-1",
                                              region: "eu-west-1", credentials: AuroraTestSupport.credentials)
            let identity = try await Self.sts.callerIdentity(region: "eu-west-1", credentials: AuroraTestSupport.temporaryCredentials)
            return (endpoint.calls, identity)
        }
        #expect(calls.count == 2 && calls.allSatisfy { $0.isSigned && $0.signatureMatches && $0.service == "sts" && $0.region == "eu-west-1" })
        #expect(calls.first?.form["ExternalId"] == "ext-1" && calls.first?.form["RoleArn"] == "arn:aws:iam::123456789012:role/Admin")
        #expect(identity.account == "123456789012" && identity.arn == "arn:aws:iam::123456789012:user/puggle")
    }

    @Test("STS’s refusals of a federated sign-in are sentences about the identity provider, not about keys: catches “the temporary AWS credentials have expired” for a stale assertion")
    func federationSentences() async throws {
        let errors = try await ScriptedAWSEndpoint.with({ call in
            call.form["RoleArn"]?.hasSuffix("Expired") == true
                ? AWSReplies.xmlError("ExpiredTokenException", "Token must be redeemed within 5 minutes of issuance", status: 400)
                : AWSReplies.xmlError("IDPRejectedClaim", "Error on processing the SAML assertion.", status: 403)
        }) { _ in
            let expired = await #expect(throws: AWSServiceError.self) {
                try await Self.sts.assumeRoleWithSAML(roleARN: "arn:aws:iam::1:role/Expired", principalARN: "p", assertion: "a", region: "us-east-1")
            }
            let rejected = await #expect(throws: AWSServiceError.self) {
                try await Self.sts.assumeRoleWithSAML(roleARN: "arn:aws:iam::1:role/Other", principalARN: "p", assertion: "a", region: "us-east-1")
            }
            return (expired, rejected)
        }
        #expect(errors.0?.errorDescription == "The identity provider’s sign-in has expired, so AWS STS refused it. Sign in again.")
        #expect(errors.1?.errorDescription == "AWS STS refused the identity provider’s sign-in (AWS said: “Error on processing the SAML assertion.”). "
            + "Check that the IAM role trusts this identity provider and that the sign-in is meant for the role.")
        let denied = AWSServiceError(code: "AccessDenied", message: "Not authorized to perform sts:AssumeRoleWithWebIdentity", status: 403,
                                     action: "sts:AssumeRoleWithWebIdentity", region: "us-east-1")
        #expect(denied.errorDescription?.hasPrefix("The IAM role doesn’t let this identity provider’s users take it on") == true)
        #expect(AWSServiceError(code: "ExpiredToken", message: "", status: 400, action: "sts:AssumeRole").errorDescription?
            .hasPrefix("The temporary AWS credentials have expired") == true)
    }

    // MARK: The protocols’ helpers

    @Test("Query forms encode every name and value and number lists from 1; results and their times read as AWS writes them: catches a group list AWS reads as one empty item")
    func queryHelpers() throws {
        let form = AWSQueryProtocol.form("GetClusterCredentials", version: "2012-12-01",
                                         [("DbUser", "alice+ops@corp"), ("AutoCreate", AWSQueryProtocol.bool(true))]
                                            + AWSQueryProtocol.list("DbGroups", item: "DbGroup", ["analysts", "a b"]))
        #expect(String(decoding: form, as: UTF8.self) == "Action=GetClusterCredentials&Version=2012-12-01&DbUser=alice%2Bops%40corp&AutoCreate=true"
            + "&DbGroups.DbGroup.1=analysts&DbGroups.DbGroup.2=a%20b")
        #expect(AWSQueryProtocol.list("DbGroups", item: "DbGroup", []).isEmpty)
        let xml = Data("""
            <PauseClusterResponse xmlns="http://redshift.amazonaws.com/doc/2012-12-01/"><PauseClusterResult><When>2019-12-27T19:44:51.001Z</When>\
            <Plain>2020-01-12T23:15:00Z</Plain><Names><member>a</member><member> </member><member>b</member></Names></PauseClusterResult>\
            </PauseClusterResponse>
            """.utf8)
        let result = try #require(AWSQueryProtocol.result("PauseCluster", in: xml))
        let when = try #require(result.date("When"))
        #expect(abs(when.timeIntervalSince1970 - 1_577_475_891.001) < 0.0005 && result.date("Plain") == Date(timeIntervalSince1970: 1_578_870_900))
        #expect(result.strings("Names") == ["a", "b"] && result.date("Missing") == nil)
        #expect(AWSQueryProtocol.result("ResumeCluster", in: xml) == nil)
        let empty = Data(#"<RebootClusterResponse><ResponseMetadata><RequestId>x</RequestId></ResponseMetadata></RebootClusterResponse>"#.utf8)
        #expect(AWSQueryProtocol.result("RebootCluster", in: empty)?.children.isEmpty == true)
        #expect(AWSTimestamp.date("2026-12-01T12:00:00+00:00") == AuroraTestSupport.date && AWSTimestamp.date("1796126400") == AuroraTestSupport.date)
        #expect(AWSTimestamp.date("soon") == nil && AWSTimestamp.text(AuroraTestSupport.date) == "2026-12-01T12:00:00Z")
    }

    @Test("JSON replies read leniently: numbers in quotes, times as seconds or text, missing and mistyped members nil: catches a workgroup lost to one odd field")
    func jsonValues() throws {
        let value = try #require(AWSJSONValue.parse(Data("""
            {"name":"default","base":128,"text":"64","flag":true,"seconds":1796126400.0,"iso":"2026-12-01T12:00:00.000Z","list":["a",2,"b"],
             "nested":{"x":1},"empty":"","nothing":null}
            """.utf8)))
        #expect(value.string("name") == "default" && value.int("base") == 128 && value.int("text") == 64 && value.bool("flag") == true)
        #expect(value.date("seconds") == AuroraTestSupport.date && value.date("iso") == AuroraTestSupport.date)
        #expect(value.strings("list") == ["a", "b"] && value.object("nested")?.int("x") == 1 && value.string("base") == "128")
        #expect(value.string("empty") == nil && value.string("nothing") == nil && value.int("name") == nil && value.object("name") == nil)
        #expect(value.array("missing").isEmpty && AWSJSONValue.parse(Data("not json".utf8)) == nil)
        struct Input: Encodable { var workgroupName: String; var dbName: String?; var durationSeconds: Int? }
        let body = try AWSJSONProtocol.body(Input(workgroupName: "a/b", dbName: nil, durationSeconds: 900))
        #expect(String(decoding: body, as: UTF8.self) == #"{"durationSeconds":900,"workgroupName":"a/b"}"#)
    }

    // MARK: Sentences

    @Test("Amazon Redshift’s and Redshift Serverless’s refusals are sentences naming what’s missing or busy: catches “AWS couldn’t find” for a mistyped cluster")
    func redshiftSentences() {
        func sentence(_ code: String, _ message: String = "", status: Int = 400, action: String, resource: String? = nil) -> String {
            AWSServiceError(code: code, message: message, status: status, action: action, region: "us-east-1", resourceName: resource).errorDescription ?? ""
        }
        #expect(sentence("ClusterNotFound", status: 404, action: "redshift:DescribeClusters", resource: "analytics")
            == "There’s no Amazon Redshift cluster “analytics” in us-east-1. Check the cluster’s identifier and the region.")
        #expect(sentence("ResourceNotFoundException", action: "redshift-serverless:GetWorkgroup", resource: "default")
            == "There’s no Redshift Serverless workgroup “default” in us-east-1. Check the workgroup’s name and the region.")
        #expect(sentence("ResourceNotFoundException", action: "redshift-serverless:CreateSnapshot", resource: "main")
            == "There’s no Redshift Serverless namespace “main” in us-east-1. Check the namespace’s name and the region.")
        #expect(sentence("ResizeNotFound", status: 404, action: "redshift:CancelResize", resource: "analytics")
            == "The Amazon Redshift cluster “analytics” has no resize to show or cancel.")
        #expect(sentence("CustomDomainAssociationNotFoundFault", status: 404, action: "redshift:DescribeCustomDomainAssociations", resource: "db.corp.example")
            == "No Amazon Redshift cluster in us-east-1 uses the custom domain “db.corp.example”. Check the host name and the region.")
        #expect(sentence("InvalidClusterState", "The specified cluster is not in the available state.", action: "redshift:PauseCluster")
            == "The cluster isn’t ready for that right now (AWS said: “The specified cluster is not in the available state.”). Wait until its status is "
            + "“available”, then try again.")
        #expect(sentence("InsufficientClusterCapacity", "No capacity.", action: "redshift:ResumeCluster")
            == "AWS doesn’t have the capacity for that in us-east-1 right now (AWS said: “No capacity.”). Try again later.")
        #expect(sentence("ClusterSnapshotAlreadyExists", action: "redshift:CreateClusterSnapshot", resource: "before-upgrade")
            == "There’s already a snapshot named “before-upgrade” in us-east-1. Choose another name.")
        #expect(sentence("ConflictException", "Workgroup is modifying.", action: "redshift-serverless:UpdateWorkgroup")
            == "Redshift Serverless can’t do that right now (AWS said: “Workgroup is modifying.”). Wait until the workgroup and its namespace are "
            + "available, then try again.")
        #expect(sentence("ConflictException", "Other.", action: "secretsmanager:GetSecretValue") == "AWS refused the request: Other.")
        #expect(AWSServiceError(code: "ClusterNotFound", message: "", status: 404).isNotFound)
    }
}
