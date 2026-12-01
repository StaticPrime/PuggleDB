#if DEBUG
import AppKit
import PuggleDBKit

/// The Structure area's launch options for SQL Server windows: `-DBSQLServerStructure…` options that set up a structure or definition tab, or one of its sheets, for a screenshot. They run after `-DBConnect` has connected the window's first
/// sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else the connection's
/// own), on the object `-DBSQLServerObject` names (`dbo.Orders` unless given):
/// - `-DBSQLServerStructureSection columns|keys|indexes|statistics|constraints|triggers|storage|options|definition`: the
///   structure tab (opened when `-DBSQLServerTab` didn't), on that section;
/// - `-DBSQLServerStructureEdits YES`: a few edits waiting on the structure tab (a column added, one changed, an index
///   dropped);
/// - `-DBSQLServerStructureSheet column|key|foreignkey|check|index|rebuild|review|rebuild-review|setting|index-properties|
///   statistics-properties|new-statistics|update-statistics|new-table|new-view|new-index|sequence|synonym|type`: that sheet,
///   over the window;
/// - `-DBSQLServerDiagramZoom 0.8`: the diagram tab's zoom.
extension DebugLaunchOptions {
    static func applySQLServerStructureOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {
        let section = defaults.string(forKey: "DBSQLServerStructureSection")
        let sheet = defaults.string(forKey: "DBSQLServerStructureSheet")
        let edits = defaults.bool(forKey: "DBSQLServerStructureEdits")
        if let zoom = defaults.string(forKey: "DBSQLServerDiagramZoom").flatMap(Double.init),
           let diagram = controller.workspace.tabs.compactMap({ $0.model as? RelationalDiagramModel }).first {
            _ = await waitForStructure { diagram.layout != nil }
            diagram.zoom = CGFloat(zoom)
        }
        guard section != nil || sheet != nil || edits else { return }
        let workspace = controller.workspace
        let object = sampleSQLServerObject(in: database)
        if let sheet, ["new-table", "new-view", "sequence", "synonym", "type"].contains(sheet) {
            showStructureSheet(sheet, controller: controller, model: nil, connection: connection, database: database)
            return
        }
        let model = workspace.openStructure(object, in: connection)
        if model.details == nil { model.load() }
        guard await waitForStructure({ model.details != nil && model.settings != nil }) else { return }
        if let section {
            if section == "statistics" {
                model.section = .indexes
                model.showsStatistics = true
            } else if let value = RelationalStructureModel.Section(rawValue: section.capitalized) {
                model.section = value
            }
        }
        if edits || sheet == "review" || sheet == "rebuild-review" {
            addSampleEdits(to: model, rebuild: sheet == "rebuild-review")
        }
        if let sheet { showStructureSheet(sheet, controller: controller, model: model, connection: connection, database: database) }
    }

    /// A few edits waiting on a structure tab: a column added, one changed, an index dropped (and, for a rebuild, an
    /// identity's start changed).
    private static func addSampleEdits(to model: RelationalStructureModel, rebuild: Bool) {
        model.discardEdits()
        model.addColumn(RelationalColumnDraft(name: "GiftWrap", type: "bit", isNullable: false, defaultExpression: "0", comment: "Wrap it as a present"))
        if let row = model.preview?.columns.first(where: { $0.name == "Note" }) {
            var draft = row.draft
            draft.type = "nvarchar(500)"
            model.changeColumn(row.id, to: draft)
        }
        if let index = model.details?.indexes.first(where: { $0.constraint == nil && !$0.isPrimary }) { model.dropIndex(index.name) }
        if rebuild, let row = model.preview?.columns.first(where: { $0.draft.identity != nil }) {
            var draft = row.draft
            draft.identity = .init(seed: "1000", increment: "1", isAlways: true)
            model.changeColumn(row.id, to: draft)
        }
        model.selectedColumn = model.preview?.columns.last?.id
    }

    private static func showStructureSheet(_ sheet: String, controller: SQLServerWindowController, model: RelationalStructureModel?,
                                           connection: RelationalOpenConnection, database: String) {
        let window = controller.window
        let schema = model?.object.schema ?? "dbo"
        switch (sheet, model) {
        case ("column", let model?): model.showColumnForm(model.preview?.columns.first { $0.name == "Note" })
        case ("key", let model?): model.showKeyForm(.unique)
        case ("foreignkey", let model?): model.showForeignKeyForm(column: model.preview?.columns.first { !$0.isPrimaryKey }?.name)
        case ("check", let model?): model.showCheckForm()
        case ("index", let model?): model.showIndexForm(column: model.preview?.columns.dropFirst().first?.name)
        case ("rebuild", let model?):
            model.showRebuildSheet()
            if let form = RelationalStructureForms.shown as? RelationalRebuildForm, let last = form.order.last {
                form.move(last, by: -1)
                form.selected = last
            }
        case ("review", let model?), ("rebuild-review", let model?): model.reviewChanges()
        case ("setting", let model?):
            if let setting = model.settings?.settings.first(where: { $0.id == "lockEscalation" }) { model.change(setting, to: "AUTO") }
        case ("index-properties", let model?):
            if let index = model.details?.indexes.first(where: { $0.constraint == nil && !$0.isPrimary }) ?? model.details?.indexes.first {
                model.showIndexProperties(index.name)
            }
        case ("statistics-properties", let model?):
            model.section = .indexes
            model.showsStatistics = true
            if let name = model.statistics?.first(where: { $0.origin == .user })?.name ?? model.statistics?.first?.name { model.showStatisticsProperties(name) }
        case ("new-statistics", let model?): model.showStatisticsForm()
        case ("update-statistics", let model?): model.showUpdateStatistics(model.statistics?.first?.name)
        case ("new-index", let model?):
            if let details = model.details, let kind = model.structureKind {
                RelationalNewObjects.newIndex(on: details, kind: kind, connection: connection, over: window)
            }
        case ("new-table", _):
            RelationalNewObjects.newTable(in: database, schema: schema, on: connection, over: window)
        case ("new-view", _):
            RelationalNewObjects.newView(in: database, schema: schema, on: connection, over: window)
        case ("sequence", _), ("synonym", _), ("type", _):
            if let kind = RelationalStructureKind(connection) {
                RelationalNewObjects.newSchemaObject(sheet, in: database, schema: schema, kind: kind, connection: connection, over: window)
                if let form = RelationalNewObjects.shownForm as? RelationalSchemaObjectForm {
                    form.name = sheet == "sequence" ? "OrderNumbers2" : sheet == "synonym" ? "ArchivedOrders" : "Phone"
                    form.target = "archive.dbo.Orders"
                    form.baseType = "nvarchar(20)"
                }
            }
        default:
            break
        }
    }

    /// Waits (up to 10 seconds) for a structure tab or diagram to read what it shows.
    private static func waitForStructure(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<250 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return condition()
    }
}
#endif
