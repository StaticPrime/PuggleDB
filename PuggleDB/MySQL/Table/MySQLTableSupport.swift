import PuggleDBKit

/// MySQL's dialect reads the filter bar's WHERE and ORDER BY back into a table tab's builder itself
/// (`MySQLDialect.reading`), under the session's `sql_mode`, keeping the builder's rows where the text still says the
/// same thing: IS TRUE stays IS TRUE, a JSON condition stays one, and a value typed as `5` stays a value.
extension MySQLDialect: RelationalTableBuilderReading {}
