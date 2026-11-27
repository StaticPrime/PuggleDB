import Foundation

/// An aggregation stage the aggregation editor offers: its operator, what it does in a line, and the body a new stage
/// starts with (in shell syntax). Some stages have more than one way to be written (`$lookup`), each a template.
public struct StageOperator: Hashable, Sendable, Identifiable {
    public struct Template: Hashable, Sendable {
        public var title: String
        public var body: String
    }

    public var name: String
    public var summary: String
    public var templates: [Template]

    public var id: String { name }
    /// The body a new stage with this operator starts with.
    public var template: String { templates.first?.body ?? "{}" }
    /// Writes the pipeline's results to a collection, so it must come last.
    public var writes: Bool { name == "$out" || name == "$merge" }

    init(_ name: String, _ summary: String, _ body: String) {
        self.init(name, summary, [Template(title: name, body: body)])
    }

    init(_ name: String, _ summary: String, _ templates: [Template]) {
        self.name = name
        self.summary = summary
        self.templates = templates
    }
}

/// The stages the operator menu lists, most used first within each group. Any other operator can be typed by hand.
public enum StageOperators {
    public static let all: [StageOperator] = [
        StageOperator("$match", "Keeps the documents that match a query", "{\n  field: \"value\"\n}"),
        StageOperator("$project", "Includes, excludes or computes fields", "{\n  _id: 0,\n  field: 1\n}"),
        StageOperator("$addFields", "Adds or replaces fields", "{\n  newField: \"$field\"\n}"),
        StageOperator("$set", "Adds or replaces fields (another name for $addFields)", "{\n  newField: \"$field\"\n}"),
        StageOperator("$unset", "Removes fields", "[\"field\"]"),
        StageOperator("$group", "Groups documents by a key and computes values for each group",
                      "{\n  _id: \"$field\",\n  count: { $sum: 1 }\n}"),
        StageOperator("$sort", "Orders the documents", "{\n  field: 1\n}"),
        StageOperator("$limit", "Passes on the first documents only", "10"),
        StageOperator("$skip", "Skips the first documents", "10"),
        StageOperator("$count", "Counts the documents into one field", "\"count\""),
        StageOperator("$unwind", "Makes a document for each element of an array",
                      [StageOperator.Template(title: "Path", body: "\"$arrayField\""),
                       StageOperator.Template(title: "Options", body: "{\n  path: \"$arrayField\",\n  preserveNullAndEmptyArrays: true\n}")]),
        StageOperator("$lookup", "Joins documents from another collection", [
            StageOperator.Template(title: "Equality Match",
                                   body: "{\n  from: \"collection\",\n  localField: \"field\",\n  foreignField: \"field\",\n  as: \"joined\"\n}"),
            StageOperator.Template(title: "Join Conditions and Subqueries",
                                   body: "{\n  from: \"collection\",\n  let: { value: \"$field\" },\n  pipeline: [\n    { $match: { $expr: { $eq: [\"$field\", \"$$value\"] } } }\n  ],\n  as: \"joined\"\n}"),
            StageOperator.Template(title: "Correlated Subqueries, Concise",
                                   body: "{\n  from: \"collection\",\n  localField: \"field\",\n  foreignField: \"field\",\n  let: { value: \"$field\" },\n  pipeline: [],\n  as: \"joined\"\n}"),
        ]),
        StageOperator("$sortByCount", "Groups by a value and counts each, largest first", "\"$field\""),
        StageOperator("$replaceRoot", "Makes a field's document the whole document", "{\n  newRoot: \"$field\"\n}"),
        StageOperator("$replaceWith", "Makes a field's document the whole document", "\"$field\""),
        StageOperator("$facet", "Runs several pipelines over the same documents",
                      "{\n  first: [\n    { $match: {} }\n  ],\n  second: [\n    { $count: \"count\" }\n  ]\n}"),
        StageOperator("$bucket", "Groups documents into ranges of a value",
                      "{\n  groupBy: \"$field\",\n  boundaries: [0, 100, 200],\n  default: \"Other\",\n  output: { count: { $sum: 1 } }\n}"),
        StageOperator("$bucketAuto", "Groups documents into a number of even ranges",
                      "{\n  groupBy: \"$field\",\n  buckets: 4\n}"),
        StageOperator("$sample", "Picks documents at random", "{\n  size: 10\n}"),
        StageOperator("$unionWith", "Adds the documents of another collection",
                      "{\n  coll: \"collection\",\n  pipeline: []\n}"),
        StageOperator("$graphLookup", "Follows references from document to document",
                      "{\n  from: \"collection\",\n  startWith: \"$field\",\n  connectFromField: \"field\",\n  connectToField: \"field\",\n  as: \"connected\"\n}"),
        StageOperator("$setWindowFields", "Computes values over windows of sorted documents",
                      "{\n  partitionBy: \"$field\",\n  sortBy: { date: 1 },\n  output: {\n    runningTotal: {\n      $sum: \"$amount\",\n      window: { documents: [\"unbounded\", \"current\"] }\n    }\n  }\n}"),
        StageOperator("$densify", "Fills in missing values in a sequence",
                      "{\n  field: \"date\",\n  range: { step: 1, unit: \"day\", bounds: \"full\" }\n}"),
        StageOperator("$fill", "Fills in null and missing values",
                      "{\n  sortBy: { date: 1 },\n  output: { field: { method: \"linear\" } }\n}"),
        StageOperator("$redact", "Keeps or prunes parts of documents by a condition",
                      "{\n  $cond: {\n    if: { $eq: [\"$level\", 1] },\n    then: \"$$DESCEND\",\n    else: \"$$PRUNE\"\n  }\n}"),
        StageOperator("$geoNear", "Orders documents by distance from a point (needs a geospatial index)",
                      "{\n  near: { type: \"Point\", coordinates: [0, 0] },\n  distanceField: \"distance\",\n  spherical: true\n}"),
        StageOperator("$documents", "Starts from documents written in the stage", "[\n  { field: 1 }\n]"),
        StageOperator("$collStats", "The collection's statistics (first stage only)", "{\n  storageStats: {}\n}"),
        StageOperator("$indexStats", "How much each index is used (first stage only)", "{}"),
        StageOperator("$search", "Full-text search with a search index", "{\n  index: \"default\",\n  text: { query: \"words\", path: \"field\" }\n}"),
        StageOperator("$out", "Writes the results to a collection, replacing it (last stage only)", "\"collection\""),
        StageOperator("$merge", "Merges the results into a collection (last stage only)",
                      "{\n  into: \"collection\",\n  on: \"_id\",\n  whenMatched: \"merge\",\n  whenNotMatched: \"insert\"\n}"),
    ]

    /// The listed operator with this name, if any (with or without its `$`).
    public static func named(_ name: String) -> StageOperator? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let wanted = trimmed.hasPrefix("$") ? trimmed : "$" + trimmed
        return all.first { $0.name == wanted }
    }
}
