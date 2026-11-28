import Foundation
import Testing
@testable import PuggleDBKit

/// AWS Signature Version 4 against AWS's published test suite: the get-vanilla and post-* cases, signed with the
/// suite's example credentials for `service` in us-east-1 at 2015-08-30T12:36:00Z. Each case checks the canonical
/// request, the string to sign and the signature, so a mistake shows where it starts.
@Suite("AWS Signature Version 4")
struct AWSSignatureV4Tests {
    struct Vector: Sendable, CustomTestStringConvertible {
        var name: String
        var method: String
        var query: [String] = []
        var headers: [(name: String, value: String)]
        var body = ""
        var canonicalRequest: String
        var canonicalRequestHash: String
        var signature: String
        var testDescription: String { name }
    }

    static let accessKeyID = "AKIDEXAMPLE"
    static let secretAccessKey = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
    static let date = Date(timeIntervalSince1970: 1_440_938_160) // 2015-08-30T12:36:00Z
    static let scope = AWSSignatureV4.Scope(date: date, region: "us-east-1", service: "service")
    static let host = ("Host", "example.amazonaws.com")
    static let amzDate = ("X-Amz-Date", "20150830T123600Z")
    static let emptyHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    static let sessionToken = "AQoDYXdzEPT//////////wEXAMPLEtc764bNrC9SAPBSM22wDOk4x4HIZ8j4FZTwdQWLWsKWHGBuFqwAeMicRXmxfpSPfIeoIYRqTflfKD8YUuwthAx7mSEI/qkPpKPi/kMcGdQrmGdeehM4IC1NtBmUpp2wUE8phUZampKsburEDy0KPkyQDYwT7WZ0wq5VSXDvp75YU9HFvlRd8Tx6q6fE8YQcHNVXAkiY9q6d+xo0rKwT38xVqr7ZD0u0iPPkUL64lIZbqBAz+scqKmlzm8FDrypNC9Yjc8fPOLn9FX9KSYvKTr4rvx3iSIlTJabIQwj2ICCR/oLxBA=="
    static let formHash = "9095672bbd1f56dfc5b65f3e153adc8731a4a654192329106275f4c7b24d0b6e"

    static let vectors: [Vector] = [
        Vector(
            name: "get-vanilla",
            method: "GET",
            headers: [host, amzDate],
            canonicalRequest: "GET\n/\n\nhost:example.amazonaws.com\nx-amz-date:20150830T123600Z\n\nhost;x-amz-date\n\(emptyHash)",
            canonicalRequestHash: "bb579772317eb040ac9ed261061d46c1f17a8133879d6129b6e1c25292927e63",
            signature: "5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31"
        ),
        Vector(
            name: "get-vanilla-empty-query-key",
            method: "GET",
            query: ["Param1", "value1"],
            headers: [host, amzDate],
            canonicalRequest: "GET\n/\nParam1=value1\nhost:example.amazonaws.com\nx-amz-date:20150830T123600Z\n\nhost;x-amz-date\n\(emptyHash)",
            canonicalRequestHash: "1e24db194ed7d0eec2de28d7369675a243488e08526e8c1c73571282f7c517ab",
            signature: "a67d582fa61cc504c4bae71f336f98b97f1ea3c7a6bfe1b6e45aec72011b9aeb"
        ),
        Vector(
            name: "get-vanilla-with-session-token",
            method: "GET",
            headers: [host, amzDate, ("X-Amz-Security-Token", "6e86291e8372ff2a2260956d9b8aae1d763fbf315fa00fa31553b73ebf194267")],
            canonicalRequest: "GET\n/\n\nhost:example.amazonaws.com\nx-amz-date:20150830T123600Z\n"
                + "x-amz-security-token:6e86291e8372ff2a2260956d9b8aae1d763fbf315fa00fa31553b73ebf194267\n\n"
                + "host;x-amz-date;x-amz-security-token\n\(emptyHash)",
            canonicalRequestHash: "067b36aa60031588cea4a4cde1f21215227a047690c72247f1d70b32fbbfad2b",
            signature: "07ec1639c89043aa0e3e2de82b96708f198cceab042d4a97044c66dd9f74e7f8"
        ),
        Vector(
            name: "post-vanilla",
            method: "POST",
            headers: [host, amzDate],
            canonicalRequest: "POST\n/\n\nhost:example.amazonaws.com\nx-amz-date:20150830T123600Z\n\nhost;x-amz-date\n\(emptyHash)",
            canonicalRequestHash: "553f88c9e4d10fc9e109e2aeb65f030801b70c2f6468faca261d401ae622fc87",
            signature: "5da7c1a2acd57cee7505fc6676e4e544621c30862966e37dddb68e92efbe5d6b"
        ),
        Vector(
            name: "post-header-key-case",
            method: "POST",
            headers: [("HOST", "example.amazonaws.com"), ("x-amz-date", "20150830T123600Z")],
            canonicalRequest: "POST\n/\n\nhost:example.amazonaws.com\nx-amz-date:20150830T123600Z\n\nhost;x-amz-date\n\(emptyHash)",
            canonicalRequestHash: "553f88c9e4d10fc9e109e2aeb65f030801b70c2f6468faca261d401ae622fc87",
            signature: "5da7c1a2acd57cee7505fc6676e4e544621c30862966e37dddb68e92efbe5d6b"
        ),
        Vector(
            name: "post-header-key-sort",
            method: "POST",
            headers: [host, ("My-Header1", "value1"), amzDate],
            canonicalRequest: "POST\n/\n\nhost:example.amazonaws.com\nmy-header1:value1\nx-amz-date:20150830T123600Z\n\nhost;my-header1;x-amz-date\n\(emptyHash)",
            canonicalRequestHash: "9368318c2967cf6de74404b30c65a91e8f6253e0a8659d6d5319f1a812f87d65",
            signature: "c5410059b04c1ee005303aed430f6e6645f61f4dc9e1461ec8f8916fdf18852c"
        ),
        Vector(
            name: "post-header-value-case",
            method: "POST",
            headers: [host, ("My-Header1", "VALUE1"), amzDate],
            canonicalRequest: "POST\n/\n\nhost:example.amazonaws.com\nmy-header1:VALUE1\nx-amz-date:20150830T123600Z\n\nhost;my-header1;x-amz-date\n\(emptyHash)",
            canonicalRequestHash: "d51ced243e649e3de6ef63afbbdcbca03131a21a7103a1583706a64618606a93",
            signature: "cdbc9802e29d2942e5e10b5bccfdd67c5f22c7c4e8ae67b53629efa58b974b7d"
        ),
        Vector(
            name: "post-sts-header-before",
            method: "POST",
            headers: [host, amzDate, ("X-Amz-Security-Token", sessionToken)],
            canonicalRequest: "POST\n/\n\nhost:example.amazonaws.com\nx-amz-date:20150830T123600Z\nx-amz-security-token:\(sessionToken)\n\n"
                + "host;x-amz-date;x-amz-security-token\n\(emptyHash)",
            canonicalRequestHash: "c237e1b440d4c63c32ca95b5b99481081cb7b13c7e40434868e71567c1a882f6",
            signature: "85d96828115b5dc0cfc3bd16ad9e210dd772bbebba041836c64533a82be05ead"
        ),
        Vector(
            name: "post-vanilla-query",
            method: "POST",
            query: ["Param1", "value1"],
            headers: [host, amzDate],
            canonicalRequest: "POST\n/\nParam1=value1\nhost:example.amazonaws.com\nx-amz-date:20150830T123600Z\n\nhost;x-amz-date\n\(emptyHash)",
            canonicalRequestHash: "9d659678c1756bb3113e2ce898845a0a79dbbc57b740555917687f1b3340fbbd",
            signature: "28038455d6de14eafc1f9222cf5aa6f1a96197d7deb8263271d420d138af7f11"
        ),
        Vector(
            name: "post-vanilla-empty-query-value",
            method: "POST",
            query: ["Param1", "value1"],
            headers: [host, amzDate],
            canonicalRequest: "POST\n/\nParam1=value1\nhost:example.amazonaws.com\nx-amz-date:20150830T123600Z\n\nhost;x-amz-date\n\(emptyHash)",
            canonicalRequestHash: "9d659678c1756bb3113e2ce898845a0a79dbbc57b740555917687f1b3340fbbd",
            signature: "28038455d6de14eafc1f9222cf5aa6f1a96197d7deb8263271d420d138af7f11"
        ),
        Vector(
            name: "post-x-www-form-urlencoded",
            method: "POST",
            headers: [
                ("Content-Type", "application/x-www-form-urlencoded"), host, ("Content-Length", "13"), amzDate, ("x-amz-content-sha256", formHash),
            ],
            body: "Param1=value1",
            canonicalRequest: "POST\n/\n\ncontent-length:13\ncontent-type:application/x-www-form-urlencoded\nhost:example.amazonaws.com\n"
                + "x-amz-content-sha256:\(formHash)\nx-amz-date:20150830T123600Z\n\n"
                + "content-length;content-type;host;x-amz-content-sha256;x-amz-date\n\(formHash)",
            canonicalRequestHash: "b1edd1d03544c25390e32085d55b57acc9a3961bb59415ff86c45c3d89d16cfb",
            signature: "d3875051da38690788ef43de4db0d8f280229d82040bfac253562e56c3f20e0b"
        ),
        Vector(
            name: "post-x-www-form-urlencoded-parameters",
            method: "POST",
            headers: [
                ("Content-Type", "application/x-www-form-urlencoded; charset=utf-8"), host, ("Content-Length", "13"), amzDate,
                ("x-amz-content-sha256", formHash),
            ],
            body: "Param1=value1",
            canonicalRequest: "POST\n/\n\ncontent-length:13\ncontent-type:application/x-www-form-urlencoded; charset=utf-8\nhost:example.amazonaws.com\n"
                + "x-amz-content-sha256:\(formHash)\nx-amz-date:20150830T123600Z\n\n"
                + "content-length;content-type;host;x-amz-content-sha256;x-amz-date\n\(formHash)",
            canonicalRequestHash: "a89f1a5b53e37702ee6363ce1da3ce8f54386f3c8f352ae652153c2982a0bc4d",
            signature: "328d1b9eaadca9f5818ef05e8392801e091653bafec24fcab71e7344e7f51422"
        ),
    ]

    private static func request(_ vector: Vector) -> AWSSignatureV4.Request {
        let query = stride(from: 0, to: vector.query.count, by: 2).map { (name: vector.query[$0], value: vector.query[$0 + 1]) }
        return AWSSignatureV4.Request(method: vector.method, path: "/", query: query, headers: vector.headers, body: Array(vector.body.utf8))
    }

    @Test("The canonical request, the string to sign and the signature match AWS's suite: catches a signature STS refuses", arguments: vectors)
    func suite(_ vector: Vector) {
        let request = Self.request(vector)
        let canonical = AWSSignatureV4.canonicalRequest(request)
        #expect(canonical == vector.canonicalRequest)
        let toSign = AWSSignatureV4.stringToSign(canonicalRequest: canonical, scope: Self.scope)
        #expect(toSign == "AWS4-HMAC-SHA256\n20150830T123600Z\n20150830/us-east-1/service/aws4_request\n\(vector.canonicalRequestHash)")
        #expect(AWSSignatureV4.signature(for: request, secretAccessKey: Self.secretAccessKey, scope: Self.scope) == vector.signature)
        let signedHeaders = vector.canonicalRequest.split(separator: "\n", omittingEmptySubsequences: false).dropLast().last.map(String.init) ?? ""
        #expect(
            AWSSignatureV4.authorization(for: request, accessKeyID: Self.accessKeyID, secretAccessKey: Self.secretAccessKey, scope: Self.scope)
                == "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, SignedHeaders=\(signedHeaders), Signature=\(vector.signature)"
        )
    }

    @Test("The authentication spec's finished Authorization header (AWS's IAM example) comes out the same")
    func specExample() {
        let request = AWSSignatureV4.Request(
            method: "GET",
            path: "/",
            query: [("Action", "ListUsers"), ("Version", "2010-05-08")],
            headers: [("Content-Type", "application/x-www-form-urlencoded; charset=utf-8"), ("Host", "iam.amazonaws.com"), Self.amzDate]
        )
        let scope = AWSSignatureV4.Scope(date: Self.date, region: "us-east-1", service: "iam")
        #expect(
            AWSSignatureV4.authorization(for: request, accessKeyID: Self.accessKeyID, secretAccessKey: Self.secretAccessKey, scope: scope)
                == "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/iam/aws4_request, SignedHeaders=content-type;host;x-amz-date, "
                + "Signature=5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7"
        )
    }

    @Test("Header values are trimmed with inner runs of spaces made one, and a repeated header's values join with commas")
    func headerNormalization() {
        let request = AWSSignatureV4.Request(method: "post", headers: [("My-Header", "  a   b  "), ("my-header", "c"), Self.host])
        #expect(AWSSignatureV4.canonicalRequest(request).hasPrefix("POST\n/\n\nhost:example.amazonaws.com\nmy-header:a b,c\n\nhost;my-header\n"))
    }

    @Test("Dates are written in UTC, whatever the Mac's time zone: catches a scope a day off near midnight")
    func dates() {
        #expect(AWSSignatureV4.amzDate(Self.date) == "20150830T123600Z")
        #expect(AWSSignatureV4.dateStamp(Self.date) == "20150830")
        #expect(AWSSignatureV4.amzDate(Date(timeIntervalSince1970: 1_573_592_482)) == "20191112T210122Z")
    }
}
