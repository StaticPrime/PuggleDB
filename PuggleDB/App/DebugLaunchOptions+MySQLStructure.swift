#if DEBUG
import AppKit
import PuggleDBKit

/// The Structure area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of the
/// structure area's screens:
/// - `-DBMySQLStructureSheet table|view|event|procedure|function|trigger`: MySQL's New … sheet, in the selected database
///   (New Trigger on customers); `-DBMySQLStructureFill YES` fills in the procedure's, function's or trigger's.
/// - `-DBMySQLStructureSheet column`: Add Column, on customers; `-DBMySQLStructureFill YES` makes it a generated one.
/// - `-DBMySQLStructureSheet editprocedure|editfunction|edittrigger`: the sample's top_products, order_total or
///   customers_before_update in its Edit sheet; `-DBMySQLStructureFill YES` changes its body, and
///   `-DBMySQLStructureReview YES` goes on to the review.
extension DebugLaunchOptions {
    /// Sets up what the Structure area's launch options ask for, once the sample connection has connected (or failed)
    /// and the shared options are done; `database` is the one selected.
    static func applyMySQLStructureOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {
        guard connection.session != nil, let sheet = defaults.string(forKey: "DBMySQLStructureSheet") else { return }
        let customers = RelationalObjectRef(database: database, schema: "", name: "customers")
        func routine(_ name: String, _ kind: RelationalRoutine.Kind) -> RelationalDefinitionTarget {
            .routine(RelationalRoutine(database: database, schema: "", name: name, routineID: kind == .procedure ? "PROCEDURE" : "FUNCTION", kind: kind))
        }
        switch sheet.lowercased() {
        case "table": MySQLObjectSheets.newTable(in: database, on: connection, over: controller.window)
        case "view": MySQLObjectSheets.newView(in: database, on: connection, over: controller.window)
        case "event": MySQLObjectSheets.newEvent(in: database, on: connection, over: controller.window)
        case "procedure": controller.makeOwnObject("procedure", in: database, table: nil, on: connection)
        case "function": controller.makeOwnObject("function", in: database, table: nil, on: connection)
        case "trigger": controller.makeOwnObject("trigger", in: database, table: customers, on: connection)
        case "column":
            let structure = controller.workspace.openStructure(customers, in: connection)
            for _ in 0..<100 where structure.details == nil { try? await Task.sleep(for: .milliseconds(50)) }
            structure.showColumnForm(nil)
            guard defaults.bool(forKey: "DBMySQLStructureFill"), let form = RelationalStructureForms.shown as? RelationalColumnForm else { return }
            form.name = "label"
            form.type = "varchar(200)"
            form.isComputed = true
            form.computedExpression = "CONCAT(name, ' (', country, ')')"
            return
        case "editprocedure": controller.editOwnObject(routine("top_products", .procedure), on: connection)
        case "editfunction": controller.editOwnObject(routine("order_total", .function), on: connection)
        case "edittrigger": controller.editOwnObject(.trigger(customers, "customers_before_update"), on: connection)
        default: return
        }
        // An Edit sheet opens once its object is read.
        for _ in 0..<100 where RelationalFormFlow.shown == nil { try? await Task.sleep(for: .milliseconds(50)) }
        guard defaults.bool(forKey: "DBMySQLStructureFill"), let flow = RelationalFormFlow.shown else { return }
        if let form = flow.form as? MySQLRoutineForm {
            if form.original == nil {
                form.name = form.kind == .procedure ? "orders_between" : "discounted"
                form.parameters = form.kind == .procedure
                    ? [.init(mode: "IN", name: "first_day", type: "date"), .init(mode: "IN", name: "last_day", type: "date"), .init(mode: "OUT", name: "how_many", type: "bigint")]
                    : [.init(mode: "IN", name: "price", type: "decimal(10,2)"), .init(mode: "IN", name: "percent", type: "tinyint unsigned")]
                form.returns = form.kind == .procedure ? "" : "decimal(10,2)"
                form.comment = form.kind == .procedure ? "How many orders came in between two days." : ""
                form.body = form.kind == .procedure
                    ? "BEGIN\n    SELECT COUNT(*) INTO how_many\n    FROM orders\n    WHERE ordered_at >= first_day AND ordered_at < last_day + INTERVAL 1 DAY;\nEND"
                    : "RETURN price * (100 - percent) / 100"
            } else {
                form.body += form.kind == .procedure ? "\n    + 1" : " + 0"
            }
            form.bodyModel.script = form.body
        } else if let form = flow.form as? MySQLTriggerForm {
            form.body = "BEGIN\n    SET NEW.updated_at = CURRENT_TIMESTAMP(6);\n    IF NEW.name = '' THEN\n        SET NEW.name = OLD.name;\n    END IF;\nEND"
            if form.original == nil { form.event = "UPDATE" }
            form.bodyModel.script = form.body
        }
        if defaults.bool(forKey: "DBMySQLStructureReview") { flow.showReview() }
    }
}
#endif
