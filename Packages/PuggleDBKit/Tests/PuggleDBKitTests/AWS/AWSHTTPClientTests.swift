import Foundation
import Testing
@testable import PuggleDBKit

/// Signing and sending requests to AWS: the signature for each service, tries after throttling and server errors,
/// AWS’s errors in both protocols, and the sentences PuggleDB words them in. Every request goes to a stub on 127.0.0.1.
@Suite("AWS HTTP client", .timeLimit(.minutes(1)))
struct AWSHTTPClientTests {
    static let form = Data("Action=DescribeDBClusters&Version=2014-10-31".utf8)

    /// An RDS request through `client`.
    static func describe(_ client: AWSHTTPClient = AuroraTestSupport.http, credentials: AWSCredentials = AuroraTestSupport.credentials,
                         region: String = "us-east-1", retriesServerErrors: Bool = true) async throws -> (status: Int, headers: [String: String], body: Data) {
        try await client.send(service: "rds", region: region, credentials: credentials, headers: [("content-type", RDSQuery.contentType)], body: form,
                              action: "rds:DescribeDBClusters", retriesServerErrors: retriesServerErrors)
    }

    // MARK: Signing

    @Test("An RDS request is signed for rds in its region with the real host, as AWS checks it: catches a signature for 127.0.0.1 or the wrong scope")
    func signsRDS() async throws {
        let calls = try await AuroraTestSupport.withStub({ _ in AuroraFixtures.clusters([]) }) { stub in
            _ = try await Self.describe()
            return stub.calls
        }
        let call = try #require(calls.first)
        #expect(calls.count == 1 && call.signatureMatches && call.service == "rds" && call.region == "us-east-1" && call.action == "DescribeDBClusters")
        #expect(call.signedHeaders == ["content-type", "host", "x-amz-date"])
        #expect(call.headers["x-amz-date"] == "20261201T120000Z" && call.headers["host"]?.hasPrefix("127.0.0.1:") == true)
        #expect(call.headers["user-agent"] == "PuggleDB" && call.headers["x-amz-security-token"] == nil)
        let expected = IndependentSigV4.authorization(headers: ["content-type": RDSQuery.contentType, "host": "rds.us-east-1.amazonaws.com",
                                                                "x-amz-date": "20261201T120000Z"],
                                                      body: Self.form, credentials: AuroraTestSupport.credentials, region: "us-east-1", service: "rds",
                                                      amzDate: "20261201T120000Z")
        #expect(call.authorization == expected)
    }

    @Test("Temporary credentials send their session token as a signed header: catches AWS refusing temporary keys as unsigned")
    func signsSessionToken() async throws {
        let calls = try await AuroraTestSupport.withStub(credentials: AuroraTestSupport.temporaryCredentials, { _ in AuroraFixtures.clusters([]) }) { stub in
            _ = try await Self.describe(credentials: AuroraTestSupport.temporaryCredentials, region: "eu-west-1")
            return stub.calls
        }
        let call = try #require(calls.first)
        #expect(call.signatureMatches && call.region == "eu-west-1" && call.headers["x-amz-security-token"] == "IQoJb3JpZ2luX2VjE+/pug==tango")
        #expect(call.signedHeaders == ["content-type", "host", "x-amz-date", "x-amz-security-token"])
        let expected = IndependentSigV4.authorization(headers: ["content-type": RDSQuery.contentType, "host": "rds.eu-west-1.amazonaws.com",
                                                                "x-amz-date": "20261201T120000Z", "x-amz-security-token": "IQoJb3JpZ2luX2VjE+/pug==tango"],
                                                      body: Self.form, credentials: AuroraTestSupport.temporaryCredentials, region: "eu-west-1",
                                                      service: "rds", amzDate: "20261201T120000Z")
        #expect(call.authorization == expected)
    }

    @Test("A Secrets Manager request signs its target header for secretsmanager: catches the JSON protocol’s header left unsigned")
    func signsSecretsManager() async throws {
        let body = Data(#"{"SecretId":"puggle-db"}"#.utf8)
        let headers = [("content-type", "application/x-amz-json-1.1"), ("x-amz-target", "secretsmanager.GetSecretValue")]
        let calls = try await AuroraTestSupport.withStub({ _ in AuroraFixtures.secret(#"{"username":"a","password":"b"}"#) }) { stub in
            _ = try await AuroraTestSupport.http.send(service: "secretsmanager", region: "us-east-1", credentials: AuroraTestSupport.credentials,
                                                      headers: headers, body: body)
            return stub.calls
        }
        let call = try #require(calls.first)
        #expect(call.signatureMatches && call.service == "secretsmanager" && call.action == "secretsmanager.GetSecretValue")
        #expect(call.signedHeaders == ["content-type", "host", "x-amz-date", "x-amz-target"])
        let expected = IndependentSigV4.authorization(headers: ["content-type": "application/x-amz-json-1.1", "host": "secretsmanager.us-east-1.amazonaws.com",
                                                                "x-amz-date": "20261201T120000Z", "x-amz-target": "secretsmanager.GetSecretValue"],
                                                      body: body, credentials: AuroraTestSupport.credentials, region: "us-east-1",
                                                      service: "secretsmanager", amzDate: "20261201T120000Z")
        #expect(call.authorization == expected)
    }

    @Test("A region typed with capitals and spaces signs and goes as its code: catches a scope AWS refuses for “ US-East-1 ”")
    func normalizesRegion() async throws {
        let calls = try await AuroraTestSupport.withStub({ _ in AuroraFixtures.clusters([]) }) { stub in
            _ = try await Self.describe(region: " US-East-1 ")
            return stub.calls
        }
        #expect(calls.first?.region == "us-east-1" && calls.first?.signatureMatches == true)
    }

    @Test("The URL keeps the override’s path and encodes the query as it’s signed: catches a stand-in under a path losing it")
    func buildsURL() async throws {
        let base = try #require(URL(string: "http://127.0.0.1:4566/aws/"))
        let url = try await AWSTestHooks.withOverrides(aws: base) {
            AWSHTTPClient.url(service: "rds", region: "us-east-1", path: "/", query: [("Marker", "a b/c+d"), ("Action", "List")])
        }
        #expect(url.absoluteString == "http://127.0.0.1:4566/aws/?Marker=a%20b%2Fc%2Bd&Action=List")
        let real = try await AWSTestHooks.exclusive { AWSHTTPClient.url(service: "secretsmanager", region: "cn-north-1", path: "/", query: []) }
        #expect(real.absoluteString == "https://secretsmanager.cn-north-1.amazonaws.com.cn/")
    }

    @Test("A client with an endpoint of its own sends signed and unsigned requests there while the override points elsewhere, signed as they'd be for AWS: catches a test's own stand-in reached by moving the override other suites share, or a request signed for 127.0.0.1")
    func ownEndpoint() async throws {
        let endpoint = try await ScriptedAWSEndpoint.start { call in
            call.isSigned ? AuroraFixtures.clusters([]) : TestHTTPServer.Response.json(#"{"roleCredentials":{}}"#)
        }
        defer { endpoint.stop() }
        var http = AuroraTestSupport.http
        http.endpoint = endpoint.url
        let nowhere = try #require(URL(string: "http://127.0.0.1:9"))
        try await AWSTestHooks.withOverrides(aws: nowhere) {
            _ = try await Self.describe(http)
            _ = try await http.sendUnsigned(endpoint: "portal.sso", region: "us-east-1", method: "GET", path: "/federation/credentials",
                                            query: [("role_name", "Analyst")], headers: [("x-amz-sso_bearer_token", "aoa-token")],
                                            action: "sso:GetRoleCredentials")
        }
        let calls = endpoint.calls
        #expect(calls.count == 2)
        let signed = try #require(calls.first)
        #expect(signed.signatureMatches && signed.service == "rds" && signed.region == "us-east-1" && signed.action == "DescribeDBClusters")
        let expected = IndependentSigV4.authorization(headers: ["content-type": RDSQuery.contentType, "host": "rds.us-east-1.amazonaws.com",
                                                                "x-amz-date": "20261201T120000Z"],
                                                      body: Self.form, credentials: AuroraTestSupport.credentials, region: "us-east-1", service: "rds",
                                                      amzDate: "20261201T120000Z")
        #expect(signed.authorization == expected)
        // The signature it would have had without an endpoint of its own.
        var plain = http
        plain.endpoint = nil
        let unmoved = plain.signedRequest(service: "rds", region: "us-east-1", credentials: AuroraTestSupport.credentials, method: "POST", path: "/",
                                          query: [], headers: [("content-type", RDSQuery.contentType)], body: Self.form)
        #expect(unmoved.value(forHTTPHeaderField: "Authorization") == expected)
        let unsigned = try #require(calls.last)
        #expect(!unsigned.isSigned && unsigned.method == "GET" && unsigned.path == "/federation/credentials" && unsigned.query == ["role_name": "Analyst"])
        #expect(unsigned.headers["x-amz-sso_bearer_token"] == "aoa-token")
    }

    // MARK: Trying again

    @Test("Throttling and server errors are tried again until AWS answers: catches a list failing on AWS’s first 503")
    func retriesThrottlingAndServerErrors() async throws {
        let replies = LockedValue([AuroraFixtures.xmlError("Throttling", "Rate exceeded", status: 400),
                                   AuroraFixtures.xmlError("InternalFailure", "An internal error occurred.", status: 500, type: "Receiver"),
                                   TestHTTPServer.Response(status: 503)])
        let calls = try await AuroraTestSupport.withStub({ _ in
            replies.withLock { $0.isEmpty ? AuroraFixtures.clusters([]) : $0.removeFirst() }
        }) { stub in
            let reply = try await Self.describe()
            #expect(reply.status == 200)
            return stub.calls
        }
        #expect(calls.count == 4)
    }

    @Test("A request is tried at most four times, then AWS’s last error is thrown: catches retrying forever while AWS is down")
    func givesUp() async throws {
        let calls = try await AuroraTestSupport.withStub({ _ in
            AuroraFixtures.xmlError("ServiceUnavailable", "Service is unavailable.", status: 503, type: "Receiver")
        }) { stub in
            await #expect(throws: AWSServiceError.self) { try await Self.describe() }
            return stub.calls
        }
        #expect(calls.count == 4)
    }

    @Test("A refusal is thrown at once, without trying again: catches four tries of a request AWS will always deny")
    func doesNotRetryRefusals() async throws {
        let calls = try await AuroraTestSupport.withStub({ _ in AuroraFixtures.denied("DescribeDBClusters") }) { stub in
            await #expect(throws: AWSServiceError.self) { try await Self.describe() }
            return stub.calls
        }
        #expect(calls.count == 1)
    }

    @Test("A call that changes something is tried again after throttling but never after a server error: catches a failover started twice")
    func changingCallsRetryOnlyThrottling() async throws {
        let throttled = LockedValue(true)
        let calls = try await AuroraTestSupport.withStub({ _ in
            throttled.withLock { value in
                defer { value = false }
                return value ? AuroraFixtures.jsonError("ThrottlingException", "Rate exceeded", status: 429) : TestHTTPServer.Response(status: 500)
            }
        }) { stub in
            await #expect(throws: AWSServiceError.self) { try await Self.describe(retriesServerErrors: false) }
            return stub.calls
        }
        #expect(calls.count == 2)
    }

    // MARK: Errors

    @Test("An XML error gives AWS’s code, message and request ID: catches a refusal shown without what AWS said")
    func readsXMLErrors() async throws {
        let error = try await AuroraTestSupport.withStub({ _ in
            AuroraFixtures.xmlError("DBClusterNotFoundFault", "DBCluster nope not found.", status: 404, requestID: "req-123")
        }) { _ in
            await #expect(throws: AWSServiceError.self) { try await Self.describe() }
        }
        let thrown = try #require(error)
        #expect(thrown.code == "DBClusterNotFoundFault" && thrown.message == "DBCluster nope not found." && thrown.requestID == "req-123")
        #expect(thrown.status == 404 && thrown.action == "rds:DescribeDBClusters" && thrown.region == "us-east-1" && thrown.isNotFound)
    }

    @Test("A JSON error’s type loses its namespace, and the request ID comes from the header: catches “com.amazonaws…#Code” compared as a code")
    func readsJSONErrors() throws {
        let body = Data(#"{"__type":"com.amazonaws.secretsmanager#ResourceNotFoundException","Message":"Secrets Manager can't find the specified secret."}"#.utf8)
        let error = AWSServiceError(status: 400, headers: ["x-amzn-requestid": "abc-1"], body: body, action: "secretsmanager:GetSecretValue", region: "us-east-1")
        #expect(error.code == "ResourceNotFoundException" && error.message == "Secrets Manager can't find the specified secret." && error.requestID == "abc-1")
        let header = AWSServiceError(status: 400, headers: ["x-amzn-errortype": "AccessDeniedException:http://internal.amazon.com/coral/com.amazon.coral.service/"],
                                     body: Data(), action: nil, region: nil)
        #expect(header.code == "AccessDeniedException" && header.isAccessDenied)
        #expect(AWSServiceError(status: 503, headers: [:], body: Data("<html>busy</html>".utf8), action: nil, region: nil).code == "ServiceUnavailable")
        #expect(AWSServiceError(status: 418, headers: [:], body: Data("not json".utf8), action: nil, region: nil).code == "HTTP418")
    }

    @Test("Keys AWS doesn’t know, or a wrong secret key, are refused with sentences about the keys: catches signing with a mistyped key unexplained")
    func wrongKeys() async throws {
        let otherKey = AWSCredentials(accessKeyID: "AKIAOTHERKEY00000001", secretAccessKey: "PuggleDBTestSecretAccessKey0000000000001")
        let wrongSecret = AWSCredentials(accessKeyID: "AKIAPUGGLEDBTEST0001", secretAccessKey: "not-the-secret")
        let errors = try await AuroraTestSupport.withStub({ _ in AuroraFixtures.clusters([]) }) { _ in
            let unknown = await #expect(throws: AWSServiceError.self) { try await Self.describe(credentials: otherKey) }
            let mismatched = await #expect(throws: AWSServiceError.self) { try await Self.describe(credentials: wrongSecret) }
            return (unknown, mismatched)
        }
        let unknown = try #require(errors.0)
        let mismatched = try #require(errors.1)
        #expect(unknown.code == "InvalidClientTokenId" && unknown.isCredentialFailure)
        #expect(unknown.errorDescription == "AWS doesn’t recognize the access key ID. Check that it’s typed correctly and still active, and that the AWS "
            + "account has the region us-east-1 turned on.")
        #expect(mismatched.code == "SignatureDoesNotMatch" && mismatched.isCredentialFailure)
        #expect(mismatched.errorDescription == "AWS refused the request’s signature: the secret access key doesn’t belong to the access key ID. Enter the "
            + "secret access key again.")
    }

    @Test("Each common refusal is a sentence with advice, and a denial names the action AWS denied: catches AWS’s raw codes in an alert")
    func sentences() {
        func sentence(_ code: String, _ message: String = "", status: Int = 400, action: String? = "rds:DescribeDBClusters", region: String? = "us-east-1",
                      resource: String? = nil) -> String {
            AWSServiceError(code: code, message: message, status: status, action: action, region: region, resourceName: resource).errorDescription ?? ""
        }
        #expect(sentence("ExpiredToken", "The security token included in the request is expired") == "The temporary AWS credentials have expired, so AWS "
            + "refused them. Get new ones (an access key ID, secret access key and session token) and enter them in the connection’s settings.")
        #expect(sentence("UnrecognizedClientException", region: nil) == "AWS doesn’t recognize the access key ID. Check that it’s typed correctly and still active.")
        #expect(sentence("SignatureDoesNotMatch", "Signature expired: 20261201T120000Z is now earlier than 20261201T121500Z") == "AWS refused the request "
            + "because the Mac’s clock is more than a few minutes off. Turn on “Set time and date automatically” in System Settings, then try again.")
        #expect(sentence("AccessDenied", "User: arn:aws:iam::123456789012:user/puggle is not authorized to perform: rds:DescribeDBInstances on resource: "
            + "arn:aws:rds:us-east-1:123456789012:db:x") == "These AWS keys aren’t allowed to call rds:DescribeDBInstances. Ask whoever manages the "
            + "AWS account to allow rds:DescribeDBInstances for the user or role the keys belong to.")
        #expect(sentence("AccessDeniedException", "Access to KMS is not allowed", action: "secretsmanager:GetSecretValue").contains("allowed to call kms:Decrypt"))
        #expect(sentence("AccessDeniedException", "Denied.", action: "secretsmanager:GetSecretValue")
            .contains("allowed to call secretsmanager:GetSecretValue"))
        #expect(sentence("AccessDenied", "No.", action: nil) == "These AWS keys aren’t allowed to do that. Ask whoever manages the AWS account for the "
            + "permission (AWS said: “No.”).")
        #expect(sentence("Throttling", "Rate exceeded") == "AWS is turning away requests from these keys for a moment because there were too many. "
            + "Wait a little, then try again.")
        #expect(sentence("DBClusterNotFoundFault", "DBCluster nope not found.", status: 404, resource: "nope") == "There’s no Aurora cluster “nope” in "
            + "us-east-1. Check the cluster’s identifier and the region.")
        #expect(sentence("DBInstanceNotFoundFault", status: 404, region: nil) == "There’s no database instance by that identifier. Check the instance’s "
            + "identifier and the region.")
        #expect(sentence("ResourceNotFoundException", status: 400, action: "secretsmanager:GetSecretValue", resource: "prod/db") == "AWS Secrets Manager "
            + "has no secret “prod/db” in us-east-1. Check its name or ARN and the region; a secret in another AWS account needs its full ARN.")
        #expect(sentence("DecryptionFailure", action: "secretsmanager:GetSecretValue") == "AWS Secrets Manager couldn’t decrypt the secret. The keys need "
            + "kms:Decrypt on the KMS key the secret is encrypted with.")
        #expect(sentence("InvalidDBClusterStateFault", "Cluster is in failing-over state") == "The cluster isn’t ready for that right now (AWS said: "
            + "“Cluster is in failing-over state”). Wait until its status is “available”, then try again.")
        #expect(sentence("InternalFailure", status: 500) == "AWS couldn’t answer just now (InternalFailure). Try again in a moment.")
        #expect(sentence("InvalidParameterValue", "Invalid cluster identifier: x--y") == "AWS refused the request: Invalid cluster identifier: x--y.")
        #expect(sentence("SomethingNew") == "AWS refused the request (SomethingNew).")
        #expect(sentence("PuggleDB.UnusableSecret", "The secret “x” has no “password”, so PuggleDB can’t sign in with it.")
            == "The secret “x” has no “password”, so PuggleDB can’t sign in with it.")
    }

    // MARK: The session

    @Test("Cookies AWS sets are never sent back, and redirects aren’t followed: catches a session that keeps state or sends keys elsewhere")
    func ephemeralSession() async throws {
        let calls = try await AuroraTestSupport.withStub({ call in
            var reply = AuroraFixtures.clusters([])
            reply.headers["Set-Cookie"] = "aws-session=pug; Path=/"
            return call.form["Marker"] == "redirect" ? TestHTTPServer.Response.redirect(to: "http://127.0.0.1:9/elsewhere") : reply
        }) { stub in
            _ = try await Self.describe()
            _ = try await Self.describe()
            let redirected = await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.http.send(service: "rds", region: "us-east-1", credentials: AuroraTestSupport.credentials,
                                                      headers: [("content-type", RDSQuery.contentType)], body: Data("Action=X&Marker=redirect".utf8))
            }
            #expect(redirected?.status == 302)
            return stub.calls
        }
        #expect(calls.count == 3 && calls.allSatisfy { $0.headers["cookie"] == nil })
    }

    @Test("An endpoint nothing answers on is a connection error naming the host, tried once: catches a raw URLError or a minute of retries")
    func unreachable() async throws {
        let closed = try #require(URL(string: "http://127.0.0.1:9"))
        let error = try await AWSTestHooks.withOverrides(aws: closed) {
            await #expect(throws: DatabaseError.self) { try await Self.describe() }
        }
        let message = try #require(error?.errorDescription)
        #expect(message.hasPrefix("PuggleDB couldn’t reach AWS at 127.0.0.1: ") && message.hasSuffix(".") && error?.isConnectionFailure == true)
    }

    @Test("Cancelling the task stops a request that’s waiting for AWS: catches a sheet that can’t be closed while AWS is slow")
    func cancellation() async throws {
        try await AuroraTestSupport.withStub({ _ in
            try? await Task.sleep(for: .seconds(20))
            return AuroraFixtures.clusters([])
        }) { _ in
            let task = Task { try await Self.describe() }
            try await Task.sleep(for: .milliseconds(200))
            task.cancel()
            let started = ContinuousClock.now
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(ContinuousClock.now - started < .seconds(5))
        }
    }
}
