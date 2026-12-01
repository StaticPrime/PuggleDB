import AuroraStandIn
import Foundation
import Testing
@testable import PuggleDBKit

/// The pieces the Aurora stand-in and the live suites share: the stand-in’s configuration and endpoint names, the
/// public request signature it checks AWS requests with, and the scratch databases’ names.
@Suite("Aurora stand-in support", .timeLimit(.minutes(1)))
struct AuroraStandInSupportTests {
    /// Every name the test certificate (`certs/standin.pem`) carries.
    static let certificateNames: Set<String> = [
        "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com", "puggledb-test.cluster-ro-c0ffee123abc.us-east-1.rds.amazonaws.com",
        "puggledb-test-instance-1.c0ffee123abc.us-east-1.rds.amazonaws.com", "puggledb-test-instance-2.c0ffee123abc.us-east-1.rds.amazonaws.com",
        "puggledb-analytics.cluster-custom-c0ffee123abc.us-east-1.rds.amazonaws.com", "puggledb-test-84.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com",
        "puggledb-test-84.cluster-ro-c0ffee123abc.us-east-1.rds.amazonaws.com", "puggledb-test-84-instance-1.c0ffee123abc.us-east-1.rds.amazonaws.com",
        "puggledb-test-84-instance-2.c0ffee123abc.us-east-1.rds.amazonaws.com",
    ]

    static var configuration: AuroraStandInConfiguration {
        AuroraStandInConfiguration(backend: .init(port: 13380, adminPassword: "pw", iamPassword: "pw"), identity: .init(pkcs12Path: "/tmp/standin.p12"),
                                   clusters: [.puggleDBTest, .puggleDBTest84])
    }

    @Test("The built-in clusters answer on exactly the names the test certificate carries, each with one writer: catches an endpoint whose TLS check can never pass")
    func endpointNames() {
        let configuration = Self.configuration
        #expect(Set(configuration.endpointNames) == Self.certificateNames && configuration.endpointNames.count == Self.certificateNames.count)
        #expect(configuration.clusters.allSatisfy { $0.instances.filter(\.isWriter).count == 1 })
        #expect(configuration.endpointNames.allSatisfy { RDSAuthToken.region(fromHost: $0) == configuration.region })
        #expect(configuration.credentials == AWSCredentials(accessKeyID: "AKIAPUGGLEDBTEST0001", secretAccessKey: "PuggleDBTestSecretAccessKey0000000000001"))
    }

    @Test("The configuration and endpoints survive JSON, as the executable reads and prints them: catches a field the stand-in never gets")
    func configurationCoding() throws {
        let configuration = Self.configuration
        #expect(try JSONDecoder().decode(AuroraStandInConfiguration.self, from: JSONEncoder().encode(configuration)) == configuration)
        let endpoints = AuroraStandInEndpoints(hostMap: ["puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com": 50001],
                                               awsEndpoint: try #require(URL(string: "http://127.0.0.1:50000")), caPEM: "PEM",
                                               accessKeyID: configuration.accessKeyID, secretAccessKey: configuration.secretAccessKey,
                                               clusterIdentifiers: configuration.clusters.map(\.identifier))
        #expect(try JSONDecoder().decode(AuroraStandInEndpoints.self, from: JSONEncoder().encode(endpoints)) == endpoints)
        #expect(endpoints.hostOverrides["puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com"]?.port == 50001)
        #expect(endpoints.credentials == configuration.credentials && endpoints.clusterIdentifiers == ["puggledb-test", "puggledb-test-84"])
    }

    @Test("The public request signature is AWS’s Signature Version 4, as AWS’s own suite signs it: catches the stand-in refusing what AWS takes")
    func requestSignature() throws {
        let date = Date(timeIntervalSince1970: 1_440_938_160)
        let credentials = AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY")
        let authorization = AWSRequestSignature.authorization(method: "GET", headers: [("Host", "example.amazonaws.com"), ("X-Amz-Date", "20150830T123600Z")],
                                                              credentials: credentials, region: "us-east-1", service: "service", date: date)
        #expect(authorization == "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, SignedHeaders=host;x-amz-date, "
            + "Signature=5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31")
        #expect(AWSRequestSignature.amzDate(date) == "20150830T123600Z" && AWSRequestSignature.date(fromAMZDate: "20150830T123600Z") == date)
        #expect(AWSRequestSignature.date(fromAMZDate: "2015-08-30") == nil)
    }

    @Test("Scratch database names carry when they were made and nothing else passes for one: catches a sweep dropping another suite’s database")
    func scratchNames() throws {
        let made = Date(timeIntervalSince1970: 1_700_000_000)
        let name = MySQLLive.scratchName("Catalog Reader!", at: made)
        #expect(name == "puggledb_t_catalog_reader__6553f100" && name.count <= 64)
        #expect(MySQLLive.isScratchName(name) && MySQLLive.scratchDate(name) == made)
        for other in ["puggledb_t_catalog", "puggledb_t_x_zzzzzzzz", "pugshop", "puggledb_t_Upper_6553f100", "puggledb_t_x_ffffffff"] {
            #expect(!MySQLLive.isScratchName(other), "\(other)")
        }
        #expect(MySQLLive.scratchName(String(repeating: "a", count: 90)).count == 60)
        #expect(MySQLLive.hostAndPort("127.0.0.1:13380") == ("127.0.0.1", 13380) && MySQLLive.hostAndPort("[::1]") == ("::1", 3306))
    }
}
