import Foundation
import os

/// Where PuggleDB sends requests to AWS’s own services (the RDS API, AWS Secrets Manager): each service’s endpoint in
/// the region, `https://<service>.<region>.amazonaws.com`, unless the test hook `override` sends them elsewhere.
///
/// PuggleDB calls AWS only for actions the person started (listing clusters, reading a secret to connect, a failover),
/// and nothing else ever goes there.
public enum AWSServiceEndpoints {
    private static let overrideURL = OSAllocatedUnfairLock<URL?>(initialState: nil)

    /// A base URL that every AWS request goes to instead of the service’s endpoint, still signed for the real service
    /// and region (the signed `host` is the real endpoint’s, `rds.us-east-1.amazonaws.com`, though the request goes
    /// here): the Aurora stand-in’s fake AWS endpoint in tests, and in debug builds the `-DBAWSEndpoint` launch
    /// argument’s. The stand-in tells the services apart by the credential scope each request is signed for. Nil
    /// (always, in release builds) sends requests to AWS.
    public static var override: URL? {
        get { overrideURL.withLock { $0 } }
        set { overrideURL.withLock { $0 = newValue } }
    }

    /// The base URL for `service` ("rds", "secretsmanager") in `region`: the override when one is set, otherwise
    /// `https://<service>.<region>.amazonaws.com` (`.amazonaws.com.cn` in China).
    public static func url(service: String, region: String) -> URL {
        if let override { return override }
        return realURL(service: service, region: region)
    }

    /// The service’s own endpoint in the region, whatever the override: the host a request is signed for.
    public static func realURL(service: String, region: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = realHost(service: service, region: region)
        // A host of letters, digits, hyphens and periods always makes a URL.
        return components.url ?? URL(fileURLWithPath: "/")
    }

    /// "rds.us-east-1.amazonaws.com": the service’s own host in the region, made only of letters, digits, hyphens and
    /// periods whatever was typed.
    public static func realHost(service: String, region: String) -> String {
        let region = AWSRegion.named(region)
        return hostLabel(service) + "." + hostLabel(region.code) + "." + region.domain
    }

    /// The text in lower case with anything but letters, digits and hyphens left out.
    private static func hostLabel(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" })
    }
}
