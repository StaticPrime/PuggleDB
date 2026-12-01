import Foundation
import GSS

/// Makes the Kerberos side of SQL Server’s Windows sign-in: the system’s GSS.framework in the app, a scripted one in
/// tests.
protocol TDSKerberosProvider: Sendable {
    /// A conversation as `principal` (nil for the Mac’s default ticket) with the service `servicePrincipal`
    /// (`MSSQLSvc/host:port`, perhaps with `@REALM`). Throws `DatabaseError` with a sentence.
    func context(principal: String?, servicePrincipal: String) throws -> any TDSSSPIContext
    /// The realm of the Mac’s default ticket, when there is one.
    func defaultRealm() -> String?
}

/// Kerberos through GSS.framework with the Mac’s tickets (Ticket Viewer, or kinit in Terminal). It never asks for a
/// password: with no ticket, signing in fails and says how to get one.
struct TDSSystemKerberos: TDSKerberosProvider {
    func context(principal: String?, servicePrincipal: String) throws -> any TDSSSPIContext {
        do throws(KerberosError) {
            return try TDSKerberosContext(principal: principal, servicePrincipal: servicePrincipal)
        } catch {
            throw TDSKerberosContext.sentence(for: error, principal: principal, servicePrincipal: servicePrincipal)
        }
    }

    func defaultRealm() -> String? {
        var minor: OM_uint32 = 0
        var credential: gss_cred_id_t?
        var mechanisms = gss_OID_set_desc(count: 1, elements: GSSObjectIdentifier.kerberos.pointer)
        let usage = gss_cred_usage_t(GSS_C_INITIATE) | gss_cred_usage_t(GSS_C_CRED_NO_UI)
        guard gss_acquire_cred(&minor, nil, 0, &mechanisms, usage, &credential, nil, nil) == 0, credential != nil else { return nil }
        defer { gss_release_cred(&minor, &credential) }
        var name: gss_name_t?
        guard gss_inquire_cred(&minor, credential, &name, nil, nil, nil) == 0, let name else { return nil }
        defer {
            var owned: gss_name_t? = name
            gss_release_name(&minor, &owned)
        }
        guard let text = SystemKerberosContext.displayName(name), let at = text.lastIndex(of: "@") else { return nil }
        let realm = String(text[text.index(after: at)...])
        return realm.isEmpty ? nil : realm
    }
}

/// Kerberos for one SQL Server connection, through GSS.framework.
///
/// - The service principal is imported as a Kerberos principal name, since a host-based name (`service@host`) can’t
///   carry the port SQL Server’s names have.
/// - Tokens are raw Kerberos ones (no SPNEGO), which SQL Server’s Negotiate package accepts.
/// - Mutual authentication is asked for but not waited on: SQL Server may accept the sign-in before it sends its last
///   token, and TLS already proves who the server is.
///
/// `@unchecked Sendable`: GSS objects may be used from any thread but not from two at once, and one sign-in calls it one
/// step after another.
final class TDSKerberosContext: TDSSSPIContext, @unchecked Sendable {
    let mechanism = "Kerberos"
    private let principal: String?
    private let servicePrincipal: String
    private var context: gss_ctx_id_t?
    private var credential: gss_cred_id_t?
    private var target: gss_name_t?
    private var isComplete = false

    /// Finds the ticket and names the service; nothing goes on the network yet.
    init(principal: String?, servicePrincipal: String) throws(KerberosError) {
        self.principal = principal
        self.servicePrincipal = servicePrincipal
        let type = GSSObjectIdentifier.kerberosPrincipalName.pointer
        let userName = try principal.map { name throws(KerberosError) in try SystemKerberosContext.importName(name, type: type, operation: .userName) }
        defer {
            var minor: OM_uint32 = 0
            var name: gss_name_t? = userName
            if name != nil { gss_release_name(&minor, &name) }
        }
        var minor: OM_uint32 = 0
        var mechanisms = gss_OID_set_desc(count: 1, elements: GSSObjectIdentifier.kerberos.pointer)
        let usage = gss_cred_usage_t(GSS_C_INITIATE) | gss_cred_usage_t(GSS_C_CRED_NO_UI)
        let major = gss_acquire_cred(&minor, userName, 0, &mechanisms, usage, &credential, nil, nil)
        guard major == 0 else { throw SystemKerberosContext.error(.credentials, major: major, minor: minor) }
        target = try SystemKerberosContext.importName(servicePrincipal, type: type, operation: .serviceName)
    }

    deinit {
        var minor: OM_uint32 = 0
        if context != nil { gss_delete_sec_context(&minor, &context, nil) }
        if credential != nil { gss_release_cred(&minor, &credential) }
        if target != nil { gss_release_name(&minor, &target) }
    }

    func initialToken() async throws -> [UInt8] {
        try await step(nil)
    }

    func respond(to token: [UInt8]) async throws -> [UInt8]? {
        guard !isComplete else { return nil }
        let output = try await step(token)
        return output.isEmpty ? nil : output
    }

    /// One GSS step, off Swift’s shared threads (asking the Kerberos server for a ticket blocks).
    private func step(_ token: [UInt8]?) async throws -> [UInt8] {
        do throws(KerberosError) {
            return try await BlockingWork.run { () throws(KerberosError) -> [UInt8] in try self.gssStep(token) }
        } catch {
            throw Self.sentence(for: error, principal: principal, servicePrincipal: servicePrincipal)
        }
    }

    private func gssStep(_ token: [UInt8]?) throws(KerberosError) -> [UInt8] {
        guard let target else { throw KerberosError(operation: .context, major: 13 << 16, minor: 0, detail: "the service wasn’t named") }
        var minor: OM_uint32 = 0
        var output = gss_buffer_desc(length: 0, value: nil)
        let mechanism = GSSObjectIdentifier.kerberos.pointer
        let flags = OM_uint32(GSS_C_MUTUAL_FLAG)
        let major: OM_uint32
        if var input = token {
            major = input.withUnsafeMutableBytes { raw -> OM_uint32 in
                var buffer = gss_buffer_desc(length: raw.count, value: raw.baseAddress)
                return gss_init_sec_context(&minor, credential, &context, target, mechanism, flags, 0, nil, &buffer, nil, &output, nil, nil)
            }
        } else {
            major = gss_init_sec_context(&minor, credential, &context, target, mechanism, flags, 0, nil, nil, nil, &output, nil, nil)
        }
        defer {
            var releaseMinor: OM_uint32 = 0
            gss_release_buffer(&releaseMinor, &output)
        }
        let bytes: [UInt8] = output.value.map { Array(UnsafeRawBufferPointer(start: $0, count: output.length)) } ?? []
        switch major {
        case 0:
            isComplete = true
            return bytes
        case 1:
            return bytes
        default:
            throw SystemKerberosContext.error(.context, major: major, minor: minor)
        }
    }

    /// A sentence for a Kerberos failure, naming the ticket and the service principal.
    static func sentence(for error: KerberosError, principal: String?, servicePrincipal: String) -> DatabaseError {
        let who = principal ?? "this Mac’s user"
        switch (error.routineError, error.minor) {
        case (KerberosError.credentialsExpired, _), (_, KerberosError.ticketExpired):
            return .configuration(message: "The Kerberos ticket for \(who) has expired: sign in again with Ticket Viewer or kinit.")
        case (KerberosError.noCredentials, _), (_, KerberosError.credentialCacheNotFound), (_, KerberosError.credentialCacheFileMissing):
            return .configuration(message: "No Kerberos ticket for \(who): sign in with Ticket Viewer or kinit first.")
        case (_, KerberosError.principalUnknown):
            return .configuration(message: "Kerberos doesn’t know the service \(servicePrincipal): the server’s name isn’t registered for it. Connect with the server’s full DNS name and port, or ask an administrator to register that service principal name.")
        case (_, KerberosError.kdcUnreachable), (_, KerberosError.realmUnknown):
            return .connection(message: "Couldn’t reach a Kerberos server for \(servicePrincipal). Check the network (a VPN to the domain may be needed) and the realm.")
        case (_, KerberosError.clockSkew):
            return .configuration(message: "This Mac’s clock is too far from the Kerberos server’s. Set the date and time automatically, then try again.")
        case (KerberosError.badName, _) where error.operation == .userName, (KerberosError.badNameType, _) where error.operation == .userName:
            return .configuration(message: "“\(principal ?? "")” isn’t a Kerberos principal. Write it as user@REALM.")
        case (KerberosError.badName, _), (KerberosError.badNameType, _):
            return .configuration(message: "Kerberos couldn’t read the service principal \(servicePrincipal).")
        default:
            let detail = error.detail.isEmpty ? "status \(error.major), \(error.minor)" : error.detail
            return .configuration(message: "Kerberos couldn’t sign \(who) in to \(servicePrincipal): \(detail).")
        }
    }
}

/// The service principal names SQL Server registers: `MSSQLSvc/<FQDN>:<port>`, for named instances too once their port
/// is known.
enum TDSServicePrincipal {
    /// The name for `host` and `port`: the host’s canonical DNS name (following CNAMEs, or a reverse lookup for an
    /// address), and `@realm` when one is given. A `ServerSPN` (or `Server SPN`) keyword in the profile’s extra
    /// parameters wins.
    static func name(host: String, port: Int, realm: String?, profile: SQLServerProfile, canonicalizer: any HostCanonicalizing) async -> String {
        if let override = override(in: profile) { return override }
        let mode: HostNameCanonicalization = NetworkTransport.isIPAddress(host) ? .forwardAndReverse : .forward
        let canonical = await canonicalizer.canonicalize(host, mode: mode)
        let name = "MSSQLSvc/\(canonical.lowercased()):\(port)"
        return realm.map { name + "@" + $0 } ?? name
    }

    /// The service principal name the profile’s connection string gave, if any.
    static func override(in profile: SQLServerProfile) -> String? {
        for (key, value) in profile.extraParameters where key.replacingOccurrences(of: " ", with: "").lowercased() == "serverspn" {
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }
}
