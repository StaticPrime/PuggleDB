import PuggleDBKit

/// SQL Server’s dialect reads the filter bar back into a table tab’s builder itself (`SQLServerDialect.reading`), so IS
/// TRUE stays IS TRUE though the text says `= 1`, and a custom row that says what a condition says stays a condition.
extension SQLServerDialect: RelationalTableBuilderReading {}
