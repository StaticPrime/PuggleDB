import Foundation

/// Where an external stage's files are, by its URL's scheme (`s3://`, `azure://`, `gcs://`), and what reaching them
/// takes: the credentials a stage may keep, and the encryption the files may have.
public enum SnowflakeStageStorage: String, CaseIterable, Hashable, Sendable, Identifiable {
    case s3 = "s3://"
    case azure = "azure://"
    case gcs = "gcs://"

    public var id: String { rawValue }

    /// The storage a URL names, by its scheme; nil for one Snowflake doesn't take.
    public init?(url: String) {
        let lower = url.trimmingCharacters(in: .whitespaces).lowercased()
        if lower.hasPrefix("s3://") || lower.hasPrefix("s3gov://") || lower.hasPrefix("s3china://") {
            self = .s3
        } else if lower.hasPrefix("azure://") {
            self = .azure
        } else if lower.hasPrefix("gcs://") {
            self = .gcs
        } else {
            return nil
        }
    }

    /// The credentials a stage of this storage may keep (`CREDENTIALS = ( … )`): none for `gcs://`, which goes through
    /// a storage integration.
    public var credentials: [SnowflakeStageCredential] {
        switch self {
        case .s3:
            [SnowflakeStageCredential(option: "AWS_KEY_ID", label: "Key ID", isSecret: false),
             SnowflakeStageCredential(option: "AWS_SECRET_KEY", label: "Secret key", isSecret: true),
             SnowflakeStageCredential(option: "AWS_TOKEN", label: "Session token", isSecret: true),
             SnowflakeStageCredential(option: "AWS_ROLE", label: "Role", isSecret: false)]
        case .azure:
            [SnowflakeStageCredential(option: "AZURE_SAS_TOKEN", label: "SAS token", isSecret: true)]
        case .gcs:
            []
        }
    }

    /// The ENCRYPTION types its files may have, as Snowflake names them.
    public var encryptionTypes: [String] {
        switch self {
        case .s3: ["AWS_SSE_S3", "AWS_SSE_KMS", "AWS_CSE", "NONE"]
        case .azure: ["AZURE_CSE", "NONE"]
        case .gcs: ["GCS_SSE_KMS", "NONE"]
        }
    }

    /// The internal stages' ENCRYPTION types: Snowflake's full encryption (the default), or server-side only.
    public static let internalEncryptionTypes = ["SNOWFLAKE_FULL", "SNOWFLAKE_SSE"]

    /// The key an encryption type takes (`MASTER_KEY`, `KMS_KEY_ID`), and whether it must have one; nil for none.
    public static func key(for encryptionType: String) -> (option: String, isRequired: Bool)? {
        switch encryptionType.uppercased() {
        case "AWS_CSE", "AZURE_CSE": ("MASTER_KEY", true)
        case "AWS_SSE_KMS", "GCS_SSE_KMS": ("KMS_KEY_ID", false)
        default: nil
        }
    }
}

/// One of the credentials an external stage may keep.
public struct SnowflakeStageCredential: Hashable, Sendable, Identifiable {
    /// Its option in `CREDENTIALS = ( … )`.
    public let option: String
    /// What the form calls it.
    public let label: String
    /// It's a secret: typed in a secure field, and never read back.
    public let isSecret: Bool

    public var id: String { option }
}

/// A stage to make or change: CREATE STAGE, and the ALTER STAGE statements that turn one into another.
public struct SnowflakeStageDraft: Hashable, Sendable {
    public var ref: RelationalObjectRef
    /// It lasts as long as the session that makes it.
    public var isTemporary = false
    /// Its files are in cloud storage at `url`, rather than kept by Snowflake.
    public var isExternal = false
    /// An external stage's URL: `s3://bucket/path/`.
    public var url = ""
    /// The storage integration an external stage reaches its files through; "" for credentials of its own (or none).
    public var storageIntegration = ""
    /// Credentials an external stage keeps, by option (`AWS_KEY_ID`); empty ones aren't written. A change writes them
    /// only when one is typed, as Snowflake never shows them back.
    public var credentials: [String: String] = [:]
    /// ENCRYPTION's TYPE; "" for Snowflake's default (nothing written).
    public var encryptionType = ""
    /// The key the encryption type takes (`MASTER_KEY`, `KMS_KEY_ID`); "" for none.
    public var encryptionKey = ""
    /// It has a directory table, and (an external stage) refreshes it as files change.
    public var directoryEnabled = false
    public var directoryAutoRefresh = false
    /// The file format COPY reads its files with when a COPY doesn't name one.
    public var fileFormat: SnowflakeFileFormatChoice = .stageDefault
    /// COPY's options when a COPY doesn't give them, by name, as the form writes them; one missing is its default.
    public var copyOptions: [String: String] = [:]
    public var comment = ""

    public init(ref: RelationalObjectRef, isExternal: Bool = false) {
        self.ref = ref
        self.isExternal = isExternal
    }

    /// A stage as SHOW STAGES and DESCRIBE STAGE give it, to change: its URL and integration, directory table, file
    /// format (a named one, or its options), copy options and comment. Credentials and keys are never given back.
    public init(info: SnowflakeStageInfo, properties: [SnowflakeStageProperty]) {
        self.init(ref: info.ref, isExternal: info.isExternal)
        isTemporary = info.isTemporary
        url = info.url.isEmpty ? (Self.property("URL", in: "STAGE_LOCATION", properties).map { SnowflakeStageProperty.items($0).first ?? $0 } ?? "") : info.url
        if url.hasPrefix("\""), url.hasSuffix("\""), url.count >= 2 { url = String(url.dropFirst().dropLast()) }
        storageIntegration = info.storageIntegration.isEmpty ? (Self.property("STORAGE_INTEGRATION", in: "STAGE_INTEGRATION", properties) ?? "") : info.storageIntegration
        directoryEnabled = info.hasDirectoryTable || Self.property("ENABLE", in: "DIRECTORY", properties)?.lowercased() == "true"
        directoryAutoRefresh = Self.property("AUTO_REFRESH", in: "DIRECTORY", properties)?.lowercased() == "true"
        let format = properties.filter { $0.group.uppercased() == "STAGE_FILE_FORMAT" }
        if let name = format.first(where: { $0.name.uppercased() == "FORMAT_NAME" })?.value, !name.isEmpty, !["NULL", "[]"].contains(name.uppercased()),
           let named = Self.objectRef(name, database: info.ref.database, schema: info.ref.schema) {
            fileFormat = .named(named)
        } else if !format.isEmpty {
            let settings = SnowflakeFileFormatSettings(properties: format)
            fileFormat = settings.type == .csv && settings.changedOptions.isEmpty ? .stageDefault : .inline(settings)
        }
        for option in Self.copyOptionList {
            if let value = Self.property(option.name, in: "STAGE_COPY_OPTIONS", properties) {
                copyOptions[option.name] = SnowflakeFileFormatSettings.formValue(value, kind: option.kind)
            }
        }
        comment = info.comment
    }

    private static func property(_ name: String, in group: String, _ properties: [SnowflakeStageProperty]) -> String? {
        properties.first { $0.group.uppercased() == group && $0.name.uppercased() == name }?.value
    }

    /// `DB.S.NAME` (quoted parts too) as an object, in the stage's schema when it names fewer parts.
    public static func objectRef(_ text: String, database: String, schema: String) -> RelationalObjectRef? {
        var parts: [String] = []
        var current = ""
        var quoted = false
        for character in text.trimmingCharacters(in: CharacterSet(charactersIn: "' ")) {
            if character == "\"" {
                quoted.toggle()
                current.append(character)
            } else if character == ".", !quoted {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        parts.append(current)
        let names = parts.map { SnowflakeNames.resolved($0) }
        guard !names.isEmpty, !names.contains(where: \.isEmpty), names.count <= 3 else { return nil }
        let full = Array(repeating: "", count: 3 - names.count) + names
        return RelationalObjectRef(database: full[0].isEmpty ? database : full[0], schema: full[1].isEmpty ? schema : full[1], name: full[2])
    }

    // MARK: Copy options

    /// The copy options a stage may keep (`COPY_OPTIONS = ( … )`) and a COPY INTO a table takes.
    public static let copyOptionList: [SnowflakeFileFormatOption] = [
        SnowflakeFileFormatOption("ON_ERROR", .text(words: ["CONTINUE", "SKIP_FILE", "ABORT_STATEMENT"]), "ABORT_STATEMENT", [],
                                  "What a file with errors does: ABORT_STATEMENT, CONTINUE, SKIP_FILE, SKIP_FILE_10 or 'SKIP_FILE_10%'."),
        SnowflakeFileFormatOption("MATCH_BY_COLUMN_NAME", .choice(["NONE", "CASE_SENSITIVE", "CASE_INSENSITIVE"]), "NONE", [],
                                  "Columns are filled by the names in the files rather than in order."),
        SnowflakeFileFormatOption("PURGE", .boolean, "false", [], "Files loaded are removed from the stage."),
        SnowflakeFileFormatOption("FORCE", .boolean, "false", [], "Files loaded before are loaded again."),
        SnowflakeFileFormatOption("SIZE_LIMIT", .integer, "", [], "The most bytes one COPY loads (empty for no limit)."),
        SnowflakeFileFormatOption("RETURN_FAILED_ONLY", .boolean, "false", [], "COPY’s results list only the files that failed."),
        SnowflakeFileFormatOption("ENFORCE_LENGTH", .boolean, "true", [], "Text too long for its column is an error."),
        SnowflakeFileFormatOption("TRUNCATECOLUMNS", .boolean, "false", [], "Text too long for its column is cut short."),
    ]

    /// ON_ERROR as SQL writes it: CONTINUE, SKIP_FILE, SKIP_FILE_10, ABORT_STATEMENT bare; a percentage
    /// (`SKIP_FILE_10%`) in quotes. Nil for another word.
    public static func onErrorSQL(_ value: String) -> String? {
        let upper = value.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "'")).uppercased()
        if ["CONTINUE", "SKIP_FILE", "ABORT_STATEMENT"].contains(upper) { return upper }
        guard upper.hasPrefix("SKIP_FILE_") else { return nil }
        let number = upper.dropFirst("SKIP_FILE_".count)
        if number.hasSuffix("%"), let percent = Double(number.dropLast()), percent > 0, percent <= 100 { return "'" + upper + "'" }
        return Int(number).map { $0 > 0 ? upper : nil } ?? nil
    }

    /// A copy option's value as SQL writes it; nil when the option doesn't take it.
    public static func copyOptionSQL(_ option: SnowflakeFileFormatOption, _ value: String) -> String? {
        option.name == "ON_ERROR" ? onErrorSQL(value) : option.sql(value)
    }

    /// `ON_ERROR = CONTINUE PURGE = TRUE`: the copy options given, those other than their defaults (with `including`,
    /// those too).
    static func copyOptionsSQL(_ values: [String: String], including: Set<String> = []) -> String {
        copyOptionList.compactMap { option -> String? in
            let value = values[option.name] ?? option.defaultValue
            let isDefault = SnowflakeFileFormatSettings.same(value, option.defaultValue, kind: option.kind)
            guard !isDefault || including.contains(option.name), !value.trimmingCharacters(in: .whitespaces).isEmpty,
                  let sql = copyOptionSQL(option, value) else { return nil }
            return option.name + " = " + sql
        }.joined(separator: " ")
    }

    // MARK: SQL

    /// The storage the URL names; nil for an internal stage or a URL Snowflake doesn't take.
    public var storage: SnowflakeStageStorage? { isExternal ? SnowflakeStageStorage(url: url) : nil }

    /// Why it can't be made (or changed) yet, in a sentence; nil when it can. `isNew`: a stage to make, which a master
    /// key must come with.
    public func problem(isNew: Bool = true) -> String? {
        if ref.name.trimmingCharacters(in: .whitespaces).isEmpty { return "Type a name for the stage." }
        if isExternal {
            let url = url.trimmingCharacters(in: .whitespaces)
            if url.isEmpty { return "Type the URL of the stage’s files: s3://…, azure://… or gcs://…." }
            guard let storage else { return "The URL starts with s3://, azure:// or gcs://." }
            if storage == .gcs, storageIntegration.trimmingCharacters(in: .whitespaces).isEmpty {
                return "A gcs:// stage reaches its files through a storage integration: name one."
            }
            if !storageIntegration.trimmingCharacters(in: .whitespaces).isEmpty, typedCredentials.isEmpty == false {
                return "Give a storage integration or credentials, not both."
            }
        }
        if let key = SnowflakeStageStorage.key(for: encryptionType), key.isRequired, isNew, encryptionKey.isEmpty {
            return "\(encryptionType) encryption needs the master key the files are encrypted with."
        }
        if case .inline(let settings) = fileFormat, let problem = settings.problem { return problem }
        for option in Self.copyOptionList {
            if let value = copyOptions[option.name], !value.trimmingCharacters(in: .whitespaces).isEmpty, Self.copyOptionSQL(option, value) == nil {
                return option.name == "ON_ERROR" ? "ON_ERROR is ABORT_STATEMENT, CONTINUE, SKIP_FILE, SKIP_FILE_ and a number, or SKIP_FILE_ and a percentage."
                    : option.problem(value)
            }
        }
        return nil
    }

    /// The credentials typed, in the storage's order.
    private var typedCredentials: [(String, String)] {
        (storage?.credentials ?? []).compactMap { credential in
            credentials[credential.option].flatMap { $0.isEmpty ? nil : (credential.option, $0) }
        }
    }

    /// `URL = '…'`, `STORAGE_INTEGRATION = …`, `CREDENTIALS = ( … )`, as an external stage's lines.
    private var locationClauses: [String] {
        guard isExternal else { return [] }
        var lines = ["URL = " + SnowflakeNames.literal(url.trimmingCharacters(in: .whitespaces))]
        let integration = storageIntegration.trimmingCharacters(in: .whitespaces)
        if !integration.isEmpty { lines.append("STORAGE_INTEGRATION = " + SnowflakeNames.quoted(integration)) }
        if let credentials = credentialsClause { lines.append(credentials) }
        return lines
    }

    private var credentialsClause: String? {
        let typed = typedCredentials
        guard !typed.isEmpty else { return nil }
        return "CREDENTIALS = (" + typed.map { $0.0 + " = " + SnowflakeNames.literal($0.1) }.joined(separator: " ") + ")"
    }

    private var encryptionClause: String? {
        guard !encryptionType.isEmpty else { return nil }
        var clause = "ENCRYPTION = (TYPE = " + SnowflakeNames.literal(encryptionType)
        if let key = SnowflakeStageStorage.key(for: encryptionType), !encryptionKey.isEmpty {
            clause += " " + key.option + " = " + SnowflakeNames.literal(encryptionKey)
        }
        return clause + ")"
    }

    private var directoryClause: String {
        "DIRECTORY = (ENABLE = " + (directoryEnabled ? "TRUE" : "FALSE") + (isExternal && directoryEnabled && directoryAutoRefresh ? " AUTO_REFRESH = TRUE" : "") + ")"
    }

    /// `CREATE STAGE DB.S.NAME`, then what it's given, a clause a line: an external stage's URL, integration or
    /// credentials, the encryption, a directory table, the file format, copy options and comment.
    public var createSQL: String {
        var lines = ["CREATE " + (isTemporary ? "TEMPORARY " : "") + "STAGE " + SnowflakeNames.qualified(ref)]
        lines += locationClauses
        if let encryption = encryptionClause { lines.append(encryption) }
        if directoryEnabled { lines.append(directoryClause) }
        if let format = fileFormat.clause { lines.append(format) }
        let copy = Self.copyOptionsSQL(copyOptions)
        if !copy.isEmpty { lines.append("COPY_OPTIONS = (" + copy + ")") }
        if !comment.isEmpty { lines.append("COMMENT = " + SnowflakeNames.literal(comment)) }
        return lines.enumerated().map { $0.offset == 0 ? $0.element : "  " + $0.element }.joined(separator: "\n")
    }

    /// The ALTER STAGE statements that make `original` this: one SET with what changed (an external stage's URL,
    /// integration, credentials typed and encryption; the file format and copy options, each written whole; the
    /// comment), the directory table turned on or off, then the new name. An internal stage's encryption can't change.
    public func alterStatements(from original: SnowflakeStageDraft) -> [String] {
        let name = SnowflakeNames.qualified(original.ref)
        var sets: [String] = []
        if isExternal {
            if url.trimmingCharacters(in: .whitespaces) != original.url { sets.append("URL = " + SnowflakeNames.literal(url.trimmingCharacters(in: .whitespaces))) }
            let integration = storageIntegration.trimmingCharacters(in: .whitespaces)
            if integration != original.storageIntegration, !integration.isEmpty { sets.append("STORAGE_INTEGRATION = " + SnowflakeNames.quoted(integration)) }
            if let credentials = credentialsClause { sets.append(credentials) }
            if encryptionType != original.encryptionType || !encryptionKey.isEmpty, let encryption = encryptionClause { sets.append(encryption) }
        }
        if fileFormat != original.fileFormat {
            switch fileFormat {
            case .stageDefault: sets.append("FILE_FORMAT = (TYPE = CSV)")
            case .named: fileFormat.clause.map { sets.append($0) }
            case .inline(var settings):
                // Written whole, the options it had kept as they were.
                if case .inline(let old) = original.fileFormat, old.type == settings.type {
                    for option in settings.type.options where settings.values[option.name] == nil { settings.values[option.name] = old.values[option.name] }
                }
                sets.append("FILE_FORMAT = (" + settings.sql + ")")
            }
        }
        let changedCopy = Set(Self.copyOptionList.map(\.name).filter { option in
            let kind = Self.copyOptionList.first { $0.name == option }?.kind ?? .boolean
            let old = original.copyOptions[option] ?? "", new = copyOptions[option] ?? ""
            return !SnowflakeFileFormatSettings.same(old.isEmpty ? defaultCopyValue(option) : old, new.isEmpty ? defaultCopyValue(option) : new, kind: kind)
        })
        if !changedCopy.isEmpty {
            let copy = Self.copyOptionsSQL(copyOptions, including: changedCopy)
            sets.append("COPY_OPTIONS = (" + (copy.isEmpty ? "ON_ERROR = ABORT_STATEMENT" : copy) + ")")
        }
        if comment != original.comment { sets.append("COMMENT = " + SnowflakeNames.literal(comment)) }
        var statements = sets.isEmpty ? [] : ["ALTER STAGE " + name + " SET " + sets.joined(separator: " ")]
        if directoryEnabled != original.directoryEnabled {
            statements.append("ALTER STAGE " + name + " SET DIRECTORY = (ENABLE = " + (directoryEnabled ? "TRUE" : "FALSE") + ")")
        }
        if ref.name != original.ref.name {
            statements.append("ALTER STAGE " + name + " RENAME TO "
                + SnowflakeNames.qualified(RelationalObjectRef(database: original.ref.database, schema: original.ref.schema, name: ref.name)))
        }
        return statements
    }

    private func defaultCopyValue(_ option: String) -> String {
        Self.copyOptionList.first { $0.name == option }?.defaultValue ?? ""
    }

    /// SQL as a sheet shows it: the secrets typed (a secret key, a token, a master key) as `'••••••••'`.
    public func redacted(_ sql: String) -> String {
        let masterKey = SnowflakeStageStorage.key(for: encryptionType)?.option == "MASTER_KEY" ? [encryptionKey] : []
        let secrets = (storage?.credentials ?? []).filter(\.isSecret).compactMap { credentials[$0.option] } + masterKey
        return secrets.filter { !$0.isEmpty }.reduce(sql) { text, secret in
            text.replacingOccurrences(of: SnowflakeNames.literal(secret), with: "'••••••••'")
        }
    }

    /// `DROP STAGE DB.S.NAME`.
    public static func dropSQL(_ ref: RelationalObjectRef) -> String {
        "DROP STAGE " + SnowflakeNames.qualified(ref)
    }
}

extension SnowflakeStages {
    /// The stage as it is now, to change: SHOW STAGES' row and DESCRIBE STAGE's properties.
    public static func draft(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> SnowflakeStageDraft {
        let properties = try await describe(ref, session: session)
        let info = try await info(ref, session: session) ?? SnowflakeStageInfo(ref: ref)
        return SnowflakeStageDraft(info: info, properties: properties)
    }
}
