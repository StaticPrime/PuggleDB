import AppKit
import PuggleDBKit
import SwiftUI

/// Export to Amazon S3… (Table menu, the explorer, the Exports and Imports tab): ExportTableToPointInTime for a table
/// with point-in-time recovery (the sheet says when it's off, and turns it on), to a bucket and prefix, in DynamoDB JSON
/// or Amazon Ion: a full export as the table is now or was at a time in its window, or an incremental export of the
/// changes in a window of 15 minutes to 24 hours. It runs in Operations until DynamoDB says COMPLETED or FAILED; the
/// export reads no capacity.
@MainActor
enum DynamoDBS3ExportSheet {
    /// The sheet opened last, while it's there: for the self-test.
    static weak var shown: DynamoDBS3ExportState?

    @discardableResult
    static func show(connection: DynamoDBOpenConnection, table: String?, over window: NSWindow?) -> DynamoDBS3ExportState? {
        guard connection.session != nil, let app = connection.workspace?.app else { return nil }
        guard !connection.isReadOnly else {
            tell("“\(connection.name)” is read-only.", "An export to Amazon S3 writes to the bucket, so PuggleDB doesn’t start one on a read-only "
                 + "connection.", over: window)
            return nil
        }
        let closer = SheetCloser()
        let state = DynamoDBS3ExportState(connection: connection, table: table ?? connection.tables?.first ?? "", app: app, closer: closer)
        DynamoDBSheets.show(DynamoDBS3ExportView(state: state), title: "Export to Amazon S3", size: NSSize(width: 600, height: 620), closer: closer, over: window)
        shown = state
        Task { await state.readRecovery() }
        return state
    }
}

@MainActor
@Observable
final class DynamoDBS3ExportState {
    enum Encryption: Hashable {
        case s3Managed
        case kms
    }

    let app: AppModel
    let closer: SheetCloser
    let connection: DynamoDBOpenConnection
    var tableName: String {
        didSet { if oldValue != tableName { Task { await readRecovery() } } }
    }
    /// Where it goes: "s3://bucket/prefix".
    var destination = ""
    var bucketOwner = ""
    var format: DynamoDBS3DataFormat = .dynamoDBJSON
    var type: DynamoDBExportType = .full
    /// A full export as the table is now, rather than at `exportTime`.
    var exportsNow = true
    var exportTime = Date()
    var incrementalFrom = Date().addingTimeInterval(-3600)
    var incrementalTo = Date()
    var incrementalView = "NEW_AND_OLD_IMAGES"
    var encryption: Encryption = .s3Managed
    var keyID = ""
    /// The table's point-in-time recovery, which an export needs.
    private(set) var recovery: DynamoDBContinuousBackups?
    private(set) var isReadingRecovery = false
    private(set) var isTurningOnRecovery = false
    private(set) var problem: String?

    init(connection: DynamoDBOpenConnection, table: String, app: AppModel, closer: SheetCloser) {
        self.connection = connection
        tableName = table
        self.app = app
        self.closer = closer
    }

    var tables: [String] { connection.tables ?? [] }

    /// Reads the table's point-in-time recovery, and puts the times chosen inside its window.
    func readRecovery() async {
        guard let session = connection.session, !tableName.isEmpty else { return }
        isReadingRecovery = true
        defer { isReadingRecovery = false }
        let table = tableName
        do {
            let read = try await session.client.send(DynamoDBDescribeContinuousBackupsRequest(tableName: table))
            guard table == tableName else { return }
            recovery = read
            if let latest = read.latestRestorableDateTime {
                exportTime = latest
                incrementalTo = latest
                incrementalFrom = max(latest.addingTimeInterval(-3600), read.earliestRestorableDateTime ?? latest.addingTimeInterval(-3600))
            }
        } catch {
            if connection.noteFailure(error) { return }
            recovery = nil
            problem = OpenConnection.message(error)
        }
    }

    /// Turns point-in-time recovery on for the table (35 days), and waits until it's ENABLED.
    func turnOnRecovery() async {
        guard let session = connection.session, !tableName.isEmpty, !connection.isReadOnly else { return }
        isTurningOnRecovery = true
        problem = nil
        defer { isTurningOnRecovery = false }
        do {
            _ = try await session.client.send(DynamoDBUpdateContinuousBackupsRequest(tableName: tableName, isEnabled: true, recoveryPeriodInDays: 35))
            recovery = try await DynamoDBStatusWaiter(client: session.client).pointInTimeRecovery(of: tableName, enabled: true)
            await readRecovery()
        } catch {
            if connection.noteFailure(error) { return }
            problem = OpenConnection.message(error)
        }
    }

    var settings: DynamoDBExportSettings? {
        guard let location = DynamoDBS3Location(destination.trimmingCharacters(in: .whitespaces)) else { return nil }
        let owner = bucketOwner.trimmingCharacters(in: .whitespaces)
        let key = keyID.trimmingCharacters(in: .whitespaces)
        return DynamoDBExportSettings(destination: location, bucketOwner: owner.isEmpty ? nil : owner,
                                      encryption: encryption == .s3Managed ? .s3Managed : .kms(key), format: format, type: type,
                                      exportTime: type == .full && !exportsNow ? exportTime : nil,
                                      incrementalFrom: type == .incremental ? incrementalFrom : nil,
                                      incrementalTo: type == .incremental ? incrementalTo : nil, incrementalView: incrementalView)
    }

    func check() -> Bool {
        problem = nil
        if connection.session == nil {
            problem = "“\(connection.name)” isn’t connected."
        } else if connection.isReadOnly {
            problem = "“\(connection.name)” is read-only."
        } else if tableName.isEmpty {
            problem = "Choose the table to export."
        } else if recovery?.isEnabled == false {
            problem = "Point-in-time recovery is off for “\(tableName)”: an export needs it."
        } else if let settings {
            problem = settings.problem
        } else {
            problem = "Enter the bucket to export to, as s3://bucket/prefix."
        }
        return problem == nil
    }

    /// Starts the export in Operations and closes the sheet. Nil when it can't run as chosen.
    @discardableResult
    func start() -> OperationsModel.Operation? {
        guard check(), let settings, let session = connection.session else { return nil }
        let table = tableName
        let connection = connection
        let waiter = DynamoDBStatusWaiter(client: session.client)
        let operation = app.operations.start("Export \(table) to Amazon S3", detail: "to " + settings.destination.url, symbol: "square.and.arrow.up.on.square",
                                             connections: [connection.id], unit: .dynamoDBItems) { stop, progress in
            let started = ContinuousClock.now
            let described = try await session.client.send(DynamoDBDescribeTableRequest(tableName: table))
            guard let tableARN = described.tableARN else {
                throw DynamoDBError(code: "ResourceNotFoundException", message: "DescribeTable gave no ARN for “\(table)”.", operation: "DescribeTable")
            }
            let made = try await session.client.send(DynamoDBExportTableRequest(tableARN: tableARN, settings: settings))
            progress(TransferProgress(item: made.exportStatus))
            let ended = try await DynamoDBWaiting.until(stop) {
                try await waiter.exportDone(made.exportARN) { status in progress(TransferProgress(item: status)) }
            }
            guard let ended else {
                return TransferReport(wasStopped: true, duration: ContinuousClock.now - started,
                                      notes: ["PuggleDB stopped waiting: DynamoDB carries on with the export (\(made.exportID))."])
            }
            guard ended.exportStatus == "COMPLETED" else {
                throw DynamoDBError(code: ended.failureCode ?? ended.exportStatus, message: ended.failureMessage ?? "The export \(ended.exportStatus.lowercased()).",
                                    operation: DynamoDBExportTableRequest.operation)
            }
            let place = ended.manifestLocation?.url ?? settings.destination.url
            return TransferReport(documents: ended.itemCount ?? 0, duration: ContinuousClock.now - started,
                                  notes: ["The export’s manifest is at \(place)."])
        } finished: { _ in
            DynamoDBS3Tabs.refresh(on: connection)
        }
        closer.close()
        return operation
    }
}

private struct DynamoDBS3ExportView: View {
    @Bindable var state: DynamoDBS3ExportState

    var body: some View {
        VStack(spacing: 0) {
            DynamoDBSheetHeader(title: "Export to Amazon S3", subtitle: "\(state.connection.name) · \(state.connection.place)", color: state.connection.color)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    tableSection
                    destinationSection
                    whatSection
                    encryptionSection
                    DynamoDBSheetNote("The export reads no capacity and doesn’t change the table. DynamoDB writes its data files and manifests "
                        + "under AWSDynamoDB/ in the prefix; it can take a while for a large table.")
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                DynamoDBSheetProblem(text: state.problem)
                Spacer()
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Export") { state.start() }.keyboardShortcut(.defaultAction).disabled(state.isTurningOnRecovery)
            }
            .padding(14)
        }
        .frame(minWidth: 520, minHeight: 480)
    }

    private var tableSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Table")
            Picker("Table", selection: $state.tableName) {
                ForEach(state.tables, id: \.self) { table in Text(table).tag(table) }
            }
            .labelsHidden()
            .fixedSize()
            if let recovery = state.recovery {
                if recovery.isEnabled {
                    DynamoDBSheetNote("Point-in-time recovery is on: it can be exported as it was from "
                        + DynamoDBBackupText.time(recovery.earliestRestorableDateTime) + " to " + DynamoDBBackupText.time(recovery.latestRestorableDateTime) + ".")
                } else {
                    HStack(spacing: 8) {
                        Label("Point-in-time recovery is off: an export needs it.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Theme.warning)
                        Button("Turn On") { Task { await state.turnOnRecovery() } }
                            .disabled(state.connection.isReadOnly || state.isTurningOnRecovery)
                        if state.isTurningOnRecovery { ProgressView().controlSize(.small) }
                    }
                }
            } else if state.isReadingRecovery {
                ProgressView().controlSize(.small)
            }
        }
        .font(.db(12))
    }

    private var destinationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("To")
            TextField("s3://bucket/prefix", text: $state.destination).textFieldStyle(.roundedBorder).font(.code(12)).frame(maxWidth: 420)
                .accessibilityLabel("Amazon S3 bucket and prefix")
            HStack(spacing: 8) {
                Text("Bucket owner").foregroundStyle(Theme.textSecondary)
                TextField("This account", text: $state.bucketOwner).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 160)
                    .accessibilityLabel("Bucket owner’s AWS account ID")
            }
            Picker("Format", selection: $state.format) {
                Text(DynamoDBS3DataFormat.dynamoDBJSON.displayName).tag(DynamoDBS3DataFormat.dynamoDBJSON)
                Text(DynamoDBS3DataFormat.ion.displayName).tag(DynamoDBS3DataFormat.ion)
            }
            .fixedSize()
        }
        .font(.db(12))
    }

    private var whatSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("What")
            Picker("Export", selection: $state.type) {
                Text("Full: the whole table").tag(DynamoDBExportType.full)
                Text("Incremental: the changes in a window").tag(DynamoDBExportType.incremental)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            switch state.type {
            case .full:
                Toggle("As it is now", isOn: $state.exportsNow).toggleStyle(.checkbox)
                if !state.exportsNow {
                    DatePicker("As it was at", selection: $state.exportTime, displayedComponents: [.date, .hourAndMinute]).fixedSize()
                }
            case .incremental:
                DatePicker("From", selection: $state.incrementalFrom, displayedComponents: [.date, .hourAndMinute]).fixedSize()
                DatePicker("To", selection: $state.incrementalTo, displayedComponents: [.date, .hourAndMinute]).fixedSize()
                Picker("Each change with", selection: $state.incrementalView) {
                    Text("Its new and old images").tag("NEW_AND_OLD_IMAGES")
                    Text("Its new image").tag("NEW_IMAGE")
                }
                .fixedSize()
                DynamoDBSheetNote("An incremental export covers 15 minutes to 24 hours, inside the recovery window.")
            }
        }
        .font(.db(12))
    }

    private var encryptionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Encryption in the bucket")
            Picker("Encryption", selection: $state.encryption) {
                Text("Amazon S3 managed keys (SSE-S3)").tag(DynamoDBS3ExportState.Encryption.s3Managed)
                Text("A key in AWS KMS (SSE-KMS)").tag(DynamoDBS3ExportState.Encryption.kms)
            }
            .labelsHidden()
            .fixedSize()
            if state.encryption == .kms {
                TextField("Key ID, ARN or alias (empty for aws/s3)", text: $state.keyID).textFieldStyle(.roundedBorder).font(.code(12)).frame(maxWidth: 380)
                    .accessibilityLabel("AWS KMS key")
            }
        }
        .font(.db(12))
    }
}

/// Import from Amazon S3… (Table menu, the explorer, the Exports and Imports tab): ImportTable, which makes a new table
/// from every object under a bucket's prefix, in DynamoDB JSON, Amazon Ion or CSV, compressed with GZIP or ZSTD or not.
/// The new table gets the keys typed here, or another table's keys, indexes and billing. List Objects shows what the
/// prefix holds. The import runs in Operations until DynamoDB says it's done, then waits for the table to be ACTIVE; it
/// writes no capacity, and lines that don't read are counted and logged to Amazon CloudWatch Logs rather than stopping it.
@MainActor
enum DynamoDBS3ImportSheet {
    /// The sheet opened last, while it's there: for the self-test.
    static weak var shown: DynamoDBS3ImportState?

    @discardableResult
    static func show(connection: DynamoDBOpenConnection, source: DynamoDBS3Location? = nil, format: DynamoDBS3DataFormat = .dynamoDBJSON,
                     compression: String = "NONE", likeTable: String? = nil, bucketOwner: String? = nil, over window: NSWindow?) -> DynamoDBS3ImportState? {
        guard connection.session != nil, let app = connection.workspace?.app else { return nil }
        guard !connection.isReadOnly else {
            tell("“\(connection.name)” is read-only.", "PuggleDB makes no tables on a read-only connection.", over: window)
            return nil
        }
        let closer = SheetCloser()
        let state = DynamoDBS3ImportState(connection: connection, app: app, closer: closer)
        if let source { state.source = source.url }
        state.format = format
        state.compression = compression
        state.bucketOwner = bucketOwner ?? ""
        if let likeTable, connection.tables?.contains(likeTable) == true {
            state.likeTable = likeTable
            state.tableName = DynamoDBRestoreSheet.freeName(for: likeTable, suffix: "-imported", taken: connection.tables ?? [])
        }
        DynamoDBSheets.show(DynamoDBS3ImportView(state: state), title: "Import from Amazon S3", size: NSSize(width: 640, height: 680), closer: closer, over: window)
        shown = state
        Task { await state.readLikeTable() }
        return state
    }
}

@MainActor
@Observable
final class DynamoDBS3ImportState {
    let app: AppModel
    let closer: SheetCloser
    let connection: DynamoDBOpenConnection
    /// Where the objects are: "s3://bucket/prefix".
    var source = ""
    var bucketOwner = ""
    var format: DynamoDBS3DataFormat = .dynamoDBJSON
    var compression = "NONE"
    var csvDelimiter = ","
    var csvHasHeader = true
    /// The CSV's column names, separated by commas, for files without a header line.
    var csvColumns = ""
    var tableName = ""
    /// A table whose keys, indexes and billing the new table takes; empty for the keys typed here.
    var likeTable = "" {
        didSet { if oldValue != likeTable { Task { await readLikeTable() } } }
    }
    var partitionKey = ""
    var partitionType: DynamoDBValueType = .string
    var sortKey = ""
    var sortType: DynamoDBValueType = .string
    var onDemand = true
    var readUnits = 5
    var writeUnits = 5
    /// The objects under the prefix, once listed.
    private(set) var objects: [DynamoDBS3Object]?
    private(set) var isListing = false
    private(set) var listProblem: String?
    private(set) var likeDescription: DynamoDBTableDescription?
    private(set) var problem: String?

    init(connection: DynamoDBOpenConnection, app: AppModel, closer: SheetCloser) {
        self.connection = connection
        self.app = app
        self.closer = closer
    }

    var tables: [String] { connection.tables ?? [] }

    static let keyTypes: [(DynamoDBValueType, String)] = [(.string, "String"), (.number, "Number"), (.binary, "Binary")]

    var location: DynamoDBS3Location? { DynamoDBS3Location(source.trimmingCharacters(in: .whitespaces)) }

    /// Reads the table the new one is like.
    func readLikeTable() async {
        guard !likeTable.isEmpty else {
            likeDescription = nil
            return
        }
        let table = likeTable
        let described = await connection.description(of: table)
        guard table == likeTable else { return }
        likeDescription = described
    }

    /// Lists the objects under the prefix (the first thousand), to see what the import would read.
    func listObjects() async {
        guard let session = connection.session else { return }
        guard let location else {
            listProblem = "Enter the bucket to import from, as s3://bucket/prefix."
            return
        }
        isListing = true
        listProblem = nil
        defer { isListing = false }
        do {
            objects = try await DynamoDBS3Reader(client: session.client).listAll(location, limit: 1000)
        } catch {
            objects = nil
            listProblem = OpenConnection.message(error)
        }
    }

    /// The new table's shape: another table's, or the keys typed.
    var shape: DynamoDBTableShape? {
        if !likeTable.isEmpty {
            return likeDescription.map(DynamoDBTableShape.init)
        }
        let partition = partitionKey.trimmingCharacters(in: .whitespaces)
        let sort = sortKey.trimmingCharacters(in: .whitespaces)
        guard !partition.isEmpty else { return nil }
        var keys = [DynamoDBKeyElement(attributeName: partition, keyType: .hash)]
        var definitions = [DynamoDBAttributeDefinition(attributeName: partition, attributeType: partitionType)]
        if !sort.isEmpty {
            keys.append(DynamoDBKeyElement(attributeName: sort, keyType: .range))
            definitions.append(DynamoDBAttributeDefinition(attributeName: sort, attributeType: sortType))
        }
        return DynamoDBTableShape(keySchema: keys, attributeDefinitions: definitions, billingMode: onDemand ? "PAY_PER_REQUEST" : "PROVISIONED",
                                  provisionedThroughput: onDemand ? nil : DynamoDBProvisionedThroughput(readCapacityUnits: readUnits, writeCapacityUnits: writeUnits))
    }

    var settings: DynamoDBImportSettings? {
        guard let location, let shape else { return nil }
        let owner = bucketOwner.trimmingCharacters(in: .whitespaces)
        let columns = csvColumns.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return DynamoDBImportSettings(source: location, bucketOwner: owner.isEmpty ? nil : owner, format: format, compression: compression,
                                      csvDelimiter: format == .csv ? csvDelimiter : nil, csvHeader: format == .csv && !csvHasHeader ? columns : nil,
                                      tableName: tableName.trimmingCharacters(in: .whitespaces), shape: shape)
    }

    func check() -> Bool {
        problem = nil
        let name = tableName.trimmingCharacters(in: .whitespaces)
        if connection.session == nil {
            problem = "“\(connection.name)” isn’t connected."
        } else if connection.isReadOnly {
            problem = "“\(connection.name)” is read-only."
        } else if location == nil {
            problem = "Enter the bucket to import from, as s3://bucket/prefix."
        } else if name.isEmpty {
            problem = "Name the new table."
        } else if let invalid = DynamoDBCopyState.nameProblem(name) {
            problem = invalid
        } else if tables.contains(name) {
            problem = "There’s already a table “\(name)”: an import makes a new table."
        } else if !likeTable.isEmpty, likeDescription == nil {
            problem = "“\(likeTable)” couldn’t be read."
        } else if likeTable.isEmpty, partitionKey.trimmingCharacters(in: .whitespaces).isEmpty {
            problem = "Name the new table’s partition key."
        } else if format == .csv, !csvHasHeader, csvColumns.trimmingCharacters(in: .whitespaces).isEmpty {
            problem = "Name the CSV’s columns, separated by commas."
        } else if let settings {
            problem = settings.problem
        }
        return problem == nil
    }

    /// Starts the import in Operations and closes the sheet. Nil when it can't run as chosen.
    @discardableResult
    func start() -> OperationsModel.Operation? {
        guard check(), let settings, let session = connection.session else { return nil }
        let connection = connection
        let waiter = DynamoDBStatusWaiter(client: session.client)
        let name = settings.tableName
        let operation = app.operations.start("Import \(name) from Amazon S3", detail: "from " + settings.source.url, symbol: "square.and.arrow.down.on.square",
                                             connections: [connection.id], unit: .dynamoDBItems) { stop, progress in
            let started = ContinuousClock.now
            let made = try await session.client.send(DynamoDBImportTableRequest(settings: settings))
            progress(TransferProgress(item: made.importStatus))
            let ended = try await DynamoDBWaiting.until(stop) { () async throws -> DynamoDBImportDescription in
                let done = try await waiter.importDone(made.importARN) { status in progress(TransferProgress(item: status)) }
                guard done.importStatus == "COMPLETED" else { return done }
                _ = try await waiter.tableReady(name) { status in progress(TransferProgress(item: status)) }
                return done
            }
            guard let ended else {
                return TransferReport(wasStopped: true, duration: ContinuousClock.now - started,
                                      notes: ["PuggleDB stopped waiting: DynamoDB carries on with the import into “\(name)”."])
            }
            guard ended.importStatus == "COMPLETED" else {
                throw DynamoDBError(code: ended.failureCode ?? ended.importStatus, message: ended.failureMessage ?? "The import \(ended.importStatus.lowercased()).",
                                    operation: DynamoDBImportTableRequest.operation)
            }
            var notes = ["“\(name)” is ACTIVE."]
            if let errors = ended.errorCount, errors > 0 {
                notes.append((errors == 1 ? "1 line didn’t read" : "\(errors.formatted()) lines didn’t read")
                    + (ended.cloudWatchLogGroupARN.map { "; Amazon CloudWatch Logs has them in \($0)." } ?? "."))
            }
            return TransferReport(documents: ended.importedItemCount ?? 0, failed: ended.errorCount ?? 0, duration: ContinuousClock.now - started, notes: notes)
        } finished: { _ in
            Task { await connection.listTables() }
            DynamoDBS3Tabs.refresh(on: connection)
        }
        closer.close()
        return operation
    }
}

private struct DynamoDBS3ImportView: View {
    @Bindable var state: DynamoDBS3ImportState

    var body: some View {
        VStack(spacing: 0) {
            DynamoDBSheetHeader(title: "Import from Amazon S3", subtitle: "\(state.connection.name) · \(state.connection.place)", color: state.connection.color)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    sourceSection
                    formatSection
                    tableSection
                    DynamoDBSheetNote("ImportTable always makes a new table, and uses none of its capacity. A line that doesn’t read is "
                        + "counted and logged in Amazon CloudWatch Logs; the rest go in.")
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                DynamoDBSheetProblem(text: state.problem)
                Spacer()
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Import") { state.start() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(minWidth: 560, minHeight: 500)
    }

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("From")
            HStack(spacing: 8) {
                TextField("s3://bucket/prefix", text: $state.source).textFieldStyle(.roundedBorder).font(.code(12)).frame(maxWidth: 400)
                    .accessibilityLabel("Amazon S3 bucket and prefix")
                Button("List Objects") { Task { await state.listObjects() } }.disabled(state.isListing)
                if state.isListing { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 8) {
                Text("Bucket owner").foregroundStyle(Theme.textSecondary)
                TextField("This account", text: $state.bucketOwner).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 160)
                    .accessibilityLabel("Bucket owner’s AWS account ID")
            }
            if let problem = state.listProblem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).textSelection(.enabled)
            } else if let objects = state.objects {
                let total = Int64(objects.reduce(0) { $0 + $1.size })
                DynamoDBSheetNote(objects.isEmpty ? "Nothing is under the prefix."
                    : (objects.count == 1 ? "1 object" : "\(objects.count.formatted()) objects") + ", \(total.fileSize): "
                        + objects.prefix(4).map { $0.key.split(separator: "/").last.map(String.init) ?? $0.key }.joined(separator: ", ")
                        + (objects.count > 4 ? "…" : "."))
            }
        }
        .font(.db(12))
    }

    private var formatSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Format")
            HStack(spacing: 12) {
                Picker("Format", selection: $state.format) {
                    ForEach(DynamoDBS3DataFormat.allCases, id: \.self) { format in Text(format.displayName).tag(format) }
                }
                .fixedSize()
                Picker("Compression", selection: $state.compression) {
                    Text("None").tag("NONE")
                    Text("GZIP").tag("GZIP")
                    Text("ZSTD").tag("ZSTD")
                }
                .fixedSize()
            }
            if state.format == .csv {
                HStack(spacing: 12) {
                    Picker("Delimiter", selection: $state.csvDelimiter) {
                        Text("Comma").tag(",")
                        Text("Tab").tag("\t")
                        Text("Colon").tag(":")
                        Text("Semicolon").tag(";")
                        Text("Vertical bar").tag("|")
                        Text("Space").tag(" ")
                    }
                    .fixedSize()
                    Toggle("The first line names the columns", isOn: $state.csvHasHeader).toggleStyle(.checkbox)
                }
                if !state.csvHasHeader {
                    TextField("Columns, separated by commas", text: $state.csvColumns).textFieldStyle(.roundedBorder).font(.code(12)).frame(maxWidth: 400)
                        .accessibilityLabel("CSV column names")
                }
                DynamoDBSheetNote("ImportTable reads every CSV value as a string, except the keys, which take the key’s type.")
            }
        }
        .font(.db(12))
    }

    private var tableSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("New table")
            HStack(spacing: 8) {
                Text("Name").foregroundStyle(Theme.textSecondary)
                TextField("Name", text: $state.tableName).textFieldStyle(.roundedBorder).font(.code(12)).frame(maxWidth: 300)
                    .accessibilityLabel("New table’s name")
            }
            Picker("Keys", selection: $state.likeTable) {
                Text("The keys below").tag("")
                ForEach(state.tables, id: \.self) { table in Text("Like \(table)").tag(table) }
            }
            .fixedSize()
            if state.likeTable.isEmpty {
                keyRow("Partition key", name: $state.partitionKey, type: $state.partitionType)
                keyRow("Sort key", name: $state.sortKey, type: $state.sortType, placeholder: "None")
                Toggle("On-demand capacity", isOn: $state.onDemand).toggleStyle(.checkbox)
                if !state.onDemand {
                    HStack(spacing: 8) {
                        Text("Read").foregroundStyle(Theme.textSecondary)
                        TextField("Read", value: $state.readUnits, format: .number).textFieldStyle(.roundedBorder).frame(width: 70)
                            .accessibilityLabel("Read capacity units")
                        Text("Write").foregroundStyle(Theme.textSecondary)
                        TextField("Write", value: $state.writeUnits, format: .number).textFieldStyle(.roundedBorder).frame(width: 70)
                            .accessibilityLabel("Write capacity units")
                    }
                }
            } else if let like = state.likeDescription {
                DynamoDBSheetNote("Keys " + like.keySchema.map(\.attributeName).joined(separator: ", ")
                    + (like.globalSecondaryIndexes.isEmpty ? "" : ", with " + like.globalSecondaryIndexes.map(\.indexName).joined(separator: ", "))
                    + (like.billingMode == "PAY_PER_REQUEST" ? ", on-demand." : ", provisioned.")
                    + (like.localSecondaryIndexes.isEmpty ? "" : " An import can’t make local secondary indexes, so they’re left out."))
            }
        }
        .font(.db(12))
    }

    private func keyRow(_ label: String, name: Binding<String>, type: Binding<DynamoDBValueType>, placeholder: String = "Attribute") -> some View {
        HStack(spacing: 8) {
            Text(label).foregroundStyle(Theme.textSecondary).frame(width: 90, alignment: .leading)
            TextField(placeholder, text: name).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 180).accessibilityLabel(label)
            Picker(label + " type", selection: type) {
                ForEach(DynamoDBS3ImportState.keyTypes, id: \.0) { entry in Text(entry.1).tag(entry.0) }
            }
            .labelsHidden()
            .fixedSize()
        }
    }
}

/// The Exports and Imports tabs open on a connection, listed again when an export or an import ends.
@MainActor
enum DynamoDBS3Tabs {
    static func refresh(on connection: DynamoDBOpenConnection) {
        guard let workspace = connection.workspace else { return }
        for tab in workspace.tabs where tab.connection === connection {
            (tab.model as? DynamoDBS3TabModel)?.load()
        }
    }
}
