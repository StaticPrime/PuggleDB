import Foundation

/// T-SQL that makes and changes objects (the structure tab and the create, alter and drop forms), and scripts them:
/// Script As, Generate Scripts and dependencies.
extension SQLServerDialect {
    public var ddlOptions: RelationalDDLOptions {
        fatalError("SQLServerDialect.ddlOptions isn't built yet")
    }

    public func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], comment: String) -> [String] {
        fatalError("SQLServerDialect.createTable isn't built yet")
    }

    public func addColumn(_ column: RelationalColumnDraft, to object: RelationalObjectRef) -> [String] {
        fatalError("SQLServerDialect.addColumn isn't built yet")
    }

    public func alterColumn(_ column: RelationalColumnInfo, to edit: RelationalColumnDraft, in details: RelationalTableDetails) -> [String] {
        fatalError("SQLServerDialect.alterColumn isn't built yet")
    }

    public func dropColumn(_ name: String, from object: RelationalObjectRef, cascade: Bool) -> [String] {
        fatalError("SQLServerDialect.dropColumn isn't built yet")
    }

    public func createIndex(_ index: RelationalIndexDraft, on object: RelationalObjectRef) -> [String] {
        fatalError("SQLServerDialect.createIndex isn't built yet")
    }

    public func addConstraint(_ constraint: RelationalConstraintDraft, to object: RelationalObjectRef) -> [String] {
        fatalError("SQLServerDialect.addConstraint isn't built yet")
    }

    public func drop(_ item: RelationalDropTarget, cascade: Bool) -> [String] {
        fatalError("SQLServerDialect.drop isn't built yet")
    }

    public func rename(_ object: RelationalObjectRef, kind: RelationalObjectKind, to name: String) -> [String] {
        fatalError("SQLServerDialect.rename isn't built yet")
    }

    public func truncate(_ objects: [RelationalObjectRef], options: Set<String>) -> [String] {
        fatalError("SQLServerDialect.truncate isn't built yet")
    }

    public func setComment(_ text: String, on target: RelationalDefinitionTarget) -> [String] {
        fatalError("SQLServerDialect.setComment isn't built yet")
    }

    public func createSchema(_ name: String, owner: String) -> [String] {
        fatalError("SQLServerDialect.createSchema isn't built yet")
    }

    public func createDatabase(_ name: String, options: [String: String]) -> [String] {
        fatalError("SQLServerDialect.createDatabase isn't built yet")
    }

    public func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) -> RelationalChangePlan {
        fatalError("SQLServerDialect.plan(_:for:) isn't built yet")
    }

    // MARK: Scripting

    public func scriptKinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] {
        fatalError("SQLServerDialect.scriptKinds isn't built yet")
    }

    public func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions,
                       session: any RelationalSession) async throws -> String {
        fatalError("SQLServerDialect.script isn't built yet")
    }

    public func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String {
        fatalError("SQLServerDialect.scriptObjects isn't built yet")
    }

    public func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        fatalError("SQLServerDialect.dependencies isn't built yet")
    }
}
