import Foundation

// MARK: Options

/// One backup to take: what it backs up, where it goes, and how it’s written.
public struct SQLServerBackupOptions: Hashable, Sendable {
    /// What happens to the backups the files already hold.
    public enum Media: Hashable, Sendable {
        /// Adds this backup after them (NOINIT).
        case append
        /// Replaces them (INIT), unless they haven’t expired yet.
        case overwrite
        /// Starts a new media set on the files, erasing everything they held (FORMAT), with a name and description.
        case newMediaSet(name: String?, description: String?)
    }

    /// When the backup may be overwritten.
    public enum Expiration: Hashable, Sendable {
        case never
        /// After this many days (RETAINDAYS).
        case afterDays(Int)
        /// On this date, in the server’s time (EXPIREDATE).
        case on(Date)
    }

    /// The compression algorithm (SQL Server 2022 and later; MS_XPRESS before).
    public enum CompressionAlgorithm: String, Hashable, Sendable, Codable, CaseIterable {
        /// SQL Server’s own, the default.
        case msXpress = "MS_XPRESS"
        /// Zstandard: SQL Server 2025 and later.
        case zstd = "ZSTD"
        /// Intel QuickAssist hardware: SQL Server 2022 and later, with the hardware set up.
        case qatDeflate = "QAT_DEFLATE"
    }

    /// How hard compression works (SQL Server 2022 and later).
    public enum CompressionLevel: String, Hashable, Sendable, Codable, CaseIterable {
        case low = "LOW"
        case medium = "MEDIUM"
        case high = "HIGH"
    }

    /// How a backup is encrypted, with a certificate or asymmetric key in master.
    public struct Encryption: Hashable, Sendable {
        /// The algorithm a backup is encrypted with.
        public enum Algorithm: String, Hashable, Sendable, Codable, CaseIterable {
            case aes128 = "AES_128"
            case aes192 = "AES_192"
            case aes256 = "AES_256"
            case tripleDES = "TRIPLE_DES_3KEY"
        }

        /// The algorithm.
        public var algorithm: Algorithm
        /// A server certificate’s name; or, when `usesAsymmetricKey`, an asymmetric key’s.
        public var encryptor: String
        /// `encryptor` names an asymmetric key rather than a certificate.
        public var usesAsymmetricKey: Bool

        public init(algorithm: Algorithm = .aes256, encryptor: String, usesAsymmetricKey: Bool = false) {
            self.algorithm = algorithm
            self.encryptor = encryptor
            self.usesAsymmetricKey = usesAsymmetricKey
        }
    }

    /// The database backed up.
    public var database: String
    /// What the backup holds.
    public var kind: SQLServerBackupTask.Kind
    /// Where it goes: one file or URL, or several, which stripe the backup across them (every one is then needed to
    /// restore it).
    public var destinations: [SQLServerBackupDevice]
    /// A backup outside the usual sequence, which doesn’t change what later differential or log backups are based on.
    public var copyOnly: Bool
    /// Whether the backup is compressed.
    public var compression: SQLServerBackupTask.Compression
    /// The algorithm when compressed; nil for the server’s default.
    public var compressionAlgorithm: CompressionAlgorithm?
    /// How hard compression works; nil for the server’s default.
    public var compressionLevel: CompressionLevel?
    /// Checksums the pages as they’re written (CHECKSUM).
    public var checksum: Bool
    /// Goes on past damaged pages (CONTINUE_AFTER_ERROR), marking the backup damaged.
    public var continuesAfterError: Bool
    /// Checks the backup can be restored once it’s written (RESTORE VERIFYONLY).
    public var verify: Bool
    /// What happens to the backups the files already hold.
    public var media: Media
    /// The backup set’s name (128 characters at most) and description (255); nil for none.
    public var name: String?
    /// The backup set’s description, 255 characters at most.
    public var description: String?
    /// When the backup may be overwritten.
    public var expiration: Expiration
    /// How the backup is encrypted; nil for not at all.
    public var encryption: Encryption?
    /// A credential for a URL that needs one (an Azure page blob with a storage key); nil for SAS credentials, which
    /// SQL Server finds by the container’s URL.
    public var credential: String?
    /// A log backup of the tail that leaves the database restoring (NORECOVERY), before restoring over it.
    public var leavesRestoring: Bool
    /// Backs up the log of a damaged database whose data files may be gone (NO_TRUNCATE).
    public var noTruncate: Bool
    /// How often the server reports progress, in percent (STATS).
    public var statsPercent: Int

    public init(database: String, kind: SQLServerBackupTask.Kind = .full, destinations: [SQLServerBackupDevice] = [], copyOnly: Bool = false,
                compression: SQLServerBackupTask.Compression = .serverDefault, compressionAlgorithm: CompressionAlgorithm? = nil,
                compressionLevel: CompressionLevel? = nil, checksum: Bool = true, continuesAfterError: Bool = false, verify: Bool = true,
                media: Media = .append, name: String? = nil, description: String? = nil, expiration: Expiration = .never, encryption: Encryption? = nil,
                credential: String? = nil, leavesRestoring: Bool = false, noTruncate: Bool = false, statsPercent: Int = 5) {
        self.database = database
        self.kind = kind
        self.destinations = destinations
        self.copyOnly = copyOnly
        self.compression = compression
        self.compressionAlgorithm = compressionAlgorithm
        self.compressionLevel = compressionLevel
        self.checksum = checksum
        self.continuesAfterError = continuesAfterError
        self.verify = verify
        self.media = media
        self.name = name
        self.description = description
        self.expiration = expiration
        self.encryption = encryption
        self.credential = credential
        self.leavesRestoring = leavesRestoring
        self.noTruncate = noTruncate
        self.statsPercent = statsPercent
    }
}

/// What a backup needs to know about its database to say what’s possible.
public struct SQLServerDatabaseBackupFacts: Hashable, Sendable {
    /// The database.
    public var database: String
    /// "FULL", "BULK_LOGGED" or "SIMPLE".
    public var recoveryModel: String
    /// "ONLINE", "RESTORING", "OFFLINE"…
    public var state: String
    /// The database is read-only.
    public var isReadOnly: Bool
    /// The log chain has started: a full backup was taken since the database went to the full or bulk-logged recovery
    /// model, so log and differential backups are possible.
    public var hasLogChain: Bool
    /// The database is in standby between restores (WITH STANDBY), which no backup can be taken of.
    public var isInStandby: Bool

    public init(database: String, recoveryModel: String = "FULL", state: String = "ONLINE", isReadOnly: Bool = false, hasLogChain: Bool = true,
                isInStandby: Bool = false) {
        self.database = database
        self.recoveryModel = recoveryModel
        self.state = state
        self.isReadOnly = isReadOnly
        self.hasLogChain = hasLogChain
        self.isInStandby = isInStandby
    }
}

/// How far a backup has got.
public struct SQLServerBackupProgress: Hashable, Sendable {
    /// What the backup is doing.
    public enum Phase: String, Hashable, Sendable {
        case backingUp
        case verifying
    }

    /// Backing up, or verifying what was backed up.
    public var phase: Phase
    /// Percent of the phase done, as the server reports it.
    public var percent: Int

    public init(phase: Phase, percent: Int) {
        self.phase = phase
        self.percent = percent
    }
}

/// What a backup did.
public struct SQLServerBackupResult: Hashable, Sendable {
    /// The database backed up.
    public var database: String
    /// The files or URLs it was written to.
    public var destinations: [String]
    /// Pages backed up, seconds taken and speed, as the server reported them.
    public var pages: Int?
    /// Seconds it took, as the server reported.
    public var seconds: Double?
    /// Its speed in MB/s, as the server reported.
    public var megabytesPerSecond: Double?
    /// Whether RESTORE VERIFYONLY found it valid; nil when it wasn’t asked for.
    public var isVerified: Bool?
    /// Every message the server sent, in order.
    public var messages: [RelationalMessage]

    public init(database: String, destinations: [String], pages: Int? = nil, seconds: Double? = nil, megabytesPerSecond: Double? = nil,
                isVerified: Bool? = nil, messages: [RelationalMessage] = []) {
        self.database = database
        self.destinations = destinations
        self.pages = pages
        self.seconds = seconds
        self.megabytesPerSecond = megabytesPerSecond
        self.isVerified = isVerified
        self.messages = messages
    }

    /// "Backed up shop to /var/opt/mssql/backup/shop.bak: 1,234 pages in 0.5 seconds (19.3 MB/s). The backup is valid."
    public var summary: String {
        var text = "Backed up \(database) to " + AdminDataText.list(destinations)
        if let pages, let seconds, let megabytesPerSecond {
            text += ": \(AdminDataText.count(pages, "page")) in \(AdminDataText.decimal(seconds, digits: 2)) seconds "
                + "(\(AdminDataText.decimal(megabytesPerSecond)) MB/s)."
        } else {
            text += "."
        }
        if isVerified == true { text += " The backup is valid." }
        return text
    }
}

// MARK: Backing up

/// Backups: the BACKUP statement for a set of options, what stands in its way, file names from templates, and taking the
/// backup with progress and verification.
public enum SQLServerBackup {
    /// Why this server can’t take or restore backups with T-SQL, as a sentence; nil when it can.
    public static func unavailableReason(server: SQLServerServerInfo) -> String? {
        guard server.isAzureSQLDatabase else { return nil }
        return "Azure SQL Database backs itself up: full, differential and log backups happen automatically, and restoring to a point in time "
            + "makes a new database from the Azure portal. Its backup history is read-only here."
    }

    /// Why a backup with `options` can’t be taken, as sentences; empty when it can. `facts` (when known) tells about the
    /// database: its recovery model, its log chain and its state.
    public static func problems(_ options: SQLServerBackupOptions, facts: SQLServerDatabaseBackupFacts?, server: SQLServerServerInfo) -> [String] {
        if let reason = unavailableReason(server: server) { return [reason] }
        var problems: [String] = []
        let database = options.database
        let lower = database.lowercased()
        if database.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Choose the database to back up.") }
        if lower == "tempdb" { problems.append("tempdb can’t be backed up: SQL Server makes it anew at every start.") }
        if lower == "master", options.kind != .full { problems.append("master can only be backed up in full.") }
        if options.destinations.isEmpty { problems.append("Choose where the backup goes.") }
        if options.destinations.count > 64 { problems.append("A backup can be striped across 64 files at most.") }
        if options.kind == .differential, options.copyOnly { problems.append("A differential backup can’t be copy-only: back up in full or the log instead.") }
        if options.leavesRestoring || options.noTruncate, options.kind != .log {
            problems.append("Only a log backup can back up the log’s tail.")
        }
        if let facts {
            if facts.recoveryModel.uppercased() == "SIMPLE", options.kind == .log {
                problems.append("\(database) uses the simple recovery model, which keeps no log to back up: back it up in full or differentially, "
                                + "or switch it to the full recovery model.")
            } else if options.kind == .log, !facts.hasLogChain {
                problems.append("\(database) has no full backup to start its log chain yet, which log backups need: back it up in full first.")
            }
            if options.kind == .differential, !facts.hasLogChain, facts.recoveryModel.uppercased() != "SIMPLE" {
                problems.append("\(database) has no full backup yet, which a differential backup is based on: back it up in full first.")
            }
            if facts.isInStandby { problems.append("\(database) is in standby between restores, so it can’t be backed up until it’s recovered.") }
            if facts.state.uppercased() != "ONLINE", !(options.kind == .log && options.noTruncate) {
                problems.append("\(database) is \(facts.state.lowercased()), so it can’t be backed up.")
            }
        }
        if server.isManagedInstance {
            if options.kind != .full || !options.copyOnly {
                problems.append("Managed Instance takes its own full, differential and log backups; yours can only be full and copy-only.")
            }
            if options.destinations.contains(where: { $0.kind != .url }) {
                problems.append("Managed Instance backs up only to URLs (Azure Blob Storage), not to files.")
            }
        } else {
            let style = SQLServerPathStyle(server: server)
            for destination in options.destinations where destination.kind == .disk {
                if let problem = SQLServerServerPath.problem(destination.path, style: style) { problems.append(problem) }
            }
        }
        if options.encryption != nil {
            if case .newMediaSet = options.media {} else if options.destinations.contains(where: { $0.kind == .disk }) {
                problems.append("An encrypted backup needs a new media set: choose to erase the files and start one.")
            }
        }
        let compresses = options.compression == .compressed
        if compresses, server.engineEdition == .express { problems.append("Express edition can’t compress backups.") }
        if compresses, let algorithm = options.compressionAlgorithm, !server.engineEdition.isCloud {
            if algorithm == .zstd, server.majorVersion < 17 { problems.append("ZSTD compression needs SQL Server 2025 or later.") }
            if algorithm == .qatDeflate, server.majorVersion < 16 { problems.append("QAT_DEFLATE compression needs SQL Server 2022 or later.") }
        }
        if compresses, options.compressionLevel != nil, !server.engineEdition.isCloud, server.majorVersion < 16 {
            problems.append("Compression levels need SQL Server 2022 or later.")
        }
        if let name = options.name, name.count > 128 { problems.append("The backup’s name can be 128 characters at most.") }
        if let description = options.description, description.count > 255 { problems.append("The backup’s description can be 255 characters at most.") }
        if let credential = options.credential, let problem = TSQLText.quotedOnlyProblem(credential, "The credential’s name", takes: "a backup’s credential") {
            problems.append(problem)
        }
        return problems
    }

    /// The BACKUP statement: `BACKUP DATABASE [shop] TO DISK = N'…' WITH …, STATS = 5;` (`BACKUP LOG` for log backups),
    /// with only the options chosen written out. Dates are written in the server’s time (`clock`). BACKUP takes only
    /// constants and variables, so a path, name or description one literal can’t hold is set in a variable first.
    public static func backupSQL(_ options: SQLServerBackupOptions, server: SQLServerServerInfo? = nil, clock: SQLServerServerClock? = nil) -> String {
        var variables = TSQLVariables()
        let devices = options.destinations.map { $0.sql(&variables) }.joined(separator: ", ")
        return backupStatement(options, clock: clock, devices: devices, variables: &variables)
    }

    /// The BACKUP statement with its devices written as given (`DISK = @path` in a job step that names its file when it
    /// runs), after the DECLAREs of `variables`, which are the batch’s so far.
    static func backupStatement(_ options: SQLServerBackupOptions, clock: SQLServerServerClock?, devices: String, variables: inout TSQLVariables) -> String {
        let urls = options.destinations.contains { $0.kind == .url }
        var items: [String] = []
        if options.kind == .differential { items.append("DIFFERENTIAL") }
        if options.copyOnly { items.append("COPY_ONLY") }
        switch options.media {
        case .append:
            if !urls { items.append("NOINIT") }
        case .overwrite:
            items.append(urls ? "FORMAT" : "INIT")
        case .newMediaSet(let name, let description):
            items.append("FORMAT")
            if !urls { items.append("INIT") }
            if let name, !name.isEmpty { items.append("MEDIANAME = " + variables.text(String(name.prefix(128)))) }
            if let description, !description.isEmpty { items.append("MEDIADESCRIPTION = " + variables.text(String(description.prefix(255)))) }
        }
        if let name = options.name, !name.isEmpty { items.append("NAME = " + variables.text(String(name.prefix(128)))) }
        if let description = options.description, !description.isEmpty { items.append("DESCRIPTION = " + variables.text(String(description.prefix(255)))) }
        switch options.expiration {
        case .never: break
        case .afterDays(let days): items.append("RETAINDAYS = \(max(days, 0))")
        case .on(let date): items.append("EXPIREDATE = " + AdminDataSQL.literal((clock ?? SQLServerServerClock(now: date)).serverTime(date)))
        }
        switch options.compression {
        case .serverDefault: break
        case .uncompressed: items.append("NO_COMPRESSION")
        case .compressed:
            var parts: [String] = []
            if let algorithm = options.compressionAlgorithm { parts.append("ALGORITHM = " + algorithm.rawValue) }
            if let level = options.compressionLevel { parts.append("LEVEL = " + level.rawValue) }
            items.append(parts.isEmpty ? "COMPRESSION" : "COMPRESSION (" + parts.joined(separator: ", ") + ")")
        }
        if let encryption = options.encryption {
            let key = (encryption.usesAsymmetricKey ? "SERVER ASYMMETRIC KEY = " : "SERVER CERTIFICATE = ") + AdminDataSQL.name(encryption.encryptor)
            items.append("ENCRYPTION (ALGORITHM = \(encryption.algorithm.rawValue), \(key))")
        }
        if let credential = options.credential, !credential.isEmpty { items.append("CREDENTIAL = " + AdminDataSQL.literal(credential)) }
        if options.checksum { items.append("CHECKSUM") }
        if options.continuesAfterError { items.append("CONTINUE_AFTER_ERROR") }
        if options.kind == .log, options.noTruncate { items.append("NO_TRUNCATE") }
        if options.kind == .log, options.leavesRestoring { items.append("NORECOVERY") }
        items.append("STATS = \(max(min(options.statsPercent, 100), 1))")
        let verb = options.kind == .log ? "BACKUP LOG" : "BACKUP DATABASE"
        return variables.statement("\(verb) \(AdminDataSQL.name(options.database)) TO \(devices)\n    WITH " + items.joined(separator: ", ") + ";")
    }

    /// The batch that verifies the backup just taken: it finds the backup’s position in its files from msdb’s history,
    /// then runs RESTORE VERIFYONLY on it (with CHECKSUM when the backup has checksums). Nil when `options` don’t ask
    /// for verification.
    public static func verifySQL(_ options: SQLServerBackupOptions) -> String? {
        guard options.verify, let first = options.destinations.first else { return nil }
        let database = AdminDataSQL.literal(options.database)
        var variables = TSQLVariables()
        let devices = options.destinations.map { $0.sql(&variables) }.joined(separator: ", ")
        return variables.declarations + """
            DECLARE @position int = (SELECT TOP (1) bs.position FROM msdb.dbo.backupset AS bs
                                     JOIN msdb.dbo.backupmediafamily AS bmf ON bmf.media_set_id = bs.media_set_id
                                     WHERE bs.database_name = \(database) AND bmf.physical_device_name = \(AdminDataSQL.literal(first.path))
                                     ORDER BY bs.backup_set_id DESC);
            IF @position IS NULL
                RAISERROR(N'The backup can’t be verified: msdb’s backup history has no record of it.', 16, 1);
            ELSE
                RESTORE VERIFYONLY FROM \(devices) WITH FILE = @position\(options.checksum ? ", CHECKSUM" : "")\
            \(options.credential.map { ", CREDENTIAL = " + AdminDataSQL.literal($0) } ?? "");
            """
    }

    /// The whole backup as the batches it runs, for the preview: the backup, then the verification when asked for.
    public static func statements(_ options: SQLServerBackupOptions, server: SQLServerServerInfo? = nil, clock: SQLServerServerClock? = nil) -> [String] {
        [backupSQL(options, server: server, clock: clock)] + (verifySQL(options).map { [$0] } ?? [])
    }

    /// What a backup needs to know about `database`: its recovery model, state, whether it’s read-only or in standby,
    /// and whether its log chain has started (`sys.database_recovery_status`).
    public static func facts(for database: String, session: any SQLServerSession) async throws -> SQLServerDatabaseBackupFacts {
        if let reason = unavailableReason(server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        let result = try await AdminDataFailure.explaining("read \(database)’s recovery model") {
            try await session.query("""
                SELECT d.name, d.recovery_model_desc, d.state_desc, \(AdminDataSQL.flag("d.is_read_only")) AS is_read_only,
                       \(AdminDataSQL.flag("d.is_in_standby")) AS is_in_standby,
                       CASE WHEN rs.last_log_backup_lsn IS NULL THEN 0 ELSE 1 END AS has_log_chain
                FROM sys.databases AS d
                LEFT JOIN sys.database_recovery_status AS rs ON rs.database_id = d.database_id
                WHERE d.name = \(AdminDataSQL.literal(database))
                """, in: "master")
        }
        guard let row = AdminDataRows(result).all.first else { throw SQLServerToolsError(.notFound, "\(database) isn’t on the server.") }
        return SQLServerDatabaseBackupFacts(database: row.string("name"), recoveryModel: row.string("recovery_model_desc"), state: row.string("state_desc"),
                                            isReadOnly: row.flag("is_read_only"), hasLogChain: row.flag("has_log_chain"), isInStandby: row.flag("is_in_standby"))
    }

    /// Takes the backup on a connection of its own to master, reporting the server’s “n percent processed.” messages,
    /// then verifies it when asked. Throws the first of `problems` (without the database’s facts) before sending
    /// anything, and the server’s reason, in a sentence, when the backup fails.
    public static func run(_ options: SQLServerBackupOptions, clock: SQLServerServerClock? = nil, session: any SQLServerSession,
                           progress: @escaping @Sendable (SQLServerBackupProgress) -> Void = { _ in }) async throws -> SQLServerBackupResult {
        if let problem = problems(options, facts: nil, server: session.server).first { throw SQLServerToolsError(.invalid, problem) }
        let connection = try await session.openConnection(database: AdminDataSQL.serverDatabase(session))
        var result = SQLServerBackupResult(database: options.database, destinations: options.destinations.map(\.path))
        do {
            progress(SQLServerBackupProgress(phase: .backingUp, percent: 0))
            let errors = try await AdminDataRunning.run(backupSQL(options, server: session.server, clock: clock), on: connection) { message in
                result.messages.append(message)
                if let percent = AdminDataRunning.percent(in: message) { progress(SQLServerBackupProgress(phase: .backingUp, percent: percent)) }
                if let processed = AdminDataRunning.processed(in: message) {
                    result.pages = processed.pages
                    result.seconds = processed.seconds
                    result.megabytesPerSecond = processed.megabytesPerSecond
                }
            }
            if !errors.isEmpty {
                throw SQLServerToolsError(.failed, "SQL Server didn’t back up \(options.database): " + AdminDataFailure.reason(of: errors), serverMessage: errors.first)
            }
            if let verify = verifySQL(options) {
                progress(SQLServerBackupProgress(phase: .verifying, percent: 0))
                let verifyErrors = try await AdminDataRunning.run(verify, on: connection) { message in
                    result.messages.append(message)
                    if let percent = AdminDataRunning.percent(in: message) { progress(SQLServerBackupProgress(phase: .verifying, percent: percent)) }
                }
                guard verifyErrors.isEmpty else {
                    throw SQLServerToolsError(.failed, "\(options.database) was backed up, but the backup didn’t verify: " + AdminDataFailure.reason(of: verifyErrors),
                                              serverMessage: verifyErrors.first)
                }
                result.isVerified = true
            }
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
        progress(SQLServerBackupProgress(phase: options.verify ? .verifying : .backingUp, percent: 100))
        return result
    }
}

// MARK: File names

/// Backup file names made from a template, as a backup task makes them on each run: `{database}`, `{kind}` (full,
/// differential, log), `{date}` (2026-11-28), `{time}` (03-00-00), `{year}`, `{month}`, `{day}`, `{hour}`, `{minute}`,
/// `{second}`, `{server}` (the server’s name, with `\` made `_`) and `{extension}` (bak, or trn for a log backup), in the
/// server’s time. Characters no file system takes become underscores.
public enum SQLServerBackupFileName {
    /// The template’s tokens, for a hint beside its field.
    public static let tokens = ["{database}", "{kind}", "{date}", "{time}", "{year}", "{month}", "{day}", "{hour}", "{minute}", "{second}", "{server}", "{extension}"]

    /// The file name a template makes for `database` and `kind` at `date` on a server whose clock is `clock`.
    public static func render(_ template: String, database: String, kind: SQLServerBackupTask.Kind, serverName: String = "", at date: Date,
                              clock: SQLServerServerClock) -> String {
        let parts = clock.parts(of: date)
        let pad = AdminDataTime.padded
        let values: [String: String] = [
            "{database}": database, "{kind}": kind.rawValue, "{year}": pad(parts.year, 4), "{month}": pad(parts.month, 2), "{day}": pad(parts.day, 2),
            "{hour}": pad(parts.hour, 2), "{minute}": pad(parts.minute, 2), "{second}": pad(parts.second, 2),
            "{date}": pad(parts.year, 4) + "-" + pad(parts.month, 2) + "-" + pad(parts.day, 2),
            "{time}": pad(parts.hour, 2) + "-" + pad(parts.minute, 2) + "-" + pad(parts.second, 2),
            "{server}": ScalarText.replacing("\\", with: "_", in: serverName), "{extension}": kind == .log ? "trn" : "bak",
        ]
        var name = template.isEmpty ? "{database}_{kind}_{date}_{time}.{extension}" : template
        for (token, value) in values {
            name = name.replacingOccurrences(of: token, with: SQLServerServerPath.safeFileName(value), options: .caseInsensitive)
        }
        return SQLServerServerPath.safeFileName(name)
    }

    /// Why a template can’t make file names, as a sentence; nil when it can. It must name a file (not a folder), and
    /// a template without a date or time token makes the same name every run, which is worth saying when backups don’t
    /// overwrite.
    public static func problem(_ template: String) -> String? {
        let trimmed = template.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Enter a file name, such as {database}_{kind}_{date}_{time}.bak." }
        if ScalarText.contains("/", in: trimmed) || ScalarText.contains("\\", in: trimmed) { return "The file name can’t hold a folder: choose the folder separately." }
        return nil
    }
}

// MARK: Backup tasks

extension SQLServerBackup {
    /// The options a backup task runs with at `date`: its file in its folder (the server’s default backup folder when it
    /// names none; a folder that’s a URL makes a URL), named from its template in the server’s time, appended to or
    /// overwriting what the file holds, with the task’s compression, checksum, verification, copy-only and retention.
    public static func options(for task: SQLServerBackupTask, folders: SQLServerServerFolders?, serverName: String = "", at date: Date,
                               clock: SQLServerServerClock) -> SQLServerBackupOptions {
        let name = SQLServerBackupFileName.render(task.fileNameTemplate, database: task.database, kind: task.kind, serverName: serverName, at: date, clock: clock)
        let folder = task.folder.trimmingCharacters(in: .whitespaces).isEmpty ? folders?.backup ?? "" : task.folder.trimmingCharacters(in: .whitespaces)
        let destination: SQLServerBackupDevice
        if SQLServerBackupDevice(folder).kind == .url {
            destination = SQLServerBackupDevice(kind: .url, path: folder.hasSuffix("/") ? folder + name : folder + "/" + name)
        } else {
            destination = SQLServerBackupDevice(kind: .disk, path: SQLServerServerPath.join(folder, name, style: folders?.style ?? SQLServerPathStyle.of(folder) ?? .posix))
        }
        return SQLServerBackupOptions(database: task.database, kind: task.kind, destinations: [destination], copyOnly: task.copyOnly, compression: task.compression,
                                      checksum: task.checksum, verify: task.verify, media: task.overwrites ? .overwrite : .append,
                                      name: String("\(task.database) \(task.kind.displayName.lowercased()) backup".prefix(128)),
                                      expiration: task.retainDays.map { .afterDays($0) } ?? .never)
    }
}
