import Foundation

/// The AWS shared config and credentials files, read as AWS's own tools read them: sections of `name = value` lines.
///
/// - The config file has `[default]` and `[profile name]` sections (`[profile default]` is the default too, and wins over
///   `[default]`), and `[sso-session name]` sections for IAM Identity Center.
/// - The credentials file's sections are the profiles' names: `[default]`, `[name]`.
/// - Lines starting with `#` or `;` are comments, and so is the rest of a line after whitespace and `#` or `;`. Setting
///   names are read in lower case. A line indented further than the setting above it continues that setting (a nested
///   block such as `s3 =` with its own settings), which no setting PuggleDB reads has, so it's skipped.
/// - Sections met twice are merged, later settings winning.
struct RedshiftAWSSharedConfig: Hashable, Sendable {
    /// Each profile's settings in the config file, by the profile's name.
    var configProfiles: [String: [String: String]] = [:]
    /// Each profile's settings in the credentials file, by the profile's name.
    var credentialProfiles: [String: [String: String]] = [:]
    /// Each `[sso-session name]` section's settings, by the session's name.
    var ssoSessions: [String: [String: String]] = [:]
    /// Whether there was either file at all.
    var hasFiles = false

    init(config: String? = nil, credentials: String? = nil) {
        hasFiles = config != nil || credentials != nil
        if let config {
            var prefixedDefault: [String: String]?
            for section in Self.sections(in: config) {
                let words = section.header.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
                if words.count == 1, words[0] == "default" {
                    configProfiles["default", default: [:]].merge(section.properties) { $1 }
                } else if words.count == 2, words[0] == "profile", let name = Self.name(words[1]) {
                    if name == "default" {
                        prefixedDefault = (prefixedDefault ?? [:]).merging(section.properties) { $1 }
                    } else {
                        configProfiles[name, default: [:]].merge(section.properties) { $1 }
                    }
                } else if words.count == 2, words[0] == "sso-session", let name = Self.name(words[1]) {
                    ssoSessions[name, default: [:]].merge(section.properties) { $1 }
                }
            }
            if let prefixedDefault { configProfiles["default"] = prefixedDefault }
        }
        if let credentials {
            for section in Self.sections(in: credentials) where !section.header.isEmpty {
                credentialProfiles[section.header, default: [:]].merge(section.properties) { $1 }
            }
        }
    }

    /// The files' contents as the app gives them. Throws what the app throws.
    static func read(_ files: any RedshiftAWSProfileFiles) async throws -> RedshiftAWSSharedConfig {
        let config = try await files.configFile().map { String(decoding: $0, as: UTF8.self) }
        let credentials = try await files.credentialsFile().map { String(decoding: $0, as: UTF8.self) }
        return RedshiftAWSSharedConfig(config: config, credentials: credentials)
    }

    /// Every profile's name, `default` first and then the rest in alphabetical order.
    var profileNames: [String] {
        let names = Set(configProfiles.keys).union(credentialProfiles.keys)
        let others = names.subtracting(["default"]).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return (names.contains("default") ? ["default"] : []) + others
    }

    /// A profile's settings from both files, the credentials file's winning; nil when neither has the profile.
    func properties(of profile: String) -> [String: String]? {
        let config = configProfiles[profile]
        let credentials = credentialProfiles[profile]
        guard config != nil || credentials != nil else { return nil }
        return (config ?? [:]).merging(credentials ?? [:]) { $1 }
    }

    // MARK: Reading

    /// One `[header]` and the settings under it.
    struct Section: Hashable, Sendable {
        /// The text between the brackets, trimmed.
        var header: String
        /// The settings, names in lower case.
        var properties: [String: String]
    }

    /// The sections of a file, in order. Lines before the first section, and under a header that isn't closed, belong
    /// to none.
    static func sections(in text: String) -> [Section] {
        var sections: [Section] = []
        var current: Section?
        // How far the last setting was indented; a line indented further continues it.
        var settingIndent: Int?
        // A byte order mark some editors write before the first section.
        let text = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            let indent = rawLine.prefix { $0 == " " || $0 == "\t" }.count
            if line.hasPrefix("[") {
                if let current { sections.append(current) }
                settingIndent = nil
                guard let close = line.firstIndex(of: "]") else {
                    current = nil
                    continue
                }
                let header = line[line.index(after: line.startIndex)..<close].trimmingCharacters(in: .whitespaces)
                current = Section(header: header, properties: [:])
                continue
            }
            if let settingIndent, indent > settingIndent { continue }
            guard current != nil, let delimiter = line.firstIndex(where: { $0 == "=" || $0 == ":" }) else { continue }
            let name = line[..<delimiter].trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty else { continue }
            current?.properties[name] = Self.value(line[line.index(after: delimiter)...])
            settingIndent = indent
        }
        if let current { sections.append(current) }
        return sections
    }

    /// A setting's value: trimmed, with a comment after whitespace and `#` or `;` left out.
    static func value(_ text: Substring) -> String {
        var previous: Character = " "
        var end = text.endIndex
        for index in text.indices {
            let character = text[index]
            if (character == "#" || character == ";") && (previous == " " || previous == "\t") && index != text.startIndex {
                end = index
                break
            }
            previous = character
        }
        return text[..<end].trimmingCharacters(in: .whitespaces)
    }

    /// A section's name after its kind ("profile", "sso-session"), quotes around it removed; nil when it's empty or has
    /// spaces in it, which AWS's tools don't take.
    static func name(_ text: String) -> String? {
        var name = text.trimmingCharacters(in: .whitespaces)
        if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") { name = String(name.dropFirst().dropLast()) }
        guard !name.isEmpty, !name.contains(where: \.isWhitespace) else { return nil }
        return name
    }
}
