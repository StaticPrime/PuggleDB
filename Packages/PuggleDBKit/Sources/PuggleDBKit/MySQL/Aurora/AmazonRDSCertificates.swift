import Foundation

/// The Amazon RDS root certificate authorities built into PuggleDB (`rds-ca-rsa2048-g1`, `rds-ca-rsa4096-g1` and
/// `rds-ca-ecc384-g1` for each commercial region, from AWS’s global bundle), which Aurora’s server certificates chain to.
/// Only the roots are trusted; the server sends its intermediate, so AWS’s certificate rotations need no update here.
public enum AmazonRDSCertificates {
    /// The roots, as PEM certificates, each checked against its published fingerprint.
    public static var roots: [CACertificate] {
        fatalError("AmazonRDSCertificates isn't built yet")
    }
}
