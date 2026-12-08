#if DEBUG
import AppKit
import PuggleDBKit

/// The Connect area's offline checks in a DynamoDB window on the made-up account: a connection whose IAM role asks for
/// an MFA device's code connects through the prompt, as the app's connector asks; a code AWS refuses is asked again,
/// saying why; Cancel on the prompt stops connecting; Sign In Again forgets the role's keys and asks afresh; and codes
/// are never kept.
extension SelfTest {
    /// Checks the area in a DynamoDB window on the made-up account (`SampleDynamoDB`), as part of
    /// `-DBSelfTestOnly dynamodb` (SelfTest+DynamoDB.swift) when `-DBSelfTestDynamoDBAreas` names "connect" or isn't
    /// given. Check names start "dynamodb connect".
    static func checkDynamoDBConnect(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        guard let app = controller.workspace.app else { return }
        let saved = dynamoDBRoleConnection("Self-Test DynamoDB Admin", role: SampleDynamoDB.adminRoleARN, mfaSerial: SampleDynamoDB.mfaSerial)
        try? await app.library.save(saved, secrets: SampleDynamoDB.secrets)
        var codes: [String] = []
        DynamoDBSignInPrompter.selfTestMFARequests = []
        DynamoDBSignInPrompter.selfTestMFACode = { _ in codes.isEmpty ? nil : codes.removeFirst() }
        DynamoDBSignInPrompter.selfTestKept = []
        SampleDynamoDB.forgetSignIns()
        defer {
            DynamoDBSignInPrompter.selfTestMFACode = nil
            DynamoDBSignInPrompter.selfTestMFARequests = []
            DynamoDBSignInPrompter.selfTestKept = nil
            SampleDynamoDB.forgetSignIns()
        }

        // The window connects through the app's connector, which asks for the code while it connects.
        codes = ["123456"]
        let admin = controller.workspace.connect(saved)
        let listed = await waitFor(10) { admin.session != nil && admin.tables?.count == 4 && !admin.isListingTables }
        let asked = DynamoDBSignInPrompter.selfTestMFARequests
        check("dynamodb connect: a connection whose IAM role asks for an MFA device’s code asks for it as the window connects, then lists the tables with the role’s keys",
              listed && asked == [DynamoDBMFARequest(serial: SampleDynamoDB.mfaSerial, roleARN: SampleDynamoDB.adminRoleARN)]
                  && SampleDynamoDB.signIns == ["AssumeRole PugShopAdmin 123456"] && admin.tables == ["customers", "events", "orders", "products"],
              "\(admin.state) \(asked) \(SampleDynamoDB.signIns)")

        // Sign In Again: offered on a connection that signs in, not on one with an access key alone; it asks afresh.
        let menu = NSMenu()
        if let row = controller.explorer.treeItem(for: .connection(admin.id)) { controller.explorer.build(menu, for: row) }
        let plainMenu = NSMenu()
        if let row = controller.explorer.treeItem(for: .connection(open.id)) { controller.explorer.build(plainMenu, for: row) }
        controller.workspace.treeSelection = .connection(open.id)
        let plainCan = controller.canPerformDynamoDBConnectCommand(#selector(DynamoDBWindowController.signInDynamoDBAgain(_:)))
        controller.workspace.treeSelection = .connection(admin.id)
        let adminCan = controller.canPerformDynamoDBConnectCommand(#selector(DynamoDBWindowController.signInDynamoDBAgain(_:)))
        check("dynamodb connect: Sign In Again is in the menu of a connection whose keys come from a role, and not of one with an access key alone",
              menu.items.contains { $0.title == "Sign In Again" } && !plainMenu.items.contains { $0.title == "Sign In Again" }
                  && adminCan == true && plainCan == false,
              "\(menu.items.map(\.title)) | \(plainMenu.items.map(\.title))")

        // A code AWS refuses is asked for again, saying why; the next is taken.
        codes = [SampleDynamoDB.refusedMFACode, "654321"]
        DynamoDBSignInPrompter.selfTestMFARequests = []
        SampleDynamoDB.forgetSignIns()
        controller.signInDynamoDBAgain(nil)
        let again = await waitFor(10) { admin.session != nil && admin.tables?.count == 4 && !admin.isListingTables && codes.isEmpty }
        let retried = DynamoDBSignInPrompter.selfTestMFARequests
        check("dynamodb connect: Sign In Again forgets the role’s keys and asks for a code again; one AWS refuses is asked for again, saying why",
              again && retried.count == 2 && retried.first?.problem == nil && retried.last?.problem?.contains("didn’t take the code 000000") == true
                  && SampleDynamoDB.signIns == ["AssumeRole PugShopAdmin 000000", "AssumeRole PugShopAdmin 654321"],
              "\(admin.state) \(retried.map { $0.problem ?? "-" }) \(SampleDynamoDB.signIns)")

        // Cancel on the prompt stops connecting.
        codes = []
        DynamoDBSignInPrompter.selfTestMFARequests = []
        SampleDynamoDB.forgetSignIns()
        controller.signInDynamoDBAgain(nil)
        let stopped = await waitFor(5) { if case .failed = admin.state { true } else { false } }
        check("dynamodb connect: Cancel on the MFA prompt stops connecting, and nothing is sent to AWS STS",
              stopped && admin.session == nil && DynamoDBSignInPrompter.selfTestMFARequests.count == 1 && SampleDynamoDB.signIns.isEmpty,
              "\(admin.state) \(SampleDynamoDB.signIns)")

        // Connecting again asks again; no code was kept anywhere.
        codes = ["112233"]
        admin.start()
        let back = await waitFor(10) { admin.session != nil && admin.tables?.count == 4 && !admin.isListingTables }
        let kept = (try? await app.library.secrets(for: saved.id)) ?? ConnectionSecrets()
        check("dynamodb connect: connecting again asks for a new code; codes and the role’s keys are never kept in the keychain",
              back && SampleDynamoDB.signIns == ["AssumeRole PugShopAdmin 112233"] && DynamoDBSignInPrompter.selfTestKept == []
                  && kept.awsSessionToken == nil && kept.awsSecretAccessKey == SampleDynamoDB.secrets.awsSecretAccessKey && kept.oauthRefreshToken == nil,
              "\(admin.state) \(SampleDynamoDB.signIns) \(DynamoDBSignInPrompter.selfTestKept ?? [])")

        controller.workspace.disconnect(saved.id)
        DynamoDBSignIn.forgetSignIns(of: saved.id)
        await app.library.delete([saved.id])
        controller.workspace.treeSelection = .connection(open.id)
    }

    /// A connection to the made-up account that takes on an IAM role with its access key.
    static func dynamoDBRoleConnection(_ name: String, role: String, mfaSerial: String = "") -> SavedConnection {
        var saved = SampleDynamoDB.connection(name)
        saved.dynamoDB?.aws.assumeRole = AWSAssumeRoleSettings(roleARN: role, mfaSerial: mfaSerial)
        return saved
    }
}
#endif
