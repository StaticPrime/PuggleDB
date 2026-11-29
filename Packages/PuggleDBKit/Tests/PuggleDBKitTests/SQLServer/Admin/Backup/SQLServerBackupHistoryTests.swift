import Foundation
import Testing
@testable import PuggleDBKit

/// Backup and restore history from msdb and Azure SQL Database, and what backup files hold, read with RESTORE LABELONLY,
/// HEADERONLY and FILELISTONLY as SQL Server 2022 answers them.
@Suite("SQL Server backup history", .timeLimit(.minutes(1)))
struct SQLServerBackupHistoryTests {
    private static let historyColumns = ["backup_set_id", "database_name", "server_name", "machine_name", "type", "is_copy_only", "name", "description", "position",
                                         "user_name", "recovery_model", "compatibility_level", "first_lsn", "last_lsn", "checkpoint_lsn", "database_backup_lsn",
                                         "differential_base_lsn", "fork_point_lsn", "differential_base_guid", "backup_set_uuid", "family_guid",
                                         "first_recovery_fork_guid", "last_recovery_fork_guid", "has_bulk_logged_data", "is_damaged", "has_backup_checksums",
                                         "is_snapshot", "backup_start_date", "backup_finish_date", "expiration_date", "backup_size", "compressed_backup_size",
                                         "software_version", "is_encrypted", "media_family_count", "family_sequence_number", "physical_device_name", "device_type"]

    private static func historyRow(_ id: Int, type: String, first: String, last: String, device: String, sequence: Int, count: Int, base: String? = nil,
                                   uuid: String) -> [String?] {
        [String(id), "shop", "box", "box", type, "0", nil, nil, "1", "sa", "FULL", "160", first, last, first, "0", nil, nil, base, uuid,
         "6B74A3C6-9945-42B2-9F3A-F045CF081AB8", "6B74A3C6-9945-42B2-9F3A-F045CF081AB8", "6B74A3C6-9945-42B2-9F3A-F045CF081AB8", "0", "0", "1", "0",
         "2026-11-29T09:00:00", "2026-11-29T09:00:01.250", nil, "2973696", "83440", "16.0.4325", "0", String(count), String(sequence), device, "2"]
    }

    @Test("History groups a striped backup’s files into one set, in their order, reading LSNs, GUIDs and the server’s local times: catches a striped backup listed twice")
    func history() async throws {
        let session = AdminDataTest.session([("msdb.dbo.backupset AS bs", AdminDataTest.rows(Self.historyColumns, [
            Self.historyRow(3, type: "I", first: "42000000046400001", last: "42000000048800001", device: "/b/s1.bak", sequence: 1, count: 2,
                            base: "0A8CB6E6-054F-4534-A1B7-41260B6D01CC", uuid: "9C58C0A4-E450-4CDB-BF3F-DB1EFA9D811D"),
            Self.historyRow(3, type: "I", first: "42000000046400001", last: "42000000048800001", device: "/b/s2.bak", sequence: 2, count: 2,
                            base: "0A8CB6E6-054F-4534-A1B7-41260B6D01CC", uuid: "9C58C0A4-E450-4CDB-BF3F-DB1EFA9D811D"),
            Self.historyRow(1, type: "D", first: "42000000032800001", last: "42000000035200001", device: "/b/full.bak", sequence: 1, count: 1,
                            uuid: "0A8CB6E6-054F-4534-A1B7-41260B6D01CC"),
        ]))])
        let sets = try await SQLServerBackupHistory.backups(of: "shop", clock: AdminDataTest.newYorkClock, session: session)
        #expect(sets.map(\.id) == ["history:3", "history:1"])
        let differential = sets[0]
        #expect(differential.type == .differential && differential.devices.map(\.path) == ["/b/s1.bak", "/b/s2.bak"] && differential.familyCount == 2)
        #expect(differential.isRestorable && differential.differentialBaseGUID == sets[1].backupSetGUID && differential.hasChecksums)
        #expect(differential.lastLSN == SQLServerLSN("42000000048800001") && differential.compressedSize == 83440 && differential.softwareVersion == "16.0.4325")
        #expect(differential.finished == AdminDataTest.local("2026-11-29T09:00:01.250") && differential.historyID == 3)
        #expect(session.calls[0].database == "msdb" && session.sentSQL[0].contains("SELECT TOP (500) backup_set_id") && session.sentSQL[0].contains("N'shop'"))
    }

    @Test("Azure SQL Database’s history is its automatic backups, read in its own database: catches msdb queried where there’s none")
    func azureHistory() async throws {
        let session = AdminDataTest.session(server: AdminDataTest.azure, [("sys.dm_database_backups", AdminDataTest.rows(
            ["backup_file_id", "logical_database_name", "backup_type", "in_retention", "backup_start_date", "backup_finish_date"],
            [["A1", "shop", "D", "1", "2026-11-29T01:00:00", "2026-11-29T01:10:00"], ["A2", "shop", "L", "0", "2026-11-20T01:00:00", "2026-11-20T01:00:30"]]))])
        let sets = try await SQLServerBackupHistory.backups(of: "shop", clock: AdminDataTest.utcClock, session: session)
        #expect(sets.map(\.type) == [.full, .log] && sets[0].isInRetention == true && sets[1].isInRetention == false && !sets[0].isRestorable)
        #expect(session.calls.allSatisfy { $0.database == "shop" } && !session.sentSQL.contains { $0.contains("msdb") })
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerBackupHistory.read([SQLServerBackupDevice("/b/x.bak")], session: session) }
    }

    @Test("Restore history keeps one entry per restore with every file it read: catches a restore of a striped backup counted twice")
    func restores() async throws {
        let columns = ["restore_history_id", "restore_date", "destination_database_name", "user_name", "restore_type", "replace", "recovery", "stop_at",
                       "source_database", "source_server", "backup_type", "backup_finish_date", "physical_device_name"]
        let session = AdminDataTest.session([("msdb.dbo.restorehistory", AdminDataTest.rows(columns, [
            ["7", "2026-11-29T10:00:00", "shop_copy", "sa", "D", "1", "0", nil, "shop", "box", "D", "2026-11-29T09:00:00", "/b/s1.bak"],
            ["7", "2026-11-29T10:00:00", "shop_copy", "sa", "D", "1", "0", nil, "shop", "box", "D", "2026-11-29T09:00:00", "/b/s2.bak"],
            ["6", "2026-11-28T10:00:00", "shop", "sa", "L", "0", "1", "2026-11-28T09:30:00", "shop", "box", "L", "2026-11-28T09:45:00", "/b/log.trn"],
        ]))])
        let entries = try await SQLServerBackupHistory.restores(of: "shop_copy", clock: AdminDataTest.newYorkClock, session: session)
        #expect(entries.count == 2 && entries[0].devices == ["/b/s1.bak", "/b/s2.bak"] && entries[0].replaced && !entries[0].recovered)
        #expect(entries[1].kind == .log && entries[1].stopAt == AdminDataTest.local("2026-11-28T09:30:00") && entries[1].backupType == .log)
        #expect(session.sentSQL[0].contains("WHERE destination_database_name = N'shop_copy'"))
    }

    @Test("The last full, differential and log backups of every database read with its recovery model, copy-only backups left out: catches a copy-only backup badged as the last one")
    func lastBackups() async throws {
        let session = AdminDataTest.session([("LEFT JOIN msdb.dbo.backupset", AdminDataTest.rows(["name", "recovery_model", "last_full", "last_diff", "last_log"],
                                                                                                    [["shop", "FULL", "2026-11-29T02:00:00", nil, "2026-11-29T09:45:00"]]))])
        let last = try await SQLServerBackupHistory.lastBackups(clock: AdminDataTest.newYorkClock, session: session)
        #expect(last == [SQLServerLastBackups(database: "shop", lastFull: AdminDataTest.local("2026-11-29T02:00:00"), lastLog: AdminDataTest.local("2026-11-29T09:45:00"),
                                              recoveryModel: "FULL")])
        #expect(session.sentSQL[0].contains("bs.is_copy_only = 0"))
    }

    @Test("Deleting history writes msdb’s procedures with the server’s time: catches history deleted up to the Mac’s midnight")
    func deleteHistory() {
        #expect(SQLServerBackupHistory.deleteHistorySQL(olderThan: AdminDataTest.local("2026-01-01T00:00:00"), clock: AdminDataTest.newYorkClock)
            == "EXEC msdb.dbo.sp_delete_backuphistory @oldest_date = N'2026-01-01T00:00:00';")
        #expect(SQLServerBackupHistory.deleteHistorySQL(of: "shop") == "EXEC msdb.dbo.sp_delete_database_backuphistory @database_name = N'shop';")
    }

    // MARK: Files

    private static let labelColumns = ["MediaName", "MediaSetId", "FamilyCount", "FamilySequenceNumber", "MediaFamilyId", "MediaSequenceNumber", "MediaLabelPresent",
                                       "MediaDescription", "SoftwareName", "SoftwareVendorId", "MediaDate", "MirrorCount", "IsCompressed"]
    /// RESTORE HEADERONLY’s columns as SQL Server 2022 sends them.
    private static let headerColumns = ["BackupName", "BackupDescription", "BackupType", "ExpirationDate", "Compressed", "Position", "DeviceType", "UserName", "ServerName",
                                        "DatabaseName", "DatabaseVersion", "DatabaseCreationDate", "BackupSize", "FirstLSN", "LastLSN", "CheckpointLSN", "DatabaseBackupLSN",
                                        "BackupStartDate", "BackupFinishDate", "SortOrder", "CodePage", "UnicodeLocaleId", "UnicodeComparisonStyle", "CompatibilityLevel",
                                        "SoftwareVendorId", "SoftwareVersionMajor", "SoftwareVersionMinor", "SoftwareVersionBuild", "MachineName", "Flags", "BindingID",
                                        "RecoveryForkID", "Collation", "FamilyGUID", "HasBulkLoggedData", "IsSnapshot", "IsReadOnly", "IsSingleUser", "HasBackupChecksums",
                                        "IsDamaged", "BeginsLogChain", "HasIncompleteMetaData", "IsForceOffline", "IsCopyOnly", "FirstRecoveryForkID", "ForkPointLSN",
                                        "RecoveryModel", "DifferentialBaseLSN", "DifferentialBaseGUID", "BackupTypeDescription", "BackupSetGUID", "CompressedBackupSize",
                                        "Containment", "KeyAlgorithm", "EncryptorThumbprint", "EncryptorType", "LastValidRestoreTime", "TimeZone", "CompressionAlgorithm"]

    private static func header(type: String, position: String, first: String, last: String, base: String?, uuid: String, finished: String) -> [String?] {
        ["chk", nil, type, nil, "0", position, "2", "sa", "c1ccb18c3c74", "shop", "957", "2026-11-29 20:09:28.000", "2973696", first, last, first, "0",
         "2026-11-29 20:09:28.000", finished, "52", "0", "1033", "196609", "160", "4608", "16", "0", "4325", "c1ccb18c3c74", "528",
         "88001708-3741-45AE-8E82-C8F7564A3B74", "6B74A3C6-9945-42B2-9F3A-F045CF081AB8", "SQL_Latin1_General_CP1_CI_AS", "6B74A3C6-9945-42B2-9F3A-F045CF081AB8",
         "0", "0", "0", "0", "1", "0", "0", "0", "0", "0", "6B74A3C6-9945-42B2-9F3A-F045CF081AB8", nil, "FULL", nil, base, "Database", uuid, "2973696", "0", nil,
         nil, nil, nil, "0", nil]
    }

    @Test("Backup files are read media set by media set, a striped set’s files together, as SQL Server 2022 describes them: catches the second stripe read as a backup of its own")
    func readFiles() async throws {
        let session = AdminDataSession(server: AdminDataTest.sql2022) { sql, _ in
            if sql.contains("LABELONLY FROM DISK = N'/b/full.bak'") {
                return AdminDataTest.rows(Self.labelColumns, [[nil, "11111111-0000-0000-0000-000000000001", "1", "1", "x", "1", "0", nil, "Microsoft SQL Server", "4608", "2026-11-29 20:09:28.000", "1", "0"]])
            }
            if sql.contains("LABELONLY FROM DISK = N'/b/s2.bak'") {
                return AdminDataTest.rows(Self.labelColumns, [[nil, "9CBE94E8-D901-45BD-B9B0-FAC6603327FC", "2", "2", "x", "1", "0", nil, "Microsoft SQL Server", "4608", "2026-11-29 20:09:28.000", "1", "1"]])
            }
            if sql.contains("LABELONLY FROM DISK = N'/b/s1.bak'") {
                return AdminDataTest.rows(Self.labelColumns, [[nil, "9CBE94E8-D901-45BD-B9B0-FAC6603327FC", "2", "1", "x", "1", "0", nil, "Microsoft SQL Server", "4608", "2026-11-29 20:09:28.000", "1", "1"]])
            }
            if sql.contains("LABELONLY FROM DISK = N'/b/notes.txt'") {
                return [AdminDataTest.error("The volume on device '/b/notes.txt' is empty.", number: 3254), AdminDataTest.error("RESTORE LABELONLY is terminating abnormally.", number: 3013)]
            }
            if sql == "RESTORE HEADERONLY FROM DISK = N'/b/full.bak'" {
                return AdminDataTest.rows(Self.headerColumns, [Self.header(type: "1", position: "1", first: "42000000032800001", last: "42000000035200001", base: nil,
                                                                           uuid: "0A8CB6E6-054F-4534-A1B7-41260B6D01CC", finished: "2026-11-29 20:09:28.000")])
            }
            if sql == "RESTORE HEADERONLY FROM DISK = N'/b/s1.bak', DISK = N'/b/s2.bak'" {
                return AdminDataTest.rows(Self.headerColumns, [Self.header(type: "5", position: "1", first: "42000000046400001", last: "42000000048800001",
                                                                           base: "0A8CB6E6-054F-4534-A1B7-41260B6D01CC", uuid: "9C58C0A4-E450-4CDB-BF3F-DB1EFA9D811D",
                                                                           finished: "2026-11-29 20:10:00.000")])
            }
            return [.message(Scripted.error("Not scripted: \(sql)"))]
        }
        let devices = ["/b/s2.bak", "/b/full.bak", "/b/notes.txt", "/b/s1.bak"].map { SQLServerBackupDevice($0) }
        let reading = try await SQLServerBackupHistory.read(devices, clock: AdminDataTest.utcClock, session: session)
        #expect(reading.problems == ["“notes.txt” can’t be read as a backup: The volume on device '/b/notes.txt' is empty."])
        #expect(reading.sets.map(\.type) == [.full, .differential])
        let differential = reading.sets[1]
        #expect(differential.devices.map(\.path) == ["/b/s1.bak", "/b/s2.bak"] && differential.familyCount == 2 && differential.isRestorable)
        #expect(differential.differentialBaseGUID == reading.sets[0].backupSetGUID && differential.id == "/b/s1.bak#1")
        #expect(reading.sets[0].finished == AdminDataTest.utc("2026-11-29T20:09:28Z") && reading.sets[0].name == "chk" && reading.sets[0].softwareVersion == "16.0.4325")
        #expect(reading.sets[0].databaseBackupLSN == SQLServerLSN("0") && reading.sets[0].lastRecoveryForkGUID == AdminDataTest.family)
    }

    @Test("A striped backup with files missing says how many to add, and isn’t read: catches a restore that fails on its second stripe")
    func missingStripes() async throws {
        let session = AdminDataTest.session([("LABELONLY", AdminDataTest.rows(Self.labelColumns, [[nil, "9CBE94E8-D901-45BD-B9B0-FAC6603327FC", "3", "2", "x", "1", "0", nil,
                                                                                                    "Microsoft SQL Server", "4608", nil, "1", "1"]]))])
        let reading = try await SQLServerBackupHistory.read([SQLServerBackupDevice("/b/s2.bak")], clock: AdminDataTest.utcClock, session: session)
        #expect(reading.sets.isEmpty)
        #expect(reading.problems == ["“s2.bak” is one of 3 files a backup was striped across: add the other 2 to restore from it."])
        #expect(!session.sentSQL.contains { $0.contains("HEADERONLY") })
    }

    @Test("A backup’s files list in file order with their kinds, read with FILELISTONLY at the set’s position: catches the first set’s files read for the third")
    func fileList() async throws {
        let columns = ["LogicalName", "PhysicalName", "Type", "FileGroupName", "Size", "MaxSize", "FileId", "CreateLSN", "DropLSN", "UniqueId", "ReadOnlyLSN",
                       "ReadWriteLSN", "BackupSizeInBytes", "SourceBlockSize", "FileGroupId", "LogGroupGUID", "DifferentialBaseLSN", "DifferentialBaseGUID",
                       "IsReadOnly", "IsPresent", "TDEThumbprint", "SnapshotUrl"]
        let session = AdminDataTest.session([("FILELISTONLY", AdminDataTest.rows(columns, [
            ["shop_log", "C:\\Data\\shop_log.ldf", "L", nil, "8388608", "2199023255552", "2", "0", "0", "x", "0", "0", "0", "4096", "0", nil, "0", nil, "0", "1", nil, nil],
            ["shop", "C:\\Data\\shop.mdf", "D", "PRIMARY", "8388608", "35184372080640", "1", "0", "0", "x", "0", "0", "2752512", "4096", "1", nil, "0", nil, "0", "1", nil, nil],
        ]))])
        var set = AdminDataTest.set(.full, "full", first: 1, last: 2, finished: "2026-11-29T02:00:00")
        set.position = 3
        let files = try await SQLServerBackupHistory.files(of: set, session: session)
        #expect(files.map(\.logicalName) == ["shop", "shop_log"] && files[1].kind == .log && files[0].fileGroup == "PRIMARY" && files[0].size == 8_388_608)
        #expect(session.sentSQL[0] == "RESTORE FILELISTONLY FROM DISK = N'/backups/full.bak' WITH FILE = 3")
    }

    @Test("Backup set types read from msdb’s letters and HEADERONLY’s numbers, and devices from their numbers: catches a log backup read as a full one")
    func types() {
        #expect(SQLServerBackupSetType(headerType: 1) == .full && SQLServerBackupSetType(headerType: 2) == .log && SQLServerBackupSetType(headerType: 5) == .differential)
        #expect(SQLServerBackupSetType(headerType: 3) == nil && SQLServerBackupSetType(rawValue: "Q") == .partialDifferential)
        #expect(SQLServerBackupDevice.Kind(deviceType: 9) == .url && SQLServerBackupDevice.Kind(deviceType: 7) == .virtualDevice && SQLServerBackupDevice("s3://b/x").kind == .url)
        #expect(!SQLServerBackupDevice(kind: .virtualDevice, path: "{GUID}").isRestorable)
    }
}
