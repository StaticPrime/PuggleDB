#if DEBUG
import AppKit
import PuggleDBKit

/// The Cluster area's checks: the provisioned cluster's and the Serverless workgroup's tabs, their commands in the menu
/// bar and on the explorer's Cluster or Workgroup row, what each change's sheet says before anything is sent, following a
/// change until AWS describes it done, and what the tabs say without AWS access or when AWS refuses the keys.
extension SelfTest {
    /// Checks the area in a Redshift window signed in to the made-up account (`SampleRedshift`), as part of
    /// `-DBSelfTestOnly redshift` (SelfTest+Redshift.swift). The made-up account's control plane answers for AWS
    /// (`SampleRedshiftControlPlane`), its changes settling in 0.3 s and the tab's waits between reads shortened to match.
    /// Check names start "redshift cluster".
    static func checkRedshiftCluster(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        let plane = SampleRedshiftControlPlane.shared
        plane.reset()
        plane.step = .milliseconds(300)
        RedshiftClusterModel.intervalScale = 0.02
        let workspace = controller.workspace
        workspace.selectedTabID = nil
        workspace.treeSelection = .connection(open.id)

        checkRedshiftClusterMenus(controller, open: open)
        if open.explorerRoots == nil { await open.loadExplorerRoots() }
        let row = open.explorerRoots?.last
        checkRedshiftClusterRow(row, controller: controller, open: open)
        if let model = await checkRedshiftClusterTab(row, controller: controller, open: open) {
            await checkRedshiftClusterPause(model, row: row, controller: controller)
            await checkRedshiftClusterReboot(model)
            await checkRedshiftClusterResize(model, row: row, controller: controller)
            await checkRedshiftClusterSnapshot(model)
            let reopened = await checkRedshiftClusterReopened(model, controller: controller, open: open)
            await checkRedshiftClusterAccess(reopened, controller: controller, open: open)
            workspace.closeTabs { $0.model === reopened }
        }
        await checkRedshiftWorkgroup(controller)

        RedshiftClusterSheetState.shown?.close()
        ConnectionManager.closeIfOpen()
        plane.reset()
        RedshiftClusterModel.intervalScale = 1
        workspace.treeSelection = .connection(open.id)
    }

    // MARK: Commands and the explorer's row

    private static func checkRedshiftClusterMenus(_ controller: RedshiftWindowController, open: RelationalOpenConnection) {
        typealias C = RedshiftWindowController
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        let all = NSApp.mainMenu.map(items) ?? []
        func holder(of action: Selector) -> NSMenuItem? { all.first { $0.submenu?.items.contains { $0.action == action } == true } }
        func titles(_ item: NSMenuItem?) -> [String] { item?.submenu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? [] }
        let cluster = holder(of: #selector(C.showRedshiftCluster(_:)))
        let workgroup = holder(of: #selector(C.showRedshiftWorkgroup(_:)))
        let top = NSApp.mainMenu?.items.first { $0.submenu?.items.contains { $0 === cluster } == true }
        check("redshift cluster: the Connection menu has a Cluster and a Workgroup submenu with the tools’ commands, which only Redshift windows answer",
              top?.title == "Connection" && cluster?.title == "Cluster" && workgroup?.title == "Workgroup"
                  && titles(cluster) == ["Show Cluster", "Pause Cluster…", "Resume Cluster…", "Resize Cluster…", "Cancel Resize…", "Reboot Cluster…",
                                         "Show Snapshots", "Create Snapshot…"]
                  && titles(workgroup) == ["Show Workgroup", "Change Capacity…", "Show Snapshots", "Create Snapshot…"]
                  && MenuBuilder.owners(of: #selector(C.showRedshiftCluster(_:))) == [.redshift]
                  && MenuBuilder.owners(of: #selector(C.changeRedshiftWorkgroupCapacity(_:))) == [.redshift],
              "\(top?.title ?? "none") \(titles(cluster)) \(titles(workgroup))")

        let plane = SampleRedshiftControlPlane.shared
        plane.clearCalls()
        func can(_ action: Selector) -> Bool? { controller.canPerformAreaCommand(action) }
        let clusterOn = [#selector(C.showRedshiftCluster(_:)), #selector(C.showRedshiftClusterSnapshots(_:)), #selector(C.pauseRedshiftCluster(_:)),
                         #selector(C.resizeRedshiftCluster(_:)), #selector(C.rebootRedshiftCluster(_:)), #selector(C.createRedshiftClusterSnapshot(_:))]
        let workgroupOff = [#selector(C.showRedshiftWorkgroup(_:)), #selector(C.showRedshiftWorkgroupSnapshots(_:)),
                            #selector(C.changeRedshiftWorkgroupCapacity(_:)), #selector(C.createRedshiftWorkgroupSnapshot(_:))]
        check("redshift cluster: on a provisioned cluster’s connection the Cluster commands are on and the Workgroup ones off, before AWS is asked anything",
              clusterOn.allSatisfy { can($0) == true } && workgroupOff.allSatisfy { can($0) == false } && plane.calls.isEmpty,
              "\(clusterOn.map { String(describing: can($0)) }) \(workgroupOff.map { String(describing: can($0)) }) \(plane.calls)")
    }

    private static func checkRedshiftClusterRow(_ row: RelationalExplorerNode?, controller: RedshiftWindowController, open: RelationalOpenConnection) {
        check("redshift cluster: the explorer’s last row is the Cluster, named for the cluster’s identifier, with nothing under it",
              row?.kind == RedshiftExplorerKind.cluster.rawValue && row?.title == "Cluster" && row?.detail == SampleRedshiftData.clusterIdentifier
                  && row?.isExpandable == false,
              "\(open.explorerRoots?.map { "\($0.kind) \($0.title) \($0.detail ?? "")" } ?? [])")
        guard let row else { return }
        let menu = RelationalExplorerMenu(window: controller)
        controller.addRedshiftClusterItems(for: row, connection: open, to: menu)
        check("redshift cluster: the Cluster row’s menu opens the cluster’s tab and its snapshots, and offers its changes",
              menu.items.map(\.title) == ["Show Cluster", "Show Snapshots", "Pause Cluster…", "Resize Cluster…", "Reboot Cluster…", "Create Snapshot…"]
                  && menu.items.allSatisfy { $0.target === controller },
              menu.items.map(\.title).joined(separator: ", "))

        let readOnly = RelationalOpenConnection(saved: SampleRedshift.connection("Self-Test Redshift Read-Only", readOnly: true),
                                                workspace: controller.workspace)
        let readOnlyMenu = RelationalExplorerMenu(window: controller)
        controller.addRedshiftClusterItems(for: row, connection: readOnly, to: readOnlyMenu)
        let readOnlyModel = RedshiftClusterModel(connection: readOnly, window: controller)
        let refusal = readOnlyModel.refusal(of: .pause)
        readOnlyModel.close()
        check("redshift cluster: a read-only connection’s Cluster row only shows the cluster and its snapshots, and its tab makes no changes",
              readOnlyMenu.items.map(\.title) == ["Show Cluster", "Show Snapshots"]
                  && refusal == "“Self-Test Redshift Read-Only” is read-only, so PuggleDB doesn’t change its cluster through it.",
              "\(readOnlyMenu.items.map(\.title)) \(refusal ?? "none")")
    }

    // MARK: The cluster's tab

    /// Opens the tab from the explorer's row, and checks what it asks AWS.
    private static func checkRedshiftClusterTab(_ row: RelationalExplorerNode?, controller: RedshiftWindowController,
                                                open: RelationalOpenConnection) async -> RedshiftClusterModel? {
        let plane = SampleRedshiftControlPlane.shared
        let workspace = controller.workspace
        await waitForRedshiftQuiet(controller, "redshift cluster", "before the Cluster row is double-clicked")
        SampleRedshift.recorder.clear()
        plane.clearCalls()
        let opened = row.map { controller.openExplorerNode($0, connection: open) } ?? false
        guard let model = controller.redshiftClusterModel(on: open) else {
            check("redshift cluster: double-clicking the Cluster row opens the cluster’s tab", false, "\(opened)")
            return nil
        }
        model.appeared()
        let read = await waitFor(5) { model.cluster != nil && !model.isReading }
        let status = model.cluster.map(RedshiftClusterStatus.init)
        check("redshift cluster: double-clicking the Cluster row opens its tab, which asks AWS for the cluster’s status once and sends no SQL",
              opened && read && workspace.selectedTab?.model === model && model.tabTitle == "Cluster" && model.tabSymbol == "server.rack"
                  && plane.calls == ["DescribeClusters pugshop"] && SampleRedshift.recorder.sentSQL.isEmpty && status?.tone == .ready
                  && model.problem == nil && model.noAccess == nil,
              "\(plane.calls) \(SampleRedshift.recorder.sentSQL) \(status?.headline ?? "") \(model.problem?.text ?? "")")

        plane.clearCalls()
        model.refresh()
        let refreshed = await waitFor(5) { plane.calls.count == 1 && !model.isReading }
        let afterRefresh = plane.calls
        plane.clearCalls()
        try? await Task.sleep(for: .milliseconds(600))
        check("redshift cluster: Refresh asks AWS again, and with nothing under way the tab asks nothing on its own",
              refreshed && afterRefresh == ["DescribeClusters pugshop"] && plane.calls.isEmpty, "\(afterRefresh) \(plane.calls)")

        controller.showRedshiftClusterSnapshots(nil)
        let listed = await waitFor(5) { model.snapshotsReadAt != nil && !model.isReadingSnapshots }
        let dates = model.clusterSnapshots.compactMap(\.createdAt)
        model.snapshotKind = .manual
        let manual = model.shownClusterSnapshots
        model.snapshotKind = .automated
        let automated = model.shownClusterSnapshots
        model.snapshotKind = .all
        check("redshift cluster: Show Snapshots lists the cluster’s snapshots newest first, and shows the manual or the automated ones alone",
              listed && plane.calls == ["DescribeClusterSnapshots pugshop"] && model.snapshotsShown && model.clusterSnapshots.count == 3
                  && dates.count == 3 && dates == dates.sorted(by: >) && manual.count == 1 && manual.allSatisfy(\.isManual)
                  && automated.count == 2 && !automated.contains(where: \.isManual),
              "\(plane.calls) \(model.clusterSnapshots.map(\.identifier))")
        return model
    }

    /// Pause Cluster… and Resume Cluster….
    private static func checkRedshiftClusterPause(_ model: RedshiftClusterModel, row: RelationalExplorerNode?, controller: RedshiftWindowController) async {
        typealias C = RedshiftWindowController
        let plane = SampleRedshiftControlPlane.shared
        func can(_ action: Selector) -> Bool? { controller.canPerformAreaCommand(action) }

        plane.clearCalls()
        controller.pauseRedshiftCluster(nil)
        guard let pause = await shownClusterSheet() else {
            check("redshift cluster: Pause Cluster… shows what pausing does", false, model.note?.text ?? "")
            return
        }
        let review = pause.review
        let couldSendUntyped = pause.canSend
        pause.typedName = "pugshop2"
        let couldSendMistyped = pause.canSend
        pause.typedName = "pugshop"
        check("redshift cluster: Pause Cluster… says first that sessions end, running queries stop and storage is still billed, and sends nothing until the cluster’s identifier is typed",
              pause.title == "Pause the cluster “pugshop”?" && review?.interruption.contains("Every session on it ends and its running queries stop") == true
                  && review?.cost?.contains("stops billing its compute") == true && review?.cost?.contains("storage") == true
                  && review?.request == "Action=PauseCluster\nClusterIdentifier=pugshop" && review?.isDisruptive == true
                  && !couldSendUntyped && !couldSendMistyped && pause.canSend && plane.calls.isEmpty,
              "\(plane.calls) \(review?.request ?? "")")

        await pause.go()
        let following = RedshiftClusterSheetState.shown == nil && model.follow?.change == .pause && model.note?.text.hasPrefix("AWS is pausing") == true
        let refusesMore = model.refusal(of: .reboot) == "Wait until the change under way is done." && can(#selector(C.rebootRedshiftCluster(_:))) == false
        let paused = await waitFor(10) { model.follow == nil }
        let calls = plane.calls
        plane.clearCalls()
        try? await Task.sleep(for: .milliseconds(600))
        check("redshift cluster: once confirmed, the pause is sent and followed until AWS says the cluster is paused, and then the tab stops asking",
              following && refusesMore && paused && model.cluster?.isPaused == true && calls.first == "PauseCluster pugshop" && calls.count >= 2
                  && calls.dropFirst().allSatisfy { $0 == "DescribeClusters pugshop" }
                  && model.note?.text == "“pugshop” is paused. AWS bills only its storage until it’s resumed." && plane.calls.isEmpty,
              "\(calls) \(plane.calls) \(model.note?.text ?? "")")

        await model.perform(.resize)
        let menu = RelationalExplorerMenu(window: controller)
        if let row { controller.addRedshiftClusterItems(for: row, connection: model.connection, to: menu) }
        let offered = menu.items.map(\.title)
        check("redshift cluster: while it’s paused, Resize says to resume it first without asking AWS, and the menus offer Resume, not Pause",
              model.note?.text.hasSuffix("Resume it first.") == true && model.note?.isFailure == true && RedshiftClusterSheetState.shown == nil
                  && plane.calls.isEmpty && can(#selector(C.resizeRedshiftCluster(_:))) == false && can(#selector(C.resumeRedshiftCluster(_:))) == true
                  && can(#selector(C.pauseRedshiftCluster(_:))) == false && offered.contains("Resume Cluster…") && !offered.contains("Pause Cluster…"),
              "\(model.note?.text ?? "") \(offered)")

        await model.perform(.resume)
        let resume = RedshiftClusterSheetState.shown
        let asks = resume?.confirmName == nil && resume?.canSend == true && resume?.review?.cost == "AWS bills its compute by the hour again from when it resumes."
        await resume?.go()
        let resumed = await waitFor(10) { model.follow == nil }
        check("redshift cluster: Resume Cluster… needs no typing, and is followed until the cluster is available again",
              asks && resumed && model.cluster?.isAvailable == true && plane.calls.first == "ResumeCluster pugshop"
                  && model.note?.text == "“pugshop” is available again.",
              "\(plane.calls) \(model.note?.text ?? "")")
    }

    /// Reboot Cluster…, refused by AWS and then sent again.
    private static func checkRedshiftClusterReboot(_ model: RedshiftClusterModel) async {
        let plane = SampleRedshiftControlPlane.shared
        plane.clearCalls()
        plane.failNext("RebootCluster", with: SampleRedshiftControlPlane.refusal("InvalidClusterState", "The cluster pugshop is being modified by another operation.",
                                                                                 action: "redshift:RebootCluster", resource: "pugshop"))
        await model.perform(.reboot)
        guard let reboot = RedshiftClusterSheetState.shown else {
            check("redshift cluster: Reboot Cluster… shows what rebooting does", false, model.note?.text ?? "")
            return
        }
        let ends = reboot.review?.interruption.contains("Every session on it ends") == true && reboot.confirmName == "pugshop"
        reboot.typedName = "pugshop"
        await reboot.go()
        let refusal = reboot.refusal ?? ""
        check("redshift cluster: AWS’s refusal stays in the sheet in AWS’s words, so it can be sent again, and nothing is followed",
              ends && RedshiftClusterSheetState.shown === reboot && refusal.contains("AWS said: “The cluster pugshop is being modified by another operation.”")
                  && model.follow == nil && plane.calls == ["RebootCluster pugshop"],
              "\(refusal) \(plane.calls)")
        await reboot.go()
        let rebooted = await waitFor(10) { model.follow == nil }
        check("redshift cluster: sent again, the reboot is followed until the cluster is available",
              RedshiftClusterSheetState.shown == nil && rebooted && model.cluster?.isAvailable == true
                  && plane.calls.filter { $0 == "RebootCluster pugshop" }.count == 2 && model.note?.text == "“pugshop” has rebooted and is available.",
              "\(plane.calls) \(model.note?.text ?? "")")
    }

    /// Resize Cluster…: an elastic resize followed to its end, then a classic one cancelled.
    private static func checkRedshiftClusterResize(_ model: RedshiftClusterModel, row: RelationalExplorerNode?, controller: RedshiftWindowController) async {
        typealias C = RedshiftWindowController
        let plane = SampleRedshiftControlPlane.shared
        plane.clearCalls()
        await model.perform(.resize)
        guard let sizes = RedshiftClusterSheetState.shown else {
            check("redshift cluster: Resize Cluster… offers the sizes AWS does", false, model.note?.text ?? "")
            return
        }
        let offered = plane.calls == ["DescribeNodeConfigurationOptions pugshop"]
        let suggested = sizes.nodeType == "ra3.xlplus" && sizes.numberOfNodes == 3 && !sizes.isClassic
        let elasticCost = sizes.review?.cost ?? ""
        let elasticInterruption = sizes.review?.interruption ?? ""
        sizes.numberOfNodes = 6
        let classicForced = sizes.isClassic && sizes.review?.summary.hasPrefix("A classic resize") == true
            && sizes.review?.interruption.contains("read-only") == true
        sizes.nodeType = "ra3.4xlarge"
        let otherType = sizes.numberOfNodes == 2 && sizes.review?.cost?.contains("different rate") == true
        sizes.nodeType = "ra3.xlplus"
        sizes.numberOfNodes = 4
        sizes.isClassic = false
        let untyped = sizes.canSend
        sizes.typedName = "pugshop"
        check("redshift cluster: Resize Cluster… offers AWS’s sizes, suggests the next elastic one with what it costs, and makes a size elastic can’t reach classic",
              offered && suggested && elasticCost.contains("one and a half times") && elasticInterruption.contains("Connections are dropped briefly")
                  && classicForced && otherType && !untyped && sizes.canSend && sizes.resizeRequest?.numberOfNodes == 4
                  && sizes.resizeRequest?.isClassic == false,
              "\(plane.calls) \(elasticCost) | \(elasticInterruption)")

        plane.clearCalls()
        await sizes.go()
        let started = model.follow?.change == .resize(classic: false)
        let progressed = await waitFor(5) { model.resizeProgress?.status == "IN_PROGRESS" && (model.resizeProgress?.percentDone ?? 0) > 0 }
        let done = await waitFor(10) { model.follow == nil }
        check("redshift cluster: an elastic resize is sent as chosen, shows AWS’s progress, and is followed until AWS describes the new size",
              started && progressed && done && plane.calls.first == "ResizeCluster pugshop ra3.xlplus 4 elastic" && plane.calls.contains("DescribeResize pugshop")
                  && model.cluster?.numberOfNodes == 4 && model.note?.text == "The resize is done: “pugshop” has 4 ra3.xlplus nodes.",
              "\(plane.calls) \(model.note?.text ?? "")")

        // A classic resize takes five of the plane's steps: long enough to cancel.
        plane.step = .seconds(1)
        defer { plane.step = .milliseconds(300) }
        plane.clearCalls()
        await model.perform(.resize)
        guard let classic = RedshiftClusterSheetState.shown else {
            check("redshift cluster: Resize Cluster… opens again after a resize", false, model.note?.text ?? "")
            return
        }
        classic.numberOfNodes = 8
        classic.isClassic = true
        classic.typedName = "pugshop"
        let classicInterruption = classic.review?.interruption ?? ""
        await classic.go()
        let classicStarted = model.follow?.change == .resize(classic: true)
        let menu = RelationalExplorerMenu(window: controller)
        if let row { controller.addRedshiftClusterItems(for: row, connection: model.connection, to: menu) }
        let cancellable = controller.canPerformAreaCommand(#selector(C.cancelRedshiftClusterResize(_:))) == true
            && controller.canPerformAreaCommand(#selector(C.rebootRedshiftCluster(_:))) == false && menu.items.map(\.title).contains("Cancel Resize…")
        await model.perform(.cancelResize)
        let cancel = RedshiftClusterSheetState.shown
        let cancelTitle = cancel?.title
        await cancel?.go()
        let cancelling = model.follow?.change == .cancelResize
        let cancelled = await waitFor(10) { model.follow == nil }
        check("redshift cluster: a classic resize can be cancelled while it’s followed, and the cancel is followed until the cluster is as it was",
              classicInterruption.contains("read-only") && classicStarted && cancellable && cancelTitle == "Cancel the resize of “pugshop”?" && cancelling
                  && cancelled && plane.calls.contains("ResizeCluster pugshop ra3.xlplus 8 classic") && plane.calls.contains("CancelResize pugshop")
                  && model.cluster?.numberOfNodes == 4 && model.cluster?.isResizing == false
                  && model.note?.text == "The resize of “pugshop” was cancelled. It has 4 ra3.xlplus nodes, as before.",
              "\(plane.calls) \(model.note?.text ?? "")")
    }

    /// Create Snapshot….
    private static func checkRedshiftClusterSnapshot(_ model: RedshiftClusterModel) async {
        let plane = SampleRedshiftControlPlane.shared
        plane.clearCalls()
        await model.perform(RedshiftClusterAction.createSnapshot)
        guard let snapshot = RedshiftClusterSheetState.shown else {
            check("redshift cluster: Create Snapshot… asks for the snapshot’s name", false, model.note?.text ?? "")
            return
        }
        let suggested = RedshiftAWSClient.snapshotNameProblem(snapshot.snapshotName) == nil && snapshot.snapshotName.hasPrefix("pugshop-")
        snapshot.snapshotName = "Not a name!"
        let refusesName = snapshot.formProblem != nil && !snapshot.canSend
        snapshot.snapshotName = "pugshop-self-test"
        snapshot.retentionDays = 7
        let request = snapshot.review?.request ?? ""
        await snapshot.go()
        let followed = model.follow?.change == .snapshot("pugshop-self-test") && model.snapshotsShown
        let taken = await waitFor(10) { model.follow == nil }
        let newest = model.clusterSnapshots.first
        check("redshift cluster: Create Snapshot… takes only names AWS accepts, sends the retention chosen, and follows the snapshot until it’s taken",
              suggested && refusesName && request.contains("SnapshotIdentifier=pugshop-self-test") && request.contains("ManualSnapshotRetentionPeriod=7")
                  && followed && taken && plane.calls.first == "CreateClusterSnapshot pugshop pugshop-self-test"
                  && newest?.identifier == "pugshop-self-test" && newest?.status == "available" && newest?.retentionDays == 7
                  && model.note?.text == "The snapshot “pugshop-self-test” is taken.",
              "\(plane.calls) \(request) \(model.note?.text ?? "")")
    }

    /// A change under way goes on being followed when the tab is closed and opened again; returns the tab opened again.
    private static func checkRedshiftClusterReopened(_ model: RedshiftClusterModel, controller: RedshiftWindowController,
                                                     open: RelationalOpenConnection) async -> RedshiftClusterModel {
        let workspace = controller.workspace
        await model.perform(.pause)
        let pause = RedshiftClusterSheetState.shown
        pause?.typedName = "pugshop"
        await pause?.go()
        let followed = model.follow?.change == .pause
        if let tab = workspace.tab(of: model) { workspace.closeTab(tab.id) }
        let reopened = controller.openRedshiftCluster(on: open)
        reopened.appeared()
        let kept = reopened !== model && reopened.follow?.change == .pause
        let paused = await waitFor(10) { reopened.follow == nil }
        check("redshift cluster: a change under way is still followed after the tab is closed and opened again",
              followed && kept && paused && reopened.cluster?.isPaused == true && reopened.note?.text.hasSuffix("is paused. AWS bills only its storage until it’s resumed.") == true,
              "\(followed) \(kept) \(reopened.note?.text ?? "")")
        await reopened.perform(.resume)
        await RedshiftClusterSheetState.shown?.go()
        _ = await waitFor(10) { reopened.follow == nil }
        return reopened
    }

    /// No AWS access, and keys AWS refuses.
    private static func checkRedshiftClusterAccess(_ model: RedshiftClusterModel, controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        typealias C = RedshiftWindowController
        let plane = SampleRedshiftControlPlane.shared
        controller.workspace.treeSelection = .connection(open.id)
        plane.clearCalls()
        plane.answers = false
        await model.readAndWait()
        let noAccess = model.noAccess ?? ""
        let refusal = model.refusal(of: .reboot)
        let menuOff = controller.canPerformAreaCommand(#selector(C.rebootRedshiftCluster(_:))) == false
        plane.answers = true
        await model.readAndWait()
        check("redshift cluster: without AWS access the tab says how to add it on the connection’s AWS tab, asks nothing, and offers no changes",
              noAccess.contains("has no AWS access") && noAccess.contains("on the AWS tab") && refusal == "Add AWS access to “Self-Test Redshift” first."
                  && menuOff && plane.calls == ["DescribeClusters pugshop"] && model.noAccess == nil,
              "\(noAccess) | \(refusal ?? "none") \(plane.calls)")

        plane.failNext("DescribeClusters", with: SampleRedshiftControlPlane.refusal("ExpiredToken", "The security token included in the request is expired",
                                                                                    action: "redshift:DescribeClusters", status: 403))
        await model.readAndWait()
        let keys = model.problem
        model.editAWSSettings()
        let editing = await waitFor(5) {
            guard case .redshiftEditor(let editor)? = ConnectionManager.shownState?.page else { return false }
            return editor.tab == .aws && editor.draft.profile.id == open.id
        }
        ConnectionManager.closeIfOpen()
        await model.readAndWait()
        check("redshift cluster: keys AWS refuses are said in AWS’s words, and Edit AWS Settings… opens the connection’s settings on the AWS tab",
              keys?.isKeys == true && keys?.isFailure == true && keys?.text.contains("expired") == true && editing && model.problem == nil,
              "\(keys?.text ?? "none") \(editing)")
    }

    /// The change sheet, once a command shows it.
    private static func shownClusterSheet() async -> RedshiftClusterSheetState? {
        _ = await waitFor(5) { RedshiftClusterSheetState.shown != nil }
        return RedshiftClusterSheetState.shown
    }

    // MARK: A Serverless workgroup

    /// A Serverless connection in the same window: its row and commands, its tab, its capacity and its snapshots.
    private static func checkRedshiftWorkgroup(_ controller: RedshiftWindowController) async {
        typealias C = RedshiftWindowController
        let plane = SampleRedshiftControlPlane.shared
        let workspace = controller.workspace
        guard let app = workspace.app else { return }
        let saved = SampleRedshift.connection("Self-Test Redshift Serverless", deployment: .serverless)
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pw"))
        let open = workspace.connect(saved)
        let connected = await waitFor(15) { open.redshiftSession != nil && open.databases != nil }
        workspace.selectedTabID = nil
        workspace.treeSelection = .connection(open.id)
        func can(_ action: Selector) -> Bool? { controller.canPerformAreaCommand(action) }
        let commands = can(#selector(C.showRedshiftWorkgroup(_:))) == true && can(#selector(C.changeRedshiftWorkgroupCapacity(_:))) == true
            && can(#selector(C.createRedshiftWorkgroupSnapshot(_:))) == true && can(#selector(C.showRedshiftCluster(_:))) == false
            && can(#selector(C.pauseRedshiftCluster(_:))) == false
        if connected, open.explorerRoots == nil { await open.loadExplorerRoots() }
        let row = open.explorerRoots?.last
        let menu = RelationalExplorerMenu(window: controller)
        if let row { controller.addRedshiftClusterItems(for: row, connection: open, to: menu) }
        check("redshift cluster: a Serverless connection’s last row is the Workgroup, with the workgroup’s commands on and the cluster’s off",
              connected && commands && row?.kind == RedshiftExplorerKind.workgroup.rawValue && row?.title == "Workgroup" && row?.detail == "pugshop"
                  && menu.items.map(\.title) == ["Show Workgroup", "Show Snapshots", "Change Capacity…", "Create Snapshot…"],
              "\(open.state) \(open.explorerRoots?.map(\.title) ?? []) \(menu.items.map(\.title))")

        plane.clearCalls()
        let opened = row.map { controller.openExplorerNode($0, connection: open) } ?? false
        if let model = controller.redshiftClusterModel(on: open) {
            model.appeared()
            let read = await waitFor(5) { model.workgroup != nil && model.namespace != nil && !model.isReading }
            check("redshift cluster: the Workgroup tab asks Redshift Serverless for the workgroup and its namespace, and nothing else",
                  opened && read && model.tabTitle == "Workgroup" && model.tabSymbol == "cloud" && plane.calls == ["GetWorkgroup pugshop", "GetNamespace pugshop-ns"]
                      && model.workgroup?.baseCapacity == 8 && model.workgroup?.maxCapacity == 64 && model.cluster == nil,
                  "\(plane.calls) \(model.problem?.text ?? "")")
            await checkRedshiftWorkgroupCapacity(model)
            await checkRedshiftWorkgroupSnapshot(model)
        } else {
            check("redshift cluster: double-clicking the Workgroup row opens the workgroup’s tab", false, "\(opened)")
        }
        workspace.disconnect(saved.id)
        await app.library.delete([saved.id])
    }

    private static func checkRedshiftWorkgroupCapacity(_ model: RedshiftClusterModel) async {
        let plane = SampleRedshiftControlPlane.shared
        plane.clearCalls()
        await model.perform(.changeCapacity)
        guard let capacity = RedshiftClusterSheetState.shown else {
            check("redshift cluster: Change Capacity… shows the workgroup’s capacity", false, model.note?.text ?? "")
            return
        }
        let starts = capacity.base == 8 && capacity.maximum == 64 && capacity.formProblem != nil && !capacity.canSend
        capacity.base = 128
        let raised = capacity.maximum == 128
        let review = capacity.review
        let requests = review?.request.components(separatedBy: "\n") ?? []
        check("redshift cluster: Change Capacity… raises the maximum to a base above it, sends the maximum first, and says what an RPU-hour costs without prices",
              starts && raised && requests == ["UpdateWorkgroup {\"workgroupName\":\"pugshop\",\"maxCapacity\":128}",
                                               "UpdateWorkgroup {\"workgroupName\":\"pugshop\",\"baseCapacity\":128}"]
                  && review?.cost == RedshiftClusterReview.rpuHourSentence(region: SampleRedshiftData.region) && review?.cost?.contains("$") == false
                  && review?.interruption.contains("may cancel some running queries") == true && capacity.confirmName == nil && capacity.canSend
                  && plane.calls.isEmpty,
              "\(requests) \(plane.calls)")

        await capacity.go()
        let changing = RedshiftClusterSheetState.shown == nil && model.follow?.change == .capacity(base: 128, max: 128)
        let changed = await waitFor(10) { model.follow == nil }
        let updates = plane.calls.filter { $0.hasPrefix("UpdateWorkgroup") }
        check("redshift cluster: the capacity is changed one setting at a time, and followed until the workgroup is available with both",
              changing && changed && updates == ["UpdateWorkgroup pugshop maxCapacity=128", "UpdateWorkgroup pugshop baseCapacity=128"]
                  && model.workgroup?.baseCapacity == 128 && model.workgroup?.maxCapacity == 128
                  && model.note?.text == "The capacity of “pugshop” is changed: a base of 128 RPUs, and at most 128 RPUs.",
              "\(plane.calls) \(model.note?.text ?? "")")

        plane.clearCalls()
        plane.failNext("UpdateWorkgroup", with: SampleRedshiftControlPlane.refusal("ConflictException", "There is an operation running on the workgroup. Try again later.",
                                                                                   action: "redshift-serverless:UpdateWorkgroup", resource: "pugshop"))
        await model.perform(.changeCapacity)
        if let again = RedshiftClusterSheetState.shown {
            again.maximum = 256
            await again.go()
        }
        let refused = await waitFor(5) { model.note?.isFailure == true && model.follow == nil }
        let readAgain = await waitFor(5) { plane.calls.contains("GetNamespace pugshop-ns") && !model.isReading }
        check("redshift cluster: AWS’s refusal of a capacity change is said in AWS’s words, and the workgroup is read again as it is",
              refused && readAgain && model.note?.text.contains("AWS said: “There is an operation running on the workgroup. Try again later.”") == true
                  && plane.calls.first == "UpdateWorkgroup pugshop maxCapacity=256" && model.workgroup?.maxCapacity == 128,
              "\(plane.calls) \(model.note?.text ?? "")")
    }

    private static func checkRedshiftWorkgroupSnapshot(_ model: RedshiftClusterModel) async {
        let plane = SampleRedshiftControlPlane.shared
        plane.clearCalls()
        await model.perform(RedshiftWorkgroupAction.createSnapshot)
        guard let snapshot = RedshiftClusterSheetState.shown else {
            check("redshift cluster: Create Snapshot… for a workgroup asks for the snapshot’s name", false, model.note?.text ?? "")
            return
        }
        let suggested = snapshot.snapshotName.hasPrefix("pugshop-ns-") && snapshot.title == "Create a snapshot of “pugshop-ns”"
        snapshot.snapshotName = "pugshop-ns-self-test"
        snapshot.retentionDays = 7
        let request = snapshot.review?.request ?? ""
        await snapshot.go()
        let taken = await waitFor(10) { model.follow == nil }
        let newest = model.serverlessSnapshots.first
        check("redshift cluster: a workgroup’s snapshot is of its namespace, sent with the retention chosen, and followed until it’s taken",
              suggested && taken
                  && request == "CreateSnapshot {\"namespaceName\":\"pugshop-ns\",\"snapshotName\":\"pugshop-ns-self-test\",\"retentionPeriod\":7}"
                  && plane.calls.first == "CreateSnapshot pugshop-ns pugshop-ns-self-test" && newest?.name == "pugshop-ns-self-test"
                  && newest?.status == "AVAILABLE" && model.note?.text == "The snapshot “pugshop-ns-self-test” is taken.",
              "\(plane.calls) \(request) \(model.note?.text ?? "")")
    }

    // MARK: Live

    /// Checks the area in a Redshift window signed in to the local Redshift stand-in, as part of `-DBSelfTestRedshift YES`
    /// when `-DBSelfTestRedshiftAreas` names "cluster" or isn't given (SelfTest+RedshiftLive.swift). The stand-in's
    /// connection has no AWS settings; the checks that ask AWS use connections of their own, signed with the stand-in's
    /// test keys and sent only to its fake AWS endpoint on this Mac, as `-DBRedshiftStandIn`'s line gives them (else
    /// `PUGGLEDB_LIVE_REDSHIFT_AWS` and its keys' variables). Pausing, resuming, rebooting and resizing are done to the
    /// stand-in's paused cluster, which no session uses, and leave it paused, as it began. Check names start "redshift
    /// live cluster".
    static func checkRedshiftLiveCluster(_ run: RedshiftLiveRun) async {
        let controller = run.controller
        let workspace = controller.workspace
        workspace.selectedTabID = nil
        workspace.treeSelection = .connection(run.open.id)
        let tab = controller.openRedshiftCluster(on: run.open)
        await tab.readAndWait()
        check("redshift live cluster: a connection without AWS settings says how to add AWS access on its AWS tab, and asks AWS nothing",
              tab.noAccess?.contains("on the AWS tab") == true && tab.cluster == nil && tab.problem == nil,
              tab.noAccess ?? tab.problem?.text ?? "")
        workspace.closeTabs { $0.model === tab }

        let environment = ProcessInfo.processInfo.environment
        let line = DebugLaunchOptions.redshiftStandIn
        let endpoint = AWSServiceEndpoints.override ?? line?.awsURL ?? environment["PUGGLEDB_LIVE_REDSHIFT_AWS"].flatMap(URL.init(string:))
        let keys = DebugLaunchOptions.redshiftTestKeys
            ?? environment["PUGGLEDB_LIVE_REDSHIFT_AWS_ACCESS_KEY_ID"].flatMap { id in
                environment["PUGGLEDB_LIVE_REDSHIFT_AWS_SECRET_ACCESS_KEY"].map { (accessKeyID: id, secretAccessKey: $0) }
            }
        guard let endpoint, ["127.0.0.1", "localhost", "::1"].contains(endpoint.host ?? ""),
              let key = keys?.accessKeyID, !key.isEmpty, let secret = keys?.secretAccessKey, !secret.isEmpty else {
            check("redshift live cluster: the run has the stand-in’s fake AWS endpoint on this Mac and its test keys", false,
                  "\(AWSServiceEndpoints.override?.absoluteString ?? "none")")
            return
        }
        let endpointBefore = AWSServiceEndpoints.override
        AWSServiceEndpoints.override = endpoint
        RedshiftClusterModel.intervalScale = 0.1
        let lineRegion = line.map(\.region).flatMap { $0.isEmpty ? nil : $0 }
        let region = lineRegion ?? environment["PUGGLEDB_LIVE_REDSHIFT_REGION"] ?? run.open.redshiftProfile?.effectiveRegion ?? "us-east-1"
        let pausedCluster = line?.endpoints.first { $0.deployment == RedshiftDeployment.provisioned.rawValue && $0.status.lowercased() == "paused" }?.target
            ?? "puggledb-paused"
        let availableCluster = line?.endpoints.first { $0.deployment == RedshiftDeployment.provisioned.rawValue && $0.isAvailable }?.target
            ?? "puggledb-test"
        let workgroupName = line?.endpoints.first { $0.deployment == RedshiftDeployment.serverless.rawValue }?.target ?? "puggledb-wg"
        var secrets = ConnectionSecrets()
        secrets.awsSecretAccessKey = secret
        func connection(_ name: String, serverless: Bool, target: String) -> SavedConnection {
            var profile = serverless
                ? RedshiftProfile(name: name, deployment: .serverless, workgroupName: target, region: region, authentication: .password)
                : RedshiftProfile(name: name, clusterIdentifier: target, region: region, authentication: .password)
            profile.aws = RedshiftAWSSettings(credentials: .accessKey(accessKeyID: key))
            return SavedConnection(redshift: profile)
        }
        let cluster = connection("Self-Test Redshift Live Cluster", serverless: false, target: pausedCluster)
        let workgroup = connection("Self-Test Redshift Live Workgroup", serverless: true, target: workgroupName)
        let wrong = connection("Self-Test Redshift Live Wrong Keys", serverless: false, target: availableCluster)
        var wrongSecrets = ConnectionSecrets()
        wrongSecrets.awsSecretAccessKey = String(secret.reversed())
        try? await run.app.library.save(cluster, secrets: secrets)
        try? await run.app.library.save(workgroup, secrets: secrets)
        try? await run.app.library.save(wrong, secrets: wrongSecrets)

        await checkRedshiftLiveClusterChanges(RedshiftClusterModel(connection: RelationalOpenConnection(saved: cluster, workspace: workspace), window: controller),
                                              identifier: pausedCluster)
        await checkRedshiftLiveWorkgroup(RedshiftClusterModel(connection: RelationalOpenConnection(saved: workgroup, workspace: workspace), window: controller),
                                         name: workgroupName)

        let refused = RedshiftClusterModel(connection: RelationalOpenConnection(saved: wrong, workspace: workspace), window: controller)
        await refused.readAndWait()
        check("redshift live cluster: keys AWS refuses are said in AWS’s words, with the connection’s AWS settings offered",
              refused.problem?.isKeys == true && refused.cluster == nil, refused.problem?.text ?? "read")
        refused.close()

        RedshiftClusterSheetState.shown?.close()
        await run.app.library.delete([cluster.id, workgroup.id, wrong.id])
        RedshiftClusterModel.intervalScale = 1
        AWSServiceEndpoints.override = endpointBefore
    }

    /// Resume, reboot, a classic resize cancelled, a snapshot, and a pause, of the stand-in's paused cluster.
    private static func checkRedshiftLiveClusterChanges(_ model: RedshiftClusterModel, identifier: String) async {
        await model.readAndWait()
        check("redshift live cluster: the tab reads the cluster’s status from AWS with the connection’s AWS keys",
              model.cluster?.identifier == identifier && model.cluster?.isPaused == true && model.problem == nil,
              "\(model.cluster?.status ?? "") \(model.problem?.text ?? "")")
        guard model.cluster?.isPaused == true else {
            model.close()
            return
        }

        func confirm(_ action: RedshiftClusterAction) async -> String? {
            await model.perform(action)
            guard let sheet = RedshiftClusterSheetState.shown else { return model.note?.text ?? "no sheet" }
            sheet.typedName = sheet.confirmName ?? ""
            await sheet.go()
            if let refusal = sheet.refusal {
                sheet.close()
                return refusal
            }
            return nil
        }

        let resumeRefusal = await confirm(.resume)
        let resumed = await waitFor(90) { model.follow == nil }
        check("redshift live cluster: Resume is sent and followed until AWS describes the cluster available",
              resumeRefusal == nil && resumed && model.cluster?.isAvailable == true && model.note?.isFailure == false,
              "\(resumeRefusal ?? "") \(model.cluster?.status ?? "") \(model.note?.text ?? "")")

        let rebootRefusal = await confirm(.reboot)
        let rebooted = await waitFor(90) { model.follow == nil }
        check("redshift live cluster: Reboot is sent and followed until AWS describes the cluster available",
              rebootRefusal == nil && rebooted && model.cluster?.isAvailable == true && model.note?.isFailure == false,
              "\(rebootRefusal ?? "") \(model.cluster?.status ?? "") \(model.note?.text ?? "")")

        let before = model.cluster.map { ($0.nodeType, $0.numberOfNodes) }
        await model.perform(.resize)
        var resizeRefusal: String?
        if let sizes = RedshiftClusterSheetState.shown {
            sizes.isClassic = true
            sizes.typedName = sizes.confirmName ?? ""
            await sizes.go()
            if let refusal = sizes.refusal {
                resizeRefusal = refusal
                sizes.close()
            }
        } else {
            resizeRefusal = model.note?.text ?? "no sheet"
        }
        let resizing = await waitFor(30) { model.cluster?.isResizing == true }
        var cancelRefusal: String?
        if resizing { cancelRefusal = await confirm(.cancelResize) }
        let cancelled = await waitFor(120) { model.follow == nil }
        let after = model.cluster.map { ($0.nodeType, $0.numberOfNodes) }
        check("redshift live cluster: a classic resize from AWS’s sizes is sent, and cancelled while it’s under way, leaving the cluster as it was",
              resizeRefusal == nil && resizing && cancelRefusal == nil && cancelled && after?.0 == before?.0 && after?.1 == before?.1
                  && model.cluster?.isAvailable == true,
              "\(resizeRefusal ?? "") \(cancelRefusal ?? "") \(model.cluster?.status ?? "") \(model.resizeProgress?.status ?? "") \(model.note?.text ?? "")")

        await model.perform(RedshiftClusterAction.createSnapshot)
        var name = ""
        var snapshotRefusal: String?
        if let sheet = RedshiftClusterSheetState.shown {
            sheet.retentionDays = 1
            name = sheet.snapshotName
            await sheet.go()
            if let refusal = sheet.refusal {
                snapshotRefusal = refusal
                sheet.close()
            }
        }
        let taken = await waitFor(90) { model.follow == nil }
        check("redshift live cluster: a manual snapshot is taken with the retention chosen, and listed first",
              snapshotRefusal == nil && taken && !name.isEmpty && model.clusterSnapshots.first?.identifier == name
                  && model.clusterSnapshots.first?.status.lowercased() == "available" && model.clusterSnapshots.first?.retentionDays == 1,
              "\(snapshotRefusal ?? "") \(model.clusterSnapshots.prefix(2).map { "\($0.identifier) \($0.status)" }) \(model.note?.text ?? "")")

        let pauseRefusal = await confirm(.pause)
        let paused = await waitFor(90) { model.follow == nil }
        check("redshift live cluster: Pause is sent and followed until AWS describes the cluster paused, as it began",
              pauseRefusal == nil && paused && model.cluster?.isPaused == true,
              "\(pauseRefusal ?? "") \(model.cluster?.status ?? "") \(model.note?.text ?? "")")
        model.close()
    }

    /// The stand-in's workgroup: its status, its maximum capacity changed and changed back, and a snapshot.
    private static func checkRedshiftLiveWorkgroup(_ model: RedshiftClusterModel, name: String) async {
        await model.readAndWait()
        check("redshift live cluster: the Workgroup tab reads the workgroup and its namespace from Redshift Serverless",
              model.workgroup?.name == name && model.namespace != nil && model.namespace?.name == model.workgroup?.namespaceName && model.problem == nil,
              "\(model.workgroup?.status ?? "") \(model.problem?.text ?? "")")
        guard let workgroup = model.workgroup, workgroup.isAvailable else {
            model.close()
            return
        }
        let base = workgroup.baseCapacity ?? 8
        let original = workgroup.maxCapacity
        let maximum = RedshiftCapacityChoices.maximums(base: base, current: original).first { $0 != original && $0 > base } ?? base * 2

        func setMaximum(_ value: Int) async -> String? {
            await model.perform(.changeCapacity)
            guard let sheet = RedshiftClusterSheetState.shown else { return model.note?.text ?? "no sheet" }
            sheet.maximum = value
            await sheet.go()
            if let refusal = sheet.refusal {
                sheet.close()
                return refusal
            }
            _ = await waitFor(120) { model.follow == nil }
            return model.note?.isFailure == true ? model.note?.text : nil
        }

        let refusal = await setMaximum(maximum)
        check("redshift live cluster: the workgroup’s maximum capacity is changed and followed until AWS describes it",
              refusal == nil && model.workgroup?.maxCapacity == maximum && model.workgroup?.isAvailable == true,
              "\(refusal ?? "") \(model.workgroup?.maxCapacity.map(String.init) ?? "none") \(model.note?.text ?? "")")
        if let original { _ = await setMaximum(original) }

        await model.perform(RedshiftWorkgroupAction.createSnapshot)
        var name = ""
        var snapshotRefusal: String?
        if let sheet = RedshiftClusterSheetState.shown {
            sheet.retentionDays = 1
            name = sheet.snapshotName
            await sheet.go()
            if let refusal = sheet.refusal {
                snapshotRefusal = refusal
                sheet.close()
            }
        }
        let taken = await waitFor(90) { model.follow == nil }
        check("redshift live cluster: a snapshot of the workgroup’s namespace is taken, and listed first",
              snapshotRefusal == nil && taken && !name.isEmpty && model.serverlessSnapshots.first?.name == name
                  && model.serverlessSnapshots.first?.status.uppercased() == "AVAILABLE",
              "\(snapshotRefusal ?? "") \(model.serverlessSnapshots.prefix(2).map { "\($0.name) \($0.status)" }) \(model.note?.text ?? "")")
        model.close()
    }
}
#endif
