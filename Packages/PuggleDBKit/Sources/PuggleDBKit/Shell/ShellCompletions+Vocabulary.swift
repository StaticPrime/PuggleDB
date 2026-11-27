/// The names completions offer: the shell's methods and helpers, MongoDB's operators and stages, and JavaScript's
/// keywords.
extension ShellCompleter {
    private static func list(_ kind: ShellCompletion.Kind, _ entries: [(String, String?)]) -> [ShellCompletion] {
        entries.map { ShellCompletion(text: $0.0, kind: kind, detail: $0.1) }
    }

    private static func names(_ kind: ShellCompletion.Kind, _ names: [String]) -> [ShellCompletion] {
        names.map { ShellCompletion(text: $0, kind: kind) }
    }

    static let helpers = list(.helper, [
        ("use", "use <database>"), ("show", "show dbs, collections, users, roles, profile"), ("it", "the next page of the last cursor"),
        ("help", "what the shell can do"), ("exit", "stop the script here"),
    ])

    static let showArguments: [(String, String?)] = [
        ("dbs", "the databases and their sizes"), ("databases", "the databases and their sizes"),
        ("collections", "the current database's collections"), ("tables", "the current database's collections"),
        ("users", "the current database's users"), ("roles", "the current database's roles"),
        ("profile", "the five newest profiler entries"), ("log", "a server log"), ("logs", "the server's logs"),
    ]

    static let globals = list(.helper, [
        ("db", "the current database"), ("rs", "replica set helpers"), ("print", "print(value, …)"), ("printjson", "printjson(value)"),
        ("console", "console.log(value, …)"), ("sleep", "sleep(milliseconds)"), ("EJSON", "EJSON.stringify(value), EJSON.parse(text)"),
    ])

    static let constructors = list(.constructor, [
        ("ObjectId", "ObjectId(\"hex\")"), ("ISODate", "ISODate(\"2026-09-30T12:00:00Z\")"), ("NumberLong", "NumberLong(value)"),
        ("NumberInt", "NumberInt(value)"), ("NumberDecimal", "NumberDecimal(\"9.99\")"), ("Decimal128", "Decimal128(\"9.99\")"),
        ("Double", "Double(value)"), ("Long", "Long(value)"), ("Int32", "Int32(value)"), ("UUID", "UUID(\"…\")"),
        ("BinData", "BinData(subtype, \"base64\")"), ("HexData", "HexData(subtype, \"hex\")"), ("Timestamp", "Timestamp({ t, i })"),
        ("MinKey", "MinKey()"), ("MaxKey", "MaxKey()"), ("Code", "Code(\"source\", scope)"), ("DBRef", "DBRef(\"collection\", id)"),
        ("BSONRegExp", "BSONRegExp(\"pattern\", \"flags\")"), ("Date", "new Date()"), ("RegExp", "new RegExp(\"pattern\", \"flags\")"),
    ])

    static let statementKeywords = names(.keyword, [
        "var", "let", "const", "function", "if", "else", "for", "while", "do", "switch", "try", "catch", "finally", "return",
        "break", "continue", "throw", "class", "new", "typeof", "true", "false", "null", "undefined",
    ])

    static let expressionKeywords = names(.keyword, ["true", "false", "null", "undefined", "new", "function", "typeof", "this"])

    static let databaseMethods = list(.method, [
        ("getCollection", "getCollection(name)"), ("getName", "getName()"), ("getSiblingDB", "getSiblingDB(name)"),
        ("getCollectionNames", "getCollectionNames()"), ("getCollectionInfos", "getCollectionInfos(filter, options)"),
        ("createCollection", "createCollection(name, options)"), ("createView", "createView(name, source, pipeline)"),
        ("dropDatabase", "dropDatabase()"), ("stats", "stats(scale)"), ("runCommand", "runCommand(command)"),
        ("adminCommand", "adminCommand(command)"), ("aggregate", "aggregate(pipeline, options)"), ("version", "version()"),
        ("serverStatus", "serverStatus()"), ("serverBuildInfo", "serverBuildInfo()"), ("hostInfo", "hostInfo()"), ("hello", "hello()"),
        ("isMaster", "isMaster()"), ("currentOp", "currentOp(filter)"), ("killOp", "killOp(opid)"), ("getUsers", "getUsers()"),
        ("getUser", "getUser(name)"), ("getRoles", "getRoles()"), ("getRole", "getRole(name)"), ("getMongo", "getMongo()"),
        ("getProfilingStatus", "getProfilingStatus()"), ("setProfilingLevel", "setProfilingLevel(level, options)"), ("help", "help()"),
    ])

    static let collectionMethods = list(.method, [
        ("find", "find(filter, projection)"), ("findOne", "findOne(filter, projection)"), ("countDocuments", "countDocuments(filter)"),
        ("estimatedDocumentCount", "estimatedDocumentCount()"), ("count", "count(filter)"), ("distinct", "distinct(field, filter)"),
        ("aggregate", "aggregate(pipeline, options)"), ("insertOne", "insertOne(document)"), ("insertMany", "insertMany(documents)"),
        ("updateOne", "updateOne(filter, update, options)"), ("updateMany", "updateMany(filter, update, options)"),
        ("replaceOne", "replaceOne(filter, replacement, options)"), ("deleteOne", "deleteOne(filter)"), ("deleteMany", "deleteMany(filter)"),
        ("findOneAndUpdate", "findOneAndUpdate(filter, update, options)"),
        ("findOneAndReplace", "findOneAndReplace(filter, replacement, options)"), ("findOneAndDelete", "findOneAndDelete(filter, options)"),
        ("bulkWrite", "bulkWrite(operations, options)"), ("createIndex", "createIndex(keys, options)"),
        ("createIndexes", "createIndexes(keyPatterns, options)"), ("dropIndex", "dropIndex(name)"), ("dropIndexes", "dropIndexes()"),
        ("getIndexes", "getIndexes()"), ("drop", "drop()"), ("renameCollection", "renameCollection(newName, dropTarget)"),
        ("stats", "stats()"), ("explain", "explain(verbosity)"), ("getName", "getName()"), ("getFullName", "getFullName()"),
        ("help", "help()"),
    ])

    static let findCursorChainable: Set<String> = [
        "sort", "limit", "skip", "project", "projection", "hint", "collation", "comment", "maxTimeMS", "batchSize", "allowDiskUse",
        "noCursorTimeout", "readPref", "returnKey", "showRecordId", "min", "max", "readConcern", "pretty", "map",
    ]

    static let findCursorMethods = list(.method, [
        ("sort", "sort(spec)"), ("limit", "limit(n)"), ("skip", "skip(n)"), ("project", "project(spec)"), ("hint", "hint(index)"),
        ("collation", "collation(spec)"), ("comment", "comment(text)"), ("maxTimeMS", "maxTimeMS(ms)"), ("batchSize", "batchSize(n)"),
        ("allowDiskUse", "allowDiskUse()"), ("toArray", "toArray()"), ("forEach", "forEach(fn)"), ("map", "map(fn)"), ("next", "next()"),
        ("hasNext", "hasNext()"), ("tryNext", "tryNext()"), ("count", "count()"), ("size", "size()"), ("itcount", "itcount()"),
        ("explain", "explain(verbosity)"), ("close", "close()"), ("pretty", "pretty()"), ("isExhausted", "isExhausted()"),
    ])

    static let aggregationCursorChainable: Set<String> = ["batchSize", "maxTimeMS", "comment", "pretty", "map"]

    static let aggregationCursorMethods = list(.method, [
        ("toArray", "toArray()"), ("forEach", "forEach(fn)"), ("map", "map(fn)"), ("next", "next()"), ("hasNext", "hasNext()"),
        ("tryNext", "tryNext()"), ("itcount", "itcount()"), ("explain", "explain(verbosity)"), ("close", "close()"),
        ("batchSize", "batchSize(n)"), ("maxTimeMS", "maxTimeMS(ms)"), ("comment", "comment(text)"), ("pretty", "pretty()"),
        ("isExhausted", "isExhausted()"),
    ])

    static let globalMembers: [String: [ShellCompletion]] = [
        "rs": list(.method, [("status", "rs.status()"), ("conf", "rs.conf()"), ("config", "rs.config()"), ("hello", "rs.hello()"), ("help", "rs.help()")]),
        "console": list(.method, [("log", "console.log(value, …)"), ("error", "console.error(value, …)"), ("warn", "console.warn(value, …)"),
                                  ("info", "console.info(value, …)")]),
        "EJSON": list(.method, [("stringify", "EJSON.stringify(value, replacer, space, { relaxed })"), ("parse", "EJSON.parse(text)")]),
    ]

    static let queryOperators = names(.operator, [
        "$eq", "$ne", "$gt", "$gte", "$lt", "$lte", "$in", "$nin", "$and", "$or", "$nor", "$not", "$exists", "$type", "$regex",
        "$options", "$expr", "$jsonSchema", "$mod", "$text", "$search", "$where", "$all", "$elemMatch", "$size", "$geoWithin",
        "$geoIntersects", "$near", "$nearSphere", "$bitsAllSet", "$bitsAnySet", "$bitsAllClear", "$bitsAnyClear", "$comment",
    ])

    static let updateOperators = names(.operator, [
        "$set", "$unset", "$inc", "$mul", "$rename", "$min", "$max", "$currentDate", "$setOnInsert", "$push", "$pull", "$pullAll",
        "$addToSet", "$pop", "$bit",
    ])

    static let stages = names(.operator, [
        "$match", "$project", "$group", "$sort", "$limit", "$skip", "$unwind", "$lookup", "$addFields", "$set", "$unset", "$count",
        "$facet", "$bucket", "$bucketAuto", "$sortByCount", "$replaceRoot", "$replaceWith", "$sample", "$unionWith", "$graphLookup",
        "$densify", "$fill", "$setWindowFields", "$geoNear", "$documents", "$collStats", "$indexStats", "$currentOp", "$redact",
        "$out", "$merge",
    ])

    static let expressionOperators = names(.operator, [
        "$sum", "$avg", "$min", "$max", "$first", "$last", "$push", "$addToSet", "$count", "$add", "$subtract", "$multiply",
        "$divide", "$mod", "$abs", "$round", "$concat", "$substr", "$toUpper", "$toLower", "$split", "$size", "$arrayElemAt",
        "$filter", "$map", "$reduce", "$in", "$cond", "$ifNull", "$switch", "$eq", "$ne", "$gt", "$gte", "$lt", "$lte", "$and",
        "$or", "$not", "$dateToString", "$year", "$month", "$dayOfMonth", "$toString", "$toInt", "$toDouble", "$toDate",
        "$literal", "$mergeObjects", "$objectToArray", "$arrayToObject",
    ])
}
