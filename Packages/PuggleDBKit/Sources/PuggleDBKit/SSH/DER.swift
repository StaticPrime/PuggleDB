/// One ASN.1 DER element: its tag and its contents.
struct DERElement: Hashable, Sendable {
    static let integer: UInt8 = 0x02
    static let bitString: UInt8 = 0x03
    static let octetString: UInt8 = 0x04
    static let null: UInt8 = 0x05
    static let objectIdentifier: UInt8 = 0x06
    static let sequence: UInt8 = 0x30

    /// `[n]` with constructed contents, as SEC1 and PKCS #8 use for optional fields.
    static func contextSpecific(_ number: UInt8) -> UInt8 { 0xA0 | number }

    var tag: UInt8
    var contents: [UInt8]

    /// The elements inside a SEQUENCE (or another constructed element).
    func children() throws(SSHWireError) -> [DERElement] {
        var reader = DERReader(contents)
        var elements: [DERElement] = []
        while !reader.isAtEnd { elements.append(try reader.read()) }
        return elements
    }

    /// A non-negative INTEGER's magnitude, big-endian, without leading zeros.
    func positiveInteger() throws(SSHWireError) -> [UInt8] {
        guard tag == Self.integer, let first = contents.first else { throw SSHWireError("an INTEGER was expected") }
        guard first & 0x80 == 0 else { throw SSHWireError("an INTEGER is negative where it can’t be") }
        return Array(contents.drop { $0 == 0 })
    }

    /// A small INTEGER, such as a version number.
    func smallInteger() throws(SSHWireError) -> Int {
        let magnitude = try positiveInteger()
        guard magnitude.count <= 4 else { throw SSHWireError("an INTEGER is too large") }
        return magnitude.reduce(0) { $0 << 8 | Int($1) }
    }

    /// An OBJECT IDENTIFIER in dotted form, "1.2.840.113549.1.1.1".
    func objectIdentifier() throws(SSHWireError) -> String {
        guard tag == Self.objectIdentifier, !contents.isEmpty else { throw SSHWireError("an OBJECT IDENTIFIER was expected") }
        var arcs: [UInt64] = []
        var value: UInt64 = 0
        for byte in contents {
            guard value >> 57 == 0 else { throw SSHWireError("an OBJECT IDENTIFIER is too long") }
            value = value << 7 | UInt64(byte & 0x7F)
            if byte & 0x80 == 0 {
                arcs.append(value)
                value = 0
            }
        }
        guard contents.last.map({ $0 & 0x80 == 0 }) == true else { throw SSHWireError("an OBJECT IDENTIFIER ends early") }
        let first = arcs.removeFirst()
        let prefix: [UInt64] = first < 40 ? [0, first] : first < 80 ? [1, first - 40] : [2, first - 80]
        return (prefix + arcs).map(String.init).joined(separator: ".")
    }

    /// An OCTET STRING's bytes.
    func octets() throws(SSHWireError) -> [UInt8] {
        guard tag == Self.octetString else { throw SSHWireError("an OCTET STRING was expected") }
        return contents
    }

    /// A BIT STRING's bytes; only whole bytes (no unused bits) are accepted.
    func bits() throws(SSHWireError) -> [UInt8] {
        guard tag == Self.bitString, contents.first == 0 else { throw SSHWireError("a BIT STRING of whole bytes was expected") }
        return Array(contents.dropFirst())
    }
}

/// Reads DER elements, checking every length against what's left. Indefinite lengths and lengths of more than four
/// bytes are refused, as DER requires.
struct DERReader {
    private let bytes: [UInt8]
    private var offset = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var isAtEnd: Bool { offset >= bytes.count }

    mutating func read() throws(SSHWireError) -> DERElement {
        guard offset + 2 <= bytes.count else { throw SSHWireError("a DER element ends early") }
        let tag = bytes[offset]
        guard tag & 0x1F != 0x1F else { throw SSHWireError("a DER element uses a multi-byte tag") }
        var length = Int(bytes[offset + 1])
        offset += 2
        if length & 0x80 != 0 {
            let lengthBytes = length & 0x7F
            guard lengthBytes >= 1, lengthBytes <= 4 else { throw SSHWireError("a DER element has an invalid length") }
            guard offset + lengthBytes <= bytes.count else { throw SSHWireError("a DER element ends early") }
            length = 0
            for _ in 0..<lengthBytes {
                length = length << 8 | Int(bytes[offset])
                offset += 1
            }
        }
        guard length <= bytes.count - offset else { throw SSHWireError("a DER element runs past the end") }
        defer { offset += length }
        return DERElement(tag: tag, contents: Array(bytes[offset..<offset + length]))
    }

    /// The one element `bytes` holds; anything after it is refused.
    static func single(_ bytes: [UInt8]) throws(SSHWireError) -> DERElement {
        var reader = DERReader(bytes)
        let element = try reader.read()
        guard reader.isAtEnd else { throw SSHWireError("data follows the DER structure") }
        return element
    }
}

/// Writes DER, for the RSA key structures the Security framework takes.
enum DERWriter {
    static func element(_ tag: UInt8, _ contents: [UInt8]) -> [UInt8] {
        [tag] + length(contents.count) + contents
    }

    static func sequence(_ children: [[UInt8]]) -> [UInt8] {
        element(DERElement.sequence, children.flatMap { $0 })
    }

    /// A non-negative INTEGER from its big-endian magnitude.
    static func integer(_ magnitude: [UInt8]) -> [UInt8] {
        var trimmed = Array(magnitude.drop { $0 == 0 })
        if trimmed.isEmpty || trimmed[0] & 0x80 != 0 { trimmed.insert(0, at: 0) }
        return element(DERElement.integer, trimmed)
    }

    private static func length(_ count: Int) -> [UInt8] {
        guard count >= 0x80 else { return [UInt8(count)] }
        var bytes: [UInt8] = []
        var value = count
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }
}

/// The elliptic curves SSH keys use, recognized by name or by explicit parameters.
enum NamedCurve: String, Hashable, Sendable, CaseIterable {
    case p256 = "nistp256"
    case p384 = "nistp384"
    case p521 = "nistp521"

    /// The curve's OBJECT IDENTIFIER in key files.
    var objectIdentifier: String {
        switch self {
        case .p256: "1.2.840.10045.3.1.7"
        case .p384: "1.3.132.0.34"
        case .p521: "1.3.132.0.35"
        }
    }

    /// The size of a coordinate or a scalar, in bytes.
    var fieldSize: Int {
        switch self {
        case .p256: 32
        case .p384: 48
        case .p521: 66
        }
    }

    init?(objectIdentifier: String) {
        guard let curve = Self.allCases.first(where: { $0.objectIdentifier == objectIdentifier }) else { return nil }
        self = curve
    }

    /// Recognizes explicit parameters (an `ECParameters` SEQUENCE, which some tools write instead of the curve's
    /// name) by comparing every one of them with the named curve's: the prime, a, b, the generator and the order.
    init(explicitParameters element: DERElement) throws(SSHWireError) {
        let fields = try element.children()
        guard fields.count >= 5, try fields[0].smallInteger() == 1 else { throw SSHWireError("the curve’s parameters aren’t a version 1 ECParameters") }
        let fieldID = try fields[1].children()
        guard fieldID.count == 2, try fieldID[0].objectIdentifier() == "1.2.840.10045.1.1" else {
            throw SSHWireError("the curve isn’t over a prime field")
        }
        let prime = try fieldID[1].positiveInteger()
        let curve = try fields[2].children()
        guard curve.count >= 2 else { throw SSHWireError("the curve’s parameters lack a or b") }
        let a = Array(try curve[0].octets().drop { $0 == 0 })
        let b = Array(try curve[1].octets().drop { $0 == 0 })
        let generator = try fields[3].octets()
        let order = try fields[4].positiveInteger()
        for named in Self.allCases {
            let constants = named.constants
            if prime == constants.prime, a == constants.a, b == constants.b, generator == constants.generator, order == constants.order {
                self = named
                return
            }
        }
        throw SSHWireError("the curve’s explicit parameters aren’t P-256, P-384 or P-521")
    }

    /// The curve's defining numbers, big-endian without leading zeros; the generator is an uncompressed point.
    private var constants: (prime: [UInt8], a: [UInt8], b: [UInt8], generator: [UInt8], order: [UInt8]) {
        func hex(_ text: String) -> [UInt8] {
            let digits = Array(text.utf8)
            let bytes = stride(from: 0, to: digits.count, by: 2).map { UInt8(String(decoding: digits[$0..<$0 + 2], as: UTF8.self), radix: 16) ?? 0 }
            return Array(bytes.drop { $0 == 0 })
        }
        switch self {
        case .p256:
            return (
                hex("FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF"),
                hex("FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFC"),
                hex("5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B"),
                hex("046B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296"
                    + "4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5"),
                hex("FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551")
            )
        case .p384:
            return (
                hex("FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFFFF0000000000000000FFFFFFFF"),
                hex("FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFFFF0000000000000000FFFFFFFC"),
                hex("B3312FA7E23EE7E4988E056BE3F82D19181D9C6EFE8141120314088F5013875AC656398D8A2ED19D2A85C8EDD3EC2AEF"),
                hex("04AA87CA22BE8B05378EB1C71EF320AD746E1D3B628BA79B9859F741E082542A385502F25DBF55296C3A545E3872760AB7"
                    + "3617DE4A96262C6F5D9E98BF9292DC29F8F41DBD289A147CE9DA3113B5F0B8C00A60B1CE1D7E819D7A431D7C90EA0E5F"),
                hex("FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFC7634D81F4372DDF581A0DB248B0A77AECEC196ACCC52973")
            )
        case .p521:
            return (
                hex("01FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF"
                    + "FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF"),
                hex("01FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF"
                    + "FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFC"),
                hex("0051953EB9618E1C9A1F929A21A0B68540EEA2DA725B99B315F3B8B489918EF109E156193951EC7E937B1652C0BD3BB1BF0735"
                    + "73DF883D2C34F1EF451FD46B503F00"),
                hex("0400C6858E06B70404E9CD9E3ECB662395B4429C648139053FB521F828AF606B4D3DBAA14B5E77EFE75928FE1DC127A2FFA8DE33"
                    + "48B3C1856A429BF97E7E31C2E5BD66011839296A789A3BC0045C8A5FB42C7D1BD998F54449579B446817AFBD17273E662C97EE7299"
                    + "5EF42640C550B9013FAD0761353C7086A272C24088BE94769FD16650"),
                hex("01FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFA51868783BF2F966B7FCC0148F709A5D03BB5C9B8"
                    + "899C47AEBB6FB71E91386409")
            )
        }
    }
}
