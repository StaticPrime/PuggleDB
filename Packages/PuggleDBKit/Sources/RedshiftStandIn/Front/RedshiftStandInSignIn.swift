import Foundation

/// The sign-in requests Redshift sends and the arithmetic of their replies:
/// - code 3, the password in clear (`p`);
/// - code 5, MD5 with a 4-byte salt (`p` with "md5" and 32 hex digits);
/// - code 13, the SHA-256 digest exchange (`d`);
/// - code 14, an identity provider's token (`i`).
enum RedshiftStandInSignIn {
    /// How a client proved who it is, as the `signIn` event names it.
    enum Method: String, Sendable {
        case cleartext, md5, sha256, token
    }

    /// The reply to code 5 for a user whose password is kept as `verifier` ("md5" and the 32 hex digits of MD5(password ‖
    /// user)): "md5" followed by the hex digits of MD5(those 32 digits ‖ salt).
    static func md5Reply(verifier: String, salt: [UInt8]) -> String {
        let digits = verifier.hasPrefix("md5") ? String(verifier.dropFirst(3)) : verifier
        return "md5" + RedshiftStandInDigest.md5Hex(Array(digits.utf8) + salt)
    }

    /// The reply to code 5 for a password the stand-in holds itself (a temporary one) and the name it's for.
    static func md5Reply(password: String, user: String, salt: [UInt8]) -> String {
        md5Reply(verifier: RedshiftStandInDigest.md5Hex(Array(password.utf8) + Array(user.utf8)), salt: salt)
    }

    /// Code 13: algorithm 0 (SHA-256), then the salt and the server's nonce, each after its length.
    static func digestRequest(salt: [UInt8], nonce: [UInt8]) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.int32(13)
        writer.int32(0)
        writer.int32(Int32(clamping: salt.count))
        writer.raw(salt)
        writer.int32(Int32(clamping: nonce.count))
        writer.raw(nonce)
        return writer.message("R")
    }

    /// The digest and the client's nonce in the body of a `d` reply, each after its length.
    static func digestReply(_ body: [UInt8]) throws(RedshiftStandInWireError) -> (digest: [UInt8], clientNonce: [UInt8]) {
        var reader = RedshiftStandInWireReader(body)
        let digest = try reader.take(Int(try reader.int32()))
        let clientNonce = try reader.take(Int(try reader.int32()))
        guard reader.isAtEnd else { throw RedshiftStandInWireError("a digest reply runs on after its nonce") }
        return (digest, clientNonce)
    }

    /// SHA-256(h1 ‖ server nonce ‖ client nonce), where h1 = SHA-256(password ‖ salt) is what Redshift keeps of a
    /// `sha256|…` password.
    static func digest(h1: [UInt8], serverNonce: [UInt8], clientNonce: [UInt8]) -> [UInt8] {
        RedshiftStandInDigest.sha256(h1 + serverNonce + clientNonce)
    }

    /// The token in the body of an `i` reply. One driver ends it with a NUL that its length counts, another doesn't, so
    /// one trailing NUL is dropped.
    static func token(_ body: [UInt8]) -> String {
        var bytes = body
        if bytes.last == 0 { bytes.removeLast() }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Whether two byte strings are equal, taking as long wherever they differ.
    static func isEqual(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(lhs, rhs) {
            difference |= left ^ right
        }
        return difference == 0
    }

    /// The sentence a refused sign-in gets: PostgreSQL 8.0's, which Redshift is believed to keep.
    static func failure(user: String) -> RedshiftStandInWireNotice {
        RedshiftStandInWireNotice(severity: "FATAL", code: "28000", message: "password authentication failed for user \"\(user)\"")
    }
}
