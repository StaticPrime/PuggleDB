import Foundation

/// Redshift's catalog and explorer for the shared code (rs-catalog).
extension RedshiftDialect {
    /// The catalog reader: SHOW first, then Redshift's SVV_ views and `pg_catalog`.
    public var catalog: any RelationalCatalogReader { RedshiftCatalogReader() }

    /// The explorer's tree.
    public var explorer: any RelationalExplorerTree { RedshiftExplorerTree() }
}
