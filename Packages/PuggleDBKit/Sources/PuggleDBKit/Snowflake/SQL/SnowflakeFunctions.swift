import Foundation

/// Snowflake's built-in functions people call most, with their parameters, what they return and what they do: for
/// coloring, completions and Parameter Info.
///
/// Each is written as its call: `NAME(parameter, [optional], repeating…) → returns | What it does.` A parameter in
/// brackets may be left out; one ending in `…` may be given again and again.
enum SnowflakeFunctions {
    struct Function: Hashable, Sendable {
        /// In capitals, as Snowflake's documentation writes it.
        var name: String
        /// Each parameter as written: `format`, `[scale]`, `expr…`, `INPUT => expr`.
        var parameters: [String]
        /// What it returns, in words or a type; empty when it's a table function's rows.
        var returns: String
        var summary: String
        /// It returns rows (`FROM TABLE(FLATTEN(…))`, `FROM TABLE(GENERATOR(…))`).
        var isTableFunction: Bool

        /// The call on one line: `DATEADD(date_or_time_part, value, date_or_time_expr) → the expression's type`.
        var signature: String {
            name + "(" + parameters.joined(separator: ", ") + ")" + (returns.isEmpty ? "" : " → " + returns)
        }
    }

    /// Every function, by name in lower case.
    static let byName: [String: Function] = Dictionary(all.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })

    /// Whether a word (lower case) names a built-in function.
    static func isFunction(_ word: String) -> Bool {
        byName[word] != nil || word.hasPrefix("system$")
    }

    static let all: [Function] = definitions.compactMap(function)

    /// A definition read into a function: `NAME(parameters) → returns | summary`; a table function's returns is
    /// `rows`.
    static func function(_ definition: String) -> Function? {
        let halves = definition.components(separatedBy: " | ")
        let call = halves[0]
        guard let open = call.firstIndex(of: "("), let close = call.lastIndex(of: ")") else { return nil }
        let name = String(call[..<open])
        let inside = call[call.index(after: open)..<close]
        let parameters = inside.isEmpty ? [] : inside.components(separatedBy: ", ").map { $0.trimmingCharacters(in: .whitespaces) }
        let after = call[call.index(after: close)...]
        let returns = after.components(separatedBy: "→ ").dropFirst().first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return Function(name: name, parameters: parameters, returns: returns == "rows" ? "" : returns,
                        summary: halves.count > 1 ? halves[1] : "", isTableFunction: returns == "rows")
    }

    private static let definitions: [String] = [
        // Conditions and NULLs
        "IFF(condition, expr_if_true, expr_if_false) → the values' type | One value when the condition is true, the other otherwise.",
        "NVL(expr, expr_if_null) → the values' type | The first value, or the second when it's NULL.",
        "IFNULL(expr, expr_if_null) → the values' type | The first value, or the second when it's NULL.",
        "NVL2(expr, expr_if_not_null, expr_if_null) → the values' type | One value when the first isn't NULL, the other when it is.",
        "COALESCE(expr, expr…) → the values' type | The first value that isn't NULL.",
        "NULLIF(expr1, expr2) → the first value's type | NULL when the two are equal, else the first.",
        "ZEROIFNULL(expr) → NUMBER | 0 for NULL, else the value.",
        "NULLIFZERO(expr) → NUMBER | NULL for 0, else the value.",
        "DECODE(expr, search, result, [search_and_result…], [default]) → the results' type | The result paired with the first search value that matches.",
        "GREATEST(expr, expr…) → the values' type | The largest value.",
        "LEAST(expr, expr…) → the values' type | The smallest value.",
        "EQUAL_NULL(expr1, expr2) → BOOLEAN | Whether two values are equal, NULLs equal to each other.",
        "IS_NULL_VALUE(variant_expr) → BOOLEAN | Whether a VARIANT holds JSON null.",
        // Conversions
        "CAST(expr AS type) → the type | The value converted to a type.",
        "TRY_CAST(string_expr AS type) → the type | The text converted to a type, or NULL when it can't be.",
        "TO_CHAR(expr, [format]) → VARCHAR | The value as text.",
        "TO_VARCHAR(expr, [format]) → VARCHAR | The value as text.",
        "TO_NUMBER(expr, [format], [precision], [scale]) → NUMBER | The value as a number.",
        "TO_DECIMAL(expr, [format], [precision], [scale]) → NUMBER | The value as a number.",
        "TO_DOUBLE(expr, [format]) → FLOAT | The value as a floating-point number.",
        "TO_BOOLEAN(expr) → BOOLEAN | The value as true or false.",
        "TO_DATE(expr, [format]) → DATE | The value as a date.",
        "TO_TIME(expr, [format]) → TIME | The value as a time of day.",
        "TO_TIMESTAMP(expr, [format]) → TIMESTAMP | The value as a timestamp, of the session's default kind.",
        "TO_TIMESTAMP_NTZ(expr, [format]) → TIMESTAMP_NTZ | The value as a timestamp without a time zone.",
        "TO_TIMESTAMP_LTZ(expr, [format]) → TIMESTAMP_LTZ | The value as a timestamp in the session's time zone.",
        "TO_TIMESTAMP_TZ(expr, [format]) → TIMESTAMP_TZ | The value as a timestamp with its own time zone.",
        "TO_BINARY(string_expr, [format]) → BINARY | Text (hex, base64 or UTF-8) as bytes.",
        "TO_VARIANT(expr) → VARIANT | The value as a VARIANT.",
        "TO_OBJECT(expr) → OBJECT | A VARIANT holding an object, as an OBJECT.",
        "TO_ARRAY(expr) → ARRAY | The value as an ARRAY (in one of its own).",
        "TO_JSON(variant_expr) → VARCHAR | A VARIANT as JSON text.",
        "TO_GEOGRAPHY(expr, [allow_invalid]) → GEOGRAPHY | WKT, WKB, EWKT or GeoJSON as a GEOGRAPHY.",
        "TO_GEOMETRY(expr, [srid], [allow_invalid]) → GEOMETRY | WKT, WKB, EWKT or GeoJSON as a GEOMETRY.",
        "TRY_TO_NUMBER(expr, [format], [precision], [scale]) → NUMBER | The text as a number, or NULL when it isn't one.",
        "TRY_TO_DATE(expr, [format]) → DATE | The text as a date, or NULL when it isn't one.",
        "TRY_TO_TIMESTAMP(expr, [format]) → TIMESTAMP | The text as a timestamp, or NULL when it isn't one.",
        "TRY_TO_BOOLEAN(expr) → BOOLEAN | The text as true or false, or NULL when it's neither.",
        "PARSE_JSON(string_expr) → VARIANT | JSON text as a VARIANT.",
        "TRY_PARSE_JSON(string_expr) → VARIANT | JSON text as a VARIANT, or NULL when it isn't JSON.",
        "PARSE_XML(string_expr, [disable_auto_convert]) → OBJECT | XML text as an OBJECT.",
        "CHECK_JSON(string_expr) → VARCHAR | Why the text isn't JSON, or NULL when it is.",
        // Text
        "CONCAT(expr, expr…) → VARCHAR | The values joined together.",
        "CONCAT_WS(separator, expr, expr…) → VARCHAR | The values joined with a separator.",
        "LENGTH(expr) → NUMBER | The number of characters (bytes for BINARY).",
        "LEN(expr) → NUMBER | The number of characters (bytes for BINARY).",
        "UPPER(expr) → VARCHAR | The text in capitals.",
        "LOWER(expr) → VARCHAR | The text in lower case.",
        "INITCAP(expr, [delimiters]) → VARCHAR | Each word's first letter in capitals.",
        "TRIM(expr, [characters]) → VARCHAR | The text without spaces (or the characters) at both ends.",
        "LTRIM(expr, [characters]) → VARCHAR | The text without spaces (or the characters) at its start.",
        "RTRIM(expr, [characters]) → VARCHAR | The text without spaces (or the characters) at its end.",
        "LPAD(base, length, [pad]) → VARCHAR | The text padded on the left to a length.",
        "RPAD(base, length, [pad]) → VARCHAR | The text padded on the right to a length.",
        "SUBSTR(base_expr, start_expr, [length_expr]) → VARCHAR | Part of the text, from a position counted from 1.",
        "SUBSTRING(base_expr, start_expr, [length_expr]) → VARCHAR | Part of the text, from a position counted from 1.",
        "LEFT(string_expr, length_expr) → VARCHAR | The first characters of the text.",
        "RIGHT(string_expr, length_expr) → VARCHAR | The last characters of the text.",
        "REPLACE(subject, pattern, [replacement]) → VARCHAR | The text with every occurrence of a substring replaced.",
        "TRANSLATE(subject, source_alphabet, target_alphabet) → VARCHAR | The text with characters replaced one for one.",
        "REVERSE(subject) → VARCHAR | The text backwards.",
        "REPEAT(input, n) → VARCHAR | The text repeated n times.",
        "SPLIT(string, separator) → ARRAY | The text split at a separator.",
        "SPLIT_PART(string, delimiter, part_number) → VARCHAR | One part of the text split at a delimiter, counted from 1.",
        "STRTOK(string, [delimiters], [part_number]) → VARCHAR | One token of the text.",
        "CHARINDEX(substring, string, [start_position]) → NUMBER | Where a substring first appears, from 1 (0 when it doesn't).",
        "POSITION(substring, string, [start_position]) → NUMBER | Where a substring first appears, from 1 (0 when it doesn't).",
        "CONTAINS(expr, substring) → BOOLEAN | Whether the text contains a substring.",
        "STARTSWITH(expr, prefix) → BOOLEAN | Whether the text starts with a prefix.",
        "ENDSWITH(expr, suffix) → BOOLEAN | Whether the text ends with a suffix.",
        "REGEXP_LIKE(subject, pattern, [parameters]) → BOOLEAN | Whether the whole text matches a regular expression.",
        "REGEXP_SUBSTR(subject, pattern, [position], [occurrence], [parameters], [group_num]) → VARCHAR | The part of the text a regular expression matches.",
        "REGEXP_REPLACE(subject, pattern, [replacement], [position], [occurrence], [parameters]) → VARCHAR | The text with a regular expression's matches replaced.",
        "REGEXP_COUNT(subject, pattern, [position], [parameters]) → NUMBER | How many times a regular expression matches.",
        "REGEXP_INSTR(subject, pattern, [position], [occurrence], [option], [parameters], [group_num]) → NUMBER | Where a regular expression matches, from 1.",
        "EDITDISTANCE(string_expr1, string_expr2, [max_distance]) → NUMBER | The Levenshtein distance between two texts.",
        "SOUNDEX(varchar_expr) → VARCHAR | How the text sounds, as a code.",
        "MD5(msg) → VARCHAR | The MD5 hash as hex.",
        "SHA2(msg, [digest_size]) → VARCHAR | The SHA-2 hash as hex.",
        "HASH(expr, expr…) → NUMBER | A 64-bit hash of the values.",
        "UUID_STRING([uuid], [name]) → VARCHAR | A random UUID, or one made from a namespace and a name.",
        "BASE64_ENCODE(input, [max_line_length], [alphabet]) → VARCHAR | The text or bytes in base64.",
        "BASE64_DECODE_STRING(input, [alphabet]) → VARCHAR | Base64 text decoded.",
        "HEX_ENCODE(input, [case]) → VARCHAR | The text or bytes in hex.",
        "HEX_DECODE_STRING(input) → VARCHAR | Hex text decoded.",
        "ASCII(input) → NUMBER | The code of the first character.",
        "CHR(input) → VARCHAR | The character with a code.",
        "COLLATE(string_expr, collation_specification) → VARCHAR | The text with a collation.",
        // Numbers
        "ABS(num_expr) → NUMBER | The value without its sign.",
        "CEIL(input_expr, [scale_expr]) → NUMBER | The value rounded up.",
        "FLOOR(input_expr, [scale_expr]) → NUMBER | The value rounded down.",
        "ROUND(input_expr, [scale_expr], [rounding_mode]) → NUMBER | The value rounded to a number of decimal places.",
        "TRUNC(input_expr, [scale_or_part]) → the value's type | The number cut to decimal places, or the date or time cut to a part.",
        "MOD(expr1, expr2) → NUMBER | The remainder of dividing one value by another.",
        "POWER(base, exponent) → FLOAT | A value raised to a power.",
        "SQRT(expr) → FLOAT | The square root.",
        "EXP(expr) → FLOAT | e raised to the value.",
        "LN(expr) → FLOAT | The natural logarithm.",
        "LOG(base, expr) → FLOAT | The logarithm to a base.",
        "SIGN(expr) → NUMBER | -1, 0 or 1 by the value's sign.",
        "DIV0(dividend, divisor) → NUMBER | The division, or 0 when the divisor is 0.",
        "DIV0NULL(dividend, divisor) → NUMBER | The division, or 0 when the divisor is 0 or NULL.",
        "RANDOM([seed]) → NUMBER | A random 64-bit integer.",
        "UNIFORM(min, max, gen) → NUMBER | A number spread evenly between two bounds.",
        "WIDTH_BUCKET(expr, min_value, max_value, num_buckets) → NUMBER | The bucket a value falls in.",
        "PI() → FLOAT | π.",
        // Dates and times
        "CURRENT_DATE() → DATE | Today's date in the session's time zone.",
        "CURRENT_TIME([fract_sec_precision]) → TIME | The time of day now.",
        "CURRENT_TIMESTAMP([fract_sec_precision]) → TIMESTAMP_LTZ | The date and time now.",
        "SYSDATE() → TIMESTAMP_NTZ | The date and time now in UTC.",
        "GETDATE() → TIMESTAMP_LTZ | The date and time now.",
        "DATEADD(date_or_time_part, value, date_or_time_expr) → the expression's type | A date or time moved by a number of units.",
        "DATEDIFF(date_or_time_part, date_or_time_expr1, date_or_time_expr2) → NUMBER | How many unit boundaries lie between two dates or times.",
        "TIMEADD(date_or_time_part, value, date_or_time_expr) → the expression's type | A date or time moved by a number of units.",
        "TIMEDIFF(date_or_time_part, date_or_time_expr1, date_or_time_expr2) → NUMBER | How many unit boundaries lie between two dates or times.",
        "TIMESTAMPADD(date_or_time_part, value, date_or_time_expr) → the expression's type | A date or time moved by a number of units.",
        "TIMESTAMPDIFF(date_or_time_part, date_or_time_expr1, date_or_time_expr2) → NUMBER | How many unit boundaries lie between two dates or times.",
        "DATE_TRUNC(date_or_time_part, date_or_time_expr) → the expression's type | A date or time cut to the start of a unit.",
        "DATE_PART(date_or_time_part, date_or_time_expr) → NUMBER | One part of a date or time.",
        "EXTRACT(date_or_time_part FROM date_or_time_expr) → NUMBER | One part of a date or time.",
        "YEAR(date_or_timestamp_expr) → NUMBER | The year.",
        "MONTH(date_or_timestamp_expr) → NUMBER | The month, from 1.",
        "DAY(date_or_timestamp_expr) → NUMBER | The day of the month.",
        "DAYOFWEEK(date_or_timestamp_expr) → NUMBER | The day of the week, by the session's WEEK_START.",
        "DAYOFYEAR(date_or_timestamp_expr) → NUMBER | The day of the year.",
        "WEEK(date_or_timestamp_expr) → NUMBER | The week of the year.",
        "QUARTER(date_or_timestamp_expr) → NUMBER | The quarter, from 1.",
        "HOUR(time_or_timestamp_expr) → NUMBER | The hour.",
        "MINUTE(time_or_timestamp_expr) → NUMBER | The minute.",
        "SECOND(time_or_timestamp_expr) → NUMBER | The second.",
        "DAYNAME(date_or_timestamp_expr) → VARCHAR | The day of the week's three-letter name.",
        "MONTHNAME(date_or_timestamp_expr) → VARCHAR | The month's three-letter name.",
        "LAST_DAY(date_or_time_expr, [date_part]) → DATE | The last day of the month (or another unit).",
        "NEXT_DAY(date_or_time_expr, dow_string) → DATE | The next date that's a day of the week.",
        "PREVIOUS_DAY(date_or_time_expr, dow_string) → DATE | The last date before that's a day of the week.",
        "ADD_MONTHS(date_or_timestamp_expr, num_months_expr) → the expression's type | A date moved by months.",
        "MONTHS_BETWEEN(date_expr1, date_expr2) → NUMBER | The months between two dates, with a fraction.",
        "DATE_FROM_PARTS(year, month, day) → DATE | A date from its parts.",
        "TIME_FROM_PARTS(hour, minute, second, [nanoseconds]) → TIME | A time of day from its parts.",
        "TIMESTAMP_FROM_PARTS(year, month, day, hour, minute, second, [nanosecond], [time_zone]) → TIMESTAMP | A timestamp from its parts.",
        "CONVERT_TIMEZONE([source_tz], target_tz, source_timestamp) → TIMESTAMP | A timestamp in another time zone.",
        "TIME_SLICE(date_or_time_expr, slice_length, date_or_time_part, [start_or_end]) → the expression's type | The start or end of the slice of time a value falls in.",
        // Semi-structured data
        "GET(variant_expr, index_or_field) → VARIANT | An array's element or an object's field.",
        "GET_PATH(variant_expr, path_name) → VARIANT | The value at a path.",
        "OBJECT_CONSTRUCT(key, value…) → OBJECT | An object from keys and values (NULL values left out).",
        "OBJECT_CONSTRUCT_KEEP_NULL(key, value…) → OBJECT | An object from keys and values, NULLs kept.",
        "OBJECT_INSERT(object, key, value, [update_flag]) → OBJECT | The object with a field added (or replaced).",
        "OBJECT_DELETE(object, key…) → OBJECT | The object without some fields.",
        "OBJECT_PICK(object, key…) → OBJECT | The object with only some fields.",
        "OBJECT_KEYS(object) → ARRAY | An object's field names.",
        "ARRAY_CONSTRUCT(value…) → ARRAY | An array of the values.",
        "ARRAY_SIZE(array) → NUMBER | How many elements an array has.",
        "ARRAY_CONTAINS(value_expr, array) → BOOLEAN | Whether an array holds a value.",
        "ARRAY_APPEND(array, new_element) → ARRAY | The array with an element added at its end.",
        "ARRAY_CAT(array1, array2) → ARRAY | Two arrays joined.",
        "ARRAY_COMPACT(array) → ARRAY | The array without NULLs.",
        "ARRAY_DISTINCT(array) → ARRAY | The array's elements, each once.",
        "ARRAY_INSERT(array, pos, new_element) → ARRAY | The array with an element put at a position.",
        "ARRAY_POSITION(variant_expr, array) → NUMBER | Where an element first appears, from 0.",
        "ARRAY_SLICE(array, from, to) → ARRAY | Part of an array.",
        "ARRAY_TO_STRING(array, separator_string) → VARCHAR | An array's elements joined as text.",
        "ARRAY_INTERSECTION(array1, array2) → ARRAY | The elements two arrays share.",
        "ARRAY_EXCEPT(source_array, array_of_elements_to_exclude) → ARRAY | An array without the other's elements.",
        "ARRAY_SORT(array, [sort_ascending], [nulls_first]) → ARRAY | The array sorted.",
        "ARRAY_FLATTEN(array) → ARRAY | An array of arrays as one array.",
        "ARRAYS_OVERLAP(array1, array2) → BOOLEAN | Whether two arrays share an element.",
        "TYPEOF(variant_expr) → VARCHAR | The type of the value a VARIANT holds.",
        "IS_ARRAY(variant_expr) → BOOLEAN | Whether a VARIANT holds an array.",
        "IS_OBJECT(variant_expr) → BOOLEAN | Whether a VARIANT holds an object.",
        "AS_VARCHAR(variant_expr) → VARCHAR | A VARIANT's text, or NULL when it holds something else.",
        "AS_NUMBER(variant_expr) → NUMBER | A VARIANT's number, or NULL when it holds something else.",
        "STRIP_NULL_VALUE(variant_expr) → VARIANT | JSON null as SQL NULL.",
        "FILTER(array, lambda_expression) → ARRAY | The elements a lambda keeps.",
        "TRANSFORM(array, lambda_expression) → ARRAY | Each element changed by a lambda.",
        "REDUCE(array, initial_value, lambda_expression) → the result's type | An array folded into one value by a lambda.",
        "FLATTEN(INPUT => expr, [PATH => path], [OUTER => boolean], [RECURSIVE => boolean], [MODE => mode]) → rows | A row for each element of an array or object (SEQ, KEY, PATH, INDEX, VALUE, THIS).",
        // Aggregates
        "COUNT(expr) → NUMBER | How many rows have a value (COUNT(*) counts every row).",
        "COUNT_IF(condition) → NUMBER | How many rows the condition holds for.",
        "SUM(expr) → NUMBER | The values added up.",
        "AVG(expr) → NUMBER | The mean of the values.",
        "MIN(expr) → the values' type | The smallest value.",
        "MAX(expr) → the values' type | The largest value.",
        "MEDIAN(expr) → NUMBER | The middle value.",
        "MODE(expr) → the values' type | The most frequent value.",
        "STDDEV(expr) → NUMBER | The sample standard deviation.",
        "VARIANCE(expr) → NUMBER | The sample variance.",
        "LISTAGG(expr, [delimiter]) → VARCHAR | The values joined into one text (WITHIN GROUP (ORDER BY …) orders them).",
        "ARRAY_AGG(expr) → ARRAY | The values in an array (WITHIN GROUP (ORDER BY …) orders them).",
        "OBJECT_AGG(key, value) → OBJECT | An object of the rows' keys and values.",
        "ANY_VALUE(expr) → the values' type | Any one of the values.",
        "APPROX_COUNT_DISTINCT(expr…) → NUMBER | About how many different values there are.",
        "APPROX_PERCENTILE(expr, percentile) → FLOAT | About the value at a percentile.",
        "PERCENTILE_CONT(percentile) → the values' type | The value at a percentile, interpolated (WITHIN GROUP (ORDER BY …)).",
        "MIN_BY(col_to_return, col_containing_minimum, [maximum_number_of_values]) → the column's type | The value in the row where another column is smallest.",
        "MAX_BY(col_to_return, col_containing_maximum, [maximum_number_of_values]) → the column's type | The value in the row where another column is largest.",
        "BOOLAND_AGG(expr) → BOOLEAN | Whether every value is true.",
        "BOOLOR_AGG(expr) → BOOLEAN | Whether any value is true.",
        "CORR(y, x) → FLOAT | The correlation of two columns.",
        // Windows
        "ROW_NUMBER() → NUMBER | The row's number in its partition, from 1.",
        "RANK() → NUMBER | The row's rank, with gaps after ties.",
        "DENSE_RANK() → NUMBER | The row's rank, without gaps.",
        "PERCENT_RANK() → FLOAT | The row's relative rank, from 0 to 1.",
        "CUME_DIST() → FLOAT | The share of rows up to this one.",
        "NTILE(constant_value) → NUMBER | Which of n buckets the row falls in.",
        "LAG(expr, [offset], [default]) → the value's type | The value in a row before this one.",
        "LEAD(expr, [offset], [default]) → the value's type | The value in a row after this one.",
        "FIRST_VALUE(expr) → the value's type | The value in the window's first row.",
        "LAST_VALUE(expr) → the value's type | The value in the window's last row.",
        "NTH_VALUE(expr, n) → the value's type | The value in the window's nth row.",
        "RATIO_TO_REPORT(expr) → NUMBER | The value's share of its partition's total.",
        "CONDITIONAL_TRUE_EVENT(expr) → NUMBER | A number that goes up each time the condition is true.",
        "CONDITIONAL_CHANGE_EVENT(expr) → NUMBER | A number that goes up each time the value changes.",
        // The session and the account
        "CURRENT_USER() → VARCHAR | The signed-in user's name.",
        "CURRENT_ROLE() → VARCHAR | The session's primary role.",
        "CURRENT_DATABASE() → VARCHAR | The session's database.",
        "CURRENT_SCHEMA() → VARCHAR | The session's schema.",
        "CURRENT_WAREHOUSE() → VARCHAR | The session's warehouse.",
        "CURRENT_ACCOUNT() → VARCHAR | The account's locator.",
        "CURRENT_REGION() → VARCHAR | The account's region.",
        "CURRENT_SESSION() → VARCHAR | The session's ID.",
        "CURRENT_STATEMENT() → VARCHAR | The text of the statement running.",
        "CURRENT_VERSION() → VARCHAR | Snowflake's version.",
        "CURRENT_AVAILABLE_ROLES() → VARCHAR | The roles the user may use, as a JSON array.",
        "CURRENT_SECONDARY_ROLES() → VARCHAR | The session's secondary roles, as JSON.",
        "IS_ROLE_IN_SESSION(role_name) → BOOLEAN | Whether the session has a role.",
        "LAST_QUERY_ID([num]) → VARCHAR | The ID of a query run earlier in the session.",
        "IDENTIFIER(name) → an object's name | A name from text or a variable: IDENTIFIER($table), IDENTIFIER(:name).",
        "GET_DDL(object_type, object_name, [use_fully_qualified_names_for_recreated_objects]) → VARCHAR | The DDL that makes an object.",
        "SEQ4([sign]) → NUMBER | A sequence of 4-byte integers.",
        "SEQ8([sign]) → NUMBER | A sequence of 8-byte integers.",
        // Table functions
        "RESULT_SCAN(query_id) → rows | The rows an earlier query returned.",
        "GENERATOR(ROWCOUNT => count, [TIMELIMIT => seconds]) → rows | Empty rows to select from.",
        "SPLIT_TO_TABLE(string, delimiter) → rows | A row for each part of the text.",
        "STRTOK_SPLIT_TO_TABLE(string, [delimiters]) → rows | A row for each token of the text.",
        "INFER_SCHEMA(LOCATION => '@stage/path', FILE_FORMAT => 'format_name', [FILES => 'file_name']) → rows | The columns of staged files.",
        "VALIDATE(table_name, JOB_ID => query_id) → rows | The errors a COPY INTO load found.",
        "GET_QUERY_OPERATOR_STATS(query_id) → rows | Each operator of a query's plan, with what it did.",
        // Spatial and vectors
        "ST_MAKEPOINT(longitude, latitude) → GEOGRAPHY | A point.",
        "ST_DISTANCE(geography_or_geometry_expr1, geography_or_geometry_expr2) → FLOAT | The distance between two shapes (meters for GEOGRAPHY).",
        "ST_INTERSECTS(geography_or_geometry_expr1, geography_or_geometry_expr2) → BOOLEAN | Whether two shapes meet.",
        "ST_CONTAINS(geography_or_geometry_expr1, geography_or_geometry_expr2) → BOOLEAN | Whether one shape holds the other.",
        "ST_AREA(geography_or_geometry_expr) → FLOAT | A shape's area.",
        "ST_ASTEXT(geography_or_geometry_expr) → VARCHAR | A shape as WKT.",
        "ST_ASGEOJSON(geography_or_geometry_expr) → OBJECT | A shape as GeoJSON.",
        "ST_X(geography_or_geometry_expr) → FLOAT | A point's longitude or X.",
        "ST_Y(geography_or_geometry_expr) → FLOAT | A point's latitude or Y.",
        "VECTOR_COSINE_SIMILARITY(vector, vector) → FLOAT | How alike two vectors point, from -1 to 1.",
        "VECTOR_L2_DISTANCE(vector, vector) → FLOAT | The Euclidean distance between two vectors.",
        "VECTOR_INNER_PRODUCT(vector, vector) → FLOAT | The dot product of two vectors.",
        // System functions
        "SYSTEM$CANCEL_QUERY(query_id) → VARCHAR | Cancels a running query.",
        "SYSTEM$ABORT_SESSION(session_id) → VARCHAR | Ends a session, cancelling what it runs.",
        "SYSTEM$CLUSTERING_INFORMATION(table_name, [expr]) → VARCHAR | How well a table is clustered, as JSON.",
        "SYSTEM$TYPEOF(expr) → VARCHAR | The type of an expression.",
        "SYSTEM$WAIT(amount, [time_unit]) → VARCHAR | Waits a while.",
        "SYSTEM$STREAM_HAS_DATA(stream_name) → BOOLEAN | Whether a stream has changes to read.",
        "SYSTEM$PIPE_STATUS(pipe_name) → VARCHAR | A pipe's state, as JSON.",
        "SYSTEM$GET_TAG(tag_name, object_name, object_domain) → VARCHAR | A tag's value on an object.",
    ]
}
