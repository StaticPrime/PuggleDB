import Foundation

// MARK: The aggregation pipeline

/// One step of an `FT.AGGREGATE` pipeline. Steps run in order, each on the rows the one before produced.
public struct RedisAggregateStep: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    /// What the step does.
    public var operation: RedisAggregateOperation
    /// A switched-off step writes nothing.
    public var isEnabled: Bool

    public init(id: UUID = UUID(), operation: RedisAggregateOperation, isEnabled: Bool = true) {
        self.id = id
        self.operation = operation
        self.isEnabled = isEnabled
    }
}

/// What a pipeline step does. Property names are kept without their `@` (written with it); a JSON path (`$.a.b`)
/// is written as it is.
public enum RedisAggregateOperation: Hashable, Sendable, Codable {
    /// Loads fields from the documents (`LOAD n @f … | LOAD *`); fields that aren’t SORTABLE must be loaded before
    /// later steps can use them. It can’t come after a GROUPBY.
    case load(RedisAggregateLoad)
    /// Groups rows by properties and reduces each group (`GROUPBY n @p … REDUCE …`).
    case groupBy(RedisAggregateGroupBy)
    /// Adds a property worked out from an expression (`APPLY expr AS name`).
    case apply(RedisAggregateApply)
    /// Keeps the rows an expression is true for (`FILTER expr`).
    case filter(String)
    /// Sorts the rows (`SORTBY n @p ASC|DESC … [MAX n]`).
    case sortBy(RedisAggregateSortBy)
    /// Keeps a page of rows (`LIMIT offset count`).
    case limit(offset: Int, count: Int)

    /// "Load", "Group", "Apply", "Filter", "Sort", "Limit".
    public var displayName: String {
        switch self {
        case .load: "Load"
        case .groupBy: "Group"
        case .apply: "Apply"
        case .filter: "Filter"
        case .sortBy: "Sort"
        case .limit: "Limit"
        }
    }
}

/// A field to load, perhaps under another name (`LOAD … $.a.b AS b`).
public struct RedisAggregateLoadField: Hashable, Sendable, Codable {
    /// A field’s name or a JSON path.
    public var property: String
    /// The name it’s loaded as (`AS`).
    public var alias: String?

    public init(property: String, alias: String? = nil) {
        self.property = property
        self.alias = alias
    }
}

/// What a LOAD step loads.
public struct RedisAggregateLoad: Hashable, Sendable, Codable {
    /// Every field (`LOAD *`).
    public var all: Bool
    /// The fields to load, when not all of them.
    public var fields: [RedisAggregateLoadField]

    public init(all: Bool = false, fields: [RedisAggregateLoadField] = []) {
        self.all = all
        self.fields = fields
    }
}

/// A GROUPBY step: the properties to group by (none groups every row together) and the reducers.
public struct RedisAggregateGroupBy: Hashable, Sendable, Codable {
    /// The properties rows are grouped by (without `@`).
    public var properties: [String]
    /// What each group is reduced to.
    public var reducers: [RedisAggregateReducer]

    public init(properties: [String] = [], reducers: [RedisAggregateReducer] = []) {
        self.properties = properties
        self.reducers = reducers
    }
}

/// A reducer function of a GROUPBY.
public enum RedisAggregateFunction: String, Hashable, Sendable, Codable, CaseIterable {
    /// `COUNT`: rows per group.
    case count = "COUNT"
    /// `COUNT_DISTINCT`: distinct values, exactly.
    case countDistinct = "COUNT_DISTINCT"
    /// `COUNT_DISTINCTISH`: distinct values, approximately.
    case countDistinctish = "COUNT_DISTINCTISH"
    /// `SUM`: the total.
    case sum = "SUM"
    /// `MIN`: the smallest value.
    case min = "MIN"
    /// `MAX`: the largest value.
    case max = "MAX"
    /// `AVG`: the mean.
    case average = "AVG"
    /// `STDDEV`: the standard deviation.
    case standardDeviation = "STDDEV"
    /// `QUANTILE`: the value at a share of the sorted values.
    case quantile = "QUANTILE"
    /// `TOLIST`: the distinct values as a list.
    case toList = "TOLIST"
    /// `FIRST_VALUE`: the first row’s value, optionally in an order.
    case firstValue = "FIRST_VALUE"
    /// `RANDOM_SAMPLE`: some values picked at random.
    case randomSample = "RANDOM_SAMPLE"

    /// Whether it reads a property (all but COUNT).
    public var takesProperty: Bool { self != .count }

    /// What it does, in a few words.
    public var summary: String {
        switch self {
        case .count: "How many rows each group has."
        case .countDistinct: "How many different values the property has."
        case .countDistinctish: "About how many different values the property has, using little memory."
        case .sum: "The sum of the property."
        case .min: "The smallest value."
        case .max: "The largest value."
        case .average: "The mean value."
        case .standardDeviation: "How spread out the values are."
        case .quantile: "The value below which a share of the values fall (0.5 is the median)."
        case .toList: "Every distinct value, as a list."
        case .firstValue: "The property’s value in the first row, optionally ordered by another property."
        case .randomSample: "A random sample of the values, as a list."
        }
    }
}

/// One reducer: a function, the property it reads, its extra arguments, and the name of its result.
public struct RedisAggregateReducer: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    /// The reducer function.
    public var function: RedisAggregateFunction
    /// The property it reads (without `@`); nil for COUNT.
    public var property: String?
    /// QUANTILE: the share, 0 to 1.
    public var quantile: Double?
    /// RANDOM_SAMPLE: how many values.
    public var sampleSize: Int?
    /// FIRST_VALUE: the property to order rows by (`BY @p`).
    public var orderBy: String?
    /// FIRST_VALUE: ascending (`ASC`) or descending (`DESC`) order; nil leaves the server’s.
    public var orderAscending: Bool?
    /// The result’s name (`AS`); nil leaves the server’s (`__generated_aliascount`…).
    public var alias: String?

    public init(id: UUID = UUID(), function: RedisAggregateFunction, property: String? = nil, quantile: Double? = nil, sampleSize: Int? = nil,
                orderBy: String? = nil, orderAscending: Bool? = nil, alias: String? = nil) {
        self.id = id
        self.function = function
        self.property = property
        self.quantile = quantile
        self.sampleSize = sampleSize
        self.orderBy = orderBy
        self.orderAscending = orderAscending
        self.alias = alias
    }
}

/// An APPLY step.
public struct RedisAggregateApply: Hashable, Sendable, Codable {
    /// The expression (`@age * 7`, `upper(@name)`, `year(@arrived)`).
    public var expression: String
    /// The new property’s name.
    public var alias: String

    public init(expression: String = "", alias: String = "") {
        self.expression = expression
        self.alias = alias
    }
}

/// One key of a SORTBY step.
public struct RedisAggregateSortKey: Hashable, Sendable, Codable {
    /// The property to sort by (without `@`).
    public var property: String
    /// Smallest first.
    public var ascending: Bool

    public init(property: String, ascending: Bool = true) {
        self.property = property
        self.ascending = ascending
    }
}

/// A SORTBY step. Without MAX the server keeps only the first 10 sorted rows (unless a LIMIT says more).
public struct RedisAggregateSortBy: Hashable, Sendable, Codable {
    /// The properties to sort by, in order.
    public var keys: [RedisAggregateSortKey]
    /// How many sorted rows to keep (`MAX n`).
    public var max: Int?

    public init(keys: [RedisAggregateSortKey] = [], max: Int? = nil) {
        self.keys = keys
        self.max = max
    }
}

/// Reading an aggregation’s rows in batches (`WITHCURSOR [COUNT n] [MAXIDLE ms]`).
public struct RedisAggregateCursorOptions: Hashable, Sendable, Codable {
    /// Rows per batch.
    public var count: Int?
    /// How long, in milliseconds, the cursor stays open between reads.
    public var maxIdle: Int?

    public init(count: Int? = nil, maxIdle: Int? = nil) {
        self.count = count
        self.maxIdle = maxIdle
    }
}

/// `FT.AGGREGATE`’s options.
public struct RedisAggregateOptions: Hashable, Sendable, Codable {
    /// Don’t stem words (`VERBATIM`).
    public var verbatim: Bool
    /// Add each document’s score as `__score` (`ADDSCORES`).
    public var addScores: Bool
    /// How documents are scored (`SCORER`).
    public var scorer: String?
    /// The time limit in milliseconds (`TIMEOUT`).
    public var timeout: Int?
    /// Read the rows in batches.
    public var cursor: RedisAggregateCursorOptions?
    /// The query dialect: 2 by default.
    public var dialect: Int

    public init(verbatim: Bool = false, addScores: Bool = false, scorer: String? = nil, timeout: Int? = nil, cursor: RedisAggregateCursorOptions? = nil,
                dialect: Int = 2) {
        self.verbatim = verbatim
        self.addScores = addScores
        self.scorer = scorer
        self.timeout = timeout
        self.cursor = cursor
        self.dialect = dialect
    }
}

// MARK: Expressions

/// A function APPLY and FILTER expressions can use, for a palette and completion.
public struct RedisAggregateExpressionFunction: Hashable, Sendable, Identifiable {
    /// The function’s name, as expressions write it.
    public var name: String
    /// How it’s called: `substr(s, offset, count)`.
    public var signature: String
    /// What it does, in a sentence.
    public var summary: String

    public var id: String { name }

    public init(name: String, signature: String, summary: String) {
        self.name = name
        self.signature = signature
        self.summary = summary
    }

    /// Every function, grouped as people look for them: math, text, dates and times, then the rest.
    public static let all: [RedisAggregateExpressionFunction] = [
        .init(name: "abs", signature: "abs(x)", summary: "The value without its sign."),
        .init(name: "ceil", signature: "ceil(x)", summary: "The value rounded up."),
        .init(name: "floor", signature: "floor(x)", summary: "The value rounded down."),
        .init(name: "sqrt", signature: "sqrt(x)", summary: "The square root."),
        .init(name: "exp", signature: "exp(x)", summary: "e raised to the value."),
        .init(name: "log", signature: "log(x)", summary: "The natural logarithm."),
        .init(name: "log2", signature: "log2(x)", summary: "The logarithm to base 2."),
        .init(name: "upper", signature: "upper(s)", summary: "The text in capitals."),
        .init(name: "lower", signature: "lower(s)", summary: "The text in small letters."),
        .init(name: "strlen", signature: "strlen(s)", summary: "How long the text is."),
        .init(name: "substr", signature: "substr(s, offset, count)", summary: "Part of the text, from offset for count characters."),
        .init(name: "startswith", signature: "startswith(s, prefix)", summary: "1 when the text starts with the prefix, else 0."),
        .init(name: "contains", signature: "contains(s, part)", summary: "How many times the part appears in the text."),
        .init(name: "split", signature: "split(s, separators, strip)", summary: "The text split at any of the separators, as a list."),
        .init(name: "format", signature: "format(fmt, …)", summary: "Text made from a format with %s for each value."),
        .init(name: "matched_terms", signature: "matched_terms(max)", summary: "The query words each row matched."),
        .init(name: "timefmt", signature: "timefmt(x, fmt)", summary: "A Unix time written with a strftime format."),
        .init(name: "parsetime", signature: "parsetime(s, fmt)", summary: "A Unix time read from text with a strftime format."),
        .init(name: "minute", signature: "minute(x)", summary: "The Unix time rounded down to its minute."),
        .init(name: "hour", signature: "hour(x)", summary: "The Unix time rounded down to its hour."),
        .init(name: "day", signature: "day(x)", summary: "The Unix time rounded down to its day."),
        .init(name: "month", signature: "month(x)", summary: "The Unix time rounded down to its month."),
        .init(name: "dayofweek", signature: "dayofweek(x)", summary: "The day of the week, 0 for Sunday."),
        .init(name: "dayofmonth", signature: "dayofmonth(x)", summary: "The day of the month, 1 to 31."),
        .init(name: "dayofyear", signature: "dayofyear(x)", summary: "The day of the year, 0 to 365."),
        .init(name: "monthofyear", signature: "monthofyear(x)", summary: "The month, 0 to 11."),
        .init(name: "year", signature: "year(x)", summary: "The year."),
        .init(name: "exists", signature: "exists(@field)", summary: "1 when the row has the field, else 0."),
        .init(name: "geodistance", signature: "geodistance(@a, @b)", summary: "The distance in meters between two points."),
    ]
}
