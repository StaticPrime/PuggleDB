extension RedshiftStandInSetupSQL {
    /// GEOMETRY and GEOGRAPHY constructors.
    static let spatial = Part(name: "spatial", sql: #"""
    SELECT 1;
    """#)
}
