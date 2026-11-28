import Foundation
import GSS

/// Kerberos through the Mac's GSS.framework, with the user's ticket from the system's Kerberos sign-in (Ticket Viewer,
/// or kinit in Terminal). It never asks for a password: with no ticket, signing in fails and says how to get one.
struct SystemKerberos: KerberosClient {
    func context(user: String, service: KerberosServicePrincipal) throws(KerberosError) -> any KerberosContext {
        try SystemKerberosContext(user: user, service: service)
    }
}

/// The GSS object identifiers sign-in uses, built from their DER bytes: the framework's own constants are C globals,
/// which Swift 6 can't reference safely.
///
/// `@unchecked Sendable`: each points at memory allocated once, filled once and never changed or freed.
final class GSSObjectIdentifier: @unchecked Sendable {
    let pointer: gss_OID

    private init(_ bytes: [UInt8]) {
        let storage = UnsafeMutableRawPointer.allocate(byteCount: bytes.count, alignment: 1)
        storage.copyMemory(from: bytes, byteCount: bytes.count)
        pointer = .allocate(capacity: 1)
        pointer.initialize(to: gss_OID_desc(length: OM_uint32(bytes.count), elements: storage))
    }

    /// 1.2.840.113554.1.2.2, Kerberos V5.
    static let kerberos = GSSObjectIdentifier([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x12, 0x01, 0x02, 0x02])
    /// 1.2.840.113554.1.2.2.1, a Kerberos principal name (`user@REALM`, `service/host@REALM`).
    static let kerberosPrincipalName = GSSObjectIdentifier([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x12, 0x01, 0x02, 0x02, 0x01])
    /// 1.2.840.113554.1.2.1.4, a host-based service (`service@host`).
    static let hostBasedService = GSSObjectIdentifier([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x12, 0x01, 0x02, 0x01, 0x04])
}

/// One GSS security context with mutual authentication, using the user's ticket for the service.
///
/// `@unchecked Sendable`: GSS objects may be used from any thread but not from two at once, and one sign-in calls it
/// one step after another.
final class SystemKerberosContext: KerberosContext, @unchecked Sendable {
    private var context: gss_ctx_id_t?
    private var credential: gss_cred_id_t?
    private var target: gss_name_t?
    private(set) var isComplete = false

    /// Finds the user's ticket and names the service. Nothing goes on the network yet. An empty `user` takes the Mac's
    /// default ticket, whoever it's for (PostgreSQL maps the principal to a role itself).
    init(user: String, service: KerberosServicePrincipal) throws(KerberosError) {
        let userName = user.isEmpty ? nil : try Self.importName(user, type: GSSObjectIdentifier.kerberosPrincipalName.pointer, operation: .userName)
        defer {
            var minor: OM_uint32 = 0
            var name: gss_name_t? = userName
            if name != nil { gss_release_name(&minor, &name) }
        }
        var minor: OM_uint32 = 0
        var mechanisms = gss_OID_set_desc(count: 1, elements: GSSObjectIdentifier.kerberos.pointer)
        // GSS_C_CRED_NO_UI: never show the system's Kerberos sign-in; the error says how to get a ticket instead.
        let usage = gss_cred_usage_t(GSS_C_INITIATE) | gss_cred_usage_t(GSS_C_CRED_NO_UI)
        let major = gss_acquire_cred(&minor, userName, 0, &mechanisms, usage, &credential, nil, nil)
        guard major == Self.complete else { throw Self.error(.credentials, major: major, minor: minor) }

        if let realm = service.realm {
            target = try Self.importName(
                "\(service.service)/\(service.host)@\(realm)", type: GSSObjectIdentifier.kerberosPrincipalName.pointer, operation: .serviceName
            )
        } else {
            target = try Self.importName(
                "\(service.service)@\(service.host)", type: GSSObjectIdentifier.hostBasedService.pointer, operation: .serviceName
            )
        }
    }

    deinit {
        var minor: OM_uint32 = 0
        if context != nil { gss_delete_sec_context(&minor, &context, nil) }
        if credential != nil { gss_release_cred(&minor, &credential) }
        if target != nil { gss_release_name(&minor, &target) }
    }

    func step(_ serverToken: [UInt8]?) throws(KerberosError) -> [UInt8] {
        guard let target else { throw KerberosError(operation: .context, major: Self.failure, minor: 0, detail: "the service wasn’t named") }
        var minor: OM_uint32 = 0
        var output = gss_buffer_desc(length: 0, value: nil)
        var returnedFlags: OM_uint32 = 0
        let mechanism = GSSObjectIdentifier.kerberos.pointer
        let flags = OM_uint32(GSS_C_MUTUAL_FLAG)
        let major: OM_uint32
        if var input = serverToken {
            major = input.withUnsafeMutableBytes { raw -> OM_uint32 in
                var buffer = gss_buffer_desc(length: raw.count, value: raw.baseAddress)
                return gss_init_sec_context(&minor, credential, &context, target, mechanism, flags, 0, nil, &buffer, nil, &output, &returnedFlags, nil)
            }
        } else {
            major = gss_init_sec_context(&minor, credential, &context, target, mechanism, flags, 0, nil, nil, nil, &output, &returnedFlags, nil)
        }
        defer {
            var releaseMinor: OM_uint32 = 0
            gss_release_buffer(&releaseMinor, &output)
        }
        let token = Self.bytes(of: output)
        if major == Self.complete {
            // A context that didn't authenticate the server would let anyone pose as it.
            guard returnedFlags & OM_uint32(GSS_C_MUTUAL_FLAG) != 0 else {
                throw KerberosError(operation: .context, major: Self.badSignature, minor: 0, detail: "the server wasn’t authenticated")
            }
            isComplete = true
            return token
        }
        guard major == Self.continueNeeded else { throw Self.error(.context, major: major, minor: minor) }
        return token
    }

    func unwrap(_ message: [UInt8]) throws(KerberosError) -> [UInt8] {
        guard let context else { throw KerberosError(operation: .message, major: Self.failure, minor: 0, detail: "the context isn’t ready") }
        var minor: OM_uint32 = 0
        var output = gss_buffer_desc(length: 0, value: nil)
        var input = message
        let major = input.withUnsafeMutableBytes { raw -> OM_uint32 in
            var buffer = gss_buffer_desc(length: raw.count, value: raw.baseAddress)
            return gss_unwrap(&minor, context, &buffer, &output, nil, nil)
        }
        defer {
            var releaseMinor: OM_uint32 = 0
            gss_release_buffer(&releaseMinor, &output)
        }
        guard major == Self.complete else { throw Self.error(.message, major: major, minor: minor) }
        return Self.bytes(of: output)
    }

    func wrap(_ message: [UInt8]) throws(KerberosError) -> [UInt8] {
        guard let context else { throw KerberosError(operation: .message, major: Self.failure, minor: 0, detail: "the context isn’t ready") }
        var minor: OM_uint32 = 0
        var output = gss_buffer_desc(length: 0, value: nil)
        var input = message
        let major = input.withUnsafeMutableBytes { raw -> OM_uint32 in
            var buffer = gss_buffer_desc(length: raw.count, value: raw.baseAddress)
            // conf_req_flag 0: integrity only, as RFC 4752 asks of this message.
            return gss_wrap(&minor, context, 0, gss_qop_t(GSS_C_QOP_DEFAULT), &buffer, nil, &output)
        }
        defer {
            var releaseMinor: OM_uint32 = 0
            gss_release_buffer(&releaseMinor, &output)
        }
        guard major == Self.complete else { throw Self.error(.message, major: major, minor: minor) }
        return Self.bytes(of: output)
    }

    // MARK: Helpers

    // GSS major statuses (RFC 2744), spelled out: the framework's macros for them don't reach Swift.
    private static let complete: OM_uint32 = 0
    private static let continueNeeded: OM_uint32 = 1
    private static let failure: OM_uint32 = 13 << 16
    private static let badSignature = KerberosError.badSignature

    static func importName(_ text: String, type: gss_OID, operation: KerberosError.Operation) throws(KerberosError) -> gss_name_t {
        var minor: OM_uint32 = 0
        var name: gss_name_t?
        var bytes = Array(text.utf8)
        let major = bytes.withUnsafeMutableBytes { raw -> OM_uint32 in
            var buffer = gss_buffer_desc(length: raw.count, value: raw.baseAddress)
            return gss_import_name(&minor, &buffer, type, &name)
        }
        guard major == Self.complete, let name else { throw error(operation, major: major, minor: minor) }
        return name
    }

    /// The name GSS gives a name it imported, for tests and checks.
    static func displayName(_ name: gss_name_t) -> String? {
        var minor: OM_uint32 = 0
        var output = gss_buffer_desc(length: 0, value: nil)
        guard gss_display_name(&minor, name, &output, nil) == complete else { return nil }
        defer { gss_release_buffer(&minor, &output) }
        return String(decoding: bytes(of: output), as: UTF8.self)
    }

    static func error(_ operation: KerberosError.Operation, major: OM_uint32, minor: OM_uint32) -> KerberosError {
        var parts = [statusText(major, type: GSS_C_GSS_CODE)]
        if minor != 0 { parts.append(statusText(minor, type: GSS_C_MECH_CODE)) }
        let detail = parts.filter { !$0.isEmpty }.joined(separator: ": ")
        return KerberosError(operation: operation, major: major, minor: minor, detail: detail)
    }

    /// GSS's words for a status, every message it has for it, joined.
    private static func statusText(_ status: OM_uint32, type: Int32) -> String {
        var context: OM_uint32 = 0
        var messages: [String] = []
        repeat {
            var minor: OM_uint32 = 0
            var buffer = gss_buffer_desc(length: 0, value: nil)
            let mechanism = type == GSS_C_MECH_CODE ? GSSObjectIdentifier.kerberos.pointer : nil
            guard gss_display_status(&minor, status, type, mechanism, &context, &buffer) == complete else { break }
            let text = String(decoding: bytes(of: buffer), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            gss_release_buffer(&minor, &buffer)
            if !text.isEmpty, !text.hasPrefix("unknown mech-code 0") { messages.append(text) }
        } while context != 0 && messages.count < 4
        return messages.joined(separator: "; ")
    }

    private static func bytes(of buffer: gss_buffer_desc) -> [UInt8] {
        guard let value = buffer.value, buffer.length > 0 else { return [] }
        return Array(UnsafeRawBufferPointer(start: value, count: buffer.length))
    }
}
