import Foundation

/// MySQL’s SQL that makes and changes objects (the structure tab and the create, alter and drop forms), with
/// `ALGORITHM=INSTANT` where the server can, and scripts them: Script As (from `SHOW CREATE …`), Generate Scripts and
/// dependencies.
extension MySQLDialect {
    public var ddlOptions: RelationalDDLOptions {
        fatalError("MySQLDialect.ddlOptions isn't built yet")
    }

    public func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], comment: String) -> [String] {
        fatalError("MySQLDialect.createTable isn't built yet")
    }

    public func addColumn(_ column: RelationalColumnDraft, to object: RelationalObjectRef) -> [String] {
        fatalError("MySQLDialect.addColumn isn't built yet")
    }

    public func alterColumn(_ column: RelationalColumnInfo, to edit: RelationalColumnDraft, in details: RelationalTableDetails) -> [String] {
        fatalError("MySQLDialect.alterColumn isn't built yet")
    }

    public func dropColumn(_ name: String, from object: RelationalObjectRef, cascade: Bool) -> [String] {
        fatalError("MySQLDialect.dropColumn isn't built yet")
    }

    public func createIndex(_ index: RelationalIndexDraft, on object: RelationalObjectRef) -> [String] {
        fatalError("MySQLDialect.createIndex isn't built yet")
    }

    public func addConstraint(_ constraint: RelationalConstraintDraft, to object: RelationalObjectRef) -> [String] {
        fatalError("MySQLDialect.addConstraint isn't built yet")
    }

    public func drop(_ item: RelationalDropTarget, cascade: Bool) -> [String] {
        fatalError("MySQLDialect.drop isn't built yet")
    }

    public func rename(_ object: RelationalObjectRef, kind: RelationalObjectKind, to name: String) -> [String] {
        fatalError("MySQLDialect.rename isn't built yet")
    }

    public func truncate(_ objects: [RelationalObjectRef], options: Set<String>) -> [String] {
        fatalError("MySQLDialect.truncate isn't built yet")
    }

    public func setComment(_ text: String, on target: RelationalDefinitionTarget) -> [String] {
        fatalError("MySQLDialect.setComment isn't built yet")
    }

    public func createSchema(_ name: String, owner: String) -> [String] {
        fatalError("MySQLDialect.createSchema isn't built yet")
    }

    public func createDatabase(_ name: String, options: [String: String]) -> [String] {
        fatalError("MySQLDialect.createDatabase isn't built yet")
    }

    public func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) -> RelationalChangePlan {
        fatalError("MySQLDialect.plan(_:for:) isn't built yet")
    }

    // MARK: Scripting

    public func scriptKinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] {
        fatalError("MySQLDialect.scriptKinds isn't built yet")
    }

    public func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions,
                       session: any RelationalSession) async throws -> String {
        fatalError("MySQLDialect.script isn't built yet")
    }

    public func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String {
        fatalError("MySQLDialect.scriptObjects isn't built yet")
    }

    public func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        fatalError("MySQLDialect.dependencies isn't built yet")
    }
}
