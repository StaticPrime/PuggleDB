import AppKit
import PuggleDBKit
import SwiftUI

/// The Restore Database sheet: where the backups come from and where they go, the time line and the plan (General),
/// where the database's files go (Files), and the state it's left in (Options), over the T-SQL it runs.
struct SQLServerRestoreSheet: View {
    @Bindable var model: SQLServerRestoreSheetModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Restore a Database").font(.db(15, .bold))
                Text("Backups are read and restored on the server, “\(model.connection.name)”. Times are the server’s (\(model.clock?.offsetText ?? "…")).")
                    .font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)
            Picker("Page", selection: $model.page) {
                ForEach(SQLServerRestoreSheetModel.Page.allCases) { page in Text(page.rawValue).tag(page) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
            Divider()
            Group {
                switch model.page {
                case .general: SQLServerRestoreGeneralPage(model: model)
                case .files: SQLServerRestoreFilesPage(model: model)
                case .options: SQLServerRestoreOptionsPage(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .disabled(model.isRunning || model.result != nil)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                SQLServerDataSQLBox(sql: model.scriptText, syntax: model.connection.dataSyntax, width: 820, maximumHeight: 100)
                if model.result == nil { SQLServerDataProblems(problems: model.problems) }
                if model.isRunning, let progress = model.progress {
                    SQLServerDataProgress(text: "Step \(min(progress.batch + 1, progress.batchCount)) of \(progress.batchCount): \(progress.description) (\(progress.percent)%)",
                                          fraction: progress.fraction)
                }
                if let failure = model.failure { SQLServerDataFailure(text: failure) }
                if let result = model.result { SQLServerDataSuccess(text: result.summary) }
            }
            .padding(18)
            Divider()
            HStack {
                if model.result == nil {
                    Button("Save as Task…") { model.saveAsTask() }
                        .disabled(model.restoreTask == nil || model.isRunning)
                        .help("Save the restore as a task (a test restore under another name, say), to run again or on a schedule")
                }
                Spacer()
                if model.result != nil {
                    Button("Done") { model.close() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { model.close() }.keyboardShortcut(.cancelAction).disabled(model.isRunning)
                    Button("Restore") { Task { await model.run() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.script == nil || model.isRunning || model.connection.isReadOnly)
                }
            }
            .padding(14)
        }
        .frame(minWidth: 860, idealWidth: 900, minHeight: 560, idealHeight: 740)
    }
}

// MARK: General

/// Where the backups come from, the database restored into, the point restored to, and the plan.
struct SQLServerRestoreGeneralPage: View {
    @Bindable var model: SQLServerRestoreSheetModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 24) {
                SQLServerDataSection("Source") {
                    Picker("Source", selection: $model.source) {
                        Text("The server’s backup history").tag(SQLServerRestoreSheetModel.Source.history)
                        Text("Backup files on the server").tag(SQLServerRestoreSheetModel.Source.files)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    if model.source == .history {
                        FieldRow("Database", width: 70) {
                            // By the names' scalars: of two that differ only in how an accent is written, each is a choice.
                            Picker("Database", selection: $model.historyDatabaseName) {
                                ForEach(model.databaseNames, id: \.scalarName) { name in Text(name).tag(name.scalarName) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    } else {
                        filesList
                    }
                }
                .frame(width: 380, alignment: .leading)
                SQLServerDataSection("Destination") {
                    FieldRow("Database", width: 70) {
                        TextField("Database", text: Binding(get: { model.target }, set: { model.typeTarget($0) }))
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Database to restore into")
                    }
                    if model.targetExists {
                        Text("“\(model.target)” is on the server: restoring replaces it.").font(.db(11)).foregroundStyle(Theme.warning)
                    }
                    FieldRow("Restore to", width: 70) {
                        Picker("Restore to", selection: $model.pointChoice) {
                            Text("The newest point the backups reach").tag(SQLServerRestoreSheetModel.PointChoice.latest)
                            Text("A moment in time").tag(SQLServerRestoreSheetModel.PointChoice.time)
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    if model.pointChoice == .time {
                        FieldRow("", width: 70) {
                            DatePicker("Moment", selection: $model.pointTime, displayedComponents: [.date, .hourAndMinute])
                                .labelsHidden()
                                .environment(\.timeZone, model.zone)
                            Text(model.clock?.offsetText ?? "").foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }
            .font(.db(12))
            if model.isLoading {
                ProgressView("Reading the backups…").controlSize(.small)
            } else if let problem = model.loadProblem {
                SQLServerDataFailure(text: problem)
            }
            ForEach(model.fileProblems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(11.5)).foregroundStyle(Theme.warning)
            }
            if let range = model.timelineRange {
                SQLServerRestoreTimelineView(timeline: model.timeline, range: range, zone: model.zone,
                                             point: model.pointChoice == .time ? model.pointTime : nil) { date in model.choosePoint(date) }
                    .frame(height: 84)
            }
            planTable
            if !model.plan.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(model.plan.warnings, id: \.self) { warning in
                        Label(warning, systemImage: "info.circle").font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(18)
    }

    private var filesList: some View {
        VStack(alignment: .leading, spacing: 6) {
            List(model.backupFiles, id: \.self, selection: $model.selectedFile) { path in
                Text(path).font(.code(11)).lineLimit(1).truncationMode(.middle)
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(height: 70)
            HStack {
                Button("Add…") { model.addFiles() }
                Button("Remove") { model.removeFile() }.disabled(model.selectedFile == nil)
            }
        }
    }

    private var planTable: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Backups to Restore").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                Spacer()
                if !model.plan.sourceDatabase.isEmpty {
                    Text("Backups of “\(model.plan.sourceDatabase)”").font(.db(11)).foregroundStyle(Theme.textTertiary)
                }
            }
            Table(model.plan.steps, selection: $model.selectedStep) {
                TableColumn("#") { step in
                    Text("\((model.plan.steps.firstIndex { $0.id == step.id } ?? 0) + 1)").monospacedDigit()
                }
                .width(24)
                TableColumn("Type") { step in
                    Text(step.isTailLog ? "Tail of the log" : step.backup.type.displayName + (step.backup.isCopyOnly ? " (copy-only)" : ""))
                }
                .width(min: 70, ideal: 100)
                TableColumn("Finished") { step in
                    Text(step.isTailLog ? "When restoring" : SQLServerDataTime.full(step.backup.finished, in: model.zone)).foregroundStyle(Theme.textSecondary)
                }
                .width(min: 110, ideal: 150)
                TableColumn("Stops At") { step in
                    Text(step.stopAt.map { SQLServerDataTime.full($0, in: model.zone) } ?? "").foregroundStyle(Theme.textSecondary)
                }
                .width(min: 70, ideal: 120)
                TableColumn("File") { step in
                    Text(step.backup.devices.map { SQLServerServerPath.lastComponent($0.path) }.joined(separator: ", ") + (step.isTailLog ? "" : " #\(step.backup.position)"))
                        .font(.code(11)).lineLimit(1).truncationMode(.middle).help(step.backup.devices.map(\.path).joined(separator: "\n"))
                }
                .width(min: 120, ideal: 200)
                TableColumn("Size") { step in Text(SQLServerDataText.size(step.backup.compressedSize ?? step.backup.size)).monospacedDigit() }
                    .width(min: 50, ideal: 70)
                TableColumn("LSNs") { step in
                    Text([step.backup.firstLSN?.digits, step.backup.lastLSN?.digits].compactMap { $0 }.joined(separator: " → "))
                        .font(.code(10.5)).foregroundStyle(Theme.textTertiary).lineLimit(1)
                }
                .width(min: 80, ideal: 160)
            }
            .font(.db(12))
            .frame(minHeight: 110)
            .overlay {
                if model.plan.steps.isEmpty, !model.isLoading {
                    Text(model.plan.problem ?? (model.source == .files && model.backupFiles.isEmpty ? "Add the backup files to restore from." : "No backups to restore."))
                        .font(.db(12)).foregroundStyle(model.plan.problem == nil ? Theme.textSecondary : Theme.warning)
                        .multilineTextAlignment(.center).padding()
                }
            }
            if let reason = model.plan.steps.first(where: { $0.id == model.selectedStep })?.reason ?? model.plan.steps.first?.reason {
                Label(reason, systemImage: "text.bubble").font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Why: " + reason)
            }
        }
    }
}

/// The backups on a time line: full backups as large triangles, differentials as small ones, the spans the log
/// backups cover shaded, and a red line at the moment restored to. Clicking or dragging chooses a moment (the nearest
/// one the backups can restore to); the arrow keys move it a quarter of an hour.
struct SQLServerRestoreTimelineView: View {
    let timeline: SQLServerRestoreTimeline
    let range: ClosedRange<Date>
    let zone: TimeZone
    /// The moment chosen; nil for the newest point.
    let point: Date?
    let choose: (Date?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geometry in
                Canvas { context, size in
                    draw(in: &context, size: size)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    choose(date(at: value.location.x, width: geometry.size.width))
                })
            }
            .frame(height: 52)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            HStack(spacing: 12) {
                Text(SQLServerDataTime.full(range.lowerBound, in: zone))
                Spacer()
                legend("arrowtriangle.down.fill", "Full", Theme.accent)
                legend("arrowtriangle.down", "Differential", Theme.accent)
                legend("rectangle.fill", "Log backups", Theme.success)
                legend("line.diagonal", point == nil ? "Newest point" : "Restore point", Theme.danger)
                Spacer()
                Text(SQLServerDataTime.full(range.upperBound, in: zone))
            }
            .font(.db(10.5))
            .foregroundStyle(Theme.textTertiary)
        }
        .accessibilityElement()
        .accessibilityLabel("Backup time line")
        .accessibilityValue(point.map { "Restore to " + SQLServerDataTime.full($0, in: zone) } ?? "Restore to the newest point")
        .accessibilityAdjustableAction { direction in
            let current = point ?? range.upperBound
            switch direction {
            case .increment: choose(min(current.addingTimeInterval(900), range.upperBound))
            case .decrement: choose(max(current.addingTimeInterval(-900), range.lowerBound))
            @unknown default: break
            }
        }
    }

    private func legend(_ symbol: String, _ text: String, _ color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).foregroundStyle(color).font(.system(size: 9))
            Text(text)
        }
    }

    private var span: TimeInterval { max(range.upperBound.timeIntervalSince(range.lowerBound), 1) }

    private func x(_ date: Date, width: CGFloat) -> CGFloat {
        CGFloat(date.timeIntervalSince(range.lowerBound) / span) * width
    }

    private func date(at x: CGFloat, width: CGFloat) -> Date {
        range.lowerBound.addingTimeInterval(span * Double(min(max(x / max(width, 1), 0), 1)))
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let track = CGRect(x: 0, y: size.height * 0.55, width: size.width, height: 6)
        context.fill(Path(roundedRect: track, cornerRadius: 3), with: .color(Theme.divider))
        for coverage in timeline.logCoverage {
            let start = x(coverage.lowerBound, width: size.width)
            let end = x(coverage.upperBound, width: size.width)
            let rect = CGRect(x: start, y: track.minY - 3, width: max(end - start, 2), height: track.height + 6)
            context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(Theme.success.opacity(0.45)))
        }
        func triangle(at date: Date, size triangleSize: CGFloat, filled: Bool) {
            let center = x(date, width: size.width)
            var path = Path()
            path.move(to: CGPoint(x: center - triangleSize / 2, y: track.minY - triangleSize - 2))
            path.addLine(to: CGPoint(x: center + triangleSize / 2, y: track.minY - triangleSize - 2))
            path.addLine(to: CGPoint(x: center, y: track.minY - 2))
            path.closeSubpath()
            if filled {
                context.fill(path, with: .color(Theme.accent))
            } else {
                context.stroke(path, with: .color(Theme.accent), lineWidth: 1.5)
            }
        }
        for full in timeline.fullBackups { triangle(at: full, size: 14, filled: true) }
        for differential in timeline.differentialBackups { triangle(at: differential, size: 9, filled: false) }
        let chosen = point ?? (timeline.logCoverage.map(\.upperBound) + timeline.fullBackups + timeline.differentialBackups).max()
        if let chosen {
            let position = x(chosen, width: size.width)
            var line = Path()
            line.move(to: CGPoint(x: position, y: 2))
            line.addLine(to: CGPoint(x: position, y: size.height - 2))
            context.stroke(line, with: .color(Theme.danger), style: StrokeStyle(lineWidth: 2, dash: point == nil ? [3, 2] : []))
        }
    }
}

// MARK: Files

/// Where the backup's database files go on this server.
struct SQLServerRestoreFilesPage: View {
    @Bindable var model: SQLServerRestoreSheetModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Put every file in these folders, named after the database restored into", isOn: $model.relocatesAll)
                .toggleStyle(.checkbox)
            if model.relocatesAll {
                folderRow("Data files", text: $model.dataFolder, purpose: .data)
                folderRow("Log files", text: $model.logFolder, purpose: .log)
            }
            if let problem = model.filesProblem { SQLServerDataFailure(text: problem) }
            Table(model.filesInBackup) {
                TableColumn("Logical Name") { file in Text(file.logicalName).font(.code(11.5)) }
                    .width(min: 90, ideal: 130)
                TableColumn("Type") { file in Text(Self.kind(file.kind)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 50, ideal: 70)
                TableColumn("Original Path") { file in
                    Text(file.physicalName).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle).help(file.physicalName)
                }
                .width(min: 140, ideal: 240)
                TableColumn("Restore As") { file in
                    TextField("Path on the server", text: Binding(get: { model.restorePath(of: file) }, set: { model.editedMoves[file.logicalName] = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .accessibilityLabel("Where \(file.logicalName) goes")
                }
                .width(min: 200, ideal: 320)
            }
            .font(.db(12))
            .overlay {
                if model.filesInBackup.isEmpty {
                    Text("The plan’s first backup’s files show here.").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
            }
            Text("A file keeps its path when this server writes paths the same way and the database keeps its name; otherwise it goes to the server’s default folders. Every path is on the server.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.db(12))
        .padding(18)
    }

    private func folderRow(_ label: String, text: Binding<String>, purpose: SQLServerRememberedFolders.Purpose) -> some View {
        FieldRow(label, width: 80) {
            TextField("Folder on the server", text: text).textFieldStyle(.roundedBorder).font(.code(11.5))
            Button("Choose…") {
                SQLServerFolderBrowserModel.present(connection: model.connection, purpose: purpose, mode: .folder, title: "Choose a Folder",
                                                    startingAt: text.wrappedValue, over: model.window) { paths in
                    if let path = paths.first { text.wrappedValue = path }
                }
            }
        }
    }

    static func kind(_ kind: SQLServerBackupFile.Kind) -> String {
        switch kind {
        case .data: "Data"
        case .log: "Log"
        case .fullText: "Full-text"
        case .container: "Container"
        }
    }
}

// MARK: Options

/// What happens to the database and to its connections.
struct SQLServerRestoreOptionsPage: View {
    @Bindable var model: SQLServerRestoreSheetModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SQLServerDataSection("Restore") {
                    Toggle("Overwrite the existing database (WITH REPLACE)", isOn: $model.replaces)
                    Toggle("Keep its replication settings (only when it’s recovered)", isOn: $model.keepsReplication)
                    Toggle("Leave it open only to db_owner, dbcreator and sysadmin members", isOn: $model.restrictsAccess)
                    Toggle("Check the backups’ checksums as they’re read", isOn: $model.checksum)
                    Toggle("Go on past damaged pages, to get out what can be got", isOn: $model.continuesAfterError)
                }
                SQLServerDataSection("State Afterwards") {
                    Picker("State", selection: $model.recovery) {
                        Text("Ready to use (WITH RECOVERY)").tag(SQLServerRestoreTask.Recovery.recovery)
                        Text("Waiting for more backups to be restored (WITH NORECOVERY)").tag(SQLServerRestoreTask.Recovery.noRecovery)
                        Text("Read-only between restores (WITH STANDBY)").tag(SQLServerRestoreTask.Recovery.standby)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    if model.recovery == .standby {
                        FieldRow("Standby file", width: 90) {
                            TextField("Undo file on the server", text: $model.standbyFile).textFieldStyle(.roundedBorder).font(.code(11.5))
                        }
                    }
                }
                SQLServerDataSection("Tail of the Log") {
                    Toggle("Back up the tail of the log first, so the changes since the newest log backup aren’t lost", isOn: $model.takesTailLog)
                        .disabled(!model.canTakeTailLog)
                    if model.takesTailLog, model.canTakeTailLog {
                        FieldRow("Backup file", width: 90) {
                            TextField("Path on the server", text: $model.tailLogPath).textFieldStyle(.roundedBorder).font(.code(11.5))
                        }
                        FieldRow("", width: 90) {
                            Toggle("The database is damaged: back up what can be read (NO_TRUNCATE)", isOn: $model.tailNoTruncate)
                        }
                    }
                    if !model.canTakeTailLog {
                        Text("Only a restore over the database itself, online and keeping a log, can back up its tail.")
                            .font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                }
                SQLServerDataSection("Connections") {
                    Toggle("Close other connections to the database first, and open it to everyone again afterwards", isOn: $model.closesConnections)
                    Text("PuggleDB closes them in the same batch as the first step, so no one can take the database in between, and opens it again even when a step fails.")
                        .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.checkbox)
            .font(.db(12))
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
