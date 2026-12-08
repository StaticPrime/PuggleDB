import Foundation
import Testing
@testable import PuggleDBKit

/// DynamoDB's Query Code programs in every language, written out so each language's own tools can check them: PartiQL
/// with parameters of every type, a Query and a Scan with every member, and every way a connection finds its keys and
/// its endpoint. It runs only when `PUGGLEDB_QUERY_CODE_EXPORT` names a folder, and writes each program to
/// `<folder>/dynamodb/<language>/<case>.<extension>`.
@Suite("DynamoDB Query Code programs written out to check", .enabled(if: QueryCodeExport.folder != nil), .timeLimit(.minutes(1)))
struct DynamoDBQueryCodeExportTests {
    @Test("DynamoDB's cases are written out in every language, each program ending in a line break")
    func export() throws {
        let folder = try #require(QueryCodeExport.folder).appending(path: "dynamodb")
        var count = 0
        for language in DynamoDBQueryCode.Language.allCases {
            let directory = folder.appending(path: language.rawValue)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, request, profile) in DynamoDBQueryCodeCases.all {
                let text = DynamoDBQueryCode.generate(request, profile: profile, language: language)
                #expect(text.hasSuffix("\n"), "\(language.rawValue)/\(name)")
                try Data(text.utf8).write(to: directory.appending(path: name + "." + language.fileExtension))
                count += 1
            }
        }
        #expect(count == DynamoDBQueryCodeCases.all.count * DynamoDBQueryCode.Language.allCases.count)
    }
}

/// The connections and requests DynamoDB's programs are written for, here and in the unit tests.
enum DynamoDBQueryCodeCases {
    static func profile(_ deployment: DynamoDBDeployment = .aws, region: String = "us-west-2", endpoint: String = "",
                        keys: AWSKeySource = .profile(name: "analytics"), assumeRole: AWSAssumeRoleSettings? = nil, fips: Bool = false,
                        dualStack: Bool = false, dax: DynamoDBDAXSettings? = nil, ssh: SSHSettings? = nil, proxy: ProxySettings? = nil) -> DynamoDBProfile {
        DynamoDBProfile(name: "Orders", deployment: deployment, region: region, endpointURL: endpoint, usesFIPS: fips, usesDualStack: dualStack, dax: dax,
                        aws: AWSConnectionSettings(keys: keys, assumeRole: assumeRole), transport: ssh == nil ? .direct : .ssh, ssh: ssh, proxy: proxy)
    }

    static let local = profile(.local, region: "", keys: .localPlaceholder(accessKeyID: "puggle"))

    /// One value of every type, nested ones too, with characters each language escapes its own way.
    static let everyType: [DynamoDBValue?] = [
        .string("it's \"quoted\" \\ #{not} ${not} $not\ttab\nline 🐶 é"),
        .number(DynamoDBNumber("12345678901234567890.12345678901234567")!),
        .binary(Data([0x00, 0x01, 0x22, 0x5C, 0x23, 0x7B, 0x41, 0xFF])),
        .stringSet(["a", "b"]),
        .numberSet([DynamoDBNumber("1")!, DynamoDBNumber("-2.5E-3")!]),
        .binarySet([Data([0x01]), Data([0xFE, 0x7F])]),
        .map(DynamoDBItem([DynamoDBAttribute(name: "inner name", value: .string("x")), DynamoDBAttribute(name: "n", value: .list([.null, .bool(false)])),
                           DynamoDBAttribute(name: "empty", value: .map(DynamoDBItem())), DynamoDBAttribute(name: "none", value: .list([]))])),
        .list([.string("one"), .number(DynamoDBNumber(2)), .map(DynamoDBItem([DynamoDBAttribute(name: "k", value: .bool(true))]))]),
        .null,
        .bool(true),
    ]

    static let everyTypeStatement = "INSERT INTO \"Orders\" VALUE {'s': ?, 'n': ?, 'b': ?, 'ss': ?, 'ns': ?, 'bs': ?, 'm': ?, 'l': ?, 'nul': ?, 'bool': ?}"

    static let query = DynamoDBSavedRequest(tableName: "Orders", indexName: "status-index", operation: .query,
                                            keyConditionExpression: "#status = :status AND #date BETWEEN :from AND :to",
                                            filterExpression: "attribute_exists(total) AND total > :least", projectionExpression: "customerId, #date, total",
                                            names: ["#status": "status", "#date": "orderDate"],
                                            values: "{\":status\": {\"S\": \"SHIPPED\"}, \":from\": {\"S\": \"2026-01-01\"}, \":to\": {\"S\": \"2026-12-31\"}, \":least\": {\"N\": \"50\"}}",
                                            consistentRead: false, scanIndexForward: false, limit: 25)

    static let scan = DynamoDBSavedRequest(tableName: "Orders", operation: .scan, filterExpression: "begins_with(#n, :prefix)",
                                           names: ["#n": "customer name with a much longer placeholder"],
                                           values: "{\":prefix\": {\"S\": \"Bis\"}}", consistentRead: true)

    static let all: [(name: String, request: DynamoDBQueryCode.Request, profile: DynamoDBProfile)] = [
        ("partiql-select", .partiQL(script: "SELECT * FROM \"Orders\" WHERE \"customerId\" = ? AND \"orderDate\" >= ?",
                                    parameters: [.string("c-100"), nil], consistentRead: true), profile()),
        ("partiql-multiline", .partiQL(script: "SELECT customerId, total\nFROM \"Orders\"\nWHERE total > 50;\nSELECT * FROM \"Customers\"",
                                       parameters: [], consistentRead: false), profile(keys: .environment)),
        ("partiql-every-type", .partiQL(script: everyTypeStatement, parameters: everyType, consistentRead: false), local),
        ("partiql-update-local", .partiQL(script: "UPDATE \"Orders\" SET total = ? WHERE customerId = 'c-100' AND orderDate = '2026-01-02' RETURNING ALL NEW *",
                                          parameters: [.number(DynamoDBNumber("99.5")!)], consistentRead: false),
         profile(.local, region: "", endpoint: "http://localhost:8001", keys: .localPlaceholder(accessKeyID: "puggle"))),
        ("partiql-fips", .partiQL(script: "SELECT * FROM \"Orders\"", parameters: [], consistentRead: false),
         profile(region: "us-gov-west-1", keys: .accessKey(accessKeyID: "AKIAEXAMPLE"), fips: true, dualStack: true)),
        ("partiql-dax", .partiQL(script: "SELECT * FROM \"Orders\"", parameters: [], consistentRead: false),
         profile(.dax, region: "us-east-1", keys: .environment, dax: DynamoDBDAXSettings(clusterEndpoint: "dax://orders.abc123.dax-clusters.us-east-1.amazonaws.com"))),
        ("query-every-member", .request(query), profile(assumeRole: AWSAssumeRoleSettings(roleARN: "arn:aws:iam::123456789012:role/Analyst", externalID: "ext-1"))),
        ("query-custom-endpoint", .request(DynamoDBSavedRequest(tableName: "Orders", keyConditionExpression: "customerId = :c", values: "{\":c\": {\"S\": \"c-100\"}}")),
         profile(.customEndpoint, region: "", endpoint: "https://dynamodb.eu-west-1.amazonaws.com", keys: .identityCenter(AWSIdentityCenterSettings(accountID: "123456789012", roleName: "ReadOnly")))),
        ("scan-filter", .request(scan), profile(keys: .webIdentity(AWSWebIdentitySettings(roleARN: "arn:aws:iam::123456789012:role/Web")),
                                                ssh: SSHSettings(host: "bastion.example.com", username: "ec2-user"))),
        ("scan-plain-local", .request(DynamoDBSavedRequest(tableName: "Orders", operation: .scan)), local),
        ("scan-saml-proxy", .request(DynamoDBSavedRequest(tableName: "Orders", operation: .scan, projectionExpression: "customerId")),
         profile(region: "", keys: .saml(AWSSAMLFederationSettings(preferredRole: "arn:aws:iam::123456789012:role/Saml")),
                 proxy: ProxySettings(kind: .httpConnect, host: "proxy.example.com", port: 3128))),
        ("scan-segments", .request(DynamoDBSavedRequest(tableName: "Orders", operation: .scan, filterExpression: "total > :least",
                                                        values: "{\":least\": {\"N\": \"50\"}}", limit: 100, totalSegments: 4)), local),
    ]
}
