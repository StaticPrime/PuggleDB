import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB Query Code")
struct DynamoDBQueryCodeTests {
    typealias Cases = DynamoDBQueryCodeCases

    private func code(_ request: DynamoDBQueryCode.Request, _ profile: DynamoDBProfile, _ language: DynamoDBQueryCode.Language) -> String {
        DynamoDBQueryCode.generate(request, profile: profile, language: language)
    }

    /// The opening comment's sentences, joined, so a check doesn't depend on where a line wraps.
    private func prose(_ text: String) -> String {
        var lines: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("<?php") || line.isEmpty { continue }
            if line.hasPrefix("# ") || line.hasPrefix("// ") { lines.append(String(line.drop { $0 != " " }.dropFirst())) } else { break }
        }
        return lines.joined(separator: " ")
    }

    private func named(_ name: String) -> (request: DynamoDBQueryCode.Request, profile: DynamoDBProfile) {
        let found = Cases.all.first { $0.name == name }!
        return (found.request, found.profile)
    }

    @Test("PartiQL runs with ExecuteStatement in every language, its parameters in order and NULL for one without a value, reading every page")
    func partiQL() {
        let (request, profile) = named("partiql-select")
        let python = code(request, profile, .python)
        #expect(python.contains("STATEMENT = 'SELECT * FROM \"Orders\" WHERE \"customerId\" = ? AND \"orderDate\" >= ?'"))
        #expect(python.contains("client = boto3.Session(profile_name=\"analytics\").client(\n    \"dynamodb\",\n    region_name=\"us-west-2\",\n)"))
        #expect(python.contains("    \"Parameters\": [\n        {\"S\": \"c-100\"},\n        {\"NULL\": True},\n    ],\n    \"ConsistentRead\": True,\n}"))
        #expect(python.contains("reply = client.execute_statement(**request)"))
        #expect(python.contains("request[\"NextToken\"] = reply[\"NextToken\"]"))
        #expect(python.hasPrefix("# The parameter ?2 has no value here, so the program sends NULL for it.\n"))

        let javascript = code(request, profile, .javascript)
        #expect(javascript.contains("const { fromIni } = require(\"@aws-sdk/credential-providers\");"))
        #expect(javascript.contains("credentials: fromIni({ profile: \"analytics\" }),"))
        #expect(javascript.contains("const reply = await client.send(new ExecuteStatementCommand({\n      Statement: statement,\n"))
        #expect(javascript.contains("      NextToken: next,\n    }));"))
        #expect(javascript.contains("        { S: \"c-100\" },\n        { NULL: true },"))

        let java = code(request, profile, .java)
        #expect(java.contains(".credentialsProvider(ProfileCredentialsProvider.create(\"analytics\"))"))
        #expect(java.contains("request.nextToken(reply.nextToken());"))
        #expect(java.contains("AttributeValue.builder().nul(true).build()"))

        let go = code(request, profile, .go)
        #expect(go.contains("\t\tconfig.WithSharedConfigProfile(\"analytics\"),"))
        #expect(go.contains("\tinput := &dynamodb.ExecuteStatementInput{\n\t\tStatement: aws.String(statement),\n\t\tParameters: []types.AttributeValue{"))
        #expect(go.contains("\t\tConsistentRead: aws.Bool(true),\n\t}"))
        #expect(go.contains("\t\tif reply.NextToken == nil {"))

        let csharp = code(request, profile, .csharp)
        #expect(csharp.contains("TryGetAWSCredentials(\"analytics\", out var credentials)"))
        #expect(csharp.contains("RegionEndpoint = RegionEndpoint.GetBySystemName(\"us-west-2\"),"))
        #expect(csharp.contains("using Amazon.Runtime.CredentialManagement;"))

        let ruby = code(request, profile, .ruby)
        #expect(ruby.contains("  profile: \"analytics\",\n  simple_attributes: false\n)"))
        #expect(ruby.contains("  request[:next_token] = reply.next_token"))

        let php = code(request, profile, .php)
        #expect(php.hasPrefix("<?php\n\n// The parameter ?2"))
        #expect(php.contains("    'profile' => 'analytics',"))
        #expect(php.contains("$reply = $client->executeStatement($request);"))

        let rust = code(request, profile, .rust)
        #expect(rust.contains("        .profile_name(\"analytics\")"))
        #expect(rust.contains("        .parameters(AttributeValue::S(\"c-100\".to_string()))\n        .parameters(AttributeValue::Null(true))\n        .consistent_read(true);"))
        #expect(rust.contains("            Some(token) => request = request.next_token(token),"))
    }

    @Test("a script of several statements runs its first, and says so")
    func severalStatements() {
        let (request, profile) = named("partiql-multiline")
        for language in DynamoDBQueryCode.Language.allCases {
            let text = code(request, profile, language)
            #expect(text.contains("holds 2 statements"), "\(language)")
            #expect(!text.contains("Customers"), "\(language)")
        }
        #expect(code(request, profile, .python).contains("STATEMENT = \"\"\"\nSELECT customerId, total\nFROM \"Orders\"\nWHERE total > 50\n\"\"\""))
        #expect(code(request, profile, .go).contains("const statement = `SELECT customerId, total\nFROM \"Orders\"\nWHERE total > 50`"))
        #expect(code(request, profile, .rust).contains("const STATEMENT: &str = r#\"SELECT customerId, total\nFROM \"Orders\"\nWHERE total > 50\"#;"))
        #expect(code(request, profile, .ruby).contains("STATEMENT = <<~'PARTIQL'\n  SELECT customerId, total\n  FROM \"Orders\"\n  WHERE total > 50\nPARTIQL"))
        #expect(code(request, profile, .php).contains("$statement = <<<'PARTIQL'\nSELECT customerId, total\nFROM \"Orders\"\nWHERE total > 50\nPARTIQL;"))
    }

    @Test("every type of value is written exactly, numbers as text and binary data as bytes")
    func everyType() {
        let (request, profile) = named("partiql-every-type")
        let python = code(request, profile, .python)
        #expect(python.contains("{\"N\": \"12345678901234567890.12345678901234567\"}"))
        #expect(python.contains("{\"B\": b\"\\x00\\x01\\\"\\\\#{A\\xff\"}"))
        #expect(python.contains("{\"NS\": [\"1\", \"-2.5E-3\"]}"))
        #expect(python.contains("{\"M\": {\"inner name\": {\"S\": \"x\"}, \"n\": {\"L\": [{\"NULL\": True}, {\"BOOL\": False}]}, \"empty\": {\"M\": {}}, \"none\": {\"L\": []}}}"))
        let ruby = code(request, profile, .ruby)
        #expect(ruby.contains("{ b: \"\\x00\\x01\\\"\\\\\\#{A\\xff\".b }"))
        #expect(ruby.contains("\\#{not}"))
        let javascript = code(request, profile, .javascript)
        #expect(javascript.contains("{ B: Buffer.from(\"AAEiXCN7Qf8=\", \"base64\") }"))
        #expect(javascript.contains("{ M: { \"inner name\": { S: \"x\" }, n: { L: [{ NULL: true }, { BOOL: false }] }, empty: { M: {} }, none: { L: [] } } }"))
        let go = code(request, profile, .go)
        #expect(go.contains("&types.AttributeValueMemberB{Value: []byte(\"\\x00\\x01\\\"\\\\#{A\\xff\")}"))
        #expect(go.contains("&types.AttributeValueMemberBS{Value: [][]byte{[]byte(\"\\x01\"), []byte(\"\\xfe\\x7f\")}}"))
        let java = code(request, profile, .java)
        #expect(java.contains("AttributeValue.builder().b(SdkBytes.fromByteArray(Base64.getDecoder().decode(\"AAEiXCN7Qf8=\"))).build()"))
        #expect(java.contains("AttributeValue.builder().m(Map.of()).build()") && java.contains("AttributeValue.builder().l(List.of()).build()"))
        #expect(java.contains("import java.util.Base64;") && java.contains("import software.amazon.awssdk.core.SdkBytes;"))
        let csharp = code(request, profile, .csharp)
        #expect(csharp.contains("new AttributeValue { B = new MemoryStream(Convert.FromBase64String(\"AAEiXCN7Qf8=\")) }"))
        #expect(csharp.contains("using System.IO;"))
        let php = code(request, profile, .php)
        #expect(php.contains("['B' => base64_decode('AAEiXCN7Qf8=')]"))
        #expect(php.contains("['M' => []]"))
        let rust = code(request, profile, .rust)
        #expect(rust.contains("AttributeValue::B(Blob::new(b\"\\x00\\x01\\\"\\\\#{A\\xff\".to_vec()))"))
        #expect(rust.contains("AttributeValue::M(HashMap::new())") && rust.contains("use std::collections::HashMap;"))
    }

    @Test("DynamoDB local gets its endpoint and the placeholder key written in, and no note about keys")
    func local() {
        let (request, profile) = named("partiql-update-local")
        for language in DynamoDBQueryCode.Language.allCases {
            let text = code(request, profile, language)
            #expect(text.contains("http://localhost:8001"), "\(language)")
            #expect(text.contains("puggle") && text.contains(AWSStaticCredentialsProvider.localSecretAccessKey), "\(language)")
            #expect(text.contains("us-east-1"), "\(language)")
            #expect(!text.contains("AWS_ACCESS_KEY_ID"), "\(language)")
        }
        #expect(code(request, profile, .csharp).contains("    ServiceURL = \"http://localhost:8001\",\n    AuthenticationRegion = \"us-east-1\","))
        #expect(code(request, profile, .go).contains("\t\to.BaseEndpoint = aws.String(\"http://localhost:8001\")"))
        #expect(code(Cases.all.first { $0.name == "scan-plain-local" }!.request, Cases.local, .python).contains("endpoint_url=\"http://localhost:8000\""))
        // Laid out as rustfmt lays it out: a short chain on one line, a long call's arguments one to a line.
        let (scan, local) = named("scan-plain-local")
        let rust = code(scan, local, .rust)
        #expect(rust.contains("    let mut request = client.scan().table_name(\"Orders\");\n"))
        #expect(rust.contains("        .credentials_provider(Credentials::new(\n            \"puggle\",\n            \"puggledb-local\",\n            None,\n            None,\n            \"placeholder\",\n        ))\n        .load()\n        .await;"))
    }

    @Test("FIPS and dual-stack endpoints are asked for as each AWS SDK asks, and an access key's secret is left to the environment")
    func fipsAndKeys() {
        let (request, profile) = named("partiql-fips")
        #expect(code(request, profile, .python).contains("config=Config(use_fips_endpoint=True, use_dualstack_endpoint=True),"))
        #expect(code(request, profile, .javascript).contains("useFipsEndpoint: true,\n    useDualstackEndpoint: true,"))
        #expect(code(request, profile, .java).contains(".fipsEnabled(true)") && code(request, profile, .java).contains(".dualstackEnabled(true)"))
        #expect(code(request, profile, .csharp).contains("UseFIPSEndpoint = true,\n    UseDualstackEndpoint = true,"))
        #expect(code(request, profile, .go).contains("config.WithUseFIPSEndpoint(aws.FIPSEndpointStateEnabled),\n\t\tconfig.WithUseDualStackEndpoint(aws.DualStackEndpointStateEnabled),"))
        #expect(code(request, profile, .ruby).contains("use_fips_endpoint: true,\n  use_dualstack_endpoint: true,"))
        #expect(code(request, profile, .php).contains("'use_fips_endpoint' => true,\n    'use_dual_stack_endpoint' => true,"))
        #expect(code(request, profile, .rust).contains(".use_fips(true)\n        .use_dual_stack(true)"))
        let python = code(request, profile, .python)
        #expect(prose(python).contains("The connection signs in with the access key AKIAEXAMPLE: set AWS_ACCESS_KEY_ID to it"))
        #expect(!python.contains("aws_access_key_id"))
    }

    @Test("a Query sends every member it has, as each AWS SDK names it, and reads on with the last key it read")
    func query() {
        let (request, profile) = named("query-every-member")
        let javascript = code(request, profile, .javascript)
        for member in ["TableName: \"Orders\"", "IndexName: \"status-index\"", "KeyConditionExpression: \"#status = :status AND #date BETWEEN :from AND :to\"",
                       "FilterExpression:", "ProjectionExpression:", "\"#date\": \"orderDate\"", "\":least\": { N: \"50\" }", "ScanIndexForward: false",
                       "Limit: 25", "new QueryCommand({", "ExclusiveStartKey: next,", "next = reply.LastEvaluatedKey;"] {
            #expect(javascript.contains(member), "\(member)")
        }
        #expect(!javascript.contains("ConsistentRead"))
        let python = code(request, profile, .python)
        #expect(python.contains("reply = client.query(**request)") && python.contains("request[\"ExclusiveStartKey\"] = reply[\"LastEvaluatedKey\"]"))
        let java = code(request, profile, .java)
        #expect(java.contains(".expressionAttributeNames(Map.ofEntries(") && java.contains(".scanIndexForward(false)") && java.contains(".limit(25)"))
        #expect(java.contains("if (reply.lastEvaluatedKey().isEmpty()) {") && java.contains("request.exclusiveStartKey(reply.lastEvaluatedKey());"))
        let csharp = code(request, profile, .csharp)
        #expect(csharp.contains("if (reply.LastEvaluatedKey is not { Count: > 0 })"))
        #expect(csharp.contains("    ExpressionAttributeNames = new Dictionary<string, string>\n    {\n        [\"#date\"] = \"orderDate\",\n        [\"#status\"] = \"status\",\n    },"))
        let ruby = code(request, profile, .ruby)
        #expect(ruby.contains("reply = client.query(request)") && ruby.contains("  scan_index_forward: false,\n  limit: 25,\n}"))
        #expect(ruby.contains("request[:exclusive_start_key] = reply.last_evaluated_key.transform_values(&:to_h)"))
        let rust = code(request, profile, .rust)
        #expect(rust.contains(".expression_attribute_values(\":least\", AttributeValue::N(\"50\".to_string()))"))
        #expect(rust.contains("request = request.set_exclusive_start_key(Some(key.clone()))"))
        let php = code(request, profile, .php)
        #expect(php.contains("$reply = $client->query($request);") && php.contains("$request['ExclusiveStartKey'] = $reply['LastEvaluatedKey'];"))
        #expect(prose(python).contains("takes on the IAM role arn:aws:iam::123456789012:role/Analyst with the external ID ext-1."))
    }

    @Test("a parallel Scan reads each of its segments to its end, one after another, and says so")
    func segments() {
        let (request, profile) = named("scan-segments")
        let expected: [DynamoDBQueryCode.Language: [String]] = [
            .python: ["for segment in range(4):\n    request = {", "        \"Segment\": segment,\n        \"TotalSegments\": 4,\n    }\n    while True:"],
            .javascript: ["  for (let segment = 0; segment < 4; segment++) {\n    let next;\n    do {", "        Segment: segment,\n        TotalSegments: 4,\n        ExclusiveStartKey: next,",
                          "    } while (next);\n  }\n}"],
            .java: ["            for (int segment = 0; segment < 4; segment++) {\n                ScanRequest.Builder request = ScanRequest.builder()",
                    ".segment(segment)\n                        .totalSegments(4);"],
            .csharp: ["for (var segment = 0; segment < 4; segment++)\n{\n    var request = new ScanRequest\n    {", "        Segment = segment,\n        TotalSegments = 4,"],
            .go: ["\tfor segment := int32(0); segment < 4; segment++ {\n\t\tinput := &dynamodb.ScanInput{", "aws.Int32(segment),\n\t\t\tTotalSegments: aws.Int32(4),"],
            .ruby: ["4.times do |segment|\n  request = {", "    segment: segment,\n    total_segments: 4,", "  end\nend"],
            .php: ["for ($segment = 0; $segment < 4; $segment++) {\n    $request = [", "        'Segment' => $segment,\n        'TotalSegments' => 4,"],
            .rust: ["    for segment in 0..4 {\n        let mut request = client\n            .scan()", "            .segment(segment)\n            .total_segments(4);\n        loop {"],
        ]
        for language in DynamoDBQueryCode.Language.allCases {
            let text = code(request, profile, language)
            for part in expected[language] ?? [] { #expect(text.contains(part), "\(language): \(part)") }
            #expect(prose(text).contains("PuggleDB reads the Scan's 4 segments at once; this program reads them one after another, each to its end."),
                    "\(language)")
        }
        let whole = DynamoDBSavedRequest(tableName: "Orders", operation: .scan, totalSegments: 1)
        #expect(!code(.request(whole), profile, .python).contains("segment"))
        let query = DynamoDBSavedRequest(tableName: "Orders", keyConditionExpression: "customerId = :c", values: "{\":c\": {\"S\": \"c-100\"}}", totalSegments: 4)
        #expect(!code(.request(query), profile, .python).contains("Segment"))
    }

    @Test("Go's literals are laid out as gofmt lays them out, keys aligned in runs that an entry of several lines ends")
    func goLayout() {
        let (request, profile) = named("query-every-member")
        let go = code(request, profile, .go)
        #expect(go.contains("""
        \tinput := &dynamodb.QueryInput{
        \t\tTableName:              aws.String("Orders"),
        \t\tIndexName:              aws.String("status-index"),
        \t\tKeyConditionExpression: aws.String("#status = :status AND #date BETWEEN :from AND :to"),
        \t\tFilterExpression:       aws.String("attribute_exists(total) AND total > :least"),
        \t\tProjectionExpression:   aws.String("customerId, #date, total"),
        \t\tExpressionAttributeNames: map[string]string{
        \t\t\t"#date":   "orderDate",
        \t\t\t"#status": "status",
        \t\t},
        \t\tExpressionAttributeValues: map[string]types.AttributeValue{
        \t\t\t":status": &types.AttributeValueMemberS{Value: "SHIPPED"},
        \t\t\t":from":   &types.AttributeValueMemberS{Value: "2026-01-01"},
        \t\t\t":to":     &types.AttributeValueMemberS{Value: "2026-12-31"},
        \t\t\t":least":  &types.AttributeValueMemberN{Value: "50"},
        \t\t},
        \t\tScanIndexForward: aws.Bool(false),
        \t\tLimit:            aws.Int32(25),
        \t}
        """))
        // A key over 40 characters, more than two and a half times the others', starts a run of its own.
        let fields = DynamoDBQueryCodePrograms.goFields([("A", ["1"]), ("BB", ["2"]), (String(repeating: "C", count: 45), ["3"]), ("D", ["4"])], indent: "")
        #expect(fields == ["A:  1,", "BB: 2,", String(repeating: "C", count: 45) + ": 3,", "D: 4,"])
    }

    @Test("what the program can't do the connection's way is said at the top: single sign-on, roles, DAX, tunnels and proxies")
    func notes() {
        let (scan, scanProfile) = named("scan-filter")
        let python = code(scan, scanProfile, .python)
        #expect(prose(python).contains("set AWS_ROLE_ARN to arn:aws:iam::123456789012:role/Web and AWS_WEB_IDENTITY_TOKEN_FILE to the path"))
        #expect(prose(python).contains("PuggleDB reaches DynamoDB through an SSH tunnel; this program connects to it directly"))
        #expect(prose(python).contains("A Scan reads the whole table, a page at a time"))
        let (saml, samlProfile) = named("scan-saml-proxy")
        let go = code(saml, samlProfile, .go)
        #expect(prose(go).contains("The connection signs in through SAML in the browser, which the AWS SDK can't do."))
        #expect(prose(go).contains("use keys for the IAM role arn:aws:iam::123456789012:role/Saml."))
        #expect(prose(go).contains("through the HTTP proxy at proxy.example.com:3128;"))
        #expect(prose(go).contains("The connection names no region, so the program uses the one the AWS SDK finds."))
        #expect(go.contains("\tcfg, err := config.LoadDefaultConfig(ctx)\n"))
        let (center, centerProfile) = named("query-custom-endpoint")
        let ruby = code(center, centerProfile, .ruby)
        #expect(prose(ruby).contains("The connection signs in with IAM Identity Center in the browser."))
        #expect(prose(ruby).contains("for the role ReadOnly in the account 123456789012"))
        #expect(ruby.contains("endpoint: \"https://dynamodb.eu-west-1.amazonaws.com\""))
        #expect(ruby.contains("region: \"eu-west-1\""))
        let (dax, daxProfile) = named("partiql-dax")
        #expect(prose(code(dax, daxProfile, .rust)).contains("PuggleDB sends PartiQL to DynamoDB in the region, never through DAX, and so does this program."))
        let daxRead = code(.request(DynamoDBSavedRequest(tableName: "Orders", operation: .scan)), daxProfile, .java)
        #expect(prose(daxRead).contains("PuggleDB reads through the DAX cluster orders; this program reads from DynamoDB in the region directly."))
        let environment = code(named("partiql-multiline").request, named("partiql-multiline").profile, .php)
        #expect(prose(environment).contains("The AWS SDK reads AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY from the environment"))
    }

    @Test("values that aren't DynamoDB JSON are left out, saying so")
    func badValues() {
        let request = DynamoDBSavedRequest(tableName: "Orders", keyConditionExpression: "customerId = :c", values: "{\":c\": {\"S\": }")
        let text = code(.request(request), Cases.local, .javascript)
        #expect(prose(text).hasPrefix("The values aren't DynamoDB JSON"))
        #expect(!text.contains("ExpressionAttributeValues"))
    }

    @Test("a note's text can't end Java's or PHP's comment early")
    func commentSafety() {
        let profile = Cases.profile(keys: .accessKey(accessKeyID: "?>\\u000a"))
        let request = DynamoDBQueryCode.Request.partiQL(script: "SELECT * FROM \"Orders\"", parameters: [], consistentRead: false)
        #expect(prose(code(request, profile, .php)).contains("access key ? >\\u000a"))
        #expect(prose(code(request, profile, .java)).contains("access key ?>\\\\u000a"))
        #expect(!code(request, profile, .php).contains("?>"))
    }

    @Test("names are spelled as each AWS SDK spells them")
    func names() {
        #expect(DynamoDBQueryCodePrograms.snakeCase("ExclusiveStartKey") == "exclusive_start_key")
        #expect(DynamoDBQueryCodePrograms.snakeCase("ExecuteStatement") == "execute_statement")
        #expect(DynamoDBQueryCodePrograms.snakeCase("TableName") == "table_name")
        #expect(DynamoDBQueryCodePrograms.camelCase("LastEvaluatedKey") == "lastEvaluatedKey")
    }
}
