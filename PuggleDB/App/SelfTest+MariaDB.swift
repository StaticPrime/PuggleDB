#if DEBUG
import AppKit
import PuggleDBKit

/// MariaDB's checks without a server: its tile and logo, its editor's sign-in choices, `mariadb://` strings in New
/// Connection, the sentences that turn the wrong server away, a made-up MariaDB server in a MySQL window (MariaDB's name in
/// its sentences, its tools' choices), and its sequences and system-versioned tables in the explorer's Details. Part of
/// the main self-test (`-DBSelfTest YES`, or `-DBSelfTestOnly mariadb`); check names start "mariadb: ".
extension SelfTest {
    static func checkMariaDBOffline(app: AppModel, from window: MainWindowController) async {
        checkMariaDBKind()
        checkMariaDBEditorChoices(app: app)
        await checkMariaDBPasting(app: app, from: window)
        checkMariaDBRefusals()
        checkMariaDBExplorerFacts()
        await checkMariaDBWindow(app: app, from: window)
    }

    // MARK: The kind

    private static func checkMariaDBKind() {
        let kind = DatabaseKind.mariaDB
        check("mariadb: New Connection offers MariaDB, which opens in MySQL windows",
              DatabaseKind.offered.contains(kind) && kind.isSupported && kind.windowKind == .mySQL && kind.displayName == "MariaDB")
        check("mariadb: MariaDB's tile has its own logo", NSImage(named: kind.logoName) != nil, kind.logoName)
        check("mariadb: mariadb:// links open in PuggleDB", AppDelegate.connectionSchemes.contains("mariadb"))
        let schemes = (Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []).flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        check("mariadb: the app says it opens mariadb:// links", schemes.contains("mariadb"), schemes.joined(separator: ", "))
    }

    // MARK: The editor

    private static func checkMariaDBEditorChoices(app: AppModel) {
        check("mariadb: a MariaDB connection signs in with a password or, on Amazon RDS, an IAM token (no AWS Secrets Manager)",
              MySQLSignInMethod.choices(for: .mariaDB) == [.password, .awsIAM] && MySQLSignInMethod.choices(for: .mySQL) == MySQLSignInMethod.allCases)
        var draft = MySQLConnectionDraft(kind: .mariaDB)
        check("mariadb: a new MariaDB connection starts on localhost, as a MariaDB one", draft.isMariaDB && !draft.isAurora && draft.profile.host == "localhost")
        draft.typeHost("pugshop.c0ffee123abc.eu-west-1.rds.amazonaws.com")
        draft.iamUser = "jane_iam"
        draft.chooseSignIn(.awsIAM)
        let made = draft.makeProfile()
        check("mariadb: IAM sign-in on Amazon RDS for MariaDB signs for the host's region",
              made.kind == .mariaDB && made.authentication == .awsIAM(user: "jane_iam") && made.aws?.region == "eu-west-1",
              "\(made.authentication), \(String(describing: made.aws?.region))")
        draft.chooseSignIn(.password)
        draft.user = "jane"
        check("mariadb: going back to a password keeps it a MariaDB connection with a password",
              draft.makeProfile().authentication == .password(user: "jane") && draft.makeProfile().kind == .mariaDB)
        let parsed = try? MySQLConnectionDraft(parsing: "mariadb://jane@db.pugshop.example:3307/pugshop", kind: .mariaDB, library: app.library)
        check("mariadb: a mariadb:// link fills in a MariaDB connection",
              parsed?.profile.kind == .mariaDB && parsed?.makeProfile().host == "db.pugshop.example" && parsed?.makeProfile().port == 3307
                  && parsed?.profile.database == "pugshop" && parsed?.makeProfile().authentication == .password(user: "jane"),
              "\(String(describing: parsed?.makeProfile()))")
    }

    /// MariaDB's tile takes mariadb:// strings; MySQL's says to choose MariaDB for one.
    private static func checkMariaDBPasting(app: AppModel, from window: MainWindowController) async {
        window.bringForward()
        guard let nsWindow = window.window else { return }
        ConnectionManager.show(app: app, over: nsWindow, startingWith: .newConnection)
        guard await waitFor(5, { ConnectionManager.shownState != nil }), let state = ConnectionManager.shownState else {
            check("mariadb: the Connection Manager opens", false)
            return
        }
        state.choosePasteOrManual(.mariaDB)
        state.usesPastedString = true
        state.pastedString = "mariadb://jane@db.pugshop.example:3307/pugshop"
        state.continueFromPaste(.mariaDB)
        var pasted: MySQLConnectionDraft?
        if case .mySQLEditor(let editor) = state.page { pasted = editor.draft }
        check("mariadb: pasting a mariadb:// link on MariaDB's tile opens MariaDB's editor filled in",
              pasted?.profile.kind == .mariaDB && pasted?.makeProfile().host == "db.pugshop.example" && pasted?.makeProfile().port == 3307,
              "\(String(describing: state.page)) \(state.pasteProblem ?? "")")
        state.choosePasteOrManual(.mariaDB)
        state.usesPastedString = true
        state.pastedString = "mysql://jane@db.pugshop.example/pugshop"
        state.continueFromPaste(.mariaDB)
        pasted = nil
        if case .mySQLEditor(let editor) = state.page { pasted = editor.draft }
        check("mariadb: MariaDB's tile takes a mysql:// link too, as a MariaDB connection", pasted?.profile.kind == .mariaDB, state.pasteProblem ?? "")
        state.choosePasteOrManual(.mySQL)
        state.usesPastedString = true
        state.pastedString = "mariadb://jane@db.pugshop.example/pugshop"
        state.pasteProblem = nil
        state.continueFromPaste(.mySQL)
        let problem = state.pasteProblem ?? ""
        check("mariadb: MySQL's tile says to choose MariaDB for a mariadb:// link", problem.contains("MariaDB"), problem)
        ConnectionManager.closeIfOpen()
    }

    // MARK: The wrong server

    private static func checkMariaDBRefusals() {
        let onMySQL = MySQLServerSupport.refusal(greetingVersion: "5.5.5-10.11.20-MariaDB-ubu2204", kind: .mySQL) ?? ""
        check("mariadb: a MySQL connection that reaches MariaDB says to choose MariaDB in New Connection", onMySQL.contains("MariaDB"), onMySQL)
        let old = MySQLServerSupport.refusal(greetingVersion: "5.5.5-10.6.20-MariaDB", kind: .mariaDB) ?? ""
        check("mariadb: MariaDB before 10.11 is turned away with which versions PuggleDB works with", old.contains("10.11"), old)
        check("mariadb: MariaDB 10.11 and 12.3 are taken",
              MySQLServerSupport.refusal(greetingVersion: "5.5.5-10.11.20-MariaDB", kind: .mariaDB) == nil
                  && MySQLServerSupport.refusal(greetingVersion: "12.3.4-MariaDB", kind: .mariaDB) == nil)
    }

    // MARK: Sequences and system-versioned tables

    private static func checkMariaDBExplorerFacts() {
        func node(_ kind: MySQLExplorerKind, _ name: String, objectKind: RelationalObjectKind) -> (RelationalExplorerNode, RelationalObject) {
            let ref = RelationalObjectRef(database: "pugshop", schema: "", name: name)
            let node = RelationalExplorerNode(id: "databases/database:pugshop/\(kind.rawValue):\(name)", kind: kind.rawValue, title: name, symbol: "circle",
                                              database: "pugshop", object: ref, target: .object(ref, objectKind))
            return (node, RelationalObject(ref: ref, kind: objectKind))
        }
        let (sequenceNode, sequenceObject) = node(.sequence, "gift_card_numbers", objectKind: .sequence)
        let create = "CREATE SEQUENCE `gift_card_numbers` as int unsigned start with 1000 minvalue 1000 maxvalue 4294967294 increment by 1 nocache nocycle ENGINE=InnoDB"
        let sequence = MySQLTableDetails(details: RelationalTableDetails(object: sequenceObject, columns: []), createStatement: create,
                                         sequence: MySQLSequenceInfo(dataType: "int unsigned", start: "1000", minimum: "1000", maximum: "4294967294",
                                                                     increment: "1", cache: "0", nextNotCached: "1042"))
        let rows = Dictionary(MySQLExplorerFacts.properties(of: sequenceNode, subject: .table(sequence)) ?? [], uniquingKeysWith: { first, _ in first })
        check("mariadb: a sequence's Details show its settings",
              rows["Kind"] == "Sequence" && rows["Type"] == "int unsigned" && rows["Starts at"] == "1000" && rows["Cache"] == "None"
                  && rows["Cycles"]?.hasPrefix("No") == true && rows["Next value"]?.hasPrefix("1042") == true, "\(rows)")
        let code = MySQLExplorerFacts.code(of: sequenceNode, subject: .table(sequence))
        check("mariadb: a sequence's Details show its CREATE SEQUENCE", code?.title == "Definition" && code?.text == create, "\(String(describing: code))")
        let unread = MySQLTableDetails(details: RelationalTableDetails(object: sequenceObject, columns: []))
        let unreadRows = Dictionary(MySQLExplorerFacts.properties(of: sequenceNode, subject: .table(unread)) ?? [], uniquingKeysWith: { first, _ in first })
        check("mariadb: a sequence whose settings can't be read says what reading them needs", unreadRows["Settings"]?.contains("SELECT") == true, "\(unreadRows)")

        let (tableNode, tableObject) = node(.table, "shipping_rates", objectKind: .table)
        let versioned = MySQLTableDetails(details: RelationalTableDetails(object: tableObject, columns: []),
                                          systemVersioning: MySQLSystemVersioning())
        let tableRows = Dictionary(MySQLExplorerFacts.properties(of: tableNode, subject: .table(versioned)) ?? [], uniquingKeysWith: { first, _ in first })
        check("mariadb: a system-versioned table's Details say so, and which columns stamp its rows' versions",
              tableRows["Kind"]?.contains("system-versioned") == true && tableRows["History"]?.contains("ROW_START") == true, "\(tableRows)")
        let plain = MySQLTableDetails(details: RelationalTableDetails(object: tableObject, columns: []))
        let plainRows = Dictionary(MySQLExplorerFacts.properties(of: tableNode, subject: .table(plain)) ?? [], uniquingKeysWith: { first, _ in first })
        check("mariadb: other tables have no history row", plainRows["Kind"] == "Table" && plainRows["History"] == nil, "\(plainRows)")
    }

    // MARK: A made-up MariaDB server in a MySQL window

    private static func checkMariaDBWindow(app: AppModel, from window: MainWindowController) async {
        window.bringForward()
        guard let controller = app.openWindow(.mariaDB, from: window.window) as? MySQLWindowController else {
            check("mariadb: MariaDB's window is a MySQL window", false)
            return
        }
        let server = MadeUpMySQLServer("Self-Test MariaDB", kind: .mariaDB,
                                       info: MySQLServerInfo(versionString: "10.11.20-MariaDB", flavor: .mariaDB, currentUser: "admin@%"))
        guard let connection = await server.connect(app: app, in: controller.workspace) else {
            check("mariadb: a made-up MariaDB server connects in a MySQL window", false)
            controller.window?.close()
            return
        }
        check("mariadb: a MariaDB connection is MariaDB's, never Aurora's", connection.isMariaDB && !connection.isAurora && connection.mySQLServerName == "MariaDB")
        let mariaDB = connection.mySQLServerInfo
        let systemDatabase = MySQLDatabaseDetails(info: MySQLDatabaseInfo(name: "mysql", isSystem: true))
        let databaseRows = Dictionary(MySQLExplorerFacts.database(systemDatabase, server: mariaDB), uniquingKeysWith: { first, _ in first })
        check("mariadb: a system database is MariaDB's own", databaseRows["Kind"] == "Database, MariaDB’s own", "\(databaseRows)")

        let variable = MySQLVariable(name: "max_connections", globalValue: "151")
        let edit = MySQLVariableEditState(variable: variable, connection: connection)
        check("mariadb: Edit Value… sets a value with SET GLOBAL only (MariaDB has no SET PERSIST)", edit.modes == [.global])
        let comment = RelationalStructureFormWords.words(for: .mariaDB).commentProblem("Pugs 🐶") ?? ""
        check("mariadb: the structure's sentences name MariaDB", comment.hasPrefix("MariaDB"), comment)

        let editors = MySQLAccountName(user: "editors", host: ""), readers = MySQLAccountName(user: "readers", host: "")
        let roles = [MySQLAccount(name: editors, isRole: true), MySQLAccount(name: readers, isRole: true)]
        let jane = MySQLAccount(name: MySQLAccountName(user: "jane", host: "%"), roles: [MySQLRoleGrant(role: editors, withAdminOption: false)],
                                defaultRoles: [editors])
        let sheet = MySQLAccountSheetState(existing: jane, kind: .user, connection: connection, settings: nil, roles: roles)
        sheet.setDefault(readers, true)
        check("mariadb: a MariaDB account has one default role: choosing another replaces it", sheet.draft.defaultRoles == [readers], "\(sheet.draft.defaultRoles)")
        check("mariadb: a MariaDB account keeps no second password, and its roles show by their names alone",
              !sheet.offersRetainedPassword && sheet.shownName(editors) == "editors" && editors.shown(on: nil) == "editors@")

        controller.workspace.disconnect(server.saved.id)
        await app.library.delete([server.saved.id])
        controller.window?.close()
    }
}
#endif
