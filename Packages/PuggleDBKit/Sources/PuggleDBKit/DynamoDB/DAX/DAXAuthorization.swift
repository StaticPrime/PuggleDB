import Foundation

/// How a DAX connection proves who it is: `authorizeConnection`, sent just before a request on the same connection,
/// with no reply of its own (a refusal comes back as the next request's error).
///
/// Its arguments are the access key ID, a Signature Version 4 signature, the string that was signed, the session token
/// (never signed: it travels only here) and the user agent. The signature is for an empty POST to `/` with only the
/// `host` and `x-amz-date` headers, for the service `dax` in the cluster's region; the node checks the signature
/// against the string it's sent.
enum DAXAuthorization {
    /// The host the signature names.
    static let signedHost = "dax.amazonaws.com"
    /// The service the signature is for.
    static let service = "dax"
    /// How long an authorization is used before a connection authorizes again, well inside SigV4's five minutes.
    static let lifetime: Duration = .seconds(150)

    /// The string to sign, for keys of the cluster's `region` at `date`.
    static func stringToSign(region: String, date: Date, host: String = signedHost) -> String {
        AWSSignatureV4.stringToSign(canonicalRequest: AWSSignatureV4.canonicalRequest(request(date: date, host: host)),
                                    scope: AWSSignatureV4.Scope(date: date, region: region, service: service))
    }

    /// The signature of `stringToSign(region:date:host:)`, in lowercase hex.
    static func signature(secretAccessKey: String, region: String, date: Date, host: String = signedHost) -> String {
        AWSSignatureV4.signature(for: request(date: date, host: host), secretAccessKey: secretAccessKey,
                                 scope: AWSSignatureV4.Scope(date: date, region: region, service: service))
    }

    /// `authorizeConnection`'s request bytes, method included.
    static func request(credentials: AWSCredentials, region: String, date: Date, userAgent: String = DAXProtocol.userAgent) -> [UInt8] {
        var writer = DAXCBORWriter()
        writer.text(credentials.accessKeyID)
        writer.text(signature(secretAccessKey: credentials.secretAccessKey, region: region, date: date))
        writer.byteString(Array(stringToSign(region: region, date: date).utf8))
        if let token = credentials.sessionToken, !token.isEmpty {
            writer.text(token)
        } else {
            writer.null()
        }
        writer.text(userAgent)
        return DAXProtocol.request(.authorizeConnection, arguments: writer.bytes)
    }

    private static func request(date: Date, host: String) -> AWSSignatureV4.Request {
        AWSSignatureV4.Request(method: "POST", path: "/", headers: [("host", host), ("x-amz-date", AWSSignatureV4.amzDate(date))])
    }
}
