import Foundation
import Testing
@testable import PuggleDBKit

private typealias Support = RedshiftSignInTestSupport

@Suite("Redshift SAML responses")
struct RedshiftSAMLResponseTests {
    static let dbUser = RedshiftSAMLResponse.dbUserAttribute
    static let dbGroups = RedshiftSAMLResponse.dbGroupsAttribute

    @Test("A response gives its roles in order, either way round, its DbUser, AutoCreate and DbGroups, and is handed on as posted: catches a provider ARN taken for the role")
    func attributes() throws {
        let posted = Support.samlResponse(roles: [Support.analyst, Support.admin], providerFirst: true,
                                          attributes: [Self.dbUser: ["alice"], RedshiftSAMLResponse.autoCreateAttribute: ["true"],
                                                       Self.dbGroups: ["Analysts", "readers"], RedshiftSAMLResponse.forceLowercaseAttribute: ["1"],
                                                       RedshiftSAMLResponse.allowDbUserOverrideAttribute: ["false"]])
        let response = try RedshiftSAMLResponse(posted: "\n" + posted + " ")
        #expect(response.roles == [Support.analyst, Support.admin])
        #expect(response.encoded == posted)
        #expect(response.dbUser == "alice" && response.autoCreate == true && response.dbGroups == ["Analysts", "readers"])
        #expect(response.forceLowercase == true && response.allowsDbUserOverride == false)
        #expect(Support.admin.name == "Admin" && Support.admin.account == "123456789012")
    }

    @Test("Without DbUser the role session's name is the user; groups in one value with commas are split; a role offered twice counts once: catches a user-less sign-in")
    func fallbacks() throws {
        let posted = Support.samlResponse(roles: [Support.analyst, Support.analyst],
                                          attributes: [RedshiftSAMLResponse.roleSessionNameAttribute: ["bob@example.test"], Self.dbGroups: ["sales, ops ,"]])
        let response = try RedshiftSAMLResponse(posted: posted)
        #expect(response.roles == [Support.analyst])
        #expect(response.dbUser == "bob@example.test" && response.dbGroups == ["sales", "ops"] && response.autoCreate == nil)
    }

    @Test("A failed sign-in says the identity provider's codes and words; an encrypted assertion, no role, or what isn't a SAML response each say what to do: catches a refusal read as a response with no roles")
    func refusals() throws {
        let failed = Support.samlResponse(status: "urn:oasis:names:tc:SAML:2.0:status:Responder", statusMessage: "User is locked out")
        let refusal = try #require(throws: RedshiftSignInError.self) { try RedshiftSAMLResponse(posted: failed) }
        #expect(refusal.reason == .refused && refusal.message.contains("Responder, AuthnFailed"))
        #expect(refusal.detail == "The identity provider said: User is locked out")

        let encrypted = try #require(throws: RedshiftSignInError.self) { try RedshiftSAMLResponse(posted: Support.samlResponse(encrypted: true)) }
        #expect(encrypted.reason == .configuration && encrypted.message.contains("encrypted"))

        let roleless = try #require(throws: RedshiftSignInError.self) { try RedshiftSAMLResponse(posted: Support.samlResponse(roles: [])) }
        #expect(roleless.reason == .configuration && roleless.message.contains("https://aws.amazon.com/SAML/Attributes/Role"))

        for junk in ["not base64 at all!", Data("<html><body>Sign in</body></html>".utf8).base64EncodedString(),
                     Data("<!DOCTYPE r [<!ENTITY x \"y\">]><Response/>".utf8).base64EncodedString()] {
            let error = try #require(throws: RedshiftSignInError.self) { try RedshiftSAMLResponse(posted: junk) }
            #expect(error.reason == .invalidReply)
        }
    }

    @Test("Role values pair a role with a SAML provider in either order and skip anything else: catches a value with two roles accepted")
    func roleValues() {
        let role = "arn:aws:iam::123456789012:role/Analyst"
        let provider = "arn:aws:iam::123456789012:saml-provider/PuggleIdP"
        #expect(RedshiftSAMLResponse.roles([role + "," + provider, " " + provider + " , " + role + " "]) == [Support.analyst])
        #expect(RedshiftSAMLResponse.roles([role + "," + role, provider, "", "a,b"]).isEmpty)
    }
}
