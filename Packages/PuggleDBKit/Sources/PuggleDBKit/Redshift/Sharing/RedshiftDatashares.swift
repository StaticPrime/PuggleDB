import Foundation

/// Who a datashare is granted to (`GRANT USAGE ON DATASHARE … TO …`, dg/r_GRANT.html).
public enum RedshiftDatashareConsumer: Hashable, Sendable {
    /// A provisioned cluster's or Serverless namespace's GUID, in this AWS account.
    case namespace(String)
    /// Another AWS account, by its 12-digit number. An administrator of this account authorizes the datashare in the AWS
    /// console, then one of that account associates it with its namespaces (dg/across-account.html). `viaDataCatalog`
    /// shares it through the AWS Glue Data Catalog instead.
    case account(String, viaDataCatalog: Bool = false)

    /// `NAMESPACE '…'`, `ACCOUNT '…'`, `ACCOUNT '…' VIA DATA CATALOG`.
    public var clause: String {
        switch self {
        case .namespace(let guid): "NAMESPACE " + RedshiftLiterals.string(guid.trimmingCharacters(in: .whitespaces))
        case .account(let account, let viaDataCatalog):
            "ACCOUNT " + RedshiftLiterals.string(account.trimmingCharacters(in: .whitespaces)) + (viaDataCatalog ? " VIA DATA CATALOG" : "")
        }
    }

    /// What the review calls it: "namespace 13b8…", "AWS account 123456789012".
    public var description: String {
        switch self {
        case .namespace(let guid): "namespace \(guid.trimmingCharacters(in: .whitespaces))"
        case .account(let account, let viaDataCatalog):
            "AWS account \(account.trimmingCharacters(in: .whitespaces))" + (viaDataCatalog ? " through the AWS Glue Data Catalog" : "")
        }
    }

    /// Why it can't be granted to, in a sentence; nil when it can.
    public var problem: String? {
        switch self {
        case .namespace(let guid):
            let text = guid.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { return "Type the consumer namespace’s GUID." }
            return RedshiftSharingARN.isNamespace(text) ? nil : "“\(text)” isn’t a namespace’s GUID: 13b8833d-17c6-4f16-8fe4-1a018f5ed00d, for one."
        case .account(let account, _):
            let text = account.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { return "Type the consumer’s AWS account number." }
            return RedshiftSharingARN.isAccount(text) ? nil : "An AWS account number is 12 digits."
        }
    }
}

/// Something a datashare shares (`ALTER DATASHARE … ADD`, dg/r_ALTER_DATASHARE.html), or a stored procedure, which is
/// granted to it (`GRANT EXECUTE ON PROCEDURE … TO DATASHARE`).
public enum RedshiftDatashareObject: Hashable, Sendable {
    /// A schema: shared before the objects in it, and sharing none of them by itself.
    case schema(String)
    /// A table, a view, a late-binding view or a materialized view.
    case table(schema: String, name: String)
    /// A SQL function, with its arguments' types (`integer, varchar`).
    case function(schema: String, name: String, arguments: String)
    /// A stored procedure, with its arguments' types.
    case procedure(schema: String, name: String, arguments: String)
    /// Every table and view in a schema now (not those made later: see INCLUDENEW).
    case allTables(schema: String)
    /// Every SQL function in a schema now.
    case allFunctions(schema: String)

    /// The schema it's in, or is.
    public var schema: String {
        switch self {
        case .schema(let schema), .table(let schema, _), .function(let schema, _, _), .procedure(let schema, _, _), .allTables(let schema),
             .allFunctions(let schema):
            schema
        }
    }

    /// What the review calls it: "schema public", "table public.sales", "every table in schema public".
    public var description: String {
        switch self {
        case .schema(let schema): "schema \(schema)"
        case .table(let schema, let name): "table \(schema).\(name)"
        case .function(let schema, let name, let arguments): "function \(schema).\(name)(\(arguments))"
        case .procedure(let schema, let name, let arguments): "procedure \(schema).\(name)(\(arguments))"
        case .allTables(let schema): "every table and view in schema \(schema)"
        case .allFunctions(let schema): "every function in schema \(schema)"
        }
    }

    /// ALTER DATASHARE's words for its kind, and for it: (`TABLE`, `public.sales`). Nil for a procedure, which is
    /// granted rather than added.
    func alterParts(dialect: RedshiftDialect) -> (keyword: String, item: String)? {
        let quoted = { (name: String) in RedshiftSharingNames.quoted(name, dialect: dialect) }
        return switch self {
        case .schema(let schema): ("SCHEMA", quoted(schema))
        case .table(let schema, let name): ("TABLE", quoted(schema) + "." + quoted(name))
        case .function(let schema, let name, let arguments): ("FUNCTION", quoted(schema) + "." + quoted(name) + "(" + Self.argumentList(arguments) + ")")
        case .allTables(let schema): ("ALL TABLES IN SCHEMA", quoted(schema))
        case .allFunctions(let schema): ("ALL FUNCTIONS IN SCHEMA", quoted(schema))
        case .procedure: nil
        }
    }

    /// The order statements add kinds in: a schema before what's in it.
    var addOrder: Int {
        switch self {
        case .schema: 0
        case .table: 1
        case .function: 2
        case .allTables: 3
        case .allFunctions: 4
        case .procedure: 5
        }
    }

    /// Arguments' types as SQL writes them: `integer, character varying`.
    static func argumentList(_ text: String) -> String {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// Why it can't be shared, in a sentence; nil when it can.
    public var problem: String? {
        if schema.trimmingCharacters(in: .whitespaces).isEmpty { return "Choose the schema of what’s shared." }
        switch self {
        case .table(_, let name), .function(_, let name, _), .procedure(_, let name, _):
            if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Choose what’s shared." }
        default:
            break
        }
        switch self {
        case .function(_, let name, let arguments), .procedure(_, let name, let arguments):
            for argument in arguments.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !argument.isEmpty {
                if let problem = RedshiftExternalTables.typeProblem(argument, column: name) {
                    return problem.replacingOccurrences(of: "Column \(name)’s type", with: "An argument’s type")
                }
            }
        default:
            break
        }
        return nil
    }
}

// MARK: Reading

/// A datashare, outbound (this namespace shares it) or inbound (another one shares it with this one), as SVV_DATASHARES
/// and SHOW DATASHARES give it (dg/r_SVV_DATASHARES.html, dg/r_SHOW_DATASHARES.html).
public struct RedshiftDatashareInfo: Hashable, Sendable, Identifiable {
    /// Which way it's shared.
    public enum Direction: String, Hashable, Sendable {
        /// This namespace shares it with others.
        case outbound
        /// Another namespace shares it with this one.
        case inbound
    }

    public var name: String
    public var direction: Direction
    /// The user ID of its owner (an outbound datashare's).
    public var ownerID: Int?
    /// The database it shares from (an outbound datashare's).
    public var sourceDatabase: String
    /// The database made from it here (an inbound datashare's); "" when none has been made.
    public var consumerDatabase: String
    /// When it was made, as Redshift writes it.
    public var created: String
    /// Consumers whose clusters are publicly accessible can use it.
    public var isPubliclyAccessible: Bool
    public var producerAccount: String
    public var producerNamespace: String
    /// What manages it: "ADX" for AWS Data Exchange; "" for Redshift.
    public var managedBy: String

    public var id: String { direction.rawValue + ":" + producerNamespace + ":" + name }

    public init(name: String, direction: Direction, ownerID: Int? = nil, sourceDatabase: String = "", consumerDatabase: String = "", created: String = "",
                isPubliclyAccessible: Bool = false, producerAccount: String = "", producerNamespace: String = "", managedBy: String = "") {
        self.name = name
        self.direction = direction
        self.ownerID = ownerID
        self.sourceDatabase = sourceDatabase
        self.consumerDatabase = consumerDatabase
        self.created = created
        self.isPubliclyAccessible = isPubliclyAccessible
        self.producerAccount = producerAccount
        self.producerNamespace = producerNamespace
        self.managedBy = managedBy
    }

    /// AWS Data Exchange manages it: changing it asks for a one-time session value Redshift gives in its error.
    public var isManagedByDataExchange: Bool { managedBy.uppercased() == "ADX" }
}

/// Something a datashare shares, as SVV_DATASHARE_OBJECTS and DESC DATASHARE give it (dg/r_SVV_DATASHARE_OBJECTS.html,
/// dg/r_DESC_DATASHARE.html).
public struct RedshiftDatashareObjectInfo: Hashable, Sendable, Identifiable {
    /// What kind of object it is.
    public enum Kind: String, Hashable, Sendable {
        case schema, table, view, lateBindingView, materializedView, function, procedure, other

        /// The kind Redshift's words name: "table", "late binding view", "TABLE"…
        public init(type: String) {
            switch type.trimmingCharacters(in: .whitespaces).lowercased() {
            case "schema": self = .schema
            case "table": self = .table
            case "view": self = .view
            case "late binding view", "late-binding view": self = .lateBindingView
            case "materialized view": self = .materializedView
            case "function": self = .function
            case "procedure", "stored procedure": self = .procedure
            default: self = .other
            }
        }
    }

    public var shareName: String
    public var direction: RedshiftDatashareInfo.Direction?
    /// Its type in Redshift's words.
    public var type: String
    /// Its name, with its schema's (`public.sales`), and a function's arguments when Redshift gives them.
    public var name: String
    public var producerAccount: String
    public var producerNamespace: String
    /// For a schema: objects made in it from now on are shared too (INCLUDENEW).
    public var includesNew: Bool

    public var id: String { type.lowercased() + ":" + name }

    public init(shareName: String, direction: RedshiftDatashareInfo.Direction? = nil, type: String, name: String, producerAccount: String = "",
                producerNamespace: String = "", includesNew: Bool = false) {
        self.shareName = shareName
        self.direction = direction
        self.type = type
        self.name = name
        self.producerAccount = producerAccount
        self.producerNamespace = producerNamespace
        self.includesNew = includesNew
    }

    public var kind: Kind { Kind(type: type) }

    /// The schema it's in, or is.
    public var schema: String {
        kind == .schema ? name : Self.split(name).schema
    }

    /// It as ALTER DATASHARE names it, to remove it; nil for a function whose arguments Redshift didn't give, or a kind
    /// PuggleDB doesn't know.
    public var object: RedshiftDatashareObject? {
        switch kind {
        case .schema:
            return .schema(name)
        case .table, .view, .lateBindingView, .materializedView:
            let parts = Self.split(name)
            return parts.schema.isEmpty ? nil : .table(schema: parts.schema, name: parts.name)
        case .function, .procedure:
            let parts = Self.split(name)
            guard let open = parts.name.firstIndex(of: "("), parts.name.hasSuffix(")"), !parts.schema.isEmpty else { return nil }
            let routine = String(parts.name[..<open]), arguments = String(parts.name[parts.name.index(after: open)..<parts.name.index(before: parts.name.endIndex)])
            return kind == .function ? .function(schema: parts.schema, name: routine, arguments: arguments)
                : .procedure(schema: parts.schema, name: routine, arguments: arguments)
        case .other:
            return nil
        }
    }

    /// `schema.name` split at its first dot outside double quotes, the quotes taken off.
    static func split(_ text: String) -> (schema: String, name: String) {
        var quoted = false
        for index in text.indices {
            let character = text[index]
            if character == "\"" { quoted.toggle() }
            if character == ".", !quoted {
                return (unquoted(String(text[..<index])), unquoted(String(text[text.index(after: index)...])))
            }
            if character == "(", !quoted { break }
        }
        return ("", unquoted(text))
    }

    /// A name without the double quotes it starts in, doubled quotes read, and whatever follows them kept (a function's
    /// arguments).
    private static func unquoted(_ name: String) -> String {
        guard name.hasPrefix("\"") else { return name }
        var inner = ""
        var index = name.index(after: name.startIndex)
        while index < name.endIndex {
            let character = name[index]
            index = name.index(after: index)
            if character == "\"" {
                guard index < name.endIndex, name[index] == "\"" else { return inner + name[index...] }
                index = name.index(after: index)
            }
            inner.append(character)
        }
        return name
    }
}

/// A consumer a datashare is granted to, as SVV_DATASHARE_CONSUMERS gives it (dg/r_SVV_DATASHARE_CONSUMERS.html).
public struct RedshiftDatashareConsumerInfo: Hashable, Sendable, Identifiable {
    public var shareName: String
    public var account: String
    public var namespace: String
    /// When it was granted, as Redshift writes it.
    public var shareDate: String

    public var id: String { shareName + ":" + account + ":" + namespace }

    public init(shareName: String, account: String = "", namespace: String = "", shareDate: String = "") {
        self.shareName = shareName
        self.account = account
        self.namespace = namespace
        self.shareDate = shareDate
    }

    /// The consumer to revoke from: the account when it's another one than the producer's, else the namespace.
    public func consumer(producerAccount: String) -> RedshiftDatashareConsumer {
        let isOtherAccount = !account.isEmpty && !producerAccount.isEmpty && account != producerAccount
        return isOtherAccount || namespace.isEmpty || namespace == "*" ? .account(account) : .namespace(namespace)
    }
}

// MARK: Statements and reads

/// Datashares on both sides: making, filling, granting and dropping them (the producer), and making a database from one
/// (a consumer), each with what it shares and with whom; and reading them.
public enum RedshiftDatashares {
    /// What every change to a datashare AWS Data Exchange manages says.
    public static let dataExchangeNote = "AWS Data Exchange manages this datashare: Redshift asks for a one-time session value before it changes, and turning off public access can breach the data product’s terms."

    /// Why a typed datashare name can't be used, in a sentence; nil when it can.
    public static func nameProblem(_ name: String) -> String? {
        RedshiftSharingNames.problem(name, naming: "the datashare")
    }

    /// Who a change shares with, for the review: "its consumers: namespace …" or "no one yet".
    static func audience(_ consumers: [RedshiftDatashareConsumer]) -> String {
        consumers.isEmpty ? "no one yet: nothing is shared until a consumer is granted the datashare"
            : "its consumers: " + consumers.map(\.description).joined(separator: ", ")
    }

    /// CREATE DATASHARE, then what it shares and who it's granted to: one change, run together. `database` is the
    /// database it shares from (the connection's).
    public static func create(_ typedName: String, publiclyAccessible: Bool = false, objects: [RedshiftDatashareObject] = [],
                              consumers: [RedshiftDatashareConsumer] = [], database: String, dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        let name = RedshiftSharingNames.newName(typedName, dialect: dialect)
        var change = RedshiftSharingChange(statements: ["CREATE DATASHARE " + RedshiftSharingNames.quoted(name, dialect: dialect)
                                               + (publiclyAccessible ? " SET PUBLICACCESSIBLE = TRUE" : "")],
                                           notes: ["Makes datashare \(name), sharing from database \(database)."
                                                   + (publiclyAccessible ? " Consumers whose clusters are publicly accessible can use it too." : "")])
        if !objects.isEmpty {
            let added = add(objects, to: name, sharedSchemas: [], consumers: consumers, dialect: dialect)
            change.statements += added.statements
            change.notes += added.notes
        }
        for consumer in consumers {
            let granted = grantUsage(on: name, to: consumer, dialect: dialect)
            change.statements += granted.statements
            change.notes += granted.notes
        }
        return change
    }

    /// ALTER DATASHARE … ADD for each kind of object, a schema first when what's added is in one the datashare doesn't
    /// share yet (`sharedSchemas`), and GRANT EXECUTE … TO DATASHARE for stored procedures. `consumers` are those it's
    /// granted to, for the review.
    public static func add(_ objects: [RedshiftDatashareObject], to share: String, sharedSchemas: Set<String>,
                           consumers: [RedshiftDatashareConsumer] = [], dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        var all = objects
        let named = Set(objects.compactMap { object -> String? in
            guard case .schema(let schema) = object else { return nil }
            return schema
        })
        var needed: [String] = []
        for object in objects where !sharedSchemas.contains(object.schema) && !named.contains(object.schema) && !needed.contains(object.schema) {
            needed.append(object.schema)
        }
        all = needed.map { .schema($0) } + all
        let shareName = RedshiftSharingNames.quoted(share, dialect: dialect)
        var change = RedshiftSharingChange(statements: [])
        let audience = audience(consumers)
        for group in grouped(inAddOrder(all), dialect: dialect) {
            change.statements.append("ALTER DATASHARE " + shareName + " ADD " + group.keyword + " " + group.items.joined(separator: ", "))
            change.notes.append("Shares " + group.objects.map(\.description).joined(separator: ", ") + " with \(audience).")
        }
        for case .procedure(let schema, let name, let arguments) in all {
            change.statements.append("GRANT EXECUTE ON PROCEDURE " + RedshiftSharingNames.qualified(schema: schema, name: name, dialect: dialect)
                                     + "(" + RedshiftDatashareObject.argumentList(arguments) + ") TO DATASHARE " + shareName)
            change.notes.append("Shares procedure \(schema).\(name)(\(RedshiftDatashareObject.argumentList(arguments))) with \(audience).")
        }
        if !needed.isEmpty {
            change.notes.append((needed.count == 1 ? "Schema \(needed[0]) is" : "Schemas \(needed.joined(separator: ", ")) are")
                                + " shared first: a datashare shares a schema before what’s in it.")
        }
        // A schema added with nothing in it: its tables, views and functions aren't shared by that alone.
        let bare = named.filter { schema in
            !objects.contains { object in
                if case .schema = object { return false }
                return object.schema == schema
            }
        }
        if !bare.isEmpty {
            change.notes.append("Sharing a schema shares nothing in it by itself: add its tables, views and functions too.")
        }
        return change
    }

    /// ALTER DATASHARE … REMOVE for each kind of object, and REVOKE EXECUTE … FROM DATASHARE for stored procedures. A schema
    /// removed takes what the datashare shares in it first (`shared`). Consumers lose what's removed at once.
    public static func remove(_ objects: [RedshiftDatashareObject], from share: String, shared: [RedshiftDatashareObjectInfo] = [],
                              dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        var all = objects
        for case .schema(let schema) in objects {
            for info in shared where info.kind != .schema && info.schema == schema {
                if let object = info.object, !all.contains(object) { all.append(object) }
            }
        }
        let shareName = RedshiftSharingNames.quoted(share, dialect: dialect)
        var change = RedshiftSharingChange(statements: [], isDestructive: true)
        for case .procedure(let schema, let name, let arguments) in all {
            change.statements.append("REVOKE EXECUTE ON PROCEDURE " + RedshiftSharingNames.qualified(schema: schema, name: name, dialect: dialect)
                                     + "(" + RedshiftDatashareObject.argumentList(arguments) + ") FROM DATASHARE " + shareName)
            change.notes.append("Stops sharing procedure \(schema).\(name)(\(RedshiftDatashareObject.argumentList(arguments))).")
        }
        for group in grouped(inAddOrder(all, reversed: true), dialect: dialect) {
            change.statements.append("ALTER DATASHARE " + shareName + " REMOVE " + group.keyword + " " + group.items.joined(separator: ", "))
            change.notes.append("Stops sharing " + group.objects.map(\.description).joined(separator: ", ") + ".")
        }
        change.notes.append("Consumers lose what’s removed at once.")
        return change
    }

    /// Objects sorted by kind in the order they're added (schemas first), or removed (`reversed`), each kind in the order
    /// given.
    private static func inAddOrder(_ objects: [RedshiftDatashareObject], reversed: Bool = false) -> [RedshiftDatashareObject] {
        objects.enumerated().sorted { lhs, rhs in
            guard lhs.element.addOrder != rhs.element.addOrder else { return lhs.offset < rhs.offset }
            return reversed ? lhs.element.addOrder > rhs.element.addOrder : lhs.element.addOrder < rhs.element.addOrder
        }.map(\.element)
    }

    /// Objects of one kind in a row, as one ALTER DATASHARE writes them: (`TABLE`, [`public.a`, `public.b`]).
    private static func grouped(_ objects: [RedshiftDatashareObject], dialect: RedshiftDialect)
        -> [(keyword: String, items: [String], objects: [RedshiftDatashareObject])] {
        var groups: [(keyword: String, items: [String], objects: [RedshiftDatashareObject])] = []
        for object in objects {
            guard let parts = object.alterParts(dialect: dialect) else { continue }
            if let last = groups.indices.last, groups[last].keyword == parts.keyword {
                groups[last].items.append(parts.item)
                groups[last].objects.append(object)
            } else {
                groups.append((parts.keyword, [parts.item], [object]))
            }
        }
        return groups
    }

    /// ALTER DATASHARE … SET PUBLICACCESSIBLE.
    public static func setPubliclyAccessible(_ isOn: Bool, share: String, dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        RedshiftSharingChange(statements: ["ALTER DATASHARE " + RedshiftSharingNames.quoted(share, dialect: dialect) + " SET PUBLICACCESSIBLE = " + (isOn ? "TRUE" : "FALSE")],
                              notes: [isOn ? "Consumers whose clusters are publicly accessible can use \(share) too."
                                  : "Consumers whose clusters are publicly accessible lose \(share) at once."],
                              isDestructive: !isOn)
    }

    /// ALTER DATASHARE … SET INCLUDENEW … FOR SCHEMA, which only a superuser can change.
    public static func setIncludeNew(_ isOn: Bool, schema: String, share: String, dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        RedshiftSharingChange(statements: ["ALTER DATASHARE " + RedshiftSharingNames.quoted(share, dialect: dialect) + " SET INCLUDENEW = " + (isOn ? "TRUE" : "FALSE")
                                  + " FOR SCHEMA " + RedshiftSharingNames.quoted(schema, dialect: dialect)],
                              notes: [isOn ? "Tables, views and SQL functions made in schema \(schema) from now on are shared by \(share) too; those there now aren’t added by this."
                                  : "Objects made in schema \(schema) from now on aren’t shared by \(share). What it shares now stays shared.",
                                      "Only a superuser can change this."])
    }

    /// GRANT USAGE ON DATASHARE to one consumer (a statement grants to one consumer at most, dg/r_GRANT.html).
    public static func grantUsage(on share: String, to consumer: RedshiftDatashareConsumer, dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        let notes: [String]
        switch consumer {
        case .namespace:
            notes = ["Lets \(consumer.description) make a database from \(share) and read everything it shares."]
        case .account:
            notes = ["Offers \(share) to \(consumer.description), and everything it shares.",
                     "An administrator of this AWS account authorizes it in the AWS console, and one of that account associates it with its namespaces, before it can be used. Both clusters must be encrypted."]
        }
        return RedshiftSharingChange(statements: ["GRANT USAGE ON DATASHARE " + RedshiftSharingNames.quoted(share, dialect: dialect) + " TO " + consumer.clause], notes: notes)
    }

    /// REVOKE USAGE ON DATASHARE from each consumer, a statement each.
    public static func revokeUsage(on share: String, from consumers: [RedshiftDatashareConsumer], dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        RedshiftSharingChange(statements: consumers.map { "REVOKE USAGE ON DATASHARE " + RedshiftSharingNames.quoted(share, dialect: dialect) + " FROM " + $0.clause },
                              notes: consumers.map { "\($0.description.prefix(1).uppercased() + $0.description.dropFirst()) loses \(share) at once: databases made from it there stop reading." },
                              isDestructive: true)
    }

    /// DROP DATASHARE: every consumer loses it at once, and it can't be undone (dg/r_DROP_DATASHARE.html).
    public static func drop(_ share: String, dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        RedshiftSharingChange(statements: ["DROP DATASHARE " + RedshiftSharingNames.quoted(share, dialect: dialect)],
                              notes: ["Drops datashare \(share): every consumer loses it at once, and databases made from it stop reading. This can’t be undone."],
                              isDestructive: true)
    }

    /// Why a database can't be made from a datashare as given, in a sentence; nil when it can.
    public static func databaseProblem(_ typedName: String, producerNamespace: String, producerAccount: String) -> String? {
        if let problem = RedshiftSharingNames.problem(typedName, naming: "the database") { return problem }
        if let problem = RedshiftDatashareConsumer.namespace(producerNamespace).problem {
            return problem.replacingOccurrences(of: "consumer namespace", with: "producer namespace")
        }
        let account = producerAccount.trimmingCharacters(in: .whitespaces)
        if !account.isEmpty, !RedshiftSharingARN.isAccount(account) { return "The producer’s AWS account number is 12 digits." }
        return nil
    }

    /// CREATE DATABASE … FROM DATASHARE: a database that reads what another namespace shares with this one, run on its
    /// own (dg/r_CREATE_DATABASE.html). `producerAccount` is "" for a datashare from this account. `withPermissions`:
    /// users need permission on each object, not only USAGE on the database.
    public static func createDatabase(_ typedName: String, from share: String, producerNamespace: String, producerAccount: String = "",
                                      withPermissions: Bool = false, dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        let name = RedshiftSharingNames.newName(typedName, dialect: dialect)
        let account = producerAccount.trimmingCharacters(in: .whitespaces), namespace = producerNamespace.trimmingCharacters(in: .whitespaces)
        let sql = "CREATE DATABASE " + RedshiftSharingNames.quoted(name, dialect: dialect) + (withPermissions ? " WITH PERMISSIONS" : "")
            + " FROM DATASHARE " + RedshiftSharingNames.quoted(share, dialect: dialect) + " OF "
            + (account.isEmpty ? "" : "ACCOUNT " + RedshiftLiterals.string(account) + " ") + "NAMESPACE " + RedshiftLiterals.string(namespace)
        var notes = ["Makes database \(name) from datashare \(share) of namespace \(namespace)" + (account.isEmpty ? "" : " in AWS account \(account)")
                     + ". It reads the producer’s data as it is now, and changes it only if the datashare allows writes.",
                     withPermissions ? "Users and roles need USAGE on \(name) and permission on each object in it to read them."
                         : "Anyone granted USAGE on \(name) reads everything in it.",
                     "Grant USAGE on \(name) to the users and roles that should read it."]
        if !account.isEmpty { notes.append("A datashare from another AWS account is associated with this namespace in the AWS console first.") }
        notes.append("Runs on its own: Redshift doesn’t make databases inside a transaction.")
        return RedshiftSharingChange(statements: [sql], runsAlone: true, notes: notes)
    }

    // MARK: Reading

    /// This namespace's GUID, which producers grant datashares to (dg/r_CURRENT_NAMESPACE.html).
    public static let namespaceSQL = "SELECT current_namespace"

    /// Every datashare the user may see, outbound and inbound: superusers, the owners, and those with ALTER or USAGE on
    /// one see it.
    public static let listSQL = "SELECT * FROM svv_datashares ORDER BY share_name"

    /// SHOW DATASHARES, with LIKE's pattern when one is given (LIKE is case-sensitive there).
    public static func showSQL(like pattern: String? = nil) -> String {
        guard let pattern, !pattern.isEmpty else { return "SHOW DATASHARES" }
        return "SHOW DATASHARES LIKE " + RedshiftLiterals.string(pattern)
    }

    /// What a datashare shares, as SVV_DATASHARE_OBJECTS gives it.
    public static func objectsSQL(share: String) -> String {
        "SELECT * FROM svv_datashare_objects WHERE share_name = " + RedshiftLiterals.string(share)
    }

    /// DESC DATASHARE: what a datashare shares. An inbound one is named with its producer (only a superuser may describe
    /// one).
    public static func describeSQL(_ share: RedshiftDatashareInfo, dialect: RedshiftDialect = RedshiftDialect()) -> String {
        var sql = "DESC DATASHARE " + RedshiftSharingNames.quoted(share.name, dialect: dialect)
        if share.direction == .inbound, !share.producerNamespace.isEmpty {
            sql += " OF " + (share.producerAccount.isEmpty ? "" : "ACCOUNT " + RedshiftLiterals.string(share.producerAccount) + " ")
                + "NAMESPACE " + RedshiftLiterals.string(share.producerNamespace)
        }
        return sql
    }

    /// Who an outbound datashare is granted to.
    public static func consumersSQL(share: String) -> String {
        "SELECT * FROM svv_datashare_consumers WHERE share_name = " + RedshiftLiterals.string(share) + " ORDER BY share_date"
    }

    /// The users' names by ID, for the owners the views give as numbers. pg_user is read on its own: the leader node
    /// alone has it.
    public static let usersSQL = "SELECT usesysid, usename FROM pg_user"

    /// The GUID `SELECT current_namespace` returned; "" when it returned none.
    public static func namespace(from result: RelationalResult) -> String {
        (result.rows.first?.first ?? nil)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// SVV_DATASHARES's or SHOW DATASHARES's rows: outbound ones first, each way in name order.
    public static func datashares(from result: RelationalResult) -> [RedshiftDatashareInfo] {
        RedshiftSharingRow.rows(of: result).compactMap { row -> RedshiftDatashareInfo? in
            let name = row.text("share_name")
            guard !name.isEmpty else { return nil }
            return RedshiftDatashareInfo(name: name, direction: row.text("share_type").uppercased() == "INBOUND" ? .inbound : .outbound,
                                         ownerID: row.int("share_owner"), sourceDatabase: row.text("source_database"),
                                         consumerDatabase: row.text("consumer_database"), created: row.text("createdate"),
                                         isPubliclyAccessible: row.flag("is_publicaccessible"), producerAccount: row.text("producer_account"),
                                         producerNamespace: row.text("producer_namespace"), managedBy: row.text("managed_by"))
        }.sorted { lhs, rhs in
            lhs.direction != rhs.direction ? lhs.direction == .outbound : RedshiftSharingNames.precedes(lhs.name, rhs.name)
        }
    }

    /// SVV_DATASHARE_OBJECTS's or DESC DATASHARE's rows for one datashare: schemas first, then the rest in name order. An
    /// inbound datashare's rows are those of its producer.
    public static func objects(from result: RelationalResult, of share: RedshiftDatashareInfo? = nil) -> [RedshiftDatashareObjectInfo] {
        RedshiftSharingRow.rows(of: result).compactMap { row -> RedshiftDatashareObjectInfo? in
            let name = row.text("object_name"), type = row.text("share_type").uppercased()
            guard !name.isEmpty else { return nil }
            let direction: RedshiftDatashareInfo.Direction? = type == "INBOUND" ? .inbound : type == "OUTBOUND" ? .outbound : nil
            let info = RedshiftDatashareObjectInfo(shareName: row.text("share_name"), direction: direction, type: row.text("object_type"), name: name,
                                                   producerAccount: row.text("producer_account"), producerNamespace: row.text("producer_namespace"),
                                                   includesNew: row.flag("include_new"))
            if let share {
                if !info.shareName.isEmpty, !RedshiftSharingNames.same(info.shareName, share.name) { return nil }
                if let direction, direction != share.direction { return nil }
                if share.direction == .inbound, !share.producerNamespace.isEmpty, !info.producerNamespace.isEmpty,
                   info.producerNamespace.caseInsensitiveCompare(share.producerNamespace) != .orderedSame { return nil }
            }
            return info
        }.sorted { lhs, rhs in
            (lhs.kind == .schema) != (rhs.kind == .schema) ? lhs.kind == .schema : RedshiftSharingNames.precedes(lhs.name, rhs.name)
        }
    }

    /// SVV_DATASHARE_CONSUMERS's rows, in the order they were granted.
    public static func consumers(from result: RelationalResult) -> [RedshiftDatashareConsumerInfo] {
        RedshiftSharingRow.rows(of: result).compactMap { row in
            let share = row.text("share_name")
            guard !share.isEmpty else { return nil }
            return RedshiftDatashareConsumerInfo(shareName: share, account: row.text("consumer_account"), namespace: row.text("consumer_namespace"),
                                                 shareDate: row.text("share_date"))
        }
    }

    /// pg_user's rows: each user's name by ID.
    public static func userNames(from result: RelationalResult) -> [Int: String] {
        var names: [Int: String] = [:]
        for row in RedshiftSharingRow.rows(of: result) {
            if let id = row.int("usesysid") { names[id] = row.text("usename") }
        }
        return names
    }
}
