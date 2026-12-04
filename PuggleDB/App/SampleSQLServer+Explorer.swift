#if DEBUG
import Foundation
import PuggleDBKit

/// The Explorer area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): the ALTER scripts Modify in
/// Console opens, and answers to the catalog SQL the inspector's SQL Server sections send through the Kit
/// (`SQLServerExtendedProperties`, `SQLServerStatistics`): extended properties on a few objects, the type of a column's
/// table, and the statistics of dbo.Customers with their histograms and density vectors. Changes the explorer's checks
/// make name objects `puggledb_t_…`, and any batch that does succeeds without doing anything.
nonisolated extension SampleSQLServerData {
    static var explorer: SampleSQLServerCanned {
        var canned = SampleSQLServerCanned()
        canned.scripts = [
            "alter:pugshop.dbo.usp_PlaceOrder": """
                ALTER PROCEDURE [dbo].[usp_PlaceOrder]
                    @CustomerID int,
                    @Total decimal(10,2)
                AS
                BEGIN
                    SET NOCOUNT ON;
                    INSERT INTO dbo.Orders (CustomerID, Total) VALUES (@CustomerID, @Total);
                    SELECT SCOPE_IDENTITY() AS OrderID;
                END

                """,
            "alter:pugshop.dbo.ActiveCustomers": """
                ALTER VIEW [dbo].[ActiveCustomers]
                AS
                SELECT c.CustomerID, c.Name, c.Email
                FROM dbo.Customers AS c
                WHERE EXISTS (SELECT 1 FROM dbo.Orders AS o WHERE o.CustomerID = c.CustomerID);

                """,
        ]
        canned.respond = { request in
            let sql = request.sql
            // What the explorer's checks change: nothing happens, and it succeeds. A search of the error log for such a
            // name is a read, which the AdminServer area answers.
            if sql.range(of: "puggledb_t_", options: .caseInsensitive) != nil, sql.range(of: "readerrorlog", options: .caseInsensitive) == nil {
                return []
            }
            if sql.contains("sys.fn_listextendedproperty(NULL, @level0type") { return extendedProperties(request.parameters) }
            if sql.contains("SELECT RTRIM(o.type) AS type FROM sys.objects AS o WHERE o.object_id = OBJECT_ID(@name)") { return objectType(request) }
            if sql.contains("OUTER APPLY sys.dm_db_stats_properties"), parameter("@name", in: request.parameters) == "[dbo].[Customers]" {
                return customersStatistics
            }
            if sql.contains("sys.dm_db_stats_histogram"), parameter("@name", in: request.parameters) == "[dbo].[Customers]" {
                return histogram(of: parameter("@stat", in: request.parameters) ?? "")
            }
            if sql.hasPrefix("DBCC SHOW_STATISTICS"), sql.contains("[dbo].[Customers]"), sql.contains("DENSITY_VECTOR") { return densityVector(sql) }
            return nil
        }
        return canned
    }

    // MARK: Answers

    private static func parameter(_ name: String, in parameters: [RelationalParameter]) -> String? {
        parameters.first { $0.name == name }?.value ?? nil
    }

    /// A result of text columns.
    private static func table(_ names: [String], _ rows: [[String?]]) -> [RelationalEvent] {
        result(names.map { RelationalColumn(name: $0, type: RelationalColumnType(name: "nvarchar(max)", category: .text)) }, rows)
    }

    /// `sys.fn_listextendedproperty` for an owner: pugshop's, dbo.Customers's and its Email column's, the sales
    /// schema's; nothing for the rest.
    private static func extendedProperties(_ parameters: [RelationalParameter]) -> [RelationalEvent] {
        let levels = (0..<3).map { index in
            [parameter("@level\(index)type", in: parameters), parameter("@level\(index)name", in: parameters)].compactMap { $0 }.joined(separator: " ")
        }.filter { !$0.isEmpty }.joined(separator: "/")
        let properties: [[String?]] = switch levels {
        case "": [["MS_Description", "The pet shop’s customers, orders and products"]]
        case "SCHEMA dbo/TABLE Customers": [["MS_Description", "Everyone who has bought something"], ["Owner", "The shop team"]]
        case "SCHEMA dbo/TABLE Customers/COLUMN Email": [["MS_Description", "Where receipts are sent"]]
        case "SCHEMA sales": [["MS_Description", "Invoices and what was paid"]]
        default: []
        }
        return table(["name", "value"], properties)
    }

    /// A table's or view's `sys.objects.type`, for the owner of a column's properties.
    private static func objectType(_ request: SampleSQLServerRequest) -> [RelationalEvent] {
        let name = parameter("@name", in: request.parameters) ?? ""
        let view = name.contains("ActiveCustomers")
        let known = merged.details.keys.contains { "[\($0.schema)].[\($0.name)]" == name }
        return table(["type"], known ? [[view ? "V" : "U"]] : [])
    }

    /// dbo.Customers's statistics: its two indexes' and one the server made for City.
    private static var customersStatistics: [RelationalEvent] {
        let columns = ["stats_id", "name", "auto_created", "user_created", "no_recompute", "has_filter", "filter_definition", "is_temporary",
                       "is_incremental", "auto_drop", "is_index", "last_updated", "rows", "rows_sampled", "steps", "unfiltered_rows",
                       "modification_counter", "persisted_sample_percent"]
        let stats: [[String?]] = [
            ["1", "PK_Customers", "0", "0", "0", "0", nil, "0", "0", "0", "1", "2026-11-28 02:00:13.420", "1204", "1204", "6", "1204", "37", "0"],
            ["2", "UQ_Customers_Email", "0", "0", "0", "0", nil, "0", "0", "0", "1", "2026-11-28 02:00:13.457", "1204", "1204", "4", "1204", "12", "0"],
            ["3", "_WA_Sys_00000004_35BCFE0A", "1", "0", "0", "0", nil, "0", "0", "0", "0", "2026-11-27 18:42:01.100", "1180", "903", "5", "1180", "61", "0"],
        ]
        let statColumns: [[String?]] = [["1", "1", "CustomerID"], ["2", "1", "Email"], ["3", "1", "City"]]
        return table(columns, stats) + table(["stats_id", "stats_column_id", "column_name"], statColumns)
    }

    private static func histogram(of statistic: String) -> [RelationalEvent] {
        let columns = ["step_number", "range_high_key", "range_rows", "equal_rows", "distinct_range_rows", "average_range_rows"]
        let steps: [[String?]] = switch statistic {
        case "PK_Customers":
            [["1", "1", "0", "1", "0", "1"], ["2", "240", "238", "1", "238", "1"], ["3", "480", "239", "1", "239", "1"],
             ["4", "720", "239", "1", "239", "1"], ["5", "960", "239", "1", "239", "1"], ["6", "1204", "243", "1", "243", "1"]]
        case "_WA_Sys_00000004_35BCFE0A":
            [["1", "Amsterdam", "0", "112", "0", "1"], ["2", "Berlin", "96", "205", "3", "32"], ["3", "Lisbon", "143", "88", "6", "23.8"],
             ["4", "Oslo", "120", "170", "4", "30"], ["5", "Zurich", "92", "154", "5", "18.4"]]
        default:
            [["1", "a.lee@example.com", "0", "1", "0", "1"], ["2", "j.kim@example.com", "400", "1", "400", "1"],
             ["3", "p.ruiz@example.com", "401", "1", "401", "1"], ["4", "z.zhou@example.com", "400", "1", "400", "1"]]
        }
        return table(columns, steps)
    }

    private static func densityVector(_ sql: String) -> [RelationalEvent] {
        let column = sql.contains("[PK_Customers]") ? "CustomerID" : sql.contains("[UQ_Customers_Email]") ? "Email" : "City"
        let density = column == "City" ? "0.04166667" : "0.0008305648"
        return table(["All density", "Average Length", "Columns"], [[density, column == "CustomerID" ? "4" : "18.6", column]])
    }
}
#endif
