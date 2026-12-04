import Foundation

/// The Amazon RDS root certificate authorities built into PuggleDB (`rds-ca-rsa2048-g1`, `rds-ca-rsa4096-g1` and
/// `rds-ca-ecc384-g1` for each region, from AWS’s global bundle), which Aurora’s server certificates chain to. Only the
/// roots are trusted; the server sends its intermediate, so AWS’s certificate rotations need no update here.
///
/// The bundle of 2026-12-01 holds 108 such roots for 36 regions: the 34 `AWSRegion.commercial` lists, and me-west-1 and
/// sa-west-1, which AWS’s list of regions doesn’t have (on 2026-12-03). The RSA2048 roots are good until 2061 (2066 for
/// the newest regions), the others until 2121 (2126). The tests check each one’s subject, expiry date and SHA-256
/// fingerprint against the values read from AWS’s bundle when it was built in.
public enum AmazonRDSCertificates {
    /// The roots, one PEM certificate each, named by its common name ("Amazon RDS us-east-1 Root CA RSA2048 G1"), by
    /// region and then RSA2048, RSA4096 and ECC384.
    public static var roots: [CACertificate] { builtRoots }

    /// Every root in one PEM text, as AWS’s bundle file is: a connection that trusts the Amazon RDS roots can treat it
    /// like a CA certificate file the person chose.
    public static var bundle: CACertificate { builtBundle }

    /// The roots as Security framework certificates, read once, for a TLS check that trusts only them (anchor
    /// certificates). Nil only if the built-in text were damaged, which the tests rule out.
    static let certificateList: CertificateList? = try? CertificateList(pem: builtBundle.pem, fileName: builtBundle.fileName)

    /// `roots`, made once.
    private static let builtRoots: [CACertificate] = bundledRoots.map { CACertificate(fileName: $0.name, pem: $0.pem) }

    /// `bundle`, made once.
    private static let builtBundle = CACertificate(fileName: "Amazon RDS root certificate authorities",
                                                   pem: bundledRoots.map(\.pem).joined(separator: "\n") + "\n")
}
