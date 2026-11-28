import Foundation

/// A comparison as it runs: both sides read in the order of their match values (`CompareSide`), merged a run at a
/// time, each pair compared field by field (`DocumentComparison`) and counted in the result.
struct CompareMerge {
    private var result: CompareResult
    private let comparison: DocumentComparison
    private var sourceCompared = 0
    private var targetCompared = 0

    init(source: CollectionNamespace, target: CollectionNamespace, options: CompareOptions) {
        result = CompareResult(source: source, target: target, options: options)
        comparison = DocumentComparison(options)
    }

    mutating func run(sourceSession: any MongoSession, targetSession: any MongoSession, stop: TransferStopSignal,
                      progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> CompareResult {
        let clock = ContinuousClock()
        let start = clock.now
        var reporter = ProgressReporter(send: progress)
        let filter = QuerySpec(filter: result.options.filter)
        let expected = [
            try await ReadSource.query(result.source, filter).expectedCount(session: sourceSession),
            try await ReadSource.query(result.target, filter).expectedCount(session: targetSession),
        ].compactMap { $0 }
        reporter.progress.expectedDocuments = expected.max()
        reporter.reportNow()

        var source = try await CompareSide.open(result.source, session: sourceSession, options: result.options)
        var target: CompareSide
        do {
            target = try await CompareSide.open(result.target, session: targetSession, options: result.options)
        } catch {
            await source.close()
            throw error
        }
        do {
            var sourceRun = try await source.nextRun()
            var targetRun = try await target.nextRun()
            while sourceRun != nil || targetRun != nil {
                if stop.isStopped {
                    result.wasStopped = true
                    break
                }
                // The side whose next run sorts first is merged and moves on; runs that sort the same, together.
                let order: ComparisonResult
                switch (sourceRun, targetRun) {
                case let (sourceRun?, targetRun?): order = CompareSide.compare(sourceRun.sortKey, targetRun.sortKey)
                case (.some, nil): order = .orderedAscending
                case (nil, _): order = .orderedDescending
                }
                switch order {
                case .orderedAscending:
                    record(sourceRun, nil)
                    sourceRun = try await source.nextRun()
                case .orderedDescending:
                    record(nil, targetRun)
                    targetRun = try await target.nextRun()
                case .orderedSame:
                    record(sourceRun, targetRun)
                    sourceRun = try await source.nextRun()
                    targetRun = try await target.nextRun()
                }
                reporter.progress.documents = max(sourceCompared, targetCompared)
                reporter.report()
            }
        } catch {
            await source.close()
            await target.close()
            throw error
        }
        // A side read to the end has no cursor left to close.
        await source.close()
        await target.close()
        result.sourceCount = sourceCompared
        result.targetCount = targetCompared
        result.duration = start.duration(to: clock.now)
        reporter.progress.documents = max(sourceCompared, targetCompared)
        reporter.reportNow()
        return result
    }

    /// Records a run from one side, or runs whose match values sort the same from both: keys repeated on either side
    /// as multiple matches, keys once on each side as a pair, and the rest as on one side only.
    private mutating func record(_ sourceRun: CompareRun?, _ targetRun: CompareRun?) {
        sourceCompared += sourceRun?.documentCount ?? 0
        targetCompared += targetRun?.documentCount ?? 0
        for group in sourceRun?.groups ?? [] {
            let other = targetRun?.group(for: group.key)
            if group.count > 1 || (other?.count ?? 0) > 1 {
                recordMultiple(group.key, source: group.count, target: other?.count ?? 0)
            } else if let sourceDocument = group.document, let targetDocument = other?.document {
                if let difference = comparison.difference(key: group.key, source: sourceDocument, target: targetDocument) {
                    result.different += 1
                    keep(difference)
                } else {
                    result.identical += 1
                }
            } else if let sourceDocument = group.document {
                result.onlyInSource += 1
                keep(DocumentDifference(key: group.key, kind: .onlyInSource, source: sourceDocument, target: nil, fields: []))
            }
        }
        for group in targetRun?.groups ?? [] where sourceRun?.group(for: group.key) == nil {
            if group.count > 1 {
                recordMultiple(group.key, source: 0, target: group.count)
            } else if let targetDocument = group.document {
                result.onlyInTarget += 1
                keep(DocumentDifference(key: group.key, kind: .onlyInTarget, source: nil, target: targetDocument, fields: []))
            }
        }
    }

    private mutating func keep(_ difference: DocumentDifference) {
        if result.differences.count < CompareResult.maxKept { result.differences.append(difference) }
    }

    private mutating func recordMultiple(_ key: BSONDocument, source: Int, target: Int) {
        result.multipleMatchCount += 1
        if result.multipleMatches.count < CompareResult.maxKept { result.multipleMatches.append((key, source, target)) }
    }
}

/// A comparison's differences as CSV rows.
enum CompareTable {
    static func csv(_ result: CompareResult) -> String {
        let groups = max(result.differences.map { max($0.fields.count, 1) }.max() ?? 1, 1)
        var columns = ["kind", "key"]
        for group in 1...groups {
            let suffix = group == 1 ? "" : " \(group)"
            columns += ["path" + suffix, "source" + suffix, "target" + suffix]
        }
        let rows = result.differences.map { difference -> BSONDocument in
            var row: BSONDocument = ["kind": .string(kindText(difference.kind)), "key": .string(AnalysisCSV.compactJSON(.document(difference.key)))]
            let cells: [(path: String, source: BSONValue?, target: BSONValue?)]
            switch difference.kind {
            case .different: cells = difference.fields.map { ($0.path, $0.source, $0.target) }
            case .onlyInSource: cells = [("", difference.source.map(BSONValue.document), nil)]
            case .onlyInTarget: cells = [("", nil, difference.target.map(BSONValue.document))]
            }
            for (index, cell) in cells.enumerated() {
                let suffix = index == 0 ? "" : " \(index + 1)"
                row.append("path" + suffix, .string(cell.path))
                if let source = cell.source { row.append("source" + suffix, .string(AnalysisCSV.compactJSON(source))) }
                if let target = cell.target { row.append("target" + suffix, .string(AnalysisCSV.compactJSON(target))) }
            }
            return row
        }
        return AnalysisCSV.text(columns: columns, rows: rows)
    }

    private static func kindText(_ kind: DocumentDifference.Kind) -> String {
        switch kind {
        case .onlyInSource: "only in source"
        case .onlyInTarget: "only in target"
        case .different: "different"
        }
    }
}
