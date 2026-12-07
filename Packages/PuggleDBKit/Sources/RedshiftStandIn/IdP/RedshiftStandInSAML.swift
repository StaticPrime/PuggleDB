import AuroraStandIn
import Foundation

/// The SAML 2.0 responses the test SAML identity provider posts for its AWS app, as an identity provider set up for
/// Redshift sends them: the IAM roles it offers in AWS's Role attribute, the session name, and Redshift's DbUser, DbGroups
/// and AutoCreate attributes.
///
/// They aren't signed. The fake AWS endpoint's AssumeRoleWithSAML knows each one by its assertion's ID instead, so only
/// a response this provider issued, unexpired, is taken.
enum RedshiftStandInSAML {
    /// Where AWS takes SAML responses: the responses' `Destination` and their subject's `Recipient`.
    static let recipient = "https://signin.aws.amazon.com/saml"
    /// The audience AWS requires.
    static let audience = "urn:amazon:webservices"
    /// How long an assertion lasts: AWS takes one within five minutes of issue.
    static let assertionLifetime: TimeInterval = 300

    static let roleAttribute = "https://aws.amazon.com/SAML/Attributes/Role"
    static let roleSessionNameAttribute = "https://aws.amazon.com/SAML/Attributes/RoleSessionName"
    static let sessionDurationAttribute = "https://aws.amazon.com/SAML/Attributes/SessionDuration"
    static let dbUserAttribute = "https://redshift.amazon.com/SAML/Attributes/DbUser"
    static let dbGroupsAttribute = "https://redshift.amazon.com/SAML/Attributes/DbGroups"
    static let autoCreateAttribute = "https://redshift.amazon.com/SAML/Attributes/AutoCreate"

    private static let protocolNamespace = "urn:oasis:names:tc:SAML:2.0:protocol"
    private static let assertionNamespace = "urn:oasis:names:tc:SAML:2.0:assertion"

    /// A response signing `person` in, offering `roles` (role ARNs, each with `provider`), base64 as it's posted. Returns
    /// the response and its assertion's ID.
    static func response(for person: RedshiftStandInIdentityProviders.Person, roles: [String], provider: String, issuer: String,
                         at date: Date) -> (encoded: String, assertionID: String) {
        let assertionID = "_" + RedshiftStandInDigest.hex(RedshiftStandInDigest.randomBytes(16))
        let issued = RedshiftStandInAWSFormat.isoSeconds(date)
        let expires = RedshiftStandInAWSFormat.isoSeconds(date.addingTimeInterval(assertionLifetime))
        var attributes: [(name: String, values: [String])] = [
            (roleAttribute, roles.map { $0 + "," + provider }),
            (roleSessionNameAttribute, [person.userName]),
            (sessionDurationAttribute, ["3600"]),
            (dbUserAttribute, [person.databaseUser]),
            (autoCreateAttribute, [person.autoCreate ? "true" : "false"]),
        ]
        if !person.databaseGroups.isEmpty { attributes.append((dbGroupsAttribute, person.databaseGroups)) }
        let statements = attributes.map { attribute in
            "<saml2:Attribute Name=\"\(StandInXML.escape(attribute.name))\" NameFormat=\"urn:oasis:names:tc:SAML:2.0:attrname-format:uri\">"
                + attribute.values.map { "<saml2:AttributeValue>" + StandInXML.escape($0) + "</saml2:AttributeValue>" }.joined()
                + "</saml2:Attribute>"
        }.joined()
        let assertion = "<saml2:Assertion xmlns:saml2=\"\(assertionNamespace)\" ID=\"\(assertionID)\" IssueInstant=\"\(issued)\" Version=\"2.0\">"
            + "<saml2:Issuer>\(StandInXML.escape(issuer))</saml2:Issuer>"
            + "<saml2:Subject><saml2:NameID Format=\"urn:oasis:names:tc:SAML:2.0:nameid-format:persistent\">\(StandInXML.escape(person.userName))</saml2:NameID>"
            + "<saml2:SubjectConfirmation Method=\"urn:oasis:names:tc:SAML:2.0:cm:bearer\">"
            + "<saml2:SubjectConfirmationData NotOnOrAfter=\"\(expires)\" Recipient=\"\(recipient)\"/></saml2:SubjectConfirmation></saml2:Subject>"
            + "<saml2:Conditions NotBefore=\"\(issued)\" NotOnOrAfter=\"\(expires)\"><saml2:AudienceRestriction><saml2:Audience>\(audience)</saml2:Audience>"
            + "</saml2:AudienceRestriction></saml2:Conditions>"
            + "<saml2:AuthnStatement AuthnInstant=\"\(issued)\" SessionIndex=\"\(assertionID)\"><saml2:AuthnContext>"
            + "<saml2:AuthnContextClassRef>urn:oasis:names:tc:SAML:2.0:ac:classes:PasswordProtectedTransport</saml2:AuthnContextClassRef>"
            + "</saml2:AuthnContext></saml2:AuthnStatement>"
            + "<saml2:AttributeStatement>\(statements)</saml2:AttributeStatement></saml2:Assertion>"
        let document = envelope(issuer: issuer, at: date, status: "<saml2p:StatusCode Value=\"urn:oasis:names:tc:SAML:2.0:status:Success\"/>",
                                assertion: assertion)
        return (Data(document.utf8).base64EncodedString(), assertionID)
    }

    /// A response saying the sign-in failed (`Responder`, then `AuthnFailed`), with `message`, base64.
    static func refusal(_ message: String, issuer: String, at date: Date) -> String {
        let status = "<saml2p:StatusCode Value=\"urn:oasis:names:tc:SAML:2.0:status:Responder\">"
            + "<saml2p:StatusCode Value=\"urn:oasis:names:tc:SAML:2.0:status:AuthnFailed\"/></saml2p:StatusCode>"
            + "<saml2p:StatusMessage>\(StandInXML.escape(message))</saml2p:StatusMessage>"
        return Data(envelope(issuer: issuer, at: date, status: status, assertion: "").utf8).base64EncodedString()
    }

    /// The `<Response>` around a status and an assertion.
    private static func envelope(issuer: String, at date: Date, status: String, assertion: String) -> String {
        let id = "_" + RedshiftStandInDigest.hex(RedshiftStandInDigest.randomBytes(16))
        return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            + "<saml2p:Response xmlns:saml2p=\"\(protocolNamespace)\" Destination=\"\(recipient)\" ID=\"\(id)\" "
            + "IssueInstant=\"\(RedshiftStandInAWSFormat.isoSeconds(date))\" Version=\"2.0\">"
            + "<saml2:Issuer xmlns:saml2=\"\(assertionNamespace)\">\(StandInXML.escape(issuer))</saml2:Issuer>"
            + "<saml2p:Status>\(status)</saml2p:Status>" + assertion + "</saml2p:Response>"
    }

    /// The ID of the first assertion in a response as posted (base64); nil when it isn't a SAML response with one.
    static func assertionID(inEncoded encoded: String) -> String? {
        guard let data = Data(base64Encoded: encoded.trimmingCharacters(in: .whitespacesAndNewlines), options: .ignoreUnknownCharacters),
              !data.isEmpty, data.range(of: Data("<!DOCTYPE".utf8)) == nil, data.range(of: Data("<!doctype".utf8)) == nil else { return nil }
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        let finder = AssertionFinder()
        parser.delegate = finder
        parser.parse()
        return finder.isResponse ? finder.assertionID : nil
    }

    /// Finds the root's name and the first assertion's ID as the parser reads.
    private final class AssertionFinder: NSObject, XMLParserDelegate {
        var isResponse = false
        var assertionID: String?
        private var depth = 0

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
            if depth == 0 { isResponse = name == "Response" }
            if name == "Assertion", assertionID == nil { assertionID = attributes["ID"] }
            depth += 1
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            depth -= 1
        }
    }
}
