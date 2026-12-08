import Foundation
import os

/// Where PuggleDB sends requests to AWS’s own services (the RDS and Amazon Redshift APIs, AWS Secrets Manager, AWS STS):
/// each service’s endpoint in the region, `https://<service>.<region>.amazonaws.com`, unless the test hook `override`
/// sends them elsewhere.
///
/// PuggleDB calls AWS only for actions the person started (listing clusters, reading a secret to connect, a failover),
/// and nothing else ever goes there.
public enum AWSServiceEndpoints {
    private static let overrideURL = OSAllocatedUnfairLock<URL?>(initialState: nil)

    /// A base URL that every AWS request goes to instead of the service’s endpoint, still signed for the real service
    /// and region (the signed `host` is the real endpoint’s, `rds.us-east-1.amazonaws.com`, though the request goes
    /// here): the stand-ins’ fake AWS endpoints in tests, and in debug builds the `-DBAWSEndpoint` launch argument’s.
    /// A stand-in tells the services apart by the credential scope each request is signed for; requests that aren’t
    /// signed (AWS STS’s federation calls, IAM Identity Center’s OIDC and portal calls) by their form’s `Action` or
    /// their path. Nil (always, in release builds) sends requests to AWS.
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

    /// The base URL for an endpoint whose host starts with `prefix` ("sts", "oidc", "portal.sso") in `region`: the
    /// override when one is set, otherwise `https://<prefix>.<region>.amazonaws.com` (`.amazonaws.com.cn` in China).
    /// It’s where requests that aren’t signed go, and the pages of such an endpoint a browser opens.
    public static func url(prefix: String, region: String) -> URL {
        if let override { return override }
        return realURL(prefix: prefix, region: region)
    }

    /// The endpoint’s own URL in the region, whatever the override: `https://portal.sso.us-east-1.amazonaws.com`.
    public static func realURL(prefix: String, region: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = realHost(prefix: prefix, region: region)
        // A host of letters, digits, hyphens and periods always makes a URL.
        return components.url ?? URL(fileURLWithPath: "/")
    }

    /// "portal.sso.us-east-1.amazonaws.com": the host of an endpoint with one label or more before the region, each made
    /// only of letters, digits and hyphens whatever was typed; empty labels are left out.
    public static func realHost(prefix: String, region: String) -> String {
        let region = AWSRegion.named(region)
        let labels = prefix.split(separator: ".").map { hostLabel(String($0)) }.filter { !$0.isEmpty }
        return (labels + [hostLabel(region.code), region.domain]).joined(separator: ".")
    }

    /// The `Host` header URLSession sends for a URL, which a signature for the host actually sent must cover: the host
    /// in lower case, with the port when it isn't the scheme's own ("localhost:8000"), an IPv6 address in brackets.
    public static func hostHeader(of url: URL) -> String {
        var host = (url.host ?? "").lowercased()
        if host.contains(":"), !host.hasPrefix("[") { host = "[" + host + "]" }
        let scheme = url.scheme?.lowercased() ?? "https"
        guard let port = url.port, port != (scheme == "http" ? 80 : 443) else { return host }
        return host + ":" + String(port)
    }

    /// The text in lower case with anything but letters, digits and hyphens left out.
    private static func hostLabel(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" })
    }
}
