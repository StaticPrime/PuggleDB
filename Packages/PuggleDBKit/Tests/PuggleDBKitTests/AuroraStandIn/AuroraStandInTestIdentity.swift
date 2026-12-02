import Foundation

/// The stand-in’s test identity, embedded so unit suites run without the live-test variables: the PKCS #12 file the
/// live runs use (`PUGGLEDB_LIVE_AURORA_IDENTITY`, password `puggledb`), whose certificate carries the nine fake
/// endpoint names and is issued by the PuggleDB Test CA, which the file holds too. Every name in it is fake and local.
enum AuroraStandInTestIdentity {
    static let password = "puggledb"

    /// The file’s bytes.
    static var pkcs12: Data { Data(base64Encoded: pkcs12Base64, options: .ignoreUnknownCharacters) ?? Data() }

    /// Writes the identity to a file of its own in the temporary folder, for configurations that take a path.
    static func file() throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-standin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("standin.p12")
        try pkcs12.write(to: url)
        return url.path
    }

    private static let pkcs12Base64 = """
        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
        M6zrROh5zRcCAggA
        """
}
