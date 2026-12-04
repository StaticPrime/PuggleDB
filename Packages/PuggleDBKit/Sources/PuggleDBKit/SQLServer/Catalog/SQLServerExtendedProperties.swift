import Foundation

/// An extended property: a name and a value kept with a database, schema, object, column or other securable.
/// `MS_Description` is the one PuggleDB shows as a comment.
public struct SQLServerExtendedProperty: Hashable, Sendable, Codable, Identifiable {
    /// The property’s name: `MS_Description`, or any other.
    public var name: String
    /// The value as text; nil for NULL.
    public var value: String?

    public var id: String { name }

    public init(name: String, value: String?) {
        self.name = name
        self.value = value
    }
}

/// What an extended property belongs to, named the way `sp_addextendedproperty` and `fn_listextendedproperty` name
/// it: up to three levels of a type and a name (SCHEMA dbo, TABLE Orders, COLUMN id), or none for the database.
public struct SQLServerPropertyOwner: Hashable, Sendable, Codable {
    /// One level: its type in the procedures’ words ("SCHEMA", "TABLE", "COLUMN"…) and its name.
    public struct Level: Hashable, Sendable, Codable {
        public var type: String
        public var name: String

        public init(_ type: String, _ name: String) {
            self.type = type
            self.name = name
        }
    }

    /// The database it’s in (the properties are read and written there).
    public var database: String
    /// Its levels, from level 0; empty for the database itself.
    public var levels: [Level]

    public init(database: String, levels: [Level]) {
        self.database = database
        self.levels = Array(levels.prefix(3))
    }

    /// The database itself.
    public static func database(_ name: String) -> SQLServerPropertyOwner {
        SQLServerPropertyOwner(database: name, levels: [])
    }

    /// A schema.
    public static func schema(_ name: String, in database: String) -> SQLServerPropertyOwner {
        SQLServerPropertyOwner(database: database, levels: [Level("SCHEMA", name)])
    }

    /// A schema-scoped object, with its level-1 type: "TABLE", "VIEW", "PROCEDURE", "FUNCTION", "SYNONYM", "SEQUENCE",
    /// "TYPE", "XML SCHEMA COLLECTION", "RULE", "DEFAULT", "QUEUE" or "AGGREGATE".
    public static func object(_ ref: RelationalObjectRef, type: String) -> SQLServerPropertyOwner {
        SQLServerPropertyOwner(database: ref.database, levels: [Level("SCHEMA", ref.schema), Level(type, ref.name)])
    }

    /// Something that belongs to an object (level 2): a column, constraint, index, trigger or parameter (`type`) of a
    /// table, view, procedure, function or table type (`objectType`).
    public static func child(_ type: String, _ name: String, of ref: RelationalObjectRef, objectType: String) -> SQLServerPropertyOwner {
        SQLServerPropertyOwner(database: ref.database, levels: [Level("SCHEMA", ref.schema), Level(objectType, ref.name), Level(type, name)])
    }

    /// A database-level securable (level 0): "USER" (users and roles), "ASSEMBLY", "TRIGGER" (a database DDL trigger),
    /// "PARTITION FUNCTION", "PARTITION SCHEME", "FILEGROUP", "PLAN GUIDE", "MESSAGE TYPE", "CONTRACT", "SERVICE",
    /// "ROUTE", "REMOTE SERVICE BINDING" or "EVENT NOTIFICATION".
    public static func securable(_ type: String, _ name: String, in database: String) -> SQLServerPropertyOwner {
        SQLServerPropertyOwner(database: database, levels: [Level(type, name)])
    }

    /// The level-1 type for a kind of table-like object.
    static func objectType(_ kind: RelationalObjectKind) -> String {
        switch kind {
        case .view, .materializedView: "VIEW"
        case .sequence: "SEQUENCE"
        case .synonym: "SYNONYM"
        case .table, .partitionedTable, .foreignTable, .externalTable: "TABLE"
        }
    }

    /// The level-1 type for a `sys.objects.type` code; nil for codes that aren’t objects properties are kept on.
    static func objectType(code: String) -> String? {
        switch code {
        case "U", "ET": "TABLE"
        case "V": "VIEW"
        case "P", "PC", "RF", "X": "PROCEDURE"
        case "FN", "FS", "IF", "TF", "FT": "FUNCTION"
        case "AF": "AGGREGATE"
        case "SN": "SYNONYM"
        case "SO": "SEQUENCE"
        case "R": "RULE"
        case "D": "DEFAULT"
        case "SQ": "QUEUE"
        case "TT": "TYPE"
        default: nil
        }
    }

    /// The owner of what a definition target names, when that’s known from the target alone; nil when the server must
    /// say what the parent is (a column’s table or view, a parameter’s procedure or function): use
    /// `SQLServerExtendedProperties.owner(of:session:)`.
    public init?(_ target: RelationalDefinitionTarget) {
        switch target {
        case .object(let ref, let kind):
            self = .object(ref, type: Self.objectType(kind))
        case .routine(let routine):
            let ref = RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name)
            switch routine.kind {
            case .procedure: self = .object(ref, type: "PROCEDURE")
            case .aggregate: self = .object(ref, type: "AGGREGATE")
            case .function, .tableFunction, .window: self = .object(ref, type: "FUNCTION")
            }
        case .schema(let database, let name):
            self = .schema(name, in: database)
        case .index, .trigger:
            return nil
        case .other(let kind, let database, let schema, let name, let parent):
            let database = database ?? parent?.database
            let ref = RelationalObjectRef(database: database ?? "", schema: schema ?? parent?.schema ?? "dbo", name: name)
            switch SQLServerExplorerKind(rawValue: kind) {
            case .database: self = .database(name)
            case .schema: self = .schema(name, in: ref.database)
            case .table, .externalTable: self = .object(ref, type: "TABLE")
            case .view: self = .object(ref, type: "VIEW")
            case .storedProcedure: self = .object(ref, type: "PROCEDURE")
            case .synonym: self = .object(ref, type: "SYNONYM")
            case .sequence: self = .object(ref, type: "SEQUENCE")
            case .userDefinedDataType, .userDefinedTableType, .userDefinedType: self = .object(ref, type: "TYPE")
            case .xmlSchemaCollection: self = .object(ref, type: "XML SCHEMA COLLECTION")
            case .rule: self = .object(ref, type: "RULE")
            case .default: self = .object(ref, type: "DEFAULT")
            case .queue: self = .object(ref, type: "QUEUE")
            case .user, .databaseRole, .applicationRole: self = .securable("USER", name, in: ref.database)
            case .assembly: self = .securable("ASSEMBLY", name, in: ref.database)
            case .databaseTrigger: self = .securable("TRIGGER", name, in: ref.database)
            case .partitionFunction: self = .securable("PARTITION FUNCTION", name, in: ref.database)
            case .partitionScheme: self = .securable("PARTITION SCHEME", name, in: ref.database)
            case .planGuide: self = .securable("PLAN GUIDE", name, in: ref.database)
            case .messageType: self = .securable("MESSAGE TYPE", name, in: ref.database)
            case .contract: self = .securable("CONTRACT", name, in: ref.database)
            case .service: self = .securable("SERVICE", name, in: ref.database)
            case .route: self = .securable("ROUTE", name, in: ref.database)
            case .remoteServiceBinding: self = .securable("REMOTE SERVICE BINDING", name, in: ref.database)
            case .eventNotification: self = .securable("EVENT NOTIFICATION", name, in: ref.database)
            case .primaryKey, .uniqueKey, .foreignKey, .checkConstraint, .defaultConstraint, .edgeConstraint:
                guard let parent else { return nil }
                self = .child("CONSTRAINT", name, of: parent, objectType: "TABLE")
            default:
                return nil
            }
        }
    }

    /// The owner of what an explorer node stands for, from its kind, object and `values` (“parent_type”, the
    /// `sys.objects.type` of the object a column, index, trigger or parameter belongs to; “type” for routines); nil
    /// for nodes that properties aren’t kept on.
    public init?(node: RelationalExplorerNode) {
        guard let kind = SQLServerExplorerKind(rawValue: node.kind), let database = node.database else { return nil }
        let parentType = node.values["parent_type"].flatMap(Self.objectType(code:))
        switch kind {
        case .column, .index, .trigger, .parameter, .primaryKey, .uniqueKey, .foreignKey, .checkConstraint, .defaultConstraint, .edgeConstraint:
            guard let object = node.object, let parentType else { return nil }
            // A table type’s columns and constraints belong to the type, whose hidden table the node’s object is.
            let parent = node.values["owner_name"].map { RelationalObjectRef(database: object.database, schema: object.schema, name: $0) } ?? object
            let levelType = switch kind {
            case .column: "COLUMN"
            case .index: "INDEX"
            case .trigger: "TRIGGER"
            case .parameter: "PARAMETER"
            default: "CONSTRAINT"
            }
            self = .child(levelType, node.values["name"] ?? node.title, of: parent, objectType: parentType)
        case .function:
            guard let ref = node.object, let type = node.values["type"].flatMap(Self.objectType(code:)) else { return nil }
            self = .object(ref, type: type)
        default:
            guard let target = node.target, let owner = SQLServerPropertyOwner(target) else { return nil }
            self = owner
            self.database = database
        }
    }
}

/// Reads and writes extended properties, `MS_Description` above all: PuggleDB’s comments on tables, columns and every
/// other kind of object.
public enum SQLServerExtendedProperties {
    /// The property SQL Server’s tools keep descriptions in.
    public static let descriptionName = "MS_Description"

    /// The most a value may take: `sql_variant` holds 7,500 bytes, two per UTF-16 unit of `nvarchar`.
    public static let maximumLength = 3_750

    /// Properties a tool keeps for itself, never shown.
    static let hiddenNames: Set<String> = ["microsoft_database_tools_support"]

    // MARK: Reading

    /// `sys.fn_listextendedproperty`’s arguments for an owner, as parameters (`@level0type`…).
    static func levelParameters(_ owner: SQLServerPropertyOwner) -> [RelationalParameter] {
        var parameters: [RelationalParameter] = []
        for index in 0..<3 {
            let level = index < owner.levels.count ? owner.levels[index] : nil
            parameters.append(SQLServerCatalogText.text("@level\(index)type", level?.type))
            parameters.append(SQLServerCatalogText.text("@level\(index)name", level?.name))
        }
        return parameters
    }

    static let listSQL = """
        SELECT CAST(ep.name AS nvarchar(128)) AS name, CAST(ep.value AS nvarchar(max)) AS value
        FROM sys.fn_listextendedproperty(NULL, @level0type, @level0name, @level1type, @level1name, @level2type, @level2name) AS ep
        ORDER BY ep.name
        """

    /// An owner’s properties by name, leaving out the ones tools keep for themselves.
    public static func properties(of owner: SQLServerPropertyOwner, session: any RelationalSession) async throws -> [SQLServerExtendedProperty] {
        try await session.query(listSQL, parameters: levelParameters(owner), in: owner.database).catalogRows.compactMap { row in
            guard let name = row.optional("name"), !hiddenNames.contains(name) else { return nil }
            return SQLServerExtendedProperty(name: name, value: row.optional("value"))
        }
    }

    /// An owner’s `MS_Description`; nil without one.
    public static func description(of owner: SQLServerPropertyOwner, session: any RelationalSession) async throws -> String? {
        try await properties(of: owner, session: session).first { $0.name == descriptionName }?.value
    }

    /// The owner of a target, asking the server what a column’s, index’s, trigger’s or parameter’s parent is when the
    /// target alone doesn’t say.
    public static func owner(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> SQLServerPropertyOwner {
        if let owner = SQLServerPropertyOwner(target) { return owner }
        let parent: RelationalObjectRef
        let levelType: String
        let name: String
        switch target {
        case .index(let ref, let index): (parent, levelType, name) = (ref, "INDEX", index)
        case .trigger(let ref, let trigger): (parent, levelType, name) = (ref, "TRIGGER", trigger)
        case .other(let kind, _, _, let childName, let ref?):
            parent = ref
            name = childName
            switch SQLServerExplorerKind(rawValue: kind) {
            case .column: levelType = "COLUMN"
            case .parameter: levelType = "PARAMETER"
            case .index: levelType = "INDEX"
            case .trigger: levelType = "TRIGGER"
            default: throw SQLServerCatalogError("Extended properties can’t be kept on “\(childName)”.")
            }
        default:
            throw SQLServerCatalogError("Extended properties can’t be kept on “\(target.name)”.")
        }
        let sql = """
            SELECT RTRIM(o.type) AS type FROM sys.objects AS o WHERE o.object_id = OBJECT_ID(@name)
            UNION ALL
            SELECT 'TT' FROM sys.types AS t WHERE t.is_table_type = 1 AND t.schema_id = SCHEMA_ID(@schema) AND t.name = @type
            """
        let parameters = [SQLServerCatalogText.objectName(parent), SQLServerCatalogText.name("@schema", parent.schema), SQLServerCatalogText.name("@type", parent.name)]
        guard let code = try await session.query(sql, parameters: parameters, in: parent.database).catalogRows.first?.optional("type"),
              let objectType = SQLServerPropertyOwner.objectType(code: code) else {
            throw SQLServerCatalogErrors.missing("“\(parent.displayName)”")
        }
        return .child(levelType, name, of: parent, objectType: objectType)
    }

    // MARK: Writing

    /// The statement that sets an owner’s property to `value`, adding it or replacing it; nil or empty text drops it.
    /// It’s one statement that checks first, so it runs whether or not the property is there. A procedure’s argument
    /// can only be a constant or a variable, so a name or value written as pieces joined on is set in a variable
    /// declared first. Throws a sentence for a value longer than the server keeps.
    public static func statement(setting name: String = descriptionName, to value: String?, on owner: SQLServerPropertyOwner) throws -> String {
        var variables = TSQLVariables()
        let property = variables.text(name)
        let written = owner.levels.map { (type: variables.text($0.type), name: variables.text($0.name)) }
        let levels = written.enumerated().map { index, level in "@level\(index)type = \(level.type), @level\(index)name = \(level.name)" }
        let arguments = (0..<3).map { index in index < written.count ? written[index].type + ", " + written[index].name : "NULL, NULL" }.joined(separator: ", ")
        let exists = "IF EXISTS (SELECT 1 FROM sys.fn_listextendedproperty(\(property), \(arguments)))"
        let target = (["@name = " + property] + levels).joined(separator: ", ")
        guard let value, !value.isEmpty else {
            return variables.statement("\(exists)\n    EXEC sys.sp_dropextendedproperty \(target);")
        }
        guard value.utf16.count <= maximumLength else {
            throw SQLServerCatalogError("A value can be at most \(maximumLength.formatted()) characters long; this one has \(value.utf16.count.formatted()).")
        }
        // The value goes in a sql_variant, the parameter’s own type.
        let joined = TSQLText.needsJoining(value)
        let declaration = joined ? "DECLARE @value sql_variant = \(SQLServerCatalogText.literal(value));\n" : ""
        let withValue = (["@name = " + property, "@value = " + (joined ? "@value" : SQLServerCatalogText.literal(value))] + levels).joined(separator: ", ")
        return variables.statement("\(declaration)\(exists)\n    EXEC sys.sp_updateextendedproperty \(withValue);\nELSE\n    EXEC sys.sp_addextendedproperty \(withValue);")
    }

    /// Sets an owner’s property (its `MS_Description` unless `name` says otherwise) to `value`, or drops it for nil or
    /// empty text, in the owner’s database.
    public static func set(_ name: String = descriptionName, to value: String?, on owner: SQLServerPropertyOwner, session: any RelationalSession) async throws {
        _ = try await session.execute(try statement(setting: name, to: value, on: owner), in: owner.database)
    }
}
