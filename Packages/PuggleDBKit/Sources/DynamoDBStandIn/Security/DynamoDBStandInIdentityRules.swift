import Foundation

/// The security area's rules for sign-in: AWS STS's AssumeRole checks (trust, external ID, MFA, session lengths and role
/// chaining) and IAM Identity Center's portal. AWS STS's errors are Query-protocol XML in STS's namespace; the portal's
/// are REST JSON with `x-amzn-ErrorType`.
extension DynamoDBStandInRules {
    /// AWS STS's XML namespace, in its errors and replies.
    package static let stsNamespace = "https://sts.amazonaws.com/doc/2011-06-15/"
    /// AWS STS's API version.
    package static let stsVersion = "2011-06-15"

    /// AssumeRole's API reference: parameters, their limits, and its errors.
    package static let assumeRolePage = "https://docs.aws.amazon.com/STS/latest/APIReference/API_AssumeRole.html"
    /// AWS STS's errors common to every action.
    package static let stsCommonErrorsPage = "https://docs.aws.amazon.com/STS/latest/APIReference/CommonErrors.html"
    /// IAM's terms page: role chaining limits a session to one hour.
    package static let roleTermsPage = "https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_terms-and-concepts.html"
    /// IAM's page on a role's maximum session duration.
    package static let roleSettingsPage = "https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_update-role-settings.html"
    /// IAM's page on MFA-protected API access.
    package static let mfaPage = "https://docs.aws.amazon.com/IAM/latest/UserGuide/id_credentials_mfa_configure-api-require.html"
    /// IAM's page on external IDs for third parties.
    package static let externalIDPage = "https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_common-scenarios_third-party.html"
    /// IAM's page on troubleshooting roles, with AssumeRole's refusal.
    package static let roleTroubleshootingPage = "https://docs.aws.amazon.com/IAM/latest/UserGuide/troubleshoot_roles.html"
    /// GetCallerIdentity's API reference.
    package static let callerIdentityPage = "https://docs.aws.amazon.com/STS/latest/APIReference/API_GetCallerIdentity.html"
    /// IAM Identity Center's portal API: ListAccounts, ListAccountRoles, GetRoleCredentials and Logout.
    package static let listAccountsPage = "https://docs.aws.amazon.com/singlesignon/latest/PortalAPIReference/API_ListAccounts.html"
    package static let listAccountRolesPage = "https://docs.aws.amazon.com/singlesignon/latest/PortalAPIReference/API_ListAccountRoles.html"
    package static let roleCredentialsPage = "https://docs.aws.amazon.com/singlesignon/latest/PortalAPIReference/API_GetRoleCredentials.html"
    package static let logoutPage = "https://docs.aws.amazon.com/singlesignon/latest/PortalAPIReference/API_Logout.html"
    /// IAM Identity Center's page on permission sets' session duration.
    package static let permissionSetDurationPage = "https://docs.aws.amazon.com/singlesignon/latest/userguide/howtosessionduration.html"

    /// The sign-in rules.
    package static let identityRules: [DynamoDBStandInRule] = [
        stsValidation, stsMissingParameter, assumeNotAuthorized, assumeExternalID, assumeMFARequired, assumeMFAIncomplete, assumeMFAInvalid, assumeChainedDuration,
        assumeMaxDuration, stsUnknownAction, callerIdentity, sessionAccount, portalUnauthorized, portalForbidden, portalInvalidRequest, portalLogout,
        portalSessionLength,
    ]

    /// A parameter outside AssumeRole's limits.
    package static let stsValidation = DynamoDBStandInRule(
        "sts.validation", sources: [assumeRolePage, stsCommonErrorsPage],
        summary: "AssumeRole's parameters are checked against the reference's limits (RoleSessionName 2–64 of [\\w+=,.@-], DurationSeconds 900–43200, "
            + "ExternalId 2–1224 of [\\w+=,.@:/-], SerialNumber 9–256 of [\\w+=/:,.@-], TokenCode six digits) before anything else.",
        code: "ValidationError", namespace: stsNamespace,
        message: "1 validation error detected: Value '{value}' at '{member}' failed to satisfy constraint: {constraint}", runSheet: "q29")

    /// A required parameter left out.
    package static let stsMissingParameter = DynamoDBStandInRule(
        "sts.missing-parameter", sources: [stsCommonErrorsPage, assumeRolePage],
        summary: "AssumeRole without RoleArn or RoleSessionName is refused with MissingParameter.",
        code: "MissingParameter", namespace: stsNamespace, message: "The request must contain the parameter {member}.", runSheet: "q29")

    /// A role that doesn't exist or doesn't trust the caller.
    package static let assumeNotAuthorized = DynamoDBStandInRule(
        "sts.assume.not-authorized", sources: [roleTroubleshootingPage, assumeRolePage],
        summary: "AssumeRole of a role the stand-in doesn't have is refused with AccessDenied, naming the caller and the role.",
        code: "AccessDenied", namespace: stsNamespace, status: 403,
        message: "User: {caller} is not authorized to perform: sts:AssumeRole on resource: {role}", runSheet: "q29")

    /// A role whose trust policy asks for an external ID.
    package static let assumeExternalID = DynamoDBStandInRule(
        "sts.assume.external-id", sources: [externalIDPage],
        summary: "A role whose trust policy names an external ID (sts:ExternalId) is refused as not authorized when ExternalId is missing or "
            + "different; a role without one ignores it.",
        code: "AccessDenied", namespace: stsNamespace, status: 403,
        message: "User: {caller} is not authorized to perform: sts:AssumeRole on resource: {role}", runSheet: "q29")

    /// A role whose trust policy asks for MFA.
    package static let assumeMFARequired = DynamoDBStandInRule(
        "sts.assume.mfa-required", sources: [mfaPage],
        summary: "A role whose trust policy asks for MFA (aws:MultiFactorAuthPresent) is refused as not authorized without SerialNumber and "
            + "TokenCode.",
        code: "AccessDenied", namespace: stsNamespace, status: 403,
        message: "User: {caller} is not authorized to perform: sts:AssumeRole on resource: {role}", runSheet: "q29")

    /// SerialNumber without TokenCode, or the reverse.
    package static let assumeMFAIncomplete = DynamoDBStandInRule(
        "sts.assume.mfa-incomplete", sources: [assumeRolePage],
        summary: "SerialNumber without TokenCode, or TokenCode without SerialNumber, is refused.",
        code: "AccessDenied", namespace: stsNamespace, status: 403,
        message: "MultiFactorAuthentication failed, must provide both MFA serial number and one time pass code.", runSheet: "q29")

    /// A code that isn't the device's, or was used already.
    package static let assumeMFAInvalid = DynamoDBStandInRule(
        "sts.assume.mfa-invalid", sources: [assumeRolePage, mfaPage],
        summary: "TokenCode must be the device's TOTP code (RFC 6238: SHA-1, 30 seconds, six digits) for now or the step either side, from a "
            + "serial number that is the test user's device, and a step's code is taken once; anything else is refused. Whether AWS takes a "
            + "code twice is undocumented.",
        code: "AccessDenied", namespace: stsNamespace, status: 403,
        message: "MultiFactorAuthentication failed with invalid MFA one time pass code.", runSheet: "q29")

    /// A role session assuming a role for more than an hour.
    package static let assumeChainedDuration = DynamoDBStandInRule(
        "sts.assume.chained-duration", sources: [roleTermsPage],
        summary: "AssumeRole signed with a role session's keys is role chaining, which limits the new session to an hour: a DurationSeconds over "
            + "3600 is refused, whatever the role's maximum.",
        code: "ValidationError", namespace: stsNamespace,
        message: "The requested DurationSeconds exceeds the 1 hour session limit for roles assumed by role chaining.", runSheet: "q29")

    /// A session longer than the role allows.
    package static let assumeMaxDuration = DynamoDBStandInRule(
        "sts.assume.max-duration", sources: [roleSettingsPage, assumeRolePage],
        summary: "A DurationSeconds over the role's MaxSessionDuration (one hour unless the role says up to twelve) is refused.",
        code: "ValidationError", namespace: stsNamespace,
        message: "The requested DurationSeconds exceeds the MaxSessionDuration set for this role.", runSheet: "q29")

    /// An AWS STS action the stand-in doesn't play.
    package static let stsUnknownAction = DynamoDBStandInRule(
        "sts.unknown-action", sources: [stsCommonErrorsPage],
        summary: "An AWS STS action besides GetCallerIdentity, AssumeRole, AssumeRoleWithSAML and AssumeRoleWithWebIdentity is refused in the "
            + "stand-in's own words.",
        code: "InvalidAction", namespace: stsNamespace, message: "The local DynamoDB stand-in doesn't answer sts:{action}.")

    /// GetCallerIdentity.
    package static let callerIdentity = DynamoDBStandInRule(
        "sts.caller-identity", sources: [callerIdentityPage],
        summary: "GetCallerIdentity names the account, ARN and user ID of whoever signed: an account's IAM user (AIDA…), or a role session "
            + "(AROA…:<session name>) in the role's own account.",
        isDocumentedText: true)

    /// Which account a role session's requests reach.
    package static let sessionAccount = DynamoDBStandInRule(
        "identity.session-account", sources: [roleTermsPage],
        summary: "A role session's requests reach the tables of the role's account, so a session of the second account's role works on that "
            + "account's tables; SAML, OpenID Connect and the embedded Redshift endpoint's own sessions belong to the first account.",
        isDocumentedText: true)

    /// A portal call without a live access token.
    package static let portalUnauthorized = DynamoDBStandInRule(
        "portal.unauthorized", sources: [listAccountsPage, roleCredentialsPage],
        summary: "The portal's calls need x-amz-sso_bearer_token with an IAM Identity Center access token that hasn't expired or signed out; "
            + "anything else is UnauthorizedException (401).",
        code: "UnauthorizedException", status: 401, message: "Session token not found or invalid", runSheet: "q30")

    /// An account or permission set the person isn't assigned.
    package static let portalForbidden = DynamoDBStandInRule(
        "portal.forbidden", sources: [listAccountRolesPage, roleCredentialsPage],
        summary: "ListAccountRoles of an account the person isn't assigned, and GetRoleCredentials of a permission set they don't have there, "
            + "are refused with ForbiddenException (403), which PuggleDB reads as not assigned.",
        code: "ForbiddenException", status: 403, message: "No access", runSheet: "q30")

    /// A missing or out-of-range parameter.
    package static let portalInvalidRequest = DynamoDBStandInRule(
        "portal.invalid-request", sources: [listAccountsPage, listAccountRolesPage],
        summary: "A missing account_id or role_name, a max_result outside 1–100, or a next_token the portal didn't give is "
            + "InvalidRequestException (400).",
        code: "InvalidRequestException", message: "{problem}", runSheet: "q30")

    /// Logout.
    package static let portalLogout = DynamoDBStandInRule(
        "portal.logout", sources: [logoutPage],
        summary: "Logout ends the access token's portal session, so the portal refuses it from then on; role sessions already given out run on.",
        isDocumentedText: true)

    /// How long the portal's role credentials last.
    package static let portalSessionLength = DynamoDBStandInRule(
        "portal.session-length", sources: [permissionSetDurationPage, roleCredentialsPage],
        summary: "GetRoleCredentials gives keys for the permission set's session duration, one hour by default; `expiration` is in "
            + "milliseconds since 1970 (the page doesn't say the unit).",
        runSheet: "q30")
}
