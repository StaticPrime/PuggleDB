import Foundation
import PuggleDBKit

/// Microsoft Entra ID access tokens pasted into the SQL Server connection editor, by connection, for this run of
/// PuggleDB: handed to the client (`SQLServerEntraTokens`), which sends them when the connection signs in, and kept
/// here for the editor to say what they are. They're never written to the keychain or to a file: after PuggleDB
/// restarts, a token is pasted again. Signing out forgets them, and the client's own sign-ins too.
enum SQLServerAccessTokens {
    private static var tokens: [ConnectionProfile.ID: String] = [:]

    /// The token pasted for a connection in this run, if any.
    static func token(for id: ConnectionProfile.ID) -> String? {
        tokens[id]
    }

    /// Keeps a connection's token for this run, for the client too; nil or an empty one forgets it.
    static func set(_ token: String?, for id: ConnectionProfile.ID) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        tokens[id] = trimmed.isEmpty ? nil : trimmed
        SQLServerEntraTokens.setPastedToken(trimmed.isEmpty ? nil : trimmed, for: id)
    }

    /// Signs a connection out of Microsoft Entra ID: its pasted token and the client's sign-in for it are forgotten, so
    /// its next connection signs in afresh.
    static func signOut(_ id: ConnectionProfile.ID) {
        tokens[id] = nil
        SQLServerEntraTokens.forget(id)
    }

    /// Signs every connection out of Microsoft Entra ID.
    static func signOutAll() {
        tokens = [:]
        SQLServerEntraTokens.forgetAll()
    }
}

/// What a Microsoft Entra ID access token says about itself, read from its middle part (a JWT's claims) without checking
/// its signature, which is the server's job: who it was issued to, the resource it's for, and when it expires. The
/// token itself is never shown.
nonisolated struct SQLServerAccessTokenSummary: Equatable, Sendable {
    /// The account it was issued to ("alice@pugshop.example"), for a person's token.
    var account: String?
    /// The application it was issued to, for a service principal's token (or one without an account).
    var application: String?
    /// The resource it's for ("https://database.windows.net/").
    var audience: String?
    var expires: Date?

    /// Reads a token's claims; nil for text that isn't a JWT (three base64url parts, the first a JSON header).
    init?(token: String) {
        let parts = token.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].hasPrefix("eyJ"), let payload = Self.decode(parts[1]),
              let claims = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { return nil }
        account = ["upn", "unique_name", "preferred_username", "email"].lazy.compactMap { claims[$0] as? String }.first { !$0.isEmpty }
        application = ["app_displayname", "appid", "azp"].lazy.compactMap { claims[$0] as? String }.first { !$0.isEmpty }
        if let audience = claims["aud"] as? String {
            self.audience = audience
        } else if let audiences = claims["aud"] as? [String] {
            audience = audiences.first
        }
        if let seconds = (claims["exp"] as? NSNumber)?.doubleValue {
            expires = Date(timeIntervalSince1970: seconds)
        }
    }

    /// A base64url part's bytes (no padding, `-` and `_` for `+` and `/`).
    private static func decode(_ part: Substring) -> Data? {
        var text = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        return Data(base64Encoded: text)
    }

    /// Whether the audience is a resource address other than Azure SQL Database's, which Azure SQL Database refuses (a
    /// token for the management API, say). An audience given as an application ID isn't judged.
    var isForAnotherResource: Bool {
        guard let audience = audience?.lowercased(), audience.hasPrefix("https://") else { return false }
        return ![".database.windows.net", "//database.windows.net", "database.usgovcloudapi.net", "database.chinacloudapi.cn"].contains { audience.contains($0) }
    }

    /// The token in a sentence: "A token for alice@pugshop.example, for https://database.windows.net/, which expires at
    /// 3:45 PM (in 52 minutes)."
    func description(at now: Date) -> String {
        var parts = ["A token"]
        if let account { parts.append("for " + account) } else if let application { parts.append("for the application " + application) }
        var text = parts.joined(separator: " ")
        if let audience { text += (parts.count > 1 ? ", " : " ") + "for " + audience }
        if let expires {
            text += expires > now ? ", which expires " + Self.describe(expires, now: now) : ", which expired " + Self.describe(expires, now: now)
        }
        return text + "."
    }

    /// What's wrong with the token for signing in to Azure SQL Database, in a sentence; nil when nothing is.
    func problem(at now: Date) -> String? {
        if let expires, expires <= now { return "It has expired: paste a new one." }
        if isForAnotherResource, let audience {
            return "It’s for \(audience), not for Azure SQL Database, which refuses it. Get one for https://database.windows.net/."
        }
        return nil
    }

    /// A moment as the editor says it: "at 3:45 PM (in 52 minutes)", "at 9:10 AM on Nov 28 (2 days ago)".
    static func describe(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        let day = calendar.isDate(date, inSameDayAs: now) ? "" : " on " + date.formatted(.dateTime.month(.abbreviated).day())
        let relative = RelativeDateTimeFormatter()
        relative.unitsStyle = .full
        return "at \(time)\(day) (\(relative.localizedString(for: date, relativeTo: now)))"
    }
}
