import Foundation

/// Showplan XML as properties to show: every attribute and element, named in words, with the parts people read most
/// written out as text: column references, predicates, seek keys, sort and group columns, defined values and objects.
enum SQLServerPlanProperties {
    /// An element of a showplan document.
    typealias Element = SQLServerPlanXML.Element

    // MARK: Elements

    /// An element as a property: its name in words, a value when it has one to show in a line (a predicate’s expression,
    /// a column list, an object’s name), and its attributes and child elements nested under it.
    static func property(_ element: Element, name: String? = nil) -> RelationalPlanProperty {
        RelationalPlanProperty(name: name ?? displayName(element.name), value: summary(of: element) ?? "", children: details(of: element))
    }

    /// The attributes and child elements of an element as properties, attributes first.
    static func details(of element: Element, skipping: Set<String> = []) -> [RelationalPlanProperty] {
        switch element.name {
        case "ColumnReference":
            return columnReferenceDetails(element)
        case "ScalarOperator":
            // The expression’s tree is in its text; the nodes under it aren’t worth a row each.
            return []
        default:
            break
        }
        return attributes(of: element, skipping: skipping) + element.children.filter { !skipping.contains($0.name) }.map { child in
            switch child.name {
            case "ColumnReference": property(child, name: columnReferenceText(child))
            default: property(child)
            }
        }
    }

    /// An element’s attributes as properties, in a steady order: known names first as a reader expects them, then the
    /// rest by name.
    static func attributes(of element: Element, skipping: Set<String> = []) -> [RelationalPlanProperty] {
        let names = element.attributes.keys.filter { !skipping.contains($0) }.sorted { left, right in
            let l = attributeOrder[left] ?? Int.max
            let r = attributeOrder[right] ?? Int.max
            return l != r ? l < r : left < right
        }
        return names.map { RelationalPlanProperty(name: displayName($0), value: displayValue(element[$0] ?? "", attribute: $0)) }
    }

    /// The text an element shows in one line, when it has one.
    static func summary(of element: Element) -> String? {
        switch element.name {
        case "ScalarOperator":
            return element["ScalarString"]
        case "ColumnReference":
            return columnReferenceText(element)
        case "Predicate", "BuildResidual", "ProbeResidual", "Residual", "PassThru", "SetPredicate", "StartupExpression", "TopExpression",
             "OffsetExpression", "Condition":
            return element.descendants("ScalarOperator").first?["ScalarString"]
        case "OutputList", "GroupBy", "HashKeysBuild", "HashKeysProbe", "HashKeys", "OuterReferences", "PartitionColumns", "InnerSideJoinColumns",
             "OuterSideJoinColumns", "SegmentColumn", "TieColumns", "ProbeColumn", "ActionColumn", "OriginalActionColumn", "ColumnsWithNoStatistics",
             "ColumnsWithStaleStatistics", "RangeColumns":
            return element.children("ColumnReference").map(columnReferenceText).joined(separator: ", ")
        case "OrderBy":
            return orderByText(element)
        case "DefinedValues":
            return definedValuesText(element)
        case "SeekPredicates":
            return seekPredicatesText(element)
        case "Object":
            return objectText(element)
        case "MemoryFractions":
            return ["Input", "Output"].compactMap { name in element[name].map { name + " " + $0 } }.joined(separator: ", ")
        default:
            return nil
        }
    }

    // MARK: Text forms

    /// A column as a plan names it: `[o].[CustomerID]` with its alias, else `[dbo].[Orders].[CustomerID]`, and a computed
    /// value (`Expr1003`) or a parameter (`@id`) as it is.
    static func columnReferenceText(_ element: Element) -> String {
        let column = element["Column"] ?? ""
        let owner: [String]
        if let alias = element["Alias"] {
            owner = [alias]
        } else {
            owner = [element["Schema"], element["Table"]].compactMap { $0 }
        }
        guard !owner.isEmpty else { return column }
        let quoted = column.hasPrefix("[") ? column : SQLServerQueryText.bracketed(column)
        return (owner + [quoted]).joined(separator: ".")
    }

    private static func columnReferenceDetails(_ element: Element) -> [RelationalPlanProperty] {
        attributes(of: element) + element.children.filter { $0.name == "ScalarOperator" }.map { property($0, name: "Expression") }
    }

    /// An object as a plan names it: `[shop].[dbo].[Orders].[PK_Orders] [o]`.
    static func objectText(_ element: Element) -> String {
        let name = ["Server", "Database", "Schema", "Table", "Index"].compactMap { element[$0] }.joined(separator: ".")
        guard let alias = element["Alias"] else { return name }
        return name + " " + alias
    }

    /// Sort columns: `[o].[OrderDate] Ascending, [o].[Total] Descending`.
    static func orderByText(_ element: Element) -> String {
        element.children("OrderByColumn").map { column in
            let reference = column.child("ColumnReference").map(columnReferenceText) ?? ""
            return reference + (column.flag("Ascending") == false ? " Descending" : " Ascending")
        }.joined(separator: ", ")
    }

    /// Defined values: `[Expr1003] = Scalar Operator(…)` for each, joined.
    static func definedValuesText(_ element: Element) -> String {
        element.children("DefinedValue").map { value in
            let targets = (value.child("ValueVector")?.children("ColumnReference") ?? value.children("ColumnReference").prefix(1).map { $0 })
                .map(columnReferenceText)
            let target = targets.count == 1 ? targets[0] : "(" + targets.joined(separator: ", ") + ")"
            if let expression = value.child("ScalarOperator")?["ScalarString"] { return target + " = " + expression }
            let sources = value.children("ColumnReference").dropFirst().map(columnReferenceText)
            return sources.isEmpty ? target : target + " = " + sources.joined(separator: ", ")
        }.joined(separator: ", ")
    }

    /// Seek keys: `Seek Keys[1]: Prefix: [o].[CustomerID] = (5)`, with Start and End for ranges.
    static func seekPredicatesText(_ element: Element) -> String {
        var keySets: [Element] = []
        for child in element.children {
            switch child.name {
            case "SeekPredicate": keySets.append(child)
            case "SeekPredicateNew": keySets += child.children("SeekKeys")
            case "SeekPredicatePart": keySets += child.children("SeekPredicateNew").flatMap { $0.children("SeekKeys") }
            default: break
            }
        }
        return keySets.enumerated().map { index, keys in
            let parts = ["Prefix", "StartRange", "EndRange"].compactMap { part -> String? in
                guard let range = keys.child(part) else { return nil }
                let label = part == "Prefix" ? "Prefix" : part == "StartRange" ? "Start" : "End"
                return label + ": " + scanRangeText(range)
            } + (keys.child("IsNotNull").map { ["Is Not Null: " + ($0.child("ColumnReference").map(columnReferenceText) ?? "")] } ?? [])
            return "Seek Keys[\(index + 1)]: " + parts.joined(separator: ", ")
        }.joined(separator: "; ")
    }

    /// One range of seek keys: `[o].[OrderDate] >= '2024-01-01'`, several columns in parentheses.
    static func scanRangeText(_ range: Element) -> String {
        let columns = range.child("RangeColumns")?.children("ColumnReference").map(columnReferenceText) ?? []
        let values = range.child("RangeExpressions")?.children("ScalarOperator").compactMap { $0["ScalarString"] } ?? []
        let op = comparison(range["ScanType"] ?? "")
        func list(_ items: [String]) -> String { items.count == 1 ? items[0] : "(" + items.joined(separator: ", ") + ")" }
        guard !values.isEmpty else { return list(columns) + " " + op }
        return list(columns) + " " + op + " " + list(values)
    }

    /// A seek’s comparison as T-SQL writes it.
    static func comparison(_ scanType: String) -> String {
        switch scanType {
        case "EQ": "="
        case "NE": "<>"
        case "GE": ">="
        case "GT": ">"
        case "LE": "<="
        case "LT": "<"
        default: scanType
        }
    }

    // MARK: Names and values

    /// An attribute or element name in words: a known name as PuggleDB says it, anything else with spaces between its
    /// words ("ContainsInlineScalarTsqlUdfs" → "Contains Inline Scalar Tsql Udfs").
    static func displayName(_ name: String) -> String {
        if let known = names[name] { return known }
        var words = ""
        let characters = Array(name)
        for (index, character) in characters.enumerated() {
            if index > 0, character.isUppercase {
                let previous = characters[index - 1]
                let nextIsLower = index + 1 < characters.count && characters[index + 1].isLowercase
                if previous.isLowercase || previous.isNumber || (previous.isUppercase && nextIsLower) { words.append(" ") }
            }
            words.append(character)
        }
        return words
    }

    /// An attribute’s value as shown: flags as Yes or No, everything else as the server wrote it.
    static func displayValue(_ value: String, attribute: String) -> String {
        guard flagAttributes.contains(attribute) || value == "true" || value == "false" else { return value }
        switch value.lowercased() {
        case "1", "true": return "Yes"
        case "0", "false": return "No"
        default: return value
        }
    }

    /// Attributes that hold a flag as `1` or `0`.
    static let flagAttributes: Set<String> = ["Parallel", "Partitioned", "Ordered", "Lookup", "ForcedIndex", "ForceSeek", "ForceScan", "NoExpandHint",
                                              "Optimized", "WithOrderedPrefetch", "WithUnorderedPrefetch", "ManyToMany", "Distinct", "WithTies",
                                              "IsPercent", "BitmapCreator", "DMLRequestSort", "Stack", "Filtered", "IsAdaptive", "GroupExecuted",
                                              "RemoteDataAccess", "DynamicSeek", "IsNativelyCompiled", "ComputedColumn"]

    /// Where known attributes go among their element’s properties.
    private static let attributeOrder: [String: Int] = {
        let order = ["PhysicalOp", "LogicalOp", "EstimatedExecutionMode", "Storage", "EstimateRows", "EstimatedRowsRead", "EstimateRowsWithoutRowGoal",
                     "EstimateIO", "EstimateCPU", "AvgRowSize", "EstimatedTotalSubtreeCost", "EstimateRebinds", "EstimateRewinds", "Parallel",
                     "Partitioned", "TableCardinality", "NodeId", "StatementText", "StatementType", "StatementSubTreeCost", "StatementEstRows",
                     "StatementOptmLevel", "StatementOptmEarlyAbortReason", "CardinalityEstimationModelVersion", "DegreeOfParallelism",
                     "EffectiveDegreeOfParallelism", "NonParallelPlanReason", "MemoryGrant", "CachedPlanSize", "CompileTime", "CompileCPU",
                     "CompileMemory", "QueryHash", "QueryPlanHash", "RetrievedFromCache", "Server", "Database", "Schema", "Table", "Index", "Alias",
                     "IndexKind", "Column"]
        return Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
    }()

    /// Names PuggleDB says its own way.
    static let names: [String: String] = [
        "PhysicalOp": "Physical Operation", "LogicalOp": "Logical Operation", "EstimateRows": "Estimated Rows Per Execution",
        "EstimatedRowsRead": "Estimated Rows Read", "EstimateRowsWithoutRowGoal": "Estimated Rows Without Row Goal", "EstimateIO": "Estimated I/O Cost",
        "EstimateCPU": "Estimated CPU Cost", "AvgRowSize": "Estimated Row Size (bytes)", "EstimatedTotalSubtreeCost": "Estimated Subtree Cost",
        "EstimateRebinds": "Estimated Rebinds", "EstimateRewinds": "Estimated Rewinds", "EstimatedExecutionMode": "Estimated Execution Mode",
        "NodeId": "Node ID", "TableCardinality": "Table Cardinality", "IsAdaptive": "Adaptive", "AdaptiveThresholdRows": "Adaptive Threshold Rows",
        "EstimatedJoinType": "Estimated Join Type", "StatsCollectionId": "Statistics Collection ID", "StatementText": "Statement",
        "StatementType": "Statement Type", "StatementId": "Statement ID", "StatementCompId": "Statement Compile ID", "StatementEstRows": "Estimated Rows",
        "StatementSubTreeCost": "Estimated Subtree Cost", "StatementOptmLevel": "Optimization Level",
        "StatementOptmEarlyAbortReason": "Optimization Stopped Early Because", "CardinalityEstimationModelVersion": "Cardinality Estimation Model Version",
        "QueryHash": "Query Hash", "QueryPlanHash": "Query Plan Hash", "RetrievedFromCache": "Retrieved From Cache",
        "ParameterizedText": "Parameterized Text", "StatementParameterizationType": "Parameterization Type", "DegreeOfParallelism": "Degree of Parallelism",
        "EffectiveDegreeOfParallelism": "Effective Degree of Parallelism", "NonParallelPlanReason": "Why the Plan Isn’t Parallel",
        "MemoryGrant": "Memory Grant (KB)", "CachedPlanSize": "Cached Plan Size (KB)", "CompileTime": "Compile Time (ms)", "CompileCPU": "Compile CPU (ms)",
        "CompileMemory": "Compile Memory (KB)", "StatementSetOptions": "SET Options", "MemoryGrantInfo": "Memory Grant",
        "OptimizerHardwareDependentProperties": "Optimizer Hardware Properties", "OptimizerStatsUsage": "Statistics Used", "WaitStats": "Waits",
        "QueryTimeStats": "Query Time", "TraceFlags": "Trace Flags", "ThreadStat": "Threads", "OutputList": "Output List",
        "DefinedValues": "Defined Values", "SeekPredicates": "Seek Predicates", "HashKeysBuild": "Hash Keys Build", "HashKeysProbe": "Hash Keys Probe",
        "OuterReferences": "Outer References", "OrderBy": "Order By", "GroupBy": "Group By", "MemoryFractions": "Memory Fractions",
        "ScanDirection": "Scan Direction", "IndexKind": "Index Kind", "CpuTime": "CPU Time (ms)", "ElapsedTime": "Elapsed Time (ms)",
        "UdfCpuTime": "Function CPU Time (ms)", "UdfElapsedTime": "Function Elapsed Time (ms)", "WaitTimeMs": "Wait Time (ms)", "WaitCount": "Waits",
        "WaitType": "Wait Type", "SerialRequiredMemory": "Serial Required Memory (KB)", "SerialDesiredMemory": "Serial Desired Memory (KB)",
        "RequiredMemory": "Required Memory (KB)", "DesiredMemory": "Desired Memory (KB)", "RequestedMemory": "Requested Memory (KB)",
        "GrantWaitTime": "Grant Wait Time (s)", "GrantedMemory": "Granted Memory (KB)", "MaxUsedMemory": "Most Memory Used (KB)",
        "MaxQueryMemory": "Most Memory a Query May Use (KB)", "LastRequestedMemory": "Last Requested Memory (KB)",
        "IsMemoryGrantFeedbackAdjusted": "Memory Grant Feedback", "EstimatedAvailableMemoryGrant": "Estimated Available Memory Grant (KB)",
        "EstimatedPagesCached": "Estimated Pages Cached", "EstimatedAvailableDegreeOfParallelism": "Estimated Available Degree of Parallelism",
        "MaxCompileMemory": "Most Compile Memory (KB)", "StatisticsInfo": "Statistics", "ModificationCount": "Modifications Since Update",
        "SamplingPercent": "Sampling Percent", "LastUpdate": "Last Updated", "ParameterList": "Parameters", "ParameterDataType": "Data Type",
        "ParameterCompiledValue": "Compiled Value", "ParameterRuntimeValue": "Run-Time Value", "ActualRows": "Actual Rows",
        "ActualRowsRead": "Actual Rows Read", "ActualExecutions": "Actual Executions", "ActualElapsedms": "Actual Elapsed Time (ms)",
        "ActualCPUms": "Actual CPU Time (ms)", "ActualLogicalReads": "Logical Reads", "ActualPhysicalReads": "Physical Reads",
        "ActualReadAheads": "Read-Ahead Reads", "ActualScans": "Scans", "ActualLobLogicalReads": "LOB Logical Reads",
        "ActualLobPhysicalReads": "LOB Physical Reads", "ActualLobReadAheads": "LOB Read-Ahead Reads", "ActualPageServerReads": "Page Server Reads",
        "ActualPageServerReadAheads": "Page Server Read-Ahead Reads", "ActualLobPageServerReads": "LOB Page Server Reads",
        "ActualLobPageServerReadAheads": "LOB Page Server Read-Ahead Reads", "ActualRebinds": "Actual Rebinds", "ActualRewinds": "Actual Rewinds",
        "ActualEndOfScans": "Actual End of Scans", "ActualExecutionMode": "Actual Execution Mode", "Batches": "Actual Batches",
        "SegmentReads": "Segment Reads", "SegmentSkips": "Segment Skips", "ActualLocallyAggregatedRows": "Locally Aggregated Rows",
        "InputMemoryGrant": "Input Memory Grant (KB)", "OutputMemoryGrant": "Output Memory Grant (KB)", "UsedMemoryGrant": "Used Memory Grant (KB)",
        "ActualJoinType": "Actual Join Type", "MissingIndexes": "Missing Indexes", "RunTimePartitionSummary": "Partitions Accessed",
        "ForceSeek": "Force Seek", "ForceScan": "Force Scan", "ForcedIndex": "Forced Index", "NoExpandHint": "NOEXPAND Hint",
        "WithOrderedPrefetch": "With Ordered Prefetch", "WithUnorderedPrefetch": "With Unordered Prefetch", "ManyToMany": "Many to Many",
        "DMLRequestSort": "DML Request Sort", "PartitioningType": "Partitioning Type", "BitmapCreator": "Bitmap Creator",
        "TopExpression": "Top Expression", "OffsetExpression": "Offset Expression", "StartupExpression": "Startup Expression",
        "ProbeResidual": "Probe Residual", "BuildResidual": "Build Residual", "PassThru": "Pass Through",
    ]

    // MARK: Warnings

    /// The warnings of a Warnings element, each in a sentence.
    static func warnings(_ element: Element?) -> [RelationalPlanWarning] {
        guard let element else { return [] }
        var warnings: [RelationalPlanWarning] = []
        if element.flag("NoJoinPredicate") == true {
            warnings.append(RelationalPlanWarning(kind: "NoJoinPredicate", message: "There’s no join predicate: every row of one input joins every row of the other."))
        }
        if element.flag("SpatialGuess") == true {
            warnings.append(RelationalPlanWarning(kind: "SpatialGuess", message: "The optimizer guessed how many rows a spatial index would select."))
        }
        if element.flag("UnmatchedIndexes") == true {
            warnings.append(RelationalPlanWarning(kind: "UnmatchedIndexes",
                                                  message: "Filtered indexes couldn’t be used, because the statement is parameterized."))
        }
        if element.flag("FullUpdateForOnlineIndexBuild") == true {
            warnings.append(RelationalPlanWarning(kind: "FullUpdateForOnlineIndexBuild",
                                                  message: "A partial update became a full one, because an index is being built online."))
        }
        for child in element.children {
            if let warning = warning(child) { warnings.append(warning) }
        }
        return warnings
    }

    private static func warning(_ element: Element) -> RelationalPlanWarning? {
        func number(_ name: String) -> String { element[name] ?? "?" }
        switch element.name {
        case "SpillToTempDb":
            var message = "The operator spilled to tempdb"
            if let level = element["SpillLevel"] { message += " at spill level \(level)" }
            if let threads = element["SpilledThreadCount"] { message += ", on \(threads) thread" + (threads == "1" ? "" : "s") }
            return RelationalPlanWarning(kind: element.name, message: message + ".")
        case "SortSpillDetails", "HashSpillDetails":
            let what = element.name == "SortSpillDetails" ? "sort" : "hash"
            return RelationalPlanWarning(kind: element.name, message: "The \(what) wrote \(number("WritesToTempDb")) pages to tempdb and read "
                + "\(number("ReadsFromTempDb")), with \(number("GrantedMemoryKb")) KB of memory granted and \(number("UsedMemoryKb")) KB used.")
        case "ExchangeSpillDetails":
            return RelationalPlanWarning(kind: element.name, message: "The exchange wrote \(number("WritesToTempDb")) pages to tempdb.")
        case "SpillOccurred":
            return RelationalPlanWarning(kind: element.name, message: "The operator spilled to tempdb.")
        case "ColumnsWithNoStatistics", "ColumnsWithStaleStatistics":
            let columns = element.children("ColumnReference").map { reference in
                ["Database", "Schema", "Table"].compactMap { reference[$0] }.joined(separator: ".") + "." + SQLServerQueryText.bracketed(reference["Column"] ?? "")
            }.joined(separator: ", ")
            let what = element.name == "ColumnsWithNoStatistics" ? "have no statistics" : "have statistics that are out of date"
            return RelationalPlanWarning(kind: element.name, message: "These columns \(what): \(columns).")
        case "Wait":
            return RelationalPlanWarning(kind: element.name, message: "The query waited \(number("WaitTime")) seconds for \(number("WaitType")).")
        case "PlanAffectingConvert":
            let issue = element["ConvertIssue"] == "Seek Plan" ? "whether an index can be sought" : "the row estimates"
            return RelationalPlanWarning(kind: element.name, message: "The conversion in \(number("Expression")) may affect \(issue) in the plan.")
        case "MemoryGrantWarning":
            let kind = (element["GrantWarningKind"] ?? "a problem").lowercased()
            return RelationalPlanWarning(kind: element.name, message: "The memory grant found “\(kind)”: \(number("RequestedMemory")) KB requested, "
                + "\(number("GrantedMemory")) KB granted, \(number("MaxUsedMemory")) KB used at most.")
        default:
            return element.name.isEmpty ? nil : RelationalPlanWarning(kind: element.name, message: displayName(element.name) + ".")
        }
    }
}
