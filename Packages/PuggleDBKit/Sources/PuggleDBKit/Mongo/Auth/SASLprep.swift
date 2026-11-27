import Foundation

/// SASLprep (RFC 4013), the stringprep profile SCRAM-SHA-256 applies to passwords, so a password
/// typed with a different but equivalent spelling (a non-breaking space, a soft hyphen, a
/// compatibility character such as Ⅸ) signs in the same.
///
/// The steps, from RFC 3454: map (non-ASCII spaces become a space; characters "commonly mapped to
/// nothing" are removed), normalize with Unicode NFKC, refuse prohibited characters and code
/// points unassigned in Unicode 3.2, then check the bidirectional rule.
enum SASLprep {
    enum Failure: Error, Hashable, Sendable {
        /// A prohibited character, such as a control character or a private-use code point.
        case prohibited(Unicode.Scalar)
        /// A code point Unicode 3.2 hadn't assigned.
        case unassigned(Unicode.Scalar)
        /// Right-to-left text mixed with left-to-right letters, or not at both ends.
        case bidirectional
    }

    static func prepare(_ text: String) throws(Failure) -> String {
        var mapped = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where !isMappedToNothing(scalar) {
            mapped.append(isNonASCIISpace(scalar) ? " " : scalar)
        }
        let normalized = String(mapped).precomposedStringWithCompatibilityMapping
        var hasRandAL = false
        var hasL = false
        for scalar in normalized.unicodeScalars {
            if isProhibited(scalar) { throw .prohibited(scalar) }
            if isUnassigned(scalar) { throw .unassigned(scalar) }
            if isRandALCat(scalar) { hasRandAL = true } else if isLCat(scalar) { hasL = true }
        }
        if hasRandAL {
            let scalars = normalized.unicodeScalars
            guard !hasL, let first = scalars.first, let last = scalars.last, isRandALCat(first), isRandALCat(last) else {
                throw .bidirectional
            }
        }
        return normalized
    }

    // MARK: Mapping (RFC 3454 B.1 and C.1.2)

    /// B.1: soft hyphen, joiners, variation selectors and the like.
    static func isMappedToNothing(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00AD, 0x034F, 0x1806, 0x180B...0x180D, 0x200B...0x200D, 0x2060, 0xFE00...0xFE0F, 0xFEFF: true
        default: false
        }
    }

    /// C.1.2: spaces other than U+0020.
    static func isNonASCIISpace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00A0, 0x1680, 0x2000...0x200B, 0x202F, 0x205F, 0x3000: true
        default: false
        }
    }

    // MARK: Prohibited output (RFC 3454 C.1.2, C.2.1, C.2.2, C.3–C.9)

    static func isProhibited(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        if isNonASCIISpace(scalar) { return true }
        switch value {
        // C.2.1 ASCII control characters
        case 0x0000...0x001F, 0x007F: return true
        // C.2.2 non-ASCII control characters
        case 0x0080...0x009F, 0x06DD, 0x070F, 0x180E, 0x200C, 0x200D, 0x2028, 0x2029, 0x2060...0x2063,
             0x206A...0x206F, 0xFEFF, 0xFFF9...0xFFFC, 0x1D173...0x1D17A:
            return true
        // C.3 private use
        case 0xE000...0xF8FF, 0xF0000...0xFFFFD, 0x100000...0x10FFFD: return true
        // C.4 non-character code points (also each plane's last two, below)
        case 0xFDD0...0xFDEF: return true
        // C.5 surrogate codes can't occur in a Swift string.
        // C.6 inappropriate for plain text
        case 0xFFF9...0xFFFD: return true
        // C.7 inappropriate for canonical representation
        case 0x2FF0...0x2FFB: return true
        // C.8 change display properties or are deprecated
        case 0x0340, 0x0341, 0x200E, 0x200F, 0x202A...0x202E, 0x206A...0x206F: return true
        // C.9 tagging characters
        case 0xE0001, 0xE0020...0xE007F: return true
        default:
            // C.4: U+FFFE, U+FFFF, U+1FFFE, U+1FFFF, … U+10FFFF.
            return value & 0xFFFE == 0xFFFE
        }
    }

    /// A.1: code points Unicode 3.2 didn't assign, by the age Unicode records for each.
    static func isUnassigned(_ scalar: Unicode.Scalar) -> Bool {
        guard let age = scalar.properties.age else { return true }
        return age.major > 3 || (age.major == 3 && age.minor > 2)
    }

    // MARK: Bidirectional text (RFC 3454 section 6, D.1 and D.2)

    /// D.1: characters with bidirectional property R or AL (Hebrew, Arabic, Syriac, Thaana and
    /// their presentation forms).
    static func isRandALCat(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x05BE, 0x05C0, 0x05C3, 0x05D0...0x05EA, 0x05F0...0x05F4, 0x061B, 0x061F, 0x0621...0x063A,
             0x0640...0x064A, 0x066D...0x066F, 0x0671...0x06D5, 0x06DD, 0x06E5...0x06E6, 0x06FA...0x06FE,
             0x0700...0x070D, 0x0710, 0x0712...0x072C, 0x0780...0x07A5, 0x07B1, 0x200F, 0xFB1D, 0xFB1F...0xFB28,
             0xFB2A...0xFB36, 0xFB38...0xFB3C, 0xFB3E, 0xFB40...0xFB41, 0xFB43...0xFB44, 0xFB46...0xFBB1,
             0xFBD3...0xFD3D, 0xFD50...0xFD8F, 0xFD92...0xFDC7, 0xFDF0...0xFDFC, 0xFE70...0xFE74, 0xFE76...0xFEFC:
            true
        default:
            false
        }
    }

    /// D.2: characters with bidirectional property L. Unicode's table is long, so this takes the
    /// general categories that make it up (letters, spacing marks and letter numbers) outside the
    /// right-to-left ranges. It leaves out the few symbols the table also lists, which matters only
    /// for a password that mixes right-to-left text with those symbols.
    static func isLCat(_ scalar: Unicode.Scalar) -> Bool {
        guard !isRandALCat(scalar) else { return false }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .spacingMark, .letterNumber:
            return true
        default:
            return false
        }
    }
}
