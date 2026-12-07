import Foundation

/// What PuggleDB reads in an identity provider's SAML response before handing it to AWS STS as it came: the IAM roles it
/// offers, and the Redshift attributes that say who signs in to the database and which groups they join. The response's
/// signature isn't checked here; AWS STS checks it (AssumeRoleWithSAML) before anything it says is used.
///
/// The attributes (AWS's names for them):
/// - `https://aws.amazon.com/SAML/Attributes/Role`: one value per role, `role ARN,provider ARN` in either order;
/// - `https://aws.amazon.com/SAML/Attributes/RoleSessionName`: the database user when there's no DbUser;
/// - `https://redshift.amazon.com/SAML/Attributes/DbUser`, `…/AutoCreate`, `…/DbGroups` (one value per group),
///   `…/ForceLowercase` and `…/AllowDbUserOverride`.
struct RedshiftSAMLResponse: Hashable, Sendable {
    /// The response as the identity provider posted it, base64: what AssumeRoleWithSAML takes.
    var encoded: String
    /// The roles it offers, in its order, each once.
    var roles: [RedshiftSAMLRole]
    /// The database user it names (DbUser, else RoleSessionName).
    var dbUser: String?
    /// Whether it says to create the database user when it doesn't exist.
    var autoCreate: Bool?
    /// The database groups it names.
    var dbGroups: [String]
    /// Whether it says to lowercase the groups.
    var forceLowercase: Bool?
    /// Whether it says its database user wins over the connection's.
    var allowsDbUserOverride: Bool?

    static let roleAttribute = "https://aws.amazon.com/SAML/Attributes/Role"
    static let roleSessionNameAttribute = "https://aws.amazon.com/SAML/Attributes/RoleSessionName"
    static let dbUserAttribute = "https://redshift.amazon.com/SAML/Attributes/DbUser"
    static let autoCreateAttribute = "https://redshift.amazon.com/SAML/Attributes/AutoCreate"
    static let dbGroupsAttribute = "https://redshift.amazon.com/SAML/Attributes/DbGroups"
    static let forceLowercaseAttribute = "https://redshift.amazon.com/SAML/Attributes/ForceLowercase"
    static let allowDbUserOverrideAttribute = "https://redshift.amazon.com/SAML/Attributes/AllowDbUserOverride"
    /// The status of a response whose sign-in worked.
    static let successStatus = "urn:oasis:names:tc:SAML:2.0:status:Success"

    /// Reads a SAMLResponse as posted. Throws `RedshiftSignInError` with a sentence when it isn't a SAML response, when
    /// the identity provider says the sign-in failed, when its assertion is encrypted, and when it offers no role.
    init(posted text: String) throws {
        let encoded = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), !data.isEmpty else {
            throw RedshiftSignInError(.invalidReply, "The identity provider’s answer isn’t a SAML response PuggleDB can read: it isn’t base64.")
        }
        // A SAML response never declares a document type; refusing one keeps entity tricks out of the parser.
        if data.range(of: Data("<!DOCTYPE".utf8)) != nil || data.range(of: Data("<!doctype".utf8)) != nil {
            throw RedshiftSignInError(.invalidReply, "The identity provider’s answer isn’t a SAML response PuggleDB can read: it declares a document type.")
        }
        guard let root = RedshiftSAMLElement.parse(data), root.name == "Response" else {
            throw RedshiftSignInError(.invalidReply, "The identity provider’s answer isn’t a SAML response PuggleDB can read.")
        }
        try self.init(encoded: encoded, root: root)
    }

    private init(encoded: String, root: RedshiftSAMLElement) throws {
        self.encoded = encoded
        let statusCodes = root.child("Status").map(Self.statusCodes) ?? []
        if let status = statusCodes.first, status != Self.successStatus {
            let message = root.child("Status")?.child("StatusMessage").map { Self.text(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : $0 }
            let codes = statusCodes.map { $0.split(separator: ":").last.map(String.init) ?? $0 }.joined(separator: ", ")
            throw RedshiftSignInError(.refused, "The identity provider didn’t sign you in (\(codes)).",
                                      detail: message.map { "The identity provider said: " + $0 })
        }
        let assertions = root.children.filter { $0.name == "Assertion" }
        guard !assertions.isEmpty else {
            if root.children.contains(where: { $0.name == "EncryptedAssertion" }) {
                throw RedshiftSignInError(.configuration, "The identity provider encrypted its SAML assertion, so PuggleDB can’t read the IAM roles in it. Ask its administrator to send the assertion for the AWS app unencrypted.")
            }
            throw RedshiftSignInError(.invalidReply, "The identity provider’s SAML response has no assertion in it.")
        }
        var attributes: [String: [String]] = [:]
        for assertion in assertions {
            for statement in assertion.children where statement.name == "AttributeStatement" {
                for attribute in statement.children where attribute.name == "Attribute" {
                    guard let name = attribute.attributes["Name"] else { continue }
                    let values = attribute.children.filter { $0.name == "AttributeValue" }.map { Self.text(of: $0) }
                    attributes[name, default: []].append(contentsOf: values)
                }
            }
        }
        roles = Self.roles(attributes[Self.roleAttribute] ?? [])
        guard !roles.isEmpty else {
            throw RedshiftSignInError(.configuration, "The identity provider’s SAML response offers no IAM role to sign in with. Its AWS app must send the Role attribute (https://aws.amazon.com/SAML/Attributes/Role) with the role’s ARN and IAM’s SAML provider’s ARN.")
        }
        func first(_ name: String) -> String? {
            attributes[name]?.lazy.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        }
        func flag(_ name: String) -> Bool? {
            first(name).map { $0.lowercased() == "true" || $0 == "1" }
        }
        dbUser = first(Self.dbUserAttribute) ?? first(Self.roleSessionNameAttribute)
        autoCreate = flag(Self.autoCreateAttribute)
        // One value per group, though some identity providers send them in one value with commas.
        dbGroups = (attributes[Self.dbGroupsAttribute] ?? []).flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        forceLowercase = flag(Self.forceLowercaseAttribute)
        allowsDbUserOverride = flag(Self.allowDbUserOverrideAttribute)
    }

    /// The status codes, the outer one first, then those nested in it.
    private static func statusCodes(_ status: RedshiftSAMLElement) -> [String] {
        var codes: [String] = []
        var next = status.child("StatusCode")
        while let code = next {
            if let value = code.attributes["Value"] { codes.append(value) }
            next = code.child("StatusCode")
        }
        return codes
    }

    /// An attribute value's text, nested elements' included.
    private static func text(of element: RedshiftSAMLElement) -> String {
        element.children.isEmpty ? element.text : element.text + element.children.map(text(of:)).joined()
    }

    /// The roles in the Role attribute's values: each holds a role's ARN and a SAML provider's ARN, comma-separated, in
    /// either order. Values without both are left out.
    static func roles(_ values: [String]) -> [RedshiftSAMLRole] {
        var roles: [RedshiftSAMLRole] = []
        for value in values {
            var role: String?
            var provider: String?
            for part in value.split(separator: ",") {
                let arn = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if isSAMLProviderARN(arn) { provider = arn } else if isRoleARN(arn) { role = arn }
            }
            guard let role, let provider, !roles.contains(where: { $0.roleARN == role }) else { continue }
            roles.append(RedshiftSAMLRole(roleARN: role, principalARN: provider))
        }
        return roles
    }

    /// `arn:aws[-partition]:iam::<account>:role/<path and name>`.
    static func isRoleARN(_ text: String) -> Bool {
        iamARN(text, resource: "role/")
    }

    /// `arn:aws[-partition]:iam::<account>:saml-provider/<name>`.
    static func isSAMLProviderARN(_ text: String) -> Bool {
        iamARN(text, resource: "saml-provider/")
    }

    /// Whether `text` is an IAM ARN in any AWS partition whose resource starts with `resource` and has a name after it.
    private static func iamARN(_ text: String, resource: String) -> Bool {
        let parts = text.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
        guard parts.count == 6, parts[0] == "arn", parts[1] == "aws" || parts[1].hasPrefix("aws-"), parts[2] == "iam", parts[3].isEmpty,
              parts[4].allSatisfy(\.isNumber), parts[5].hasPrefix(resource), parts[5].count > resource.count,
              !text.contains(where: \.isWhitespace) else { return false }
        return parts[1].dropFirst(3).allSatisfy { $0 == "-" || ("a"..."z").contains($0) }
    }
}

/// An element of a SAML response as `XMLParser` reads it: its name without a namespace prefix, its attributes, its own
/// text and its child elements.
struct RedshiftSAMLElement: Hashable, Sendable {
    var name: String
    var attributes: [String: String] = [:]
    var text = ""
    var children: [RedshiftSAMLElement] = []

    /// The first child named `name`.
    func child(_ name: String) -> RedshiftSAMLElement? {
        children.first { $0.name == name }
    }

    /// The document's root element; nil when `data` isn't well-formed XML. External entities are never fetched.
    static func parse(_ data: Data) -> RedshiftSAMLElement? {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        let builder = Builder()
        parser.delegate = builder
        guard parser.parse() else { return nil }
        return builder.root
    }

    /// Builds the element tree as the parser reads it.
    private final class Builder: NSObject, XMLParserDelegate {
        /// The document's root, once its end tag is read.
        var root: RedshiftSAMLElement?
        /// The elements open now, the innermost last.
        private var stack: [RedshiftSAMLElement] = []

        /// Opens an element, its name and its attributes' names without namespace prefixes.
        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            var plain: [String: String] = [:]
            for (name, value) in attributes {
                plain[Self.local(name)] = value
            }
            stack.append(RedshiftSAMLElement(name: Self.local(elementName), attributes: plain))
        }

        /// Adds text to the innermost open element.
        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard !stack.isEmpty else { return }
            stack[stack.count - 1].text += string
        }

        /// Adds a CDATA section's text to the innermost open element.
        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard !stack.isEmpty else { return }
            stack[stack.count - 1].text += String(decoding: CDATABlock, as: UTF8.self)
        }

        /// Closes the innermost element, adding it to its parent (or making it the root).
        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            guard let element = stack.popLast() else { return }
            if stack.isEmpty {
                root = element
            } else {
                stack[stack.count - 1].children.append(element)
            }
        }

        /// "Attribute" from "saml2:Attribute".
        private static func local(_ name: String) -> String {
            name.split(separator: ":").last.map(String.init) ?? name
        }
    }
}
