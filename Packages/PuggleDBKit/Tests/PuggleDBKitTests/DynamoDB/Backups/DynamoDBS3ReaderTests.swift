import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB's Amazon S3 reads and export manifests", .serialized, .timeLimit(.minutes(1)))
struct DynamoDBS3ReaderTests {
    private func host(_ region: String, fips: Bool = false, dualStack: Bool = false) -> String {
        DynamoDBEndpoints.host(for: .s3, region: region, usesFIPS: fips, usesDualStack: dualStack)
    }

    private func awsProfile(_ region: String = "us-west-2") -> DynamoDBProfile {
        DynamoDBProfile(name: "S3", deployment: .aws, region: region, aws: AWSConnectionSettings(keys: .accessKey(accessKeyID: DynamoDBUnitTest.keys.accessKeyID)))
    }

    private static let listing = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>pug-exports</Name><Prefix>nightly/</Prefix><KeyCount>2</KeyCount>
        <IsTruncated>true</IsTruncated><NextContinuationToken>next-1</NextContinuationToken>
        <Contents><Key>nightly/a.json</Key><LastModified>2026-11-28T08:00:00.000Z</LastModified><ETag>"abc"</ETag><Size>12</Size></Contents>
        <Contents><Key>nightly/b.json</Key><LastModified>2026-11-28T08:00:01Z</LastModified><Size>3</Size></Contents>
        <CommonPrefixes><Prefix>nightly/AWSDynamoDB/</Prefix></CommonPrefixes></ListBucketResult>
        """

    @Test("Amazon S3's hosts: regional, FIPS, dual-stack, both, AWS GovCloud (US) and China, and its own protocol answers: catches s3-fips in a region that has none, or a JSON content type on a GET")
    func hosts() {
        #expect(host("us-east-1") == "s3.us-east-1.amazonaws.com")
        #expect(host("us-east-2", fips: true) == "s3-fips.us-east-2.amazonaws.com")
        #expect(host("eu-west-1", fips: true) == "s3.eu-west-1.amazonaws.com")
        #expect(host("eu-west-1", dualStack: true) == "s3.dualstack.eu-west-1.amazonaws.com")
        #expect(host("us-west-2", fips: true, dualStack: true) == "s3-fips.dualstack.us-west-2.amazonaws.com")
        #expect(host("us-gov-west-1", fips: true) == "s3-fips.us-gov-west-1.amazonaws.com")
        #expect(host("cn-north-1") == "s3.cn-north-1.amazonaws.com.cn")
        #expect(DynamoDBService.s3.signingName == "s3" && !DynamoDBService.s3.usesJSONProtocol)
        #expect(DynamoDBService.s3.target("GetObject") == "GetObject" && DynamoDBService.s3.contentType == "application/xml")
    }

    @Test("A bucket goes in front of the real host, signed for s3 with x-amz-content-sha256, and ListObjectsV2's page reads: catches a request missing the payload hash, which Amazon S3 refuses")
    func virtualHosted() async throws {
        let exchange = DynamoDBScriptedExchange([DynamoDBExchangeReply(headers: ["content-type": "application/xml"], body: Data(Self.listing.utf8))])
        let page = try await AWSTestHooks.exclusive {
            try await DynamoDBS3Reader(client: DynamoDBUnitTest.client(exchange, profile: awsProfile()))
                .list(DynamoDBS3Location(bucket: "pug-exports", key: "nightly/"), delimiter: "/")
        }
        let request = try #require(exchange.requests.first)
        #expect(request.service == .s3 && request.operation == "ListObjectsV2" && request.body.isEmpty)
        #expect(request.target.hasPrefix("ListObjectsV2 pug-exports/?") && request.target.contains("prefix=nightly%2F"))
        #expect(request.url.host == "pug-exports.s3.us-west-2.amazonaws.com" && request.url.path == "/")
        let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(Set(query.map { "\($0.name)=\($0.value ?? "")" }) == ["list-type=2", "prefix=nightly/", "delimiter=/"])
        #expect(request.headers["host"] == "pug-exports.s3.us-west-2.amazonaws.com")
        #expect(request.headers["x-amz-content-sha256"] == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        let authorization = try #require(request.headers["authorization"])
        #expect(authorization.contains("/us-west-2/s3/aws4_request") && authorization.contains("SignedHeaders=accept-encoding;host;x-amz-content-sha256;x-amz-date"))
        #expect(page.objects.map(\.key) == ["nightly/a.json", "nightly/b.json"] && page.objects[0].size == 12 && page.objects[0].eTag == "abc")
        #expect(page.objects[0].lastModified == TaskTest.utc("2026-11-28T08:00:00Z") && page.objects[1].lastModified != nil)
        #expect(page.commonPrefixes == ["nightly/AWSDynamoDB/"] && page.nextContinuationToken == "next-1")
    }

    @Test("Under the test hook, and for a bucket with dots, the bucket goes in the path, each part encoded once, signed for the real host: catches a key encoded twice")
    func pathStyle() async throws {
        let exchange = DynamoDBScriptedExchange([DynamoDBExchangeReply(body: Data("hello".utf8))])
        let url = try #require(URL(string: "http://127.0.0.1:9"))
        let data = try await AWSTestHooks.withOverrides(aws: url) {
            try await DynamoDBS3Reader(client: DynamoDBUnitTest.client(exchange, profile: awsProfile("us-east-1")))
                .object(DynamoDBS3Location(bucket: "pug.exports", key: "nightly/a b+c.json"))
        }
        #expect(data == Data("hello".utf8))
        let request = try #require(exchange.requests.first)
        #expect(request.operation == "GetObject" && request.target == "GetObject pug.exports/nightly/a b+c.json")
        #expect(request.url.absoluteString == "http://127.0.0.1:9/pug.exports/nightly/a%20b%2Bc.json")
        #expect(request.headers["host"] == "s3.us-east-1.amazonaws.com")
        let virtual = try await AWSTestHooks.exclusive {
            let other = DynamoDBScriptedExchange([DynamoDBExchangeReply(body: Data())])
            _ = try await DynamoDBS3Reader(client: DynamoDBUnitTest.client(other, profile: awsProfile())).object(DynamoDBS3Location(bucket: "pug.exports", key: "k"))
            return other.requests.first?.url.absoluteString
        }
        #expect(virtual == "https://s3.us-west-2.amazonaws.com/pug.exports/k")
    }

    @Test("A bucket in another region is asked again there, once, and Amazon S3's XML errors keep its code and words: catches a redirect followed to an address the person didn't name")
    func regionsAndErrors() async throws {
        let redirect = DynamoDBExchangeReply(status: 301, headers: ["x-amz-bucket-region": "eu-west-1"], body: Data("""
            <Error><Code>PermanentRedirect</Code><Message>The bucket you are attempting to access must be addressed using the specified endpoint.</Message></Error>
            """.utf8))
        let exchange = DynamoDBScriptedExchange([redirect, DynamoDBExchangeReply(body: Data("{}".utf8))])
        _ = try await AWSTestHooks.exclusive {
            try await DynamoDBS3Reader(client: DynamoDBUnitTest.client(exchange, profile: awsProfile())).object(DynamoDBS3Location(bucket: "pug-exports", key: "m.json"))
        }
        #expect(exchange.requests.map { $0.url.host ?? "" } == ["pug-exports.s3.us-west-2.amazonaws.com", "pug-exports.s3.eu-west-1.amazonaws.com"])
        #expect(exchange.requests.last?.headers["authorization"]?.contains("/eu-west-1/s3/aws4_request") == true)

        let missing = DynamoDBScriptedExchange([DynamoDBExchangeReply(status: 404, body: Data("""
            <Error><Code>NoSuchKey</Code><Message>The specified key does not exist.</Message><RequestId>R1</RequestId></Error>
            """.utf8))])
        let error = await #expect(throws: DynamoDBError.self) {
            try await AWSTestHooks.exclusive {
                try await DynamoDBS3Reader(client: DynamoDBUnitTest.client(missing, profile: awsProfile())).object(DynamoDBS3Location(bucket: "pug-exports", key: "x"))
            }
        }
        #expect(error?.code == "NoSuchKey" && error?.service == .s3 && error?.requestID == "R1" && missing.requests.count == 1)
        #expect(error?.errorDescription == "Amazon S3 refused the request: The specified key does not exist.")
        let denied = DynamoDBS3Reader.error(status: 403, headers: [:], body: Data(), operation: "GetObject", region: "us-east-1")
        #expect(denied.code == "AccessDenied")

        let local = DynamoDBScriptedExchange([])
        await #expect(throws: DatabaseError.self) {
            try await DynamoDBS3Reader(client: DynamoDBUnitTest.client(local)).object(DynamoDBS3Location(bucket: "pug-exports", key: "x"))
        }
        #expect(local.requests.isEmpty)
    }

    @Test("An export's manifests read: the summary, the files manifest it names, and the data files' lines, gzip-compressed or not, full or incremental: catches an incremental export's deletion read as an item")
    func manifests() async throws {
        let summary = """
            {"version":"2020-06-30","exportArn":"arn:e","startTime":"2026-11-28T08:00:00.000Z","endTime":"2026-11-28T08:05:00.000Z","tableArn":"arn:t",
             "tableId":"id","exportTime":"2026-11-28T08:00:00.000Z","s3Bucket":"pug-exports","s3Prefix":"nightly","s3SseAlgorithm":"AES256",
             "s3SseKmsKeyId":null,"manifestFilesS3Key":"nightly/AWSDynamoDB/01/manifest-files.json","billedSizeBytes":0,"itemCount":3,
             "outputFormat":"DYNAMODB_JSON","exportType":"FULL_EXPORT"}
            """
        let files = """
            {"itemCount":2,"md5Checksum":"m1","etag":"e1","dataFileS3Key":"nightly/AWSDynamoDB/01/data/a.json.gz"}
            {"itemCount":1,"md5Checksum":"m2","etag":"e2","dataFileS3Key":"nightly/AWSDynamoDB/01/data/b.json.gz"}

            """
        let exchange = DynamoDBScriptedExchange { request in
            request.url.path.hasSuffix("manifest-summary.json") ? DynamoDBExchangeReply(body: Data(summary.utf8)) : DynamoDBExchangeReply(body: Data(files.utf8))
        }
        let manifest = try await AWSTestHooks.exclusive {
            try await DynamoDBExportManifest.read(DynamoDBS3Location(bucket: "pug-exports", key: "nightly/AWSDynamoDB/01/manifest-summary.json"),
                                                  with: DynamoDBS3Reader(client: DynamoDBUnitTest.client(exchange, profile: awsProfile())))
        }
        #expect(manifest.itemCount == 3 && manifest.outputFormat == "DYNAMODB_JSON" && !manifest.isIncremental)
        #expect(manifest.exportTime == TaskTest.utc("2026-11-28T08:00:00Z") && manifest.s3SseKmsKeyID == nil)
        #expect(manifest.files.map(\.name) == ["a.json.gz", "b.json.gz"] && manifest.files.map(\.itemCount) == [2, 1])
        #expect(exchange.requests.map(\.url.path) == ["/nightly/AWSDynamoDB/01/manifest-summary.json", "/nightly/AWSDynamoDB/01/manifest-files.json"])

        let lines = #"{"Item":{"pk":{"S":"p-1"},"n":{"N":"1"}}}"# + "\n" + #"{"Item":{"pk":{"S":"p-2"}}}"# + "\n"
        let records = try DynamoDBExportData.records(in: RedisSampleBinary.gzip(Data(lines.utf8)), name: "a.json.gz")
        #expect(records.map(\.currentItem) == [["pk": "p-1", "n": 1], ["pk": "p-2"]])
        #expect(try DynamoDBExportData.records(in: Data(lines.utf8), name: "a.json", limit: 1).count == 1)
        let changes = """
            {"Metadata":{"WriteTimestampMicros":{"N":"1700000000000000"}},"Keys":{"pk":{"S":"p-1"}},"NewImage":{"pk":{"S":"p-1"},"n":{"N":"2"}},"OldImage":{"pk":{"S":"p-1"},"n":{"N":"1"}}}
            {"Metadata":{"WriteTimestampMicros":{"N":"1700000000000001"}},"Keys":{"pk":{"S":"p-2"}},"OldImage":{"pk":{"S":"p-2"}}}
            """
        let incremental = try DynamoDBExportData.records(in: Data(changes.utf8), name: "c.json")
        #expect(incremental[0].currentItem == ["pk": "p-1", "n": 2] && incremental[0].oldImage?["n"] == 1 && !incremental[0].isDeletion)
        #expect(incremental[1].isDeletion && incremental[1].currentItem == nil && incremental[1].writeTimestampMicros == 1_700_000_000_000_001)
        #expect(throws: DynamoDBValueError.self) { try DynamoDBExportData.records(in: Data("$ion_1_0 {Item:{}}".utf8), name: "d.ion") }
        #expect(throws: DynamoDBValueError.self) { try DynamoDBExportManifest.files(from: Data(#"{"itemCount":1}"#.utf8)) }
    }
}
