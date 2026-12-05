import Foundation

/// The functions the bundled SQLite has, each with how it's called and a sentence about it, for completions, coloring
/// and Parameter Info: core, date and time, math, JSON and JSONB, aggregate, window and FTS5 functions, and the
/// table-valued JSON functions.
enum SQLiteFunctions {
    enum Kind: Hashable, Sendable {
        case scalar, aggregate, window, tableValued
    }

    struct Function: Hashable, Sendable {
        /// Its name in lower case.
        var name: String
        /// How it's called: `substr(X, Y[, Z])`; `...` after what may come again.
        var signature: String
        var summary: String
        var kind: Kind
    }

    /// Every function, a function called in several ways once for each.
    static let all: [Function] = {
        var functions: [Function] = []
        func add(_ kind: Kind, _ entries: [(String, String)]) {
            for (signature, summary) in entries {
                let name = String(signature.prefix { $0 != "(" }).lowercased()
                functions.append(Function(name: name, signature: signature, summary: summary, kind: kind))
                // The JSONB twin of a JSON function that makes JSON.
                if name.hasPrefix("json_"), jsonbTwins.contains(String(name.dropFirst(5))) {
                    functions.append(Function(name: "jsonb_" + name.dropFirst(5), signature: "jsonb_" + signature.dropFirst(5),
                                              summary: String(summary.dropLast()) + ", as JSONB.", kind: kind))
                }
            }
        }
        add(.scalar, core)
        add(.scalar, dateAndTime)
        add(.scalar, math)
        add(.scalar, json)
        add(.aggregate, aggregates)
        add(.window, windows)
        add(.scalar, fullText)
        add(.tableValued, tableValued)
        return functions
    }()

    /// The functions by name (lower case).
    static let byName: [String: [Function]] = Dictionary(grouping: all, by: \.name)

    static func isFunction(_ name: String) -> Bool { byName[name.lowercased()] != nil }

    /// The JSON functions with a `jsonb_` twin that returns JSONB.
    private static let jsonbTwins: Set<String> = ["array", "array_insert", "extract", "insert", "object", "patch", "remove", "replace", "set",
                                                  "group_array", "group_object", "each", "tree"]

    /// Functions whose `...` repeats their last two arguments as a pair.
    static let repeatsPairs: Set<String> = ["iif", "if", "json_object", "jsonb_object", "json_insert", "jsonb_insert", "json_replace", "jsonb_replace",
                                            "json_set", "jsonb_set", "json_array_insert", "jsonb_array_insert"]

    private static let core: [(String, String)] = [
        ("abs(X)", "The absolute value of X."),
        ("changes()", "The rows the last INSERT, UPDATE or DELETE on this connection changed."),
        ("char(X, ...)", "The text whose characters have these code points."),
        ("coalesce(X, Y, ...)", "The first argument that isn’t NULL."),
        ("concat(X, ...)", "The arguments’ text joined, NULLs left out."),
        ("concat_ws(SEPARATOR, X, ...)", "The arguments’ text joined with SEPARATOR between them, NULLs left out."),
        ("format(FORMAT, ...)", "Text written by a printf-style FORMAT from the arguments."),
        ("glob(PATTERN, X)", "Whether X matches the GLOB PATTERN, as X GLOB PATTERN does."),
        ("hex(X)", "X’s bytes as upper-case hexadecimal digits."),
        ("if(CONDITION, VALUE, ...)", "The VALUE after the first true CONDITION, else a last argument on its own (or NULL)."),
        ("ifnull(X, Y)", "X, or Y when X is NULL."),
        ("iif(CONDITION, VALUE, ...)", "The VALUE after the first true CONDITION, else a last argument on its own (or NULL)."),
        ("instr(X, Y)", "Where Y first appears in X, from 1; 0 when it doesn’t."),
        ("last_insert_rowid()", "The rowid of the last row this connection inserted."),
        ("length(X)", "X’s length in characters, or in bytes for a blob."),
        ("like(PATTERN, X[, ESCAPE])", "Whether X matches the LIKE PATTERN, as X LIKE PATTERN ESCAPE does."),
        ("likelihood(X, PROBABILITY)", "X, telling the planner how likely it is to be true."),
        ("likely(X)", "X, telling the planner it’s usually true."),
        ("lower(X)", "X with its ASCII letters in lower case."),
        ("ltrim(X[, CHARACTERS])", "X without the CHARACTERS (spaces by default) at its start."),
        ("max(X, Y, ...)", "The largest argument; with one argument, the largest value in the group."),
        ("min(X, Y, ...)", "The smallest argument; with one argument, the smallest value in the group."),
        ("nullif(X, Y)", "NULL when X equals Y, else X."),
        ("octet_length(X)", "X’s length in bytes."),
        ("printf(FORMAT, ...)", "Text written by a printf-style FORMAT from the arguments."),
        ("quote(X)", "X written as an SQL literal."),
        ("random()", "A random 64-bit integer."),
        ("randomblob(N)", "A blob of N random bytes."),
        ("replace(X, FIND, REPLACEMENT)", "X with every FIND replaced by REPLACEMENT."),
        ("round(X[, DIGITS])", "X rounded to DIGITS places after the point (none by default)."),
        ("rtrim(X[, CHARACTERS])", "X without the CHARACTERS (spaces by default) at its end."),
        ("sign(X)", "-1, 0 or 1 for a negative, zero or positive X; NULL when X isn’t a number."),
        ("sqlite_compileoption_get(N)", "The Nth option SQLite was built with."),
        ("sqlite_compileoption_used(OPTION)", "Whether SQLite was built with OPTION."),
        ("sqlite_source_id()", "The source check-in SQLite was built from."),
        ("sqlite_version()", "The SQLite version."),
        ("substr(X, START[, LENGTH])", "LENGTH characters of X from START (counted from 1), or to its end."),
        ("substring(X, START[, LENGTH])", "LENGTH characters of X from START (counted from 1), or to its end."),
        ("subtype(X)", "The subtype of X, which JSON functions use to tell JSON from text."),
        ("total_changes()", "The rows INSERTs, UPDATEs and DELETEs changed since the connection opened."),
        ("trim(X[, CHARACTERS])", "X without the CHARACTERS (spaces by default) at either end."),
        ("typeof(X)", "X’s storage class: null, integer, real, text or blob."),
        ("unhex(X[, IGNORED])", "The bytes X’s hexadecimal digits stand for, skipping IGNORED characters; NULL when X isn’t hex."),
        ("unicode(X)", "The code point of X’s first character."),
        ("unistr(X)", "X with its \\uXXXX and \\UXXXXXXXX escapes turned into characters."),
        ("unistr_quote(X)", "X written as an SQL literal, its control characters as unistr() escapes."),
        ("unlikely(X)", "X, telling the planner it’s usually false."),
        ("upper(X)", "X with its ASCII letters in upper case."),
        ("zeroblob(N)", "A blob of N zero bytes."),
    ]

    private static let dateAndTime: [(String, String)] = [
        ("date(TIME, MODIFIER, ...)", "The date as YYYY-MM-DD, after the modifiers."),
        ("time(TIME, MODIFIER, ...)", "The time as HH:MM:SS, after the modifiers."),
        ("datetime(TIME, MODIFIER, ...)", "The date and time as YYYY-MM-DD HH:MM:SS, after the modifiers."),
        ("julianday(TIME, MODIFIER, ...)", "The Julian day number, with the time as its fraction."),
        ("unixepoch(TIME, MODIFIER, ...)", "The seconds since 1970-01-01 00:00:00 UTC."),
        ("strftime(FORMAT, TIME, MODIFIER, ...)", "The date and time written by FORMAT (%Y, %m, %d, %H, %M, %S…)."),
        ("timediff(TIME1, TIME2)", "How much later TIME1 is than TIME2, as +YYYY-MM-DD HH:MM:SS.SSS."),
    ]

    private static let math: [(String, String)] = [
        ("acos(X)", "The arccosine of X, in radians."), ("acosh(X)", "The hyperbolic arccosine of X."),
        ("asin(X)", "The arcsine of X, in radians."), ("asinh(X)", "The hyperbolic arcsine of X."),
        ("atan(X)", "The arctangent of X, in radians."), ("atan2(Y, X)", "The angle of the point (X, Y) from the X axis, in radians."),
        ("atanh(X)", "The hyperbolic arctangent of X."), ("ceil(X)", "The smallest whole number not less than X."),
        ("ceiling(X)", "The smallest whole number not less than X."), ("cos(X)", "The cosine of X radians."),
        ("cosh(X)", "The hyperbolic cosine of X."), ("degrees(X)", "X radians in degrees."),
        ("exp(X)", "e to the power X."), ("floor(X)", "The largest whole number not greater than X."),
        ("ln(X)", "The natural logarithm of X."), ("log(X)", "The base-10 logarithm of X."),
        ("log(B, X)", "The base-B logarithm of X."), ("log10(X)", "The base-10 logarithm of X."),
        ("log2(X)", "The base-2 logarithm of X."), ("mod(X, Y)", "The remainder of X divided by Y."),
        ("pi()", "π."), ("pow(X, Y)", "X to the power Y."), ("power(X, Y)", "X to the power Y."),
        ("radians(X)", "X degrees in radians."), ("sin(X)", "The sine of X radians."), ("sinh(X)", "The hyperbolic sine of X."),
        ("sqrt(X)", "The square root of X."), ("tan(X)", "The tangent of X radians."), ("tanh(X)", "The hyperbolic tangent of X."),
        ("trunc(X)", "X without its fraction, toward zero."),
    ]

    private static let json: [(String, String)] = [
        ("json(X)", "X as minified JSON text (JSONB read back as text)."),
        ("jsonb(X)", "X as SQLite’s binary JSON (JSONB)."),
        ("json_array(VALUE, ...)", "A JSON array of the arguments."),
        ("json_array_insert(X, PATH, VALUE, ...)", "X with each VALUE inserted into its array at PATH, the elements after it moved along."),
        ("json_array_length(X[, PATH])", "How many elements X’s array (or the one at PATH) has."),
        ("json_error_position(X)", "Where X stops being JSON, from 1; 0 when it’s well formed."),
        ("json_extract(X, PATH, ...)", "The value at PATH in X, or an array of the values at several paths."),
        ("json_insert(X, PATH, VALUE, ...)", "X with each VALUE set at its PATH where nothing is there yet."),
        ("json_object(LABEL, VALUE, ...)", "A JSON object of the labels and values."),
        ("json_patch(TARGET, PATCH)", "TARGET with the merge PATCH applied."),
        ("json_pretty(X[, INDENT])", "X laid out with INDENT (four spaces by default) for each level."),
        ("json_quote(X)", "X as a JSON value: text in quotes, numbers as they are."),
        ("json_remove(X, PATH, ...)", "X without the values at the paths."),
        ("json_replace(X, PATH, VALUE, ...)", "X with each VALUE set at its PATH where something is there already."),
        ("json_set(X, PATH, VALUE, ...)", "X with each VALUE set at its PATH, whether or not something is there."),
        ("json_type(X[, PATH])", "The type of X, or of the value at PATH: object, array, text, integer, real, true, false or null."),
        ("json_valid(X[, FLAGS])", "Whether X is well-formed JSON (FLAGS also take JSON5 and JSONB)."),
    ]

    private static let aggregates: [(String, String)] = [
        ("avg(X)", "The average of the group’s values that aren’t NULL."),
        ("count(X)", "How many of the group’s rows have an X that isn’t NULL; count(*) counts every row."),
        ("group_concat(X[, SEPARATOR])", "The group’s values joined with SEPARATOR (a comma by default)."),
        ("json_group_array(X)", "A JSON array of the group’s values."),
        ("json_group_object(LABEL, VALUE)", "A JSON object of the group’s labels and values."),
        ("string_agg(X, SEPARATOR)", "The group’s values joined with SEPARATOR."),
        ("sum(X)", "The total of the group’s values; NULL when they’re all NULL."),
        ("total(X)", "The total of the group’s values as a REAL; 0.0 when they’re all NULL."),
    ]

    private static let windows: [(String, String)] = [
        ("row_number()", "The row’s number in its partition, from 1."),
        ("rank()", "The row’s rank in its partition, with gaps after ties."),
        ("dense_rank()", "The row’s rank in its partition, without gaps."),
        ("percent_rank()", "The row’s rank as a fraction from 0 to 1."),
        ("cume_dist()", "The fraction of the partition’s rows up to and tied with this one."),
        ("ntile(N)", "Which of N groups of the partition the row falls in, from 1."),
        ("lag(X[, OFFSET[, DEFAULT]])", "X on the row OFFSET rows before this one (1 by default), or DEFAULT."),
        ("lead(X[, OFFSET[, DEFAULT]])", "X on the row OFFSET rows after this one (1 by default), or DEFAULT."),
        ("first_value(X)", "X on the window frame’s first row."),
        ("last_value(X)", "X on the window frame’s last row."),
        ("nth_value(X, N)", "X on the window frame’s Nth row."),
    ]

    private static let fullText: [(String, String)] = [
        ("bm25(TABLE, WEIGHT, ...)", "How well the row matches the full-text query, smaller for better, each column weighted."),
        ("highlight(TABLE, COLUMN, OPEN, CLOSE)", "The column’s text with each match between OPEN and CLOSE."),
        ("snippet(TABLE, COLUMN, OPEN, CLOSE, ELLIPSIS, TOKENS)", "A passage of up to TOKENS tokens around the matches, marked as highlight() marks them."),
        ("fts5_source_id()", "The source check-in FTS5 was built from."),
        ("fts5_locale(LOCALE, TEXT)", "TEXT with the LOCALE its full-text tokenizer should read it in."),
        ("fts5_get_locale(TABLE, COLUMN)", "The locale a full-text table’s value was stored with."),
        ("fts5_insttoken(TEXT)", "TEXT as one token for a full-text query, taken as it is."),
    ]

    private static let tableValued: [(String, String)] = [
        ("json_each(X[, PATH])", "A row for each element or member at the top of X, or at PATH."),
        ("json_tree(X[, PATH])", "A row for every element and member in X, or under PATH, walking it all."),
    ]
}
