import Foundation

/// The reply to `INFO`, read into its sections and fields, in the server's order.
public struct RedisInfo: Hashable, Sendable {
    /// One `# Name` section and its `field:value` lines.
    public struct Section: Hashable, Sendable {
        public var name: String
        public var fields: [Field]

        public init(name: String, fields: [Field]) {
            self.name = name
            self.fields = fields
        }

        public subscript(field: String) -> String? {
            fields.first { $0.name == field }?.value
        }
    }

    public struct Field: Hashable, Sendable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    public var sections: [Section]

    public init(sections: [Section]) {
        self.sections = sections
    }

    /// Reads INFO's text. Lines before the first section header go in a section named "".
    public init(parsing text: String) {
        var sections: [Section] = []
        var current = Section(name: "", fields: [])
        for rawLine in text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#") {
                if !current.name.isEmpty || !current.fields.isEmpty { sections.append(current) }
                current = Section(name: line.dropFirst().trimmingCharacters(in: .whitespaces), fields: [])
            } else if let colon = line.firstIndex(of: ":") {
                current.fields.append(Field(name: String(line[..<colon]), value: String(line[line.index(after: colon)...])))
            }
        }
        if !current.name.isEmpty || !current.fields.isEmpty { sections.append(current) }
        self.sections = sections
    }

    /// A field's value, from whichever section has it first.
    public subscript(field: String) -> String? {
        for section in sections {
            if let value = section[field] { return value }
        }
        return nil
    }

    /// A section by name, ignoring case ("server", "Server").
    public func section(_ name: String) -> Section? {
        sections.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    public func int(_ field: String) -> Int64? { self[field].flatMap { Int64($0) } }
    public func double(_ field: String) -> Double? { self[field].flatMap { Double($0) } }

    /// The keyspace section: keys, keys with an expiry and the average TTL for each logical database that has keys.
    public var keyspace: [RedisKeyspaceEntry] {
        guard let section = section("Keyspace") else { return [] }
        return section.fields.compactMap { field in
            guard field.name.hasPrefix("db"), let database = Int(field.name.dropFirst(2)) else { return nil }
            let properties = Self.properties(field.value)
            return RedisKeyspaceEntry(database: database, keys: properties["keys"].flatMap { Int($0) } ?? 0,
                                      expires: properties["expires"].flatMap { Int($0) } ?? 0,
                                      averageTTL: properties["avg_ttl"].flatMap { Int($0) } ?? 0)
        }
        .sorted { $0.database < $1.database }
    }

    /// A value made of `name=value` parts separated by commas ("keys=12,expires=0,avg_ttl=0").
    public static func properties(_ value: String) -> [String: String] {
        var result: [String: String] = [:]
        for part in value.split(separator: ",") {
            guard let equals = part.firstIndex(of: "=") else { continue }
            result[String(part[..<equals])] = String(part[part.index(after: equals)...])
        }
        return result
    }
}

/// One logical database's line in INFO's keyspace section.
public struct RedisKeyspaceEntry: Hashable, Sendable, Identifiable {
    public var database: Int
    public var keys: Int
    /// Keys that have an expiry.
    public var expires: Int
    /// The average time to live of keys with one, in milliseconds (0 when none or unknown).
    public var averageTTL: Int

    public var id: Int { database }

    public init(database: Int, keys: Int, expires: Int = 0, averageTTL: Int = 0) {
        self.database = database
        self.keys = keys
        self.expires = expires
        self.averageTTL = averageTTL
    }
}
