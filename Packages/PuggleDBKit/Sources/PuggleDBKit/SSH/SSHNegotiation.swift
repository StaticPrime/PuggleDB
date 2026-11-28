/// SSH message numbers (RFC 4250, section 4.1).
enum SSHMessage {
    static let disconnect: UInt8 = 1
    static let ignore: UInt8 = 2
    static let unimplemented: UInt8 = 3
    static let debug: UInt8 = 4
    static let serviceRequest: UInt8 = 5
    static let serviceAccept: UInt8 = 6
    static let extensionInfo: UInt8 = 7
    static let keyExchangeInit: UInt8 = 20
    static let newKeys: UInt8 = 21
    /// KEXDH_INIT and KEX_ECDH_INIT share the number.
    static let keyExchangeClientValue: UInt8 = 30
    /// KEXDH_REPLY and KEX_ECDH_REPLY share the number.
    static let keyExchangeReply: UInt8 = 31
    static let userAuthRequest: UInt8 = 50
    static let userAuthFailure: UInt8 = 51
    static let userAuthSuccess: UInt8 = 52
    static let userAuthBanner: UInt8 = 53
    /// PK_OK, PASSWD_CHANGEREQ and INFO_REQUEST share the number; the method in progress says which.
    static let userAuthMethodSpecific: UInt8 = 60
    static let userAuthInfoResponse: UInt8 = 61
    static let globalRequest: UInt8 = 80
    static let requestSuccess: UInt8 = 81
    static let requestFailure: UInt8 = 82
    static let channelOpen: UInt8 = 90
    static let channelOpenConfirmation: UInt8 = 91
    static let channelOpenFailure: UInt8 = 92
    static let channelWindowAdjust: UInt8 = 93
    static let channelData: UInt8 = 94
    static let channelExtendedData: UInt8 = 95
    static let channelEOF: UInt8 = 96
    static let channelClose: UInt8 = 97
    static let channelRequest: UInt8 = 98
    static let channelSuccess: UInt8 = 99
    static let channelFailure: UInt8 = 100

    /// Messages that may be sent between KEXINIT and NEWKEYS (RFC 4253, section 7.1): the transport's generic ones
    /// and the key exchange's own.
    static func belongsToKeyExchange(_ number: UInt8) -> Bool {
        (1...4).contains(number) || (20...49).contains(number)
    }
}

/// DISCONNECT reason codes (RFC 4250, section 4.2.2).
enum SSHDisconnectReason {
    static let protocolError: UInt32 = 2
    static let keyExchangeFailed: UInt32 = 3
    static let macError: UInt32 = 5
    static let hostKeyNotVerifiable: UInt32 = 9
    static let byApplication: UInt32 = 11
    static let noMoreAuthMethodsAvailable: UInt32 = 14
}

/// One side's KEXINIT (RFC 4253, section 7.1): a random cookie, then what it supports, most preferred first.
struct SSHKeyExchangeInit: Hashable, Sendable {
    var cookie: [UInt8]
    var keyExchange: [String]
    var hostKey: [String]
    var ciphersClientToServer: [String]
    var ciphersServerToClient: [String]
    var macsClientToServer: [String]
    var macsServerToClient: [String]
    var compressionClientToServer: [String]
    var compressionServerToClient: [String]
    var languagesClientToServer: [String] = []
    var languagesServerToClient: [String] = []
    /// The sender guessed the method and already sent its first key exchange packet.
    var firstPacketFollows = false

    init(cookie: [UInt8], keyExchange: [String], hostKey: [String], ciphers: [String], macs: [String], compression: [String] = ["none"]) {
        self.cookie = cookie
        self.keyExchange = keyExchange
        self.hostKey = hostKey
        ciphersClientToServer = ciphers
        ciphersServerToClient = ciphers
        macsClientToServer = macs
        macsServerToClient = macs
        compressionClientToServer = compression
        compressionServerToClient = compression
    }

    /// Reads a KEXINIT payload, message number included.
    init(payload: [UInt8]) throws(SSHWireError) {
        var reader = SSHReader(payload)
        guard try reader.readByte() == SSHMessage.keyExchangeInit else { throw SSHWireError("it isn’t a KEXINIT") }
        cookie = try reader.readBytes(16)
        keyExchange = try reader.readNameList()
        hostKey = try reader.readNameList()
        ciphersClientToServer = try reader.readNameList()
        ciphersServerToClient = try reader.readNameList()
        macsClientToServer = try reader.readNameList()
        macsServerToClient = try reader.readNameList()
        compressionClientToServer = try reader.readNameList()
        compressionServerToClient = try reader.readNameList()
        languagesClientToServer = try reader.readNameList()
        languagesServerToClient = try reader.readNameList()
        firstPacketFollows = try reader.readBool()
        _ = try reader.readUInt32() // Reserved.
    }

    var payload: [UInt8] {
        var writer = SSHWriter()
        writer.writeByte(SSHMessage.keyExchangeInit)
        writer.writeRaw(cookie)
        for list in [keyExchange, hostKey, ciphersClientToServer, ciphersServerToClient, macsClientToServer, macsServerToClient,
                     compressionClientToServer, compressionServerToClient, languagesClientToServer, languagesServerToClient] {
            writer.writeNameList(list)
        }
        writer.writeBool(firstPacketFollows)
        writer.writeUInt32(0)
        return writer.bytes
    }
}

/// The algorithms the client offers, most preferred first. Tests narrow them to reach one algorithm at a time.
struct SSHAlgorithmPreferences: Hashable, Sendable {
    /// Asks for strict key exchange (the Terrapin countermeasure) in the first KEXINIT.
    static let strictKeyExchangeClient = "kex-strict-c-v00@openssh.com"
    /// What a server sends when it does strict key exchange.
    static let strictKeyExchangeServer = "kex-strict-s-v00@openssh.com"
    /// Asks the server for SSH_MSG_EXT_INFO (RFC 8308), which says which signature algorithms it accepts.
    static let extensionInfoClient = "ext-info-c"
    static let hostKeyAlgorithms = ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "rsa-sha2-512", "rsa-sha2-256"]

    var keyExchange = SSHKeyExchangeMethod.allCases
    var hostKey = hostKeyAlgorithms
    var ciphers = SSHCipher.allCases
    var macs = SSHMAC.allCases

    init() {}

    /// The client's KEXINIT. The first one also asks for strict key exchange and extension info. Without strict key
    /// exchange (`strict` is known from the server's first KEXINIT, which the client reads before sending its own),
    /// ChaCha20-Poly1305 and the encrypt-then-MAC MACs are left out: the Terrapin attack can truncate their streams.
    func keyExchangeInit(initial: Bool, strict: Bool) -> SSHKeyExchangeInit {
        var methods = keyExchange.map(\.rawValue)
        if initial { methods += [Self.extensionInfoClient, Self.strictKeyExchangeClient] }
        let offeredCiphers = ciphers.filter { strict || !$0.needsStrictKeyExchange }
        let offeredMACs = macs.filter { strict || !$0.needsStrictKeyExchange }
        return SSHKeyExchangeInit(cookie: secureRandomBytes(16), keyExchange: methods, hostKey: hostKey,
                                  ciphers: offeredCiphers.map(\.rawValue), macs: offeredMACs.map(\.rawValue))
    }
}

/// What a key exchange settled on.
struct SSHNegotiatedAlgorithms: Hashable, Sendable {
    var keyExchange: SSHKeyExchangeMethod
    var hostKey: String
    var cipherClientToServer: SSHCipher
    /// Nil for ciphers that authenticate packets themselves.
    var macClientToServer: SSHMAC?
    var cipherServerToClient: SSHCipher
    var macServerToClient: SSHMAC?
    /// The server sent a guessed first key exchange packet and guessed wrong: that packet must be ignored.
    var ignoresGuessedPacket: Bool

    /// RFC 4253, section 7.1: for each list, the first of the client's algorithms that the server also lists.
    /// Pseudo-algorithms (strict key exchange, extension info) are never chosen.
    init(client: SSHKeyExchangeInit, server: SSHKeyExchangeInit) throws(SSHError) {
        let methodName = try Self.first(client.keyExchange.filter { SSHKeyExchangeMethod(rawValue: $0) != nil }, in: server.keyExchange, what: "key exchange method")
        guard let method = SSHKeyExchangeMethod(rawValue: methodName) else { throw SSHError.noCommonAlgorithm(kind: "key exchange method", serverOffers: server.keyExchange) }
        keyExchange = method
        hostKey = try Self.first(client.hostKey, in: server.hostKey, what: "host key type")
        (cipherClientToServer, macClientToServer) = try Self.cipherAndMAC(
            ciphers: client.ciphersClientToServer, serverCiphers: server.ciphersClientToServer,
            macs: client.macsClientToServer, serverMACs: server.macsClientToServer
        )
        (cipherServerToClient, macServerToClient) = try Self.cipherAndMAC(
            ciphers: client.ciphersServerToClient, serverCiphers: server.ciphersServerToClient,
            macs: client.macsServerToClient, serverMACs: server.macsServerToClient
        )
        guard server.compressionClientToServer.contains("none"), server.compressionServerToClient.contains("none") else {
            throw SSHError.noCommonAlgorithm(kind: "compression setting", serverOffers: server.compressionServerToClient)
        }
        let guessedRight = server.keyExchange.first == methodName && server.hostKey.first == hostKey
        ignoresGuessedPacket = server.firstPacketFollows && !guessedRight
    }

    private static func first(_ preferences: [String], in offered: [String], what: String) throws(SSHError) -> String {
        guard let match = preferences.first(where: offered.contains) else { throw SSHError.noCommonAlgorithm(kind: what, serverOffers: offered) }
        return match
    }

    private static func cipherAndMAC(ciphers: [String], serverCiphers: [String], macs: [String], serverMACs: [String]) throws(SSHError) -> (SSHCipher, SSHMAC?) {
        let cipherName = try first(ciphers, in: serverCiphers, what: "cipher")
        guard let cipher = SSHCipher(rawValue: cipherName) else { throw SSHError.noCommonAlgorithm(kind: "cipher", serverOffers: serverCiphers) }
        guard !cipher.isAuthenticated else { return (cipher, nil) }
        let macName = try first(macs, in: serverMACs, what: "MAC")
        guard let mac = SSHMAC(rawValue: macName) else { throw SSHError.noCommonAlgorithm(kind: "MAC", serverOffers: serverMACs) }
        return (cipher, mac)
    }
}
