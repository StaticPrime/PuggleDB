import Foundation

/// What the Change Capacity sheet offers a Serverless workgroup, in RPUs: the base capacities AWS takes in its region
/// (`RedshiftAWSClient.baseCapacityChoices(in:)`), and maximums from the base up to AWS's limit, in steps of 8.
public enum RedshiftCapacityChoices {
    /// The base capacities offered: AWS's for the region, with the workgroup's own when AWS's list lacks it.
    public static func bases(in region: String, current: Int?) -> [Int] {
        var choices = RedshiftAWSClient.baseCapacityChoices(in: region)
        if let current, !choices.contains(current) { choices = (choices + [current]).sorted() }
        return choices
    }

    /// The maximums offered for a base: the base itself, then steps that double, the workgroup's own maximum, and AWS's
    /// limit.
    public static func maximums(base: Int, current: Int?) -> [Int] {
        let limit = RedshiftAWSClient.maxCapacityLimit
        var choices = Set<Int>()
        let start = max(8, roundedUp(base))
        var value = start
        while value < limit {
            choices.insert(value)
            value = value < 64 ? value + 8 : value * 2
        }
        choices.insert(limit)
        for step in [96, 192, 384, 768, 1536, 3072] where step > start { choices.insert(step) }
        if let current, maximumProblem(current, base: base) == nil { choices.insert(current) }
        return choices.sorted()
    }

    /// Why a maximum can't go with a base, in a sentence; nil when it can. AWS takes maximums up to 5,632 RPUs; PuggleDB
    /// keeps them at or above the base, since a maximum below the base makes AWS cut the capacity at once, and in
    /// steps of 8.
    public static func maximumProblem(_ maximum: Int, base: Int) -> String? {
        let limit = RedshiftAWSClient.maxCapacityLimit
        if maximum < base { return "The maximum can’t be below the base capacity, \(base) RPUs." }
        if maximum > limit { return "The maximum can be at most \(limit.formatted(.number.locale(Locale(identifier: "en_US")))) RPUs." }
        if maximum % 8 != 0 { return "Make the maximum a multiple of 8 RPUs." }
        return nil
    }

    /// Why a base can't be used in the region, in a sentence; nil when it can.
    public static func baseProblem(_ base: Int, in region: String) -> String? {
        let choices = RedshiftAWSClient.baseCapacityChoices(in: region)
        guard !choices.contains(base) else { return nil }
        let lowest = choices.first ?? 8
        let highest = choices.last ?? 512
        return "AWS takes a base capacity of \(lowest) to \(highest) RPUs in \(region), in steps of 8 (32 above 512)."
    }

    static func roundedUp(_ value: Int) -> Int {
        (value + 7) / 8 * 8
    }
}

/// What the Create Snapshot sheets suggest and check: a name AWS takes, and how long it's kept.
public enum RedshiftSnapshotChoices {
    /// How long a manual snapshot can be kept, in days, besides until it's deleted.
    public static let retentionRange = 1...3653

    /// The retention periods offered, in days; nil keeps it until it's deleted.
    public static let retentions: [Int?] = [nil, 1, 7, 14, 30, 90, 365]

    /// "Until deleted", "1 day", "30 days".
    public static func retentionTitle(_ days: Int?) -> String {
        guard let days else { return "Until deleted" }
        return days == 1 ? "1 day" : "\(days) days"
    }

    /// Why a retention can't be used, in a sentence; nil when AWS takes it.
    public static func retentionProblem(_ days: Int) -> String? {
        retentionRange.contains(days) ? nil : "Keep the snapshot for 1 to 3,653 days, or until it’s deleted."
    }

    /// A name for a snapshot of `source` (a cluster's identifier, or a namespace's name) taken at `date`:
    /// "pugshop-2026-12-07-0412", in UTC, which AWS takes (`RedshiftAWSClient.snapshotNameProblem`).
    public static func suggestedName(for source: String, at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        var base = String(source.lowercased().unicodeScalars.map { scalar -> Character in
            ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) ? Character(scalar) : "-"
        })
        while base.contains("--") { base = base.replacingOccurrences(of: "--", with: "-") }
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if let first = base.unicodeScalars.first, !("a"..."z").contains(first) { base = "snapshot-" + base }
        if base.isEmpty { base = "snapshot" }
        let stamp = "-" + formatter.string(from: date)
        return String(base.prefix(255 - stamp.count)).trimmingCharacters(in: CharacterSet(charactersIn: "-")) + stamp
    }
}
