/// A language Query Code writes a query in.
public enum QueryCodeLanguage: String, CaseIterable, Identifiable, Sendable {
    case shell, javascript, python, java, csharp, php, ruby, go

    public var id: Self { self }

    public var displayName: String {
        switch self {
        case .shell: "MongoDB Shell"
        case .javascript: "JavaScript (Node.js)"
        case .python: "Python"
        case .java: "Java"
        case .csharp: "C#"
        case .php: "PHP"
        case .ruby: "Ruby"
        case .go: "Go"
        }
    }

    /// The extension a file of this code takes, without the dot.
    public var fileExtension: String {
        switch self {
        case .shell, .javascript: "js"
        case .python: "py"
        case .java: "java"
        case .csharp: "cs"
        case .php: "php"
        case .ruby: "rb"
        case .go: "go"
        }
    }
}

/// The query Query Code writes out: a find, or an aggregation with its options.
public enum QueryCodeInput: Sendable, Hashable {
    case find(CollectionNamespace, QuerySpec)
    case aggregate(CollectionNamespace, pipeline: [BSONDocument], options: AggregateOptions)
}

/// Writes a find or an aggregation as code a developer can paste into an application: a complete
/// program in each language's official MongoDB driver that connects, runs the query, prints each
/// result document and closes, or for the shell the statement as it's typed there.
///
/// Every value keeps its exact BSON type: Int32, Int64, Double and Decimal128 stay apart, dates
/// keep their milliseconds, field order is kept, and binary keeps its subtype. Where a driver can't
/// send a type at all (BSON undefined from Python, say), the code says so in a comment above the
/// query and writes the closest type it can.
public enum QueryCode {
    /// The connection string the code uses when none is given.
    public static let defaultConnectionString = "mongodb://localhost:27017"

    /// A complete program that connects, runs the query and prints each result document; for the
    /// shell, the statement as typed there, after `use <database>`.
    /// - Parameter connectionString: shown in the code as given (the app passes one without its
    ///   password); nil uses `defaultConnectionString`. The shell's code doesn't connect, so it
    ///   doesn't use it.
    public static func generate(_ input: QueryCodeInput, language: QueryCodeLanguage, connectionString: String? = nil) -> String {
        let query = QueryCodeQuery(input)
        let uri = connectionString ?? defaultConnectionString
        switch language {
        case .shell: return ShellQueryCode.program(query)
        case .javascript: return JavaScriptQueryCode.program(query, connectionString: uri)
        case .python: return PythonQueryCode.program(query, connectionString: uri)
        case .java: return JavaQueryCode.program(query, connectionString: uri)
        case .csharp: return CSharpQueryCode.program(query, connectionString: uri)
        case .php: return PHPQueryCode.program(query, connectionString: uri)
        case .ruby: return RubyQueryCode.program(query, connectionString: uri)
        case .go: return GoQueryCode.program(query, connectionString: uri)
        }
    }
}

/// The query as the code states it: only the options it sets, without values that change nothing.
/// A skip, limit or time limit of 0 or less means none, an empty projection or sort changes nothing,
/// and the app's own defaults (its comment, its 60-second limit) aren't part of the query.
struct QueryCodeQuery: Sendable {
    enum Operation: Sendable {
        case find(Find)
        case aggregate(pipeline: [BSONDocument])
    }

    struct Find: Sendable {
        var filter: BSONDocument
        var projection: BSONDocument?
        var sort: BSONDocument?
        var skip: Int?
        var limit: Int?
    }

    var namespace: CollectionNamespace
    var operation: Operation
    var hint: QueryHint?
    var collation: BSONDocument?
    var allowDiskUse: Bool?
    var maxTimeMS: Int?
    var comment: String?

    init(_ input: QueryCodeInput) {
        switch input {
        case .find(let namespace, let spec):
            self.namespace = namespace
            operation = .find(Find(
                filter: spec.filter,
                projection: spec.projection.flatMap { $0.isEmpty ? nil : $0 },
                sort: spec.sort.flatMap { $0.isEmpty ? nil : $0 },
                skip: spec.skip > 0 ? spec.skip : nil,
                limit: spec.limit.flatMap { $0 > 0 ? $0 : nil }
            ))
            hint = spec.hint
            collation = spec.collation
            allowDiskUse = spec.allowDiskUse
            maxTimeMS = spec.maxTimeMS.flatMap { $0 > 0 ? $0 : nil }
            comment = spec.comment.flatMap { $0.isEmpty ? nil : $0 }
        case .aggregate(let namespace, let pipeline, let options):
            self.namespace = namespace
            operation = .aggregate(pipeline: pipeline)
            hint = options.hint
            collation = options.collation
            allowDiskUse = options.allowDiskUse
            maxTimeMS = options.maxTimeMS.flatMap { $0 > 0 ? $0 : nil }
            comment = options.comment.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    /// Whether any option beside the pipeline or the find's own fields is set.
    var hasSharedOptions: Bool {
        hint != nil || collation != nil || allowDiskUse != nil || maxTimeMS != nil || comment != nil
    }
}
