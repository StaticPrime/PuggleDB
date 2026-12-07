import Foundation

/// Script As, Generate Scripts and dependencies for Amazon Redshift (`RedshiftScripter`).
extension RedshiftDialect {
    public func scriptKinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] { RedshiftScripter.kinds(for: target) }

    public func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions,
                       session: any RelationalSession) async throws -> String {
        try await RedshiftScripter(dialect: self, session: session).script(kind, for: target, options: options)
    }

    /// Generate Scripts in dependency order (see `RedshiftScripter`), gathered.
    public func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String {
        let script = RedshiftScriptText()
        try await scriptObjects(targets, options: options, session: session, progress: progress) { await script.append($0) }
        return await script.text
    }

    /// Generate Scripts in dependency order, handed over a piece at a time: a table's rows a batch of INSERTs at a time,
    /// so a dump of a big database never sits in memory whole.
    public func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                              progress: @escaping @Sendable (TransferProgress) -> Void, write: @escaping @Sendable (String) async throws -> Void) async throws {
        try await RedshiftScripter(dialect: self, session: session).scriptObjects(targets, options: options, progress: progress, write: write)
    }

    /// What an object uses and what uses it, from the catalog's dependency records.
    public func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        try await RedshiftScripter(dialect: self, session: session).dependencies(of: target)
    }
}

/// A script gathered from its pieces.
private actor RedshiftScriptText {
    var text = ""

    func append(_ piece: String) {
        text += piece
    }
}
