import Foundation

/// SQL Server’s plan operators: the name each shows as, its icon key, and what it does.
///
/// Names follow the plan’s PhysicalOp, with the remaps a plan reader needs: a Clustered Index Seek that looks up rows
/// (`Lookup="1"`) is a Key Lookup, a scan of a columnstore index is a Columnstore Index Scan (its inserts, updates,
/// deletes and merges likewise), and Parallelism shows its logical operator (Gather, Repartition or Distribute Streams).
/// Icon keys are the operator’s name in lower camel case (`clusteredIndexSeek`, `hashMatch`, `keyLookup`); an operator
/// this table doesn’t know gets `iteratorCatchAll`.
enum SQLServerPlanOperators {
    /// An operator’s name to show, its physical operation after the remaps, and its icon key.
    struct Description: Hashable {
        /// "Hash Match (Inner Join)", "Key Lookup", "Parallelism (Gather Streams)".
        var name: String
        /// The physical operation after the remaps: "Key Lookup", "Columnstore Index Scan".
        var physical: String
        var symbol: String
    }

    /// The description of a RelOp: `physical` and `logical` are its PhysicalOp and LogicalOp, `operation` its
    /// operator-specific element (IndexScan, Hash…).
    static func describe(physical: String, logical: String?, operation: SQLServerPlanXML.Element?) -> Description {
        var shown = physical
        let objects = operation?.children("Object") ?? []
        let storage = operation?["Storage"] ?? objects.first?["Storage"]
        let indexKind = objects.first?["IndexKind"]?.lowercased() ?? ""
        let columnstore = storage?.lowercased() == "columnstore" || indexKind.contains("columnstore")
        if physical == "Clustered Index Seek", operation?.flag("Lookup") == true {
            shown = "Key Lookup"
        } else if columnstore, ["Index Scan", "Clustered Index Scan"].contains(physical) {
            shown = "Columnstore Index Scan"
        } else if columnstore, let change = ["Insert", "Update", "Delete", "Merge"].first(where: { physical == "Index " + $0 || physical == "Clustered Index " + $0 }) {
            shown = "Columnstore Index " + change
        }
        var symbol = symbolKey(shown)
        if shown == "Parallelism" {
            switch logical {
            case "Repartition Streams": symbol = "parallelismRepartition"
            case "Distribute Streams": symbol = "parallelismDistribute"
            default: symbol = "parallelism"
            }
        }
        if !knownSymbols.contains(symbol) { symbol = "iteratorCatchAll" }
        var name = shown
        if let logical, !logical.isEmpty, logical != physical, logical != shown, !(shown == "Key Lookup" && logical == "Clustered Index Seek") {
            name += " (" + logical + ")"
        }
        return Description(name: name, physical: shown, symbol: symbol)
    }

    /// An operator’s name in lower camel case: `clusteredIndexSeek`, `tableValuedFunction`, `ridLookup`.
    static func symbolKey(_ name: String) -> String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard let first = words.first else { return "iteratorCatchAll" }
        return first.lowercased() + words.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }.joined()
    }

    /// The icon keys of every operator this table knows, plus the catch-alls.
    static let knownSymbols: Set<String> = [
        "adaptiveJoin", "assert", "batchHashTableBuild", "bitmap", "clusteredIndexDelete", "clusteredIndexInsert", "clusteredIndexMerge",
        "clusteredIndexScan", "clusteredIndexSeek", "clusteredIndexUpdate", "clusteredUpdate", "collapse", "columnstoreIndexDelete",
        "columnstoreIndexInsert", "columnstoreIndexMerge", "columnstoreIndexScan", "columnstoreIndexUpdate", "computeScalar", "concatenation",
        "constantScan", "constantTableGet", "deletedScan", "filter", "foreignKeyReferencesCheck", "hashMatch", "indexDelete", "indexInsert",
        "indexScan", "indexSeek", "indexSpool", "indexUpdate", "insertedScan", "keyLookup", "logRowScan", "mergeInterval", "mergeJoin",
        "nestedLoops", "onlineIndexInsert", "parallelism", "parallelismRepartition", "parallelismDistribute", "parameterTableScan", "predict",
        "print", "put", "rank", "remoteDelete", "remoteIndexScan", "remoteIndexSeek", "remoteInsert", "remoteQuery", "remoteScan",
        "remoteUpdate", "ridLookup", "rowCountSpool", "segment", "sequence", "sequenceProject", "sort", "split", "streamAggregate", "switch",
        "tableDelete", "tableInsert", "tableMerge", "tableScan", "tableSpool", "tableUpdate", "tableValuedFunction", "top", "udx",
        "windowAggregate", "windowSpool", "vectorIndexSeek", "broadcast", "computeToControlNode", "controlToComputeNodes",
        "externalBroadcast", "externalExport", "externalLocalStreaming", "externalRoundRobin", "externalShuffle", "get", "groupByApply",
        "groupByAggregate", "join", "localCube", "project", "shuffle", "singleSourceRoundRobin", "singleSourceShuffle", "trim", "union",
        "unionAll", "cursor", "fetchQuery", "populationQuery", "refreshQuery", "dynamic", "keyset", "snapshot", "fastForward",
        "iteratorCatchAll", "cursorCatchAll",
    ]

    /// What an operator does, in a sentence, by icon key.
    static let descriptions: [String: String] = [
        "adaptiveJoin": "Chooses between a hash join and nested loops while it runs, by how many rows the first input has.",
        "assert": "Checks a condition, such as a constraint, and stops the statement with an error when a row fails it.",
        "batchHashTableBuild": "Builds the hash table a batch-mode hash join probes.",
        "bitmap": "Builds a bitmap of the join keys it has seen, so rows that can’t join are dropped early on the other side.",
        "clusteredIndexDelete": "Deletes rows from a clustered index.",
        "clusteredIndexInsert": "Inserts rows into a clustered index.",
        "clusteredIndexMerge": "Inserts, updates and deletes rows of a clustered index, for MERGE.",
        "clusteredIndexScan": "Reads a clustered index, all of it or a range: the table’s rows in its order.",
        "clusteredIndexSeek": "Reads only the rows of a clustered index that its seek keys select.",
        "clusteredIndexUpdate": "Updates rows in a clustered index.",
        "clusteredUpdate": "Updates rows in a clustered index.",
        "collapse": "Turns a delete and an insert of the same key into an update, in plans that update keys.",
        "columnstoreIndexDelete": "Deletes rows from a columnstore index.",
        "columnstoreIndexInsert": "Inserts rows into a columnstore index.",
        "columnstoreIndexMerge": "Inserts, updates and deletes rows of a columnstore index, for MERGE.",
        "columnstoreIndexScan": "Reads a columnstore index, column by column, skipping segments its filters rule out.",
        "columnstoreIndexUpdate": "Updates rows in a columnstore index.",
        "computeScalar": "Works out new values from each row’s values: expressions, conversions, function calls.",
        "concatenation": "Returns the rows of each input in turn, for UNION ALL and similar.",
        "constantScan": "Returns rows of constant values, often none or one, for other operators to add to.",
        "constantTableGet": "Returns rows of constant values.",
        "deletedScan": "Reads the deleted pseudo-table inside a trigger.",
        "filter": "Keeps only the rows its predicate is true for.",
        "foreignKeyReferencesCheck": "Checks that the rows a delete or update affects aren’t still referenced by foreign keys.",
        "hashMatch": "Builds a hash table from its first input and probes it with each row of the second: joins, aggregates, DISTINCT.",
        "indexDelete": "Deletes rows from a nonclustered index.",
        "indexInsert": "Inserts rows into a nonclustered index.",
        "indexScan": "Reads a nonclustered index, all of it or a range.",
        "indexSeek": "Reads only the rows of a nonclustered index that its seek keys select.",
        "indexSpool": "Copies its input into a temporary index, then seeks in it for each row asked for.",
        "indexUpdate": "Updates rows in a nonclustered index.",
        "insertedScan": "Reads the inserted pseudo-table inside a trigger.",
        "keyLookup": "Fetches the rest of a row from the clustered index, by the key a nonclustered index gave.",
        "logRowScan": "Reads rows from the transaction log.",
        "mergeInterval": "Merges overlapping ranges, so a seek doesn’t read a row twice.",
        "mergeJoin": "Joins two inputs that arrive sorted on the join keys, reading each once.",
        "nestedLoops": "For each row of its first input, reads its second input: a join, or a lookup for each row.",
        "onlineIndexInsert": "Inserts rows into an index being built online.",
        "parallelism": "Gathers rows from several threads into one stream.",
        "parallelismRepartition": "Redistributes rows among threads, by hash, range or round robin.",
        "parallelismDistribute": "Splits one stream of rows among several threads.",
        "parameterTableScan": "Reads a table of parameter values.",
        "predict": "Scores rows with a trained machine learning model.",
        "print": "Prints a value, for PRINT.",
        "put": "Sends rows to an external table.",
        "rank": "Works out a rank for each row of a sorted input.",
        "remoteDelete": "Deletes rows from a table on another server.",
        "remoteIndexScan": "Reads an index on another server.",
        "remoteIndexSeek": "Reads a range of an index on another server.",
        "remoteInsert": "Inserts rows into a table on another server.",
        "remoteQuery": "Sends a query to another server.",
        "remoteScan": "Reads a table on another server.",
        "remoteUpdate": "Updates rows in a table on another server.",
        "ridLookup": "Fetches the rest of a row from a heap, by the row ID a nonclustered index gave.",
        "rowCountSpool": "Counts its input’s rows once and returns that many empty rows each time it’s read again.",
        "segment": "Splits a sorted input into groups of equal values, for window functions and TOP WITH TIES.",
        "sequence": "Runs its inputs in turn and returns the last one’s rows, for wide updates.",
        "sequenceProject": "Adds values worked out over an ordered group: ROW_NUMBER, RANK, NTILE.",
        "sort": "Sorts its input; a Top N Sort keeps only the first rows, a Distinct Sort drops duplicates.",
        "split": "Turns each update into a delete and an insert, in plans that update keys.",
        "streamAggregate": "Aggregates groups of rows that arrive sorted by the group’s columns.",
        "switch": "Returns the rows of one of its inputs, chosen by an expression.",
        "tableDelete": "Deletes rows from a heap.",
        "tableInsert": "Inserts rows into a heap.",
        "tableMerge": "Inserts, updates and deletes rows of a heap, for MERGE.",
        "tableScan": "Reads every row of a heap, a table without a clustered index.",
        "tableSpool": "Copies its input into a temporary table, to read it again without working it out again.",
        "tableUpdate": "Updates rows in a heap.",
        "tableValuedFunction": "Runs a table-valued function and returns its rows.",
        "top": "Returns the first rows of its input.",
        "udx": "Runs an extended operator, for XML methods and similar.",
        "windowAggregate": "Works out aggregates over windows of a sorted input, in batch mode.",
        "windowSpool": "Repeats each row for the window it belongs to, for window aggregates.",
        "vectorIndexSeek": "Finds the nearest vectors with a vector index.",
        "cursor": "A cursor, with the queries that run as it opens and fetches.",
        "fetchQuery": "The query that fetches rows from the cursor.",
        "populationQuery": "The query that fills the cursor’s work table as it opens.",
        "refreshQuery": "The query that reads the current data of the rows a fetch returns.",
        "iteratorCatchAll": "An operator PuggleDB doesn’t know.",
    ]
}
