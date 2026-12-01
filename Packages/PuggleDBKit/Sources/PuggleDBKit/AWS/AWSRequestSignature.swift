import Foundation

/// AWS Signature Version 4 for code outside the Kit that speaks AWS’s protocols itself: the Aurora stand-in signs the
/// requests it expects with the test keys and compares, so it refuses what AWS would refuse.
public enum AWSRequestSignature {
    /// The `Authorization` header AWS expects for a request: `AWS4-HMAC-SHA256 Credential=…/<date>/<region>/<service>/
    /// aws4_request, SignedHeaders=…, Signature=…`. Every header given is signed, so pass exactly the ones the request
    /// signs (`host` and `x-amz-date` among them, and `x-amz-security-token` for temporary credentials); the query’s
    /// values aren’t percent-encoded yet.
    public static func authorization(method: String, path: String = "/", query: [(name: String, value: String)] = [],
                                     headers: [(name: String, value: String)], body: Data = Data(), credentials: AWSCredentials, region: String,
                                     service: String, date: Date) -> String {
        let request = AWSSignatureV4.Request(method: method, path: path, query: query, headers: headers, body: Array(body))
        let scope = AWSSignatureV4.Scope(date: date, region: region, service: service)
        return AWSSignatureV4.authorization(for: request, accessKeyID: credentials.accessKeyID, secretAccessKey: credentials.secretAccessKey, scope: scope)
    }

    /// `X-Amz-Date`’s format, in UTC: "20261201T120000Z".
    public static func amzDate(_ date: Date) -> String {
        AWSSignatureV4.amzDate(date)
    }

    /// The date in an `X-Amz-Date` value ("20261201T120000Z"); nil for any other text.
    public static func date(fromAMZDate text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.date(from: text)
    }
}
