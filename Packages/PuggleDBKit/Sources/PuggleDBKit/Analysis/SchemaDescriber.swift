import Foundation

/// Describes documents one at a time, for a schema analysis: a tree of fields, each with its types and what their
/// values look like (`TypeTally`). Everything is counted as the documents go by, so memory grows with the fields and
/// the values kept for counting, not with the documents, and each document costs time in proportion to its size.
struct SchemaDescriber {
    /// The name of the child that describes an array's items: "tags.[]".
    static let itemsName = "[]"

    let omitsArrayElements: Bool
    private(set) var documentCount = 0
    private let root = FieldNode(name: "", path: "")
    /// Numbers each embedded document as it's described, so a key repeated in one document counts once.
    private var objectNumber = 0

    init(omitsArrayElements: Bool) {
        self.omitsArrayElements = omitsArrayElements
    }

    mutating func add(_ document: BSONDocument) {
        documentCount += 1
        describeObject(document, in: root)
    }

    /// The fields found, as the analysis reports them.
    func fields() -> [FieldSummary] {
        root.children.map { $0.summary(documents: documentCount) }
    }

    private mutating func describeObject(_ document: BSONDocument, in parent: FieldNode) {
        objectNumber += 1
        let object = objectNumber
        parent.startObject()
        for element in document {
            let field = parent.child(named: element.key)
            if field.lastObject != object {
                field.lastObject = object
                field.occurrences += 1
            }
            describe(element.value, at: field)
        }
    }

    private mutating func describe(_ value: BSONValue, at field: FieldNode) {
        if field.lastDocument != documentCount {
            field.lastDocument = documentCount
            field.count += 1
        }
        field.record(value)
        switch value {
        case .document(let document):
            describeObject(document, in: field)
        case .array(let items) where !items.isEmpty:
            let itemsField = field.child(named: Self.itemsName)
            for (index, item) in items.enumerated() {
                describe(item, at: itemsField)
                if !omitsArrayElements { describe(item, at: field.child(named: String(index))) }
            }
        default:
            break
        }
    }
}

/// One field of the tree, while documents are being described.
final class FieldNode {
    let name: String
    let path: String
    /// Documents with the field.
    var count = 0
    /// Times the field was a key of a document (once per document holding it, however many times it's repeated).
    var occurrences = 0
    /// The last document and embedded document counted, so each counts once.
    var lastDocument = 0
    var lastObject = 0
    /// In the order first seen.
    private(set) var tallies: [TypeTally] = []
    /// In the order first seen.
    private(set) var children: [FieldNode] = []
    private var childIndexes: [String: Int] = [:]
    /// Where the last child looked up sits: documents usually repeat their fields in the same order, so the next
    /// one is checked there before the names are hashed.
    private var nextChild = 0

    init(name: String, path: String) {
        self.name = name
        self.path = path
    }

    /// A new embedded document's keys are about to be looked up: the first is checked first.
    func startObject() {
        nextChild = 0
    }

    func child(named name: String) -> FieldNode {
        if nextChild < children.count, children[nextChild].name.utf8.elementsEqual(name.utf8) {
            defer { nextChild += 1 }
            return children[nextChild]
        }
        if let index = childIndexes[name] {
            nextChild = index + 1
            return children[index]
        }
        let child = FieldNode(name: name, path: path.isEmpty ? name : path + "." + name)
        childIndexes[name] = children.count
        children.append(child)
        nextChild = children.count
        return child
    }

    func record(_ value: BSONValue) {
        let type = value.type
        for index in tallies.indices where tallies[index].type == type {
            tallies[index].add(value)
            return
        }
        var tally = TypeTally(type: type)
        tally.add(value)
        tallies.append(tally)
    }

    func summary(documents: Int) -> FieldSummary {
        let values = tallies.reduce(0) { $0 + $1.count }
        let types = tallies.enumerated()
            .sorted { $0.element.count != $1.element.count ? $0.element.count > $1.element.count : $0.offset < $1.offset }
            .map { TypeSummary(type: $0.element.type, count: $0.element.count, probability: Self.share($0.element.count, of: values), statistics: $0.element.statistics()) }
        return FieldSummary(path: path, name: name, count: count, probability: Self.share(count, of: documents), types: types,
                            children: children.map { $0.summary(documents: documents) }, occurrences: occurrences)
    }

    private static func share(_ part: Int, of whole: Int) -> Double {
        whole > 0 ? Double(part) / Double(whole) : 0
    }
}

/// The values of one type seen at one field, counted as they come.
struct TypeTally {
    let type: BSONType
    private(set) var count = 0
    private var values: ValueCounter?
    private var numbers: NumberTally?
    private var lengths: SizeTally?
    private var times: TimeTally?
    private var items: SizeTally?
    private var trueCount = 0
    private var falseCount = 0

    init(type: BSONType) {
        self.type = type
        switch type {
        case .document:
            break
        case .array:
            items = SizeTally()
        default:
            values = ValueCounter()
        }
        switch type {
        case .int32, .int64, .double, .decimal128: numbers = NumberTally(seed: UInt64(type.rawValue))
        case .string: lengths = SizeTally()
        case .date, .objectId: times = TimeTally()
        default: break
        }
    }

    mutating func add(_ value: BSONValue) {
        count += 1
        values?.add(value)
        switch value {
        case .int32(let int): numbers?.add(Double(int))
        case .int64(let int): numbers?.add(Double(int))
        case .double(let double): numbers?.add(double)
        case .decimal128: numbers?.add(NumericValue(value)?.doubleValue ?? .nan)
        case .string(let string): lengths?.add(string.count)
        case .date(let date): times?.add(milliseconds: date.millisecondsSinceEpoch)
        case .objectId(let id): times?.add(milliseconds: Int64(id.creationDate.timeIntervalSince1970) * 1000)
        case .bool(let bool):
            if bool { trueCount += 1 } else { falseCount += 1 }
        case .array(let elements): items?.add(elements.count)
        default: break
        }
    }

    func statistics() -> ValueStatistics {
        var statistics = ValueStatistics()
        if let values {
            statistics.topValues = values.top(10)
            statistics.distinctCount = values.distinctCount
            statistics.distinctIsCapped = values.isCapped
        }
        if let numbers, numbers.count > 0 {
            statistics.minimum = numbers.minimum
            statistics.maximum = numbers.maximum
            statistics.average = numbers.average
            statistics.histogram = NiceHistogram.buckets(numbers, integers: type == .int32 || type == .int64)
        }
        if let lengths, lengths.count > 0 {
            statistics.minimumLength = lengths.minimum
            statistics.maximumLength = lengths.maximum
            statistics.averageLength = lengths.average
        }
        if let times, let earliest = times.earliest, let latest = times.latest {
            statistics.earliest = Date(timeIntervalSince1970: Double(earliest) / 1000)
            statistics.latest = Date(timeIntervalSince1970: Double(latest) / 1000)
            statistics.byHour = times.byHour
            statistics.byWeekday = times.byWeekday
            statistics.byMonth = times.byMonth
            statistics.byYear = times.byYear.sorted { $0.key < $1.key }.map { (year: $0.key, count: $0.value) }
        }
        if type == .bool {
            statistics.trueCount = trueCount
            statistics.falseCount = falseCount
        }
        if let items, items.count > 0 {
            statistics.minimumItems = items.minimum
            statistics.maximumItems = items.maximum
            statistics.averageItems = items.average
        }
        return statistics
    }
}

/// How often each value was seen, for the top values and the distinct count: the first 10,000 different values are
/// kept, and no more once they hold 16 MB, so a field of long texts can't take up the Mac's memory.
struct ValueCounter {
    static let limit = 10_000
    static let byteLimit = 16 * 1024 * 1024

    private var indexes: [BSONValue: Int] = [:]
    private var counts: [(value: BSONValue, count: Int)] = []
    private var bytes = 0
    private(set) var isCapped = false

    var distinctCount: Int { counts.count }

    mutating func add(_ value: BSONValue) {
        if let index = indexes[value] {
            counts[index].count += 1
            return
        }
        guard !isCapped else { return }
        let size = BSONSize.of(value) + 16
        guard counts.count < Self.limit, bytes + size <= Self.byteLimit else {
            isCapped = true
            return
        }
        bytes += size
        indexes[value] = counts.count
        counts.append((value, 1))
    }

    /// The most common values, most common first; values seen as often keep the order they were first seen in.
    func top(_ limit: Int) -> [(value: BSONValue, count: Int)] {
        Array(counts.enumerated()
            .sorted { $0.element.count != $1.element.count ? $0.element.count > $1.element.count : $0.offset < $1.offset }
            .prefix(limit)
            .map(\.element))
    }
}

/// The smallest, largest and average of numbers, and a sample of them for the histogram: every value up to
/// `sampleLimit`, then a uniform random sample of that many (reservoir sampling, seeded, so analyses repeat).
struct NumberTally {
    static let sampleLimit = 100_000

    /// Finite values seen.
    private(set) var count = 0
    private(set) var minimum = Double.infinity
    private(set) var maximum = -Double.infinity
    private(set) var samples: [Double] = []
    /// Compensated (Kahan) summation, so an average of many values keeps its digits.
    private var sum = 0.0
    private var compensation = 0.0
    private var random: SampleRandom

    init(seed: UInt64) {
        random = SampleRandom(seed: 0x5343_4845_4D41 ^ seed)
    }

    var average: Double { count > 0 ? sum / Double(count) : 0 }
    /// Whether `samples` holds every value.
    var isExact: Bool { samples.count == count }

    mutating func add(_ value: Double) {
        guard value.isFinite else { return }
        count += 1
        if value < minimum { minimum = value }
        if value > maximum { maximum = value }
        let adjusted = value - compensation
        let total = sum + adjusted
        compensation = (total - sum) - adjusted
        sum = total
        if samples.count < Self.sampleLimit {
            samples.append(value)
        } else {
            let slot = random.integer(in: 0...(count - 1))
            if slot < Self.sampleLimit { samples[slot] = value }
        }
    }
}

/// The smallest, largest and average of sizes: string lengths, array items.
struct SizeTally {
    private(set) var count = 0
    private(set) var minimum = Int.max
    private(set) var maximum = Int.min
    private var total = 0.0

    var average: Double { count > 0 ? total / Double(count) : 0 }

    mutating func add(_ size: Int) {
        count += 1
        minimum = min(minimum, size)
        maximum = max(maximum, size)
        total += Double(size)
    }
}

/// When dates fall, in UTC: the earliest and latest, and counts by hour, weekday (Sunday first), month and year.
struct TimeTally {
    private static let millisecondsPerDay: Int64 = 86_400_000

    private(set) var earliest: Int64?
    private(set) var latest: Int64?
    private(set) var byHour = Array(repeating: 0, count: 24)
    private(set) var byWeekday = Array(repeating: 0, count: 7)
    private(set) var byMonth = Array(repeating: 0, count: 12)
    private(set) var byYear: [Int: Int] = [:]

    mutating func add(milliseconds: Int64) {
        earliest = min(earliest ?? milliseconds, milliseconds)
        latest = max(latest ?? milliseconds, milliseconds)
        var days = milliseconds / Self.millisecondsPerDay
        var millisecondOfDay = milliseconds % Self.millisecondsPerDay
        if millisecondOfDay < 0 {
            millisecondOfDay += Self.millisecondsPerDay
            days -= 1
        }
        byHour[Int(millisecondOfDay / 3_600_000)] += 1
        // 1 January 1970 was a Thursday, the fifth day of a week that starts on Sunday.
        byWeekday[Int(((days % 7) + 11) % 7)] += 1
        let (year, month) = Self.yearAndMonth(days: days)
        byMonth[month - 1] += 1
        byYear[year, default: 0] += 1
    }

    /// The proleptic Gregorian year and month (1–12) of a day counted from 1 January 1970.
    static func yearAndMonth(days: Int64) -> (year: Int, month: Int) {
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthPrime = (5 * dayOfYear + 2) / 153
        let month = monthPrime < 10 ? monthPrime + 3 : monthPrime - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return (Int(year), Int(month))
    }
}
