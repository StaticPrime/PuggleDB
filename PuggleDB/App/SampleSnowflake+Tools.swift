#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up Snowflake account answers for plans: EXPLAIN USING JSON's object and GET_QUERY_OPERATOR_STATS' rows
/// for a statement on CUSTOMERS, shaped as Snowflake's documentation shows them. The operator statistics are an actual
/// plan's, for the statement it just ran: the made-up query history's queries have their own (opsAnswer).
nonisolated extension SampleSnowflakeData {
    /// The answer to a plan's statement; nil for any other.
    static func toolsAnswer(to text: String, upper: String) -> [RelationalEvent]? {
        if upper.hasPrefix("EXPLAIN USING JSON") {
            return events(["content"], [[explainJSON]])
        }
        if upper.contains("GET_QUERY_OPERATOR_STATS("), !namesHistoryQuery(upper) {
            return events(["QUERY_ID", "STEP_ID", "OPERATOR_ID", "PARENT_OPERATORS", "OPERATOR_TYPE", "OPERATOR_STATISTICS", "EXECUTION_TIME_BREAKDOWN",
                           "OPERATOR_ATTRIBUTES"], operatorStats)
        }
        return nil
    }

    static let explainJSON = """
        {"GlobalStats":{"partitionsTotal":4,"partitionsAssigned":1,"bytesAssigned":2048},"Operations":[[\
        {"id":0,"operation":"Result","expressions":["CUSTOMERS.ID","CUSTOMERS.NAME"]},\
        {"id":1,"parent":0,"operation":"Filter","expressions":["CUSTOMERS.ID = 1"]},\
        {"id":2,"parent":1,"operation":"TableScan","objects":["SHOP.PUBLIC.CUSTOMERS"],"expressions":["ID","NAME"],\
        "partitionsAssigned":1,"partitionsTotal":4,"bytesAssigned":2048}]]}
        """

    static let operatorStats: [RelationalRow] = [
        ["01b2-0000-sample", "1", "0", nil, "Result", #"{"input_rows": 1}"#, #"{"overall_percentage": 10.0}"#, #"{"expressions": ["CUSTOMERS.ID"]}"#],
        ["01b2-0000-sample", "1", "1", "[0]", "Filter", #"{"input_rows": 3, "output_rows": 1}"#, #"{"overall_percentage": 30.0}"#,
         #"{"filter_condition": "CUSTOMERS.ID = 1"}"#],
        ["01b2-0000-sample", "1", "2", "[1]", "TableScan", #"{"output_rows": 3, "pruning": {"partitions_scanned": 1, "partitions_total": 4}}"#,
         #"{"overall_percentage": 60.0}"#, #"{"columns": ["ID", "NAME"], "table_name": "SHOP.PUBLIC.CUSTOMERS"}"#],
    ]

    private static func events(_ names: [String], _ rows: [RelationalRow]) -> [RelationalEvent] {
        let columns = names.map { RelationalColumn(name: $0, type: RelationalColumnType(name: "VARCHAR", category: .text)) }
        return [.columns(columns), .rows(RelationalRowBatch(rows: rows)), .resultEnded(rowCount: rows.count, summary: rows.count == 1 ? "1 row" : "\(rows.count) rows")]
    }
}
#endif
