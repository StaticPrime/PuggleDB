import CommonCrypto
import CryptoKit
import Foundation
import Security

/// What's stored with a file the client encrypted, for whoever reads it to decrypt it: the file's own key wrapped with
/// the stage's master key, the IV, and which master key that was (the material description).
struct SnowflakeFileEncryptionMetadata: Sendable, Hashable {
    /// The file's key, encrypted with the master key, in base64.
    var key: String
    /// The IV the file was encrypted with, in base64.
    var iv: String
    /// `{"queryId":"…","smkId":"…","keySize":"128"}`.
    var materialDescription: String
}

/// How files are encrypted for a stage whose files the client encrypts: each file with a key of its own (random, as
/// long as the master key), in AES's CBC mode with PKCS #7 padding and a random IV; the file's key is then encrypted
/// with the stage's master key (AES in ECB mode, padded) and stored with the file.
enum SnowflakeFileEncryption {
    /// `count` random bytes from the system's secure generator.
    static func randomBytes(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw SnowflakeFileTransferFailure("PuggleDB couldn’t make a key to encrypt the file with.") }
        return bytes
    }

    /// The stage's master key, from the reply's base64: 16, 24 or 32 bytes.
    static func masterKey(_ material: SnowflakeFileEncryptionMaterial) throws -> [UInt8] {
        guard let key = Data(base64Encoded: material.masterKey), [16, 24, 32].contains(key.count) else {
            throw SnowflakeFileTransferFailure("Snowflake sent a key for this stage that PuggleDB can’t use.")
        }
        return Array(key)
    }

    /// The material description stored with the file: the query, the master key's number and the key's size in bits.
    static func materialDescription(_ material: SnowflakeFileEncryptionMaterial, keyBytes: Int) -> String {
        "{\"queryId\":" + jsonString(material.queryID) + ",\"smkId\":" + jsonString(material.keyID) + ",\"keySize\":" + jsonString(String(keyBytes * 8))
            + "}"
    }

    /// A new key and IV for a file, the file's key wrapped with the master key, and the metadata to store.
    static func newFileKey(_ material: SnowflakeFileEncryptionMaterial) throws -> (key: [UInt8], iv: [UInt8], metadata: SnowflakeFileEncryptionMetadata) {
        let master = try masterKey(material)
        let fileKey = try randomBytes(master.count)
        let iv = try randomBytes(kCCBlockSizeAES128)
        let wrapped = try ecb(encrypting: true, fileKey, key: master)
        let metadata = SnowflakeFileEncryptionMetadata(key: Data(wrapped).base64EncodedString(), iv: Data(iv).base64EncodedString(),
                                                       materialDescription: materialDescription(material, keyBytes: master.count))
        return (fileKey, iv, metadata)
    }

    /// The file's key and IV from its stored metadata, unwrapped with the master key.
    static func fileKey(_ metadata: SnowflakeFileEncryptionMetadata, material: SnowflakeFileEncryptionMaterial) throws -> (key: [UInt8], iv: [UInt8]) {
        let master = try masterKey(material)
        guard let wrapped = Data(base64Encoded: metadata.key), let iv = Data(base64Encoded: metadata.iv), iv.count == kCCBlockSizeAES128 else {
            throw SnowflakeFileTransferFailure("The file’s encryption details on the stage can’t be read.")
        }
        let key = try ecb(encrypting: false, Array(wrapped), key: master)
        guard [16, 24, 32].contains(key.count) else {
            throw SnowflakeFileTransferFailure("The file’s key couldn’t be unwrapped with the stage’s key.")
        }
        return (key, Array(iv))
    }

    /// AES in ECB mode with PKCS #7 padding, for wrapping a file's key.
    static func ecb(encrypting: Bool, _ input: [UInt8], key: [UInt8]) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        var moved = 0
        let status = CCCrypt(CCOperation(encrypting ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                             key, key.count, nil, input, input.count, &output, output.count, &moved)
        guard status == kCCSuccess else {
            throw SnowflakeFileTransferFailure(encrypting ? "PuggleDB couldn’t encrypt the file’s key." : "The file’s key couldn’t be unwrapped with the stage’s key.")
        }
        return Array(output.prefix(moved))
    }

    /// JSON's quoted string.
    static func jsonString(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if scalar.value < 0x20 {
                    result += String(format: "\\u%04x", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }

    /// The `encryptiondata` stored with a file in storage of the AZURE and GCS types: the wrapped key and the IV, as
    /// those stores' readers expect them. Its fields and values are the format's, kept as they are.
    static func encryptionData(_ metadata: SnowflakeFileEncryptionMetadata, agentAlgorithm: String) -> String {
        "{\"EncryptionMode\":\"FullBlob\",\"WrappedContentKey\":{\"KeyId\":\"symmKey1\",\"EncryptedKey\":" + jsonString(metadata.key)
            + ",\"Algorithm\":\"AES_CBC_256\"},\"EncryptionAgent\":{\"Protocol\":\"1.0\",\"EncryptionAlgorithm\":" + jsonString(agentAlgorithm)
            + "},\"ContentEncryptionIV\":" + jsonString(metadata.iv) + ",\"KeyWrappingMetadata\":{\"EncryptionLibrary\":\"Java 5.3.0\"}}"
    }

    /// The wrapped key and IV from an `encryptiondata` value, with the material description stored beside it; nil when
    /// it can't be read.
    static func metadata(encryptionData: String, materialDescription: String?) -> SnowflakeFileEncryptionMetadata? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(encryptionData.utf8)) as? [String: Any],
              let wrapped = object["WrappedContentKey"] as? [String: Any], let key = wrapped["EncryptedKey"] as? String,
              let iv = object["ContentEncryptionIV"] as? String else { return nil }
        return SnowflakeFileEncryptionMetadata(key: key, iv: iv, materialDescription: materialDescription ?? "")
    }
}

/// AES in CBC mode with PKCS #7 padding, a piece at a time, for files of any size.
final class SnowflakeFileCipher {
    private var cryptor: CCCryptorRef?

    init(encrypting: Bool, key: [UInt8], iv: [UInt8]) throws {
        let status = CCCryptorCreate(CCOperation(encrypting ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                     key, key.count, iv, &cryptor)
        guard status == kCCSuccess, cryptor != nil else {
            throw SnowflakeFileTransferFailure(encrypting ? "PuggleDB couldn’t start encrypting the file." : "PuggleDB couldn’t start decrypting the file.")
        }
    }

    deinit {
        if let cryptor { CCCryptorRelease(cryptor) }
    }

    /// Encrypts or decrypts a piece; what comes out may be shorter or longer by up to a block.
    func update(_ data: Data) throws -> Data {
        guard !data.isEmpty else { return Data() }
        var output = [UInt8](repeating: 0, count: CCCryptorGetOutputLength(cryptor, data.count, false))
        var moved = 0
        let status = data.withUnsafeBytes { input in
            CCCryptorUpdate(cryptor, input.baseAddress, data.count, &output, output.count, &moved)
        }
        guard status == kCCSuccess else { throw SnowflakeFileTransferFailure("The file couldn’t be encrypted or decrypted (error \(status)).") }
        return Data(output.prefix(moved))
    }

    /// The last block, with its padding added or checked and taken off.
    func finish() throws -> Data {
        var output = [UInt8](repeating: 0, count: CCCryptorGetOutputLength(cryptor, 0, true))
        var moved = 0
        let status = CCCryptorFinal(cryptor, &output, output.count, &moved)
        guard status == kCCSuccess else {
            throw SnowflakeFileTransferFailure("The file couldn’t be decrypted with its key: it may be damaged, or not encrypted the way its details say.")
        }
        return Data(output.prefix(moved))
    }
}

/// AES-GCM for files and their keys: each with a 12-byte IV, a 16-byte tag after the encrypted bytes, and no added data
/// unless given. Snowflake's replies don't yet say when a stage wants it, so PuggleDB keeps CBC for every transfer; this
/// is the form ready for when they do.
enum SnowflakeFileGCM {
    struct Metadata: Sendable, Hashable {
        /// The file's key, encrypted with the master key, in base64.
        var key: String
        var keyIV: String
        var dataIV: String
        var keyAAD: String
        var dataAAD: String
        var materialDescription: String
    }

    static let ivLength = 12

    /// Encrypts a file's bytes with a new key of its own, and that key with the master key.
    static func encrypt(_ data: Data, material: SnowflakeFileEncryptionMaterial, keyAAD: Data = Data(), dataAAD: Data = Data()) throws -> (Data, Metadata) {
        let master = try SnowflakeFileEncryption.masterKey(material)
        let fileKey = try SnowflakeFileEncryption.randomBytes(master.count)
        let keyIV = try SnowflakeFileEncryption.randomBytes(ivLength)
        let dataIV = try SnowflakeFileEncryption.randomBytes(ivLength)
        let wrapped = try seal(Data(fileKey), key: master, iv: keyIV, aad: keyAAD)
        let encrypted = try seal(data, key: fileKey, iv: dataIV, aad: dataAAD)
        let metadata = Metadata(key: wrapped.base64EncodedString(), keyIV: Data(keyIV).base64EncodedString(), dataIV: Data(dataIV).base64EncodedString(),
                                keyAAD: keyAAD.base64EncodedString(), dataAAD: dataAAD.base64EncodedString(),
                                materialDescription: SnowflakeFileEncryption.materialDescription(material, keyBytes: master.count))
        return (encrypted, metadata)
    }

    /// Decrypts a file's bytes, checking their tag and the key's.
    static func decrypt(_ data: Data, metadata: Metadata, material: SnowflakeFileEncryptionMaterial) throws -> Data {
        let master = try SnowflakeFileEncryption.masterKey(material)
        guard let wrapped = Data(base64Encoded: metadata.key), let keyIV = Data(base64Encoded: metadata.keyIV),
              let dataIV = Data(base64Encoded: metadata.dataIV), let keyAAD = Data(base64Encoded: metadata.keyAAD),
              let dataAAD = Data(base64Encoded: metadata.dataAAD) else {
            throw SnowflakeFileTransferFailure("The file’s encryption details on the stage can’t be read.")
        }
        let fileKey = try open(wrapped, key: master, iv: Array(keyIV), aad: keyAAD)
        return try open(data, key: Array(fileKey), iv: Array(dataIV), aad: dataAAD)
    }

    /// Encrypted bytes followed by their tag.
    static func seal(_ data: Data, key: [UInt8], iv: [UInt8], aad: Data) throws -> Data {
        do {
            let box = try AES.GCM.seal(data, using: SymmetricKey(data: key), nonce: try AES.GCM.Nonce(data: iv), authenticating: aad)
            return box.ciphertext + box.tag
        } catch {
            throw SnowflakeFileTransferFailure("PuggleDB couldn’t encrypt the file.")
        }
    }

    static func open(_ data: Data, key: [UInt8], iv: [UInt8], aad: Data) throws -> Data {
        guard data.count >= 16 else { throw SnowflakeFileTransferFailure("The encrypted file is too short to have its tag.") }
        do {
            let box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: iv), ciphertext: data.dropLast(16), tag: data.suffix(16))
            return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
        } catch {
            throw SnowflakeFileTransferFailure("The file couldn’t be decrypted with its key: it was changed, or it isn’t what its details say.")
        }
    }
}
