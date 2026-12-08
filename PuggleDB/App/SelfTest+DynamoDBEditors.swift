#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// Amazon DynamoDB's part of the editor checks (SelfTest+ConnectionEditors.swift), with no AWS and a keychain of the
/// self-test's own: the New Connection tile; which strings a paste or a link takes to DynamoDB's editor and which stay
/// another kind's; the paste page; the access key ID field taking pasted `export AWS_…` lines; each source of AWS keys
/// saving its own secrets, read back when edited, with a sign-in's refresh token kept only while its source still signs
/// in at the same place; what the editor asks for, and on which tab; links, and a link handed to the copy an update
/// opens; Choose Cluster… on the made-up account's DAX clusters; and Test Connection on the made-up account, step by
/// step, an IAM role with an MFA device asking for its code. Check names start with "editors: dynamodb".
extension SelfTest {
    static func checkDynamoDBEditors(app: AppModel) async {
        checkDynamoDBEditorTile(app: app)
        checkDynamoDBEditorStringKinds()
        checkDynamoDBEditorPastePage(app: app)
        checkDynamoDBEditorPastedKeys(app: app)
        await checkDynamoDBEditorSecrets(app: app)
        checkDynamoDBEditorValidation(app: app)
        await checkDynamoDBEditorLinks(app: app)
        await checkDynamoDBEditorClusterChooser(app: app)
        await checkDynamoDBEditorTest(app: app)
        await checkDynamoDBSignIn(app: app)
    }

    /// The made-up environment's AWS keys, so the AWS tab offers them; never the Mac's.
    static let dynamoDBEditorEnvironment = ["AWS_ACCESS_KEY_ID": "AKIAPUGGLEDBEDITOR01", "AWS_SECRET_ACCESS_KEY": "PuggleDBEditorTestSecretAccessKey000001"]

    /// A new connection's editor on the made-up account, with an AWS folder and an environment of the self-test's own.
    static func dynamoDBEditor(app: AppModel, draft: DynamoDBConnectionDraft = DynamoDBConnectionDraft(), isNew: Bool = true) -> DynamoDBConnectionEditorState {
        DynamoDBConnectionEditorState(app: app, draft: draft, isNew: isNew, connector: SampleDynamoDB.signInConnector(),
                                      environment: dynamoDBEditorEnvironment,
                                      awsFolder: RedshiftConnectionAWSFolder(defaults: DebugLaunchOptions.sampleDefaults))
    }

    // MARK: The tile and the strings

    private static func checkDynamoDBEditorTile(app: AppModel) {
        let state = ConnectionManagerState(app: app)
        state.choose(.dynamoDB)
        let pastePage = if case .pasteOrManual(.dynamoDB) = state.page { true } else { false }
        check("editors: dynamodb: Amazon DynamoDB’s tile in New Connection opens the page to paste a connection string or set one up by hand",
              DatabaseKind.dynamoDB.isSupported && pastePage, "\(state.page)")
    }

    /// Which editor a pasted string or a link goes to: DynamoDB's for its own forms, the other kinds' as before.
    private static func checkDynamoDBEditorStringKinds() {
        let expected: [(text: String, kind: DatabaseKind?)] = [
            ("dynamodb://us-east-1?profile=analytics", .dynamoDB),
            ("https://dynamodb.us-west-2.amazonaws.com", .dynamoDB),
            ("dynamodb-fips.us-gov-west-1.amazonaws.com", .dynamoDB),
            ("daxs://orders-dax.abc123.dax-clusters.us-west-2.amazonaws.com", .dynamoDB),
            ("arn:aws:dynamodb:us-west-2:123456789012:table/orders", .dynamoDB),
            ("export AWS_ACCESS_KEY_ID=AKIAPUGGLEDBEDITOR01\nexport AWS_SECRET_ACCESS_KEY=pasted-s3cret", .dynamoDB),
            ("redshift://awsuser@examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com/dev", .redshift),
            ("postgresql://pug@db.pugshop.example/shop", .postgreSQL),
            ("mongodb://db.pugshop.example:27017", .mongoDB),
            ("https://pugshop.snowflakecomputing.com", .snowflake),
            ("arn:aws:s3:::pugshop-exports", nil),
        ]
        let wrong = expected.filter { ConnectionManagerState.kind(ofConnectionString: $0.text) != $0.kind }
            .map { "\($0.text) → \(ConnectionManagerState.kind(ofConnectionString: $0.text).map(\.rawValue) ?? "none")" }
        check("editors: dynamodb: dynamodb:// links, endpoints, DAX endpoints, table ARNs and exported keys go to DynamoDB’s editor; other kinds’ strings stay theirs",
              wrong.isEmpty, wrong.joined(separator: "; "))
    }

    /// The paste page: each form fills in the editor; another kind's string is named; By Hand opens a blank editor.
    private static func checkDynamoDBEditorPastePage(app: AppModel) {
        let state = ConnectionManagerState(app: app)
        let forms: [(text: String, filled: (DynamoDBConnectionDraft) -> Bool)] = [
            ("dynamodb://eu-west-1?profile=analytics", { draft in
                draft.profile.deployment == .aws && draft.profile.region == "eu-west-1" && draft.keys == .profile && draft.awsProfileName == "analytics"
            }),
            ("http://localhost:8000", { draft in
                draft.profile.deployment == .local && draft.profile.effectiveEndpointURL?.absoluteString == "http://localhost:8000"
            }),
            ("daxs://orders-dax.abc123.dax-clusters.us-west-2.amazonaws.com", { draft in
                draft.profile.deployment == .dax && draft.dax.usesTLS && draft.profile.region == "us-west-2"
                    && draft.dax.clusterEndpoint.contains("orders-dax.abc123.dax-clusters.us-west-2.amazonaws.com")
            }),
            ("arn:aws:dynamodb:us-west-2:123456789012:table/orders", { draft in draft.profile.deployment == .aws && draft.profile.region == "us-west-2" }),
        ]
        var wrong: [String] = []
        for form in forms {
            state.choose(.dynamoDB)
            state.usesPastedString = true
            state.pastedString = form.text
            state.continueFromPaste(.dynamoDB)
            if case .dynamoDBEditor(let editor) = state.page {
                if !editor.isNew || !form.filled(editor.draft) { wrong.append("\(form.text): \(editor.draft.connectionString)") }
                editor.close()
            } else {
                wrong.append("\(form.text): \(state.pasteProblem ?? "no editor")")
            }
        }
        check("editors: dynamodb: the paste page fills in DynamoDB’s editor from a link, DynamoDB local’s address, a DAX endpoint and a table’s ARN",
              wrong.isEmpty, wrong.joined(separator: "; "))

        state.choose(.dynamoDB)
        state.usesPastedString = true
        state.pastedString = "mongodb://db.pugshop.example:27017"
        state.continueFromPaste(.dynamoDB)
        let other = state.pasteProblem ?? ""
        state.pastedString = "orders table please"
        state.continueFromPaste(.dynamoDB)
        let unread = state.pasteProblem ?? ""
        let stayed = if case .pasteOrManual(.dynamoDB) = state.page { true } else { false }
        state.usesPastedString = false
        state.continueFromPaste(.dynamoDB)
        var blank = false
        if case .dynamoDBEditor(let editor) = state.page {
            blank = editor.isNew && editor.draft.profile.deployment == .aws && editor.draft.keys == .accessKey && editor.draft.accessKeyID.isEmpty
                && !editor.draft.takesRole && editor.problem == nil
            editor.close()
        }
        check("editors: dynamodb: the paste page names another kind’s string, says what it reads for text it can’t, and By Hand opens a blank editor",
              stayed && other == "That’s a MongoDB connection string. To use it, go Back and choose MongoDB."
                  && unread.hasPrefix("That isn’t an Amazon DynamoDB connection string.") && blank, "\(other) | \(unread)")
    }

    /// `export AWS_…` lines pasted into the access key ID field fill in the key, its secret and session token, and the
    /// region; the expiry they name is shown.
    private static func checkDynamoDBEditorPastedKeys(app: AppModel) {
        let editor = dynamoDBEditor(app: app)
        editor.draft.profile.deployment = .customEndpoint
        editor.draft.profile.endpointURL = "https://vpce-0abc123-xyz.dynamodb.us-west-2.vpce.amazonaws.com"
        editor.draft.profile.region = "us-west-2"
        let expiry = Date().addingTimeInterval(3600)
        let lines = """
            export AWS_ACCESS_KEY_ID=ASIAPUGGLEDBPASTED01
            export AWS_SECRET_ACCESS_KEY=pasted-s3cret
            export AWS_SESSION_TOKEN=pasted-session-token
            export AWS_CREDENTIAL_EXPIRATION=\(ISO8601DateFormatter().string(from: expiry))
            """
        editor.accessKeyID.wrappedValue = lines
        let draft = editor.draft
        let typed = dynamoDBEditor(app: app)
        typed.accessKeyID.wrappedValue = "AKIAPUGGLEDBTYPED001"
        check("editors: dynamodb: export AWS_… lines pasted into the access key ID fill in the key, its secret and session token, and when they expire, "
              + "leaving where requests go as it was",
              draft.profile.deployment == .customEndpoint && draft.profile.endpointURL.hasPrefix("https://vpce-0abc123-xyz") && draft.profile.region == "us-west-2"
                  && draft.keys == .accessKey && draft.accessKeyID == "ASIAPUGGLEDBPASTED01" && draft.awsSecretAccessKey == "pasted-s3cret"
                  && draft.awsSessionToken == "pasted-session-token" && draft.pastedExpiration.map { abs($0.timeIntervalSince(expiry)) < 2 } == true
                  && typed.draft.accessKeyID == "AKIAPUGGLEDBTYPED001",
              "\(draft.accessKeyID) \(draft.awsSessionToken.isEmpty ? "no token" : "token") \(String(describing: draft.pastedExpiration))")
        editor.close()
        typed.close()
    }

    // MARK: Secrets

    private static func dynamoDBSecretKinds(_ secrets: ConnectionSecrets) -> String {
        let kinds = SecretKind.allCases.filter { secrets[$0] != nil }.map(\.rawValue)
        return kinds.isEmpty ? "none" : kinds.joined(separator: ", ")
    }

    /// An editor of a saved connection in an app of its own, whose keychain is `store`.
    private static func dynamoDBEditor(_ saved: SavedConnection, store: SelfTestSecretStore, app: AppModel) -> DynamoDBConnectionEditorState {
        let own = AppModel(store: nil, secrets: store, connector: app.connector, defaults: DebugLaunchOptions.sampleDefaults,
                           initialLibrary: ConnectionLibrary(connections: [saved]))
        return dynamoDBEditor(app: own, draft: DynamoDBConnectionDraft(saved: saved), isNew: false)
    }

    private static func checkDynamoDBEditorSecrets(app: AppModel) async {
        let tunnel = SSHSettings(host: "bastion.pugshop.example", username: "pug")
        let proxy = ProxySettings(host: "proxy.pugshop.example", port: 3128, username: "pug")
        func profile(_ keys: AWSKeySource, role: AWSAssumeRoleSettings? = nil) -> DynamoDBProfile {
            DynamoDBProfile(name: "Self-Test DynamoDB Keychain", deployment: .aws, region: "us-west-2", aws: AWSConnectionSettings(keys: keys, assumeRole: role),
                            transport: .ssh, ssh: tunnel, proxy: proxy)
        }
        let center = AWSIdentityCenterSettings(startURL: SampleDynamoDB.identityCenterStartURL, region: "us-west-2")
        let oidc = AWSWebIdentitySettings(issuerURL: "https://login.pugshop.example", clientID: "puggle", roleARN: SampleDynamoDB.readerRoleARN)
        let saml = AWSSAMLFederationSettings(loginURL: "https://login.pugshop.example/app/aws/sso/saml")
        let role = AWSAssumeRoleSettings(roleARN: SampleDynamoDB.adminRoleARN, mfaSerial: SampleDynamoDB.mfaSerial)
        let sources: [(String, AWSKeySource, AWSAssumeRoleSettings?, (inout DynamoDBConnectionDraft) -> Void, ConnectionSecrets)] = [
            ("an access key", .accessKey(accessKeyID: "AKIAPUGGLEDBEDITOR01"), nil, { draft in
                draft.awsSecretAccessKey = "aws-s3cret"
                draft.awsSessionToken = "session-s3cret"
            }, ConnectionSecrets(awsSessionToken: "session-s3cret", awsSecretAccessKey: "aws-s3cret")),
            ("an access key with a role and an MFA device", .accessKey(accessKeyID: "AKIAPUGGLEDBEDITOR01"), role, { $0.awsSecretAccessKey = "aws-s3cret" },
             ConnectionSecrets(awsSecretAccessKey: "aws-s3cret")),
            ("the environment’s keys", .environment, nil, { _ in }, ConnectionSecrets()),
            ("an AWS profile", .profile(name: "analytics"), nil, { _ in }, ConnectionSecrets()),
            ("IAM Identity Center", .identityCenter(center), nil, { _ in }, ConnectionSecrets()),
            ("SAML", .saml(saml), nil, { _ in }, ConnectionSecrets()),
            ("OpenID Connect", .webIdentity(oidc), nil, { $0.clientSecret = "client-s3cret" }, ConnectionSecrets(clientSecret: "client-s3cret")),
        ]
        var wrong: [String] = []
        for (source, keys, layer, fill, own) in sources {
            let saved = SavedConnection(dynamoDB: profile(keys, role: layer))
            let store = SelfTestSecretStore()
            let editor = dynamoDBEditor(saved, store: store, app: app)
            _ = await waitFor(5) { !editor.isReadingSecrets }
            fill(&editor.draft)
            editor.draft.sshPassword = "ssh-s3cret"
            editor.draft.proxyPassword = "proxy-s3cret"
            let resaved = await editor.save()
            var expected = own
            expected.sshPassword = "ssh-s3cret"
            expected.proxyPassword = "proxy-s3cret"
            let held = await store.held(for: saved.id)
            let problem = editor.problem
            editor.close()
            let reopened = dynamoDBEditor(saved, store: store, app: app)
            _ = await waitFor(5) { !reopened.isReadingSecrets }
            let back = reopened.draft.secrets
            reopened.close()
            if resaved == nil || resaved?.dynamoDB != saved.dynamoDB || held != expected || back != expected || reopened.hasChanges {
                wrong.append("\(source): saved \(resaved != nil) \(problem ?? ""), same settings \(resaved?.dynamoDB == saved.dynamoDB), "
                    + "kept \(dynamoDBSecretKinds(held)), read back \(dynamoDBSecretKinds(back)), changed \(reopened.hasChanges)")
            }
        }
        check("editors: dynamodb: each source of AWS keys saves its settings and its own secrets with SSH’s and the proxy’s in the keychain, and reads them back when edited",
              wrong.isEmpty, wrong.joined(separator: "; "))

        // A sign-in's refresh token stays while its source signs in at the same place, and goes when that changes.
        let centerSaved = SavedConnection(dynamoDB: profile(.identityCenter(center)))
        let store = SelfTestSecretStore()
        try? await store.setSecrets(ConnectionSecrets(oauthRefreshToken: "refresh-s3cret"), for: centerSaved.id)
        let recoloring = dynamoDBEditor(centerSaved, store: store, app: app)
        _ = await waitFor(5) { !recoloring.isReadingSecrets }
        recoloring.draft.profile.color = .purple
        _ = await recoloring.save()
        let afterRecolor = await store.held(for: centerSaved.id)
        recoloring.close()
        let moving = dynamoDBEditor(centerSaved, store: store, app: app)
        _ = await waitFor(5) { !moving.isReadingSecrets }
        moving.draft.identityCenter.startURL = "https://another.awsapps.com/start"
        _ = await moving.save()
        let afterMove = await store.held(for: centerSaved.id)
        moving.close()
        check("editors: dynamodb: IAM Identity Center’s refresh token is kept while the connection signs in at the same start URL, and let go when it changes",
              afterRecolor.oauthRefreshToken == "refresh-s3cret" && afterMove.oauthRefreshToken == nil,
              "\(dynamoDBSecretKinds(afterRecolor)) | \(dynamoDBSecretKinds(afterMove))")
    }

    // MARK: What the editor asks for

    private static func checkDynamoDBEditorValidation(app: AppModel) {
        func asked(_ setUp: (inout DynamoDBConnectionDraft) -> Void) -> (message: String, tab: DynamoDBConnectionEditorState.Tab)? {
            var draft = DynamoDBConnectionDraft()
            draft.profile.region = "us-west-2"
            draft.accessKeyID = "AKIAPUGGLEDBEDITOR01"
            draft.awsSecretAccessKey = "aws-s3cret"
            setUp(&draft)
            let editor = dynamoDBEditor(app: app, draft: draft)
            defer { editor.close() }
            return editor.validation(connecting: true)
        }
        let fine = asked { _ in }
        let noRegion = asked { $0.profile.region = "" }
        let noKey = asked { $0.accessKeyID = "" }
        let badRole = asked { draft in
            draft.takesRole = true
            draft.role.roleARN = "PugShopAdmin"
        }
        let badExternalID = asked { draft in
            draft.takesRole = true
            draft.role.roleARN = SampleDynamoDB.readerRoleARN
            draft.role.externalID = "a"
        }
        let noCluster = asked { $0.profile.deployment = .dax }
        let badStart = asked { draft in
            draft.keys = .identityCenter
            draft.identityCenter.startURL = "http://pugshop.awsapps.com/start"
            draft.identityCenter.region = "us-west-2"
        }
        let noEndpoint = asked { $0.profile.deployment = .customEndpoint }
        let results = [noRegion, noKey, badRole, badExternalID, noCluster, badStart, noEndpoint]
        check("editors: dynamodb: the editor asks for a Region, an access key, a role’s ARN and external ID as AWS takes them, a DAX cluster’s endpoint, "
              + "an HTTPS start URL and a custom endpoint, each on its tab, and nothing for settings that may work",
              fine == nil && noRegion?.tab == .connection && noKey?.tab == .aws && badRole?.tab == .aws && badExternalID?.tab == .aws
                  && noCluster?.tab == .connection && badStart?.tab == .aws && noEndpoint?.tab == .connection
                  && results.allSatisfy { ($0?.message.hasSuffix(".") ?? false) },
              results.map { "\($0?.tab.rawValue ?? "-"): \($0?.message ?? "nothing asked")" }.joined(separator: " | ") + " | fine: \(fine?.message ?? "nothing")")

        // DynamoDB local takes the placeholder key in place of a sign-in, and offers no IAM role.
        let local = dynamoDBEditor(app: app)
        local.draft.keys = .identityCenter
        local.deployment.wrappedValue = .local
        let localKeys = local.draft.keys, localChoices = local.awsKeyChoices
        local.draft.takesRole = true
        local.draft.role.roleARN = SampleDynamoDB.readerRoleARN
        let localRole = local.draft.makeProfile().aws.assumeRole
        local.deployment.wrappedValue = .aws
        let back = local.draft.keys
        local.close()
        check("editors: dynamodb: DynamoDB local takes its placeholder key in place of a single sign-on and takes on no role; an AWS Region gets an access key back",
              localKeys == .localPlaceholder && !localChoices.contains(.identityCenter) && localChoices.contains(.localPlaceholder) && localRole == nil
                  && back == .accessKey,
              "\(localKeys) \(localChoices.map(\.rawValue)) \(back)")
    }

    // MARK: Links

    private static func checkDynamoDBEditorLinks(app: AppModel) async {
        let types = (Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]) ?? []
        let schemes = types.flatMap { ($0["CFBundleURLSchemes"] as? [String]) ?? [] }
        check("editors: dynamodb: PuggleDB opens dynamodb:// links", schemes.contains("dynamodb") && AppDelegate.connectionSchemes.contains("dynamodb"),
              schemes.joined(separator: ", "))

        // What the copy an update opens is handed keeps no secret.
        func handed(_ text: String) -> String {
            let kept = LaunchHandoff.connectionString(text).forNewCopy.flatMap(LaunchHandoff.init)
            return if case let .connectionString(text)? = kept { text } else { "" }
        }
        let link = handed("dynamodb://us-west-2?profile=analytics&role_arn=\(SampleDynamoDB.adminRoleARN)")
        let keys = handed("export AWS_ACCESS_KEY_ID=AKIAPUGGLEDBEDITOR01\nexport AWS_SECRET_ACCESS_KEY=pasted-s3cret\nexport AWS_DEFAULT_REGION=us-west-2")
        check("editors: dynamodb: a dynamodb:// link handed to the copy an update opens keeps its settings, and pasted keys keep no secret",
              link.hasPrefix("dynamodb://us-west-2") && link.contains("profile=analytics") && ConnectionManagerState.kind(ofConnectionString: link) == .dynamoDB
                  && !keys.isEmpty && !keys.contains("pasted-s3cret"),
              link + " | " + keys)

        guard let front = app.frontmostWindow, let window = front.window else {
            check("editors: dynamodb: a window is in front to open a link over", false)
            return
        }
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        front.newConnection(fromConnectionString: "dynamodb://eu-central-1?profile=analytics")
        _ = await waitFor { window.attachedSheet != nil && ConnectionManager.shownState != nil }
        var shown = "no DynamoDB editor"
        var filled = false
        if case .dynamoDBEditor(let editor)? = ConnectionManager.shownState?.page {
            shown = editor.draft.connectionString
            filled = editor.isNew && editor.draft.profile.region == "eu-central-1" && editor.draft.keys == .profile && editor.draft.awsProfileName == "analytics"
        }
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        check("editors: dynamodb: a dynamodb:// link opens DynamoDB’s editor, filled in", filled, shown)
    }

    // MARK: Choose Cluster…

    /// Choose Cluster… lists the made-up account's DAX clusters with the connection's keys, signing in as it would, and
    /// fills in the cluster chosen; without a Region it asks for one, asking AWS nothing.
    private static func checkDynamoDBEditorClusterChooser(app: AppModel) async {
        var draft = DynamoDBConnectionDraft()
        draft.profile.deployment = .dax
        draft.accessKeyID = SampleDynamoDB.accessKeyID
        draft.awsSecretAccessKey = SampleDynamoDB.secrets.awsSecretAccessKey ?? ""
        let editor = dynamoDBEditor(app: app, draft: draft)
        editor.chooseCluster()
        let noRegion = editor.problem ?? ""
        let none = editor.clusterChooser == nil
        editor.draft.profile.region = SampleDynamoDB.region
        editor.chooseCluster()
        let chooser = editor.clusterChooser
        chooser?.load()
        let listed = await waitFor(10) { chooser?.state == .loaded }
        let names = chooser?.clusters.map(\.name) ?? []
        if let chooser { chooser.selectedName = names.last }
        editor.finishChoosingCluster(chooser?.selectedCluster)
        let settings = editor.draft.dax
        check("editors: dynamodb: Choose Cluster… asks for the Region first, then lists the region’s DAX clusters with the connection’s keys, and fills in the one chosen",
              none && noRegion == "Choose the AWS Region: Choose Cluster… lists the DAX clusters in it." && listed && names == ["orders-dax", "pugshop-cache"]
                  && settings.clusterName == "pugshop-cache" && settings.clusterEndpoint.contains("pugshop-cache") && editor.clusterChooser == nil,
              "\(noRegion) \(String(describing: chooser?.state)) \(names) \(settings)")
        editor.close()
    }

    // MARK: Test Connection

    /// Test Connection on the made-up account: an access key's steps, and an IAM role whose MFA device's code is asked.
    private static func checkDynamoDBEditorTest(app: AppModel) async {
        func editor(role: AWSAssumeRoleSettings? = nil) -> DynamoDBConnectionEditorState {
            var draft = DynamoDBConnectionDraft()
            draft.profile.region = SampleDynamoDB.region
            draft.accessKeyID = SampleDynamoDB.accessKeyID
            draft.awsSecretAccessKey = SampleDynamoDB.secrets.awsSecretAccessKey ?? ""
            if let role {
                draft.takesRole = true
                draft.role = role
            }
            return dynamoDBEditor(app: app, draft: draft)
        }
        SampleDynamoDB.account.reset()
        let plain = editor()
        plain.test()
        let tested = await waitFor(10) { !plain.isTesting }
        let kinds = plain.testSteps.map(\.kind)
        check("editors: dynamodb: Test Connection gets the keys, reaches Amazon DynamoDB, has AWS take the keys and lists the tables, step by step",
              tested && plain.testFailure == nil && plain.testResult?.summary == "Amazon DynamoDB in us-west-2, 4 tables"
                  && kinds == [.awsCredentials, .connecting, .authenticating, .listingDatabases] && plain.testSteps.allSatisfy { $0.outcome == .succeeded }
                  && plain.stepTitle(.awsCredentials) == "Getting the AWS keys",
              "\(plain.testSteps.map { "\($0.kind) \($0.outcome)" }) \(plain.testFailure ?? "") \(plain.testResult?.summary ?? "")")
        plain.close()

        var codes = ["123456"]
        DynamoDBSignInPrompter.selfTestMFARequests = []
        DynamoDBSignInPrompter.selfTestMFACode = { _ in codes.isEmpty ? nil : codes.removeFirst() }
        SampleDynamoDB.forgetSignIns()
        defer {
            DynamoDBSignInPrompter.selfTestMFACode = nil
            DynamoDBSignInPrompter.selfTestMFARequests = []
            SampleDynamoDB.forgetSignIns()
        }
        let admin = editor(role: AWSAssumeRoleSettings(roleARN: SampleDynamoDB.adminRoleARN, mfaSerial: SampleDynamoDB.mfaSerial))
        admin.test()
        let signedIn = await waitFor(10) { !admin.isTesting }
        check("editors: dynamodb: Test Connection takes on an IAM role with an MFA device, asking for its code, and says so in its step",
              signedIn && admin.testFailure == nil && DynamoDBSignInPrompter.selfTestMFARequests.count == 1
                  && SampleDynamoDB.signIns == ["AssumeRole PugShopAdmin 123456"] && admin.stepTitle(.awsCredentials) == "Taking on the IAM role"
                  && admin.testResult?.keys.contains("PugShopAdmin") == true,
              "\(admin.testSteps.map { "\($0.kind) \($0.outcome)" }) \(admin.testFailure ?? "") \(admin.testResult?.keys ?? "") \(SampleDynamoDB.signIns)")

        // Cancel on the prompt stops the test.
        codes = []
        DynamoDBSignInPrompter.selfTestMFARequests = []
        DynamoDBSignIn.forgetSignIns(of: admin.draft.profile.id)
        admin.test()
        let stopped = await waitFor(10) { !admin.isTesting }
        check("editors: dynamodb: Cancel on the MFA prompt stops Test Connection",
              stopped && admin.testFailure == "Stopped." && admin.testResult == nil && DynamoDBSignInPrompter.selfTestMFARequests.count == 1,
              "\(admin.testFailure ?? "") \(admin.testSteps.map { "\($0.kind) \($0.outcome)" })")
        admin.close()
        SampleDynamoDB.account.reset()
    }
}
#endif
