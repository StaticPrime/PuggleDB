import Foundation

/// The explorer's Datashares folder for an Amazon Redshift connection, at the top of the tree after the databases
/// (`RedshiftExplorerTree` adds `folder`, and asks `children(of:session:)` for the nodes `handles(_:)` takes): the
/// datashares this namespace shares and those it's given, from SVV_DATASHARES, and under each datashare what it shares,
/// from SVV_DATASHARE_OBJECTS. Each list is one query, read when its node is expanded: on Serverless every query is
/// billed, so nothing here reads on its own.
///
/// A datashare's problems come as WARNING notices rather than errors, so an empty list may only mean the producer
/// couldn't be reached: each warning a read sends is a node of its own after what was read (`warningKind`).
///
/// Node ids are paths whose every ancestor's id is a prefix of them at a "/": `datashares`,
/// `datashares/outbound:<namespace>:<name>` (or `inbound:`), then `<the datashare's id>/<type>:<object name>`.
public enum RedshiftSharingExplorer {
    /// The Datashares folder's kind.
    public static let foldersKind = "datashares"
    /// A datashare's kind; its `values` hold what SVV_DATASHARES said of it (`share(of:)` reads them back).
    public static let datashareKind = "datashare"
    /// Something a datashare shares; its `values` hold the datashare's name and direction, and the object's type and name.
    public static let objectKind = "datashare object"
    /// A warning Redshift sent while it read the list the node is in.
    public static let warningKind = "datashare warning"

    /// The Datashares folder.
    public static var folder: RelationalExplorerNode {
        RelationalExplorerNode(id: foldersKind, kind: foldersKind, title: "Datashares", symbol: "shared.with.you", isExpandable: true)
    }

    /// Whether the node's children are the Sharing area's to read.
    public static func handles(_ node: RelationalExplorerNode) -> Bool {
        node.kind == foldersKind || node.kind == datashareKind
    }

    /// The folder's datashares, or a datashare's objects, each list followed by the warnings Redshift sent reading it;
    /// read in the session's own database.
    public static func children(of node: RelationalExplorerNode, session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        let catalog = RedshiftSharingCatalog(session: session, database: session.defaultDatabase,
                                             dialect: session.dialect as? RedshiftDialect ?? RedshiftDialect())
        switch node.kind {
        case foldersKind:
            let read = try await catalog.datashares()
            return read.value.map { datashareNode($0, under: node) } + warningNodes(read.warnings, under: node)
        case datashareKind:
            guard let share = share(of: node) else { return [] }
            let read = try await catalog.objects(of: share)
            return read.value.map { objectNode($0, of: share, under: node) } + warningNodes(read.warnings, under: node)
        default:
            return []
        }
    }

    // MARK: Nodes

    /// A datashare's node: outbound ones say the database they share from, inbound ones the database made from them,
    /// if one has been.
    public static func datashareNode(_ share: RedshiftDatashareInfo, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        if share.isPubliclyAccessible { badges.append(RelationalExplorerBadge("Public", style: .info)) }
        if share.isManagedByDataExchange { badges.append(RelationalExplorerBadge("AWS Data Exchange")) }
        let detail: String
        switch share.direction {
        case .outbound:
            detail = share.sourceDatabase.isEmpty ? "Outbound" : "Outbound from \(share.sourceDatabase)"
        case .inbound:
            detail = share.consumerDatabase.isEmpty ? "Inbound, no database made from it" : "Inbound, in \(share.consumerDatabase)"
        }
        var values = ["name": share.name, "direction": share.direction.rawValue, "producerNamespace": share.producerNamespace,
                      "producerAccount": share.producerAccount, "sourceDatabase": share.sourceDatabase, "consumerDatabase": share.consumerDatabase,
                      "created": share.created, "publiclyAccessible": share.isPubliclyAccessible ? "true" : "false", "managedBy": share.managedBy]
        if let owner = share.ownerID { values["ownerID"] = String(owner) }
        return RelationalExplorerNode(id: parent.id + "/" + share.id, kind: datashareKind, title: share.name, detail: detail,
                                      symbol: share.direction == .outbound ? "square.and.arrow.up" : "square.and.arrow.down", badges: badges,
                                      isExpandable: true, database: share.direction == .outbound ? nonEmpty(share.sourceDatabase) : nonEmpty(share.consumerDatabase),
                                      target: .other(kind: datashareKind, database: nil, schema: nil, name: share.name, parent: nil), values: values)
    }

    /// The datashare a datashare's node stands for, as its values hold it; nil for other nodes.
    public static func share(of node: RelationalExplorerNode) -> RedshiftDatashareInfo? {
        guard node.kind == datashareKind, let direction = node.values["direction"].flatMap(RedshiftDatashareInfo.Direction.init(rawValue:)) else {
            return nil
        }
        let values = node.values
        return RedshiftDatashareInfo(name: values["name"] ?? node.title, direction: direction, ownerID: values["ownerID"].flatMap { Int($0) },
                                     sourceDatabase: values["sourceDatabase"] ?? "", consumerDatabase: values["consumerDatabase"] ?? "",
                                     created: values["created"] ?? "", isPubliclyAccessible: values["publiclyAccessible"] == "true",
                                     producerAccount: values["producerAccount"] ?? "", producerNamespace: values["producerNamespace"] ?? "",
                                     managedBy: values["managedBy"] ?? "")
    }

    /// Something a datashare shares: a schema it includes new objects of says so.
    public static func objectNode(_ object: RedshiftDatashareObjectInfo, of share: RedshiftDatashareInfo, under parent: RelationalExplorerNode)
        -> RelationalExplorerNode {
        let badges = object.includesNew ? [RelationalExplorerBadge("Includes new objects")] : []
        return RelationalExplorerNode(id: parent.id + "/" + object.id, kind: objectKind, title: object.name, detail: object.kind.title,
                                      symbol: object.kind.symbol, badges: badges,
                                      values: ["share": share.name, "direction": share.direction.rawValue, "producerNamespace": share.producerNamespace,
                                               "type": object.type, "name": object.name, "includesNew": object.includesNew ? "true" : "false"])
    }

    /// The object an object's node stands for, with the datashare's name and direction; nil for other nodes.
    public static func object(of node: RelationalExplorerNode) -> (share: String, direction: RedshiftDatashareInfo.Direction, object: RedshiftDatashareObjectInfo)? {
        guard node.kind == objectKind, let share = node.values["share"], let type = node.values["type"], let name = node.values["name"],
              let direction = node.values["direction"].flatMap(RedshiftDatashareInfo.Direction.init(rawValue:)) else { return nil }
        let object = RedshiftDatashareObjectInfo(shareName: share, direction: direction, type: type, name: name,
                                                 producerNamespace: node.values["producerNamespace"] ?? "", includesNew: node.values["includesNew"] == "true")
        return (share, direction, object)
    }

    /// One node for each warning, after the list it came with.
    static func warningNodes(_ warnings: [String], under parent: RelationalExplorerNode) -> [RelationalExplorerNode] {
        warnings.enumerated().map { index, warning in
            RelationalExplorerNode(id: parent.id + "/warning:\(index + 1)", kind: warningKind, title: warning, symbol: "exclamationmark.triangle.fill",
                                   badges: [RelationalExplorerBadge("Warning", style: .warning)], values: ["warning": warning])
        }
    }

    private static func nonEmpty(_ text: String) -> String? { text.isEmpty ? nil : text }
}

extension RedshiftDatashareObjectInfo.Kind {
    /// What the explorer and the Datashares tab call it.
    public var title: String {
        switch self {
        case .schema: "Schema"
        case .table: "Table"
        case .view: "View"
        case .lateBindingView: "Late-Binding View"
        case .materializedView: "Materialized View"
        case .function: "Function"
        case .procedure: "Stored Procedure"
        case .other: "Object"
        }
    }

    /// An SF Symbol's name for it.
    public var symbol: String {
        switch self {
        case .schema: "square.stack.3d.up"
        case .table: "tablecells"
        case .view, .lateBindingView: "eye"
        case .materializedView: "square.stack.3d.down.right"
        case .function: "function"
        case .procedure: "gearshape.2"
        case .other: "questionmark.square.dashed"
        }
    }
}
