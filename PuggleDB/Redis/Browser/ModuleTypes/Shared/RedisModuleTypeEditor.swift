import PuggleDBKit
import SwiftUI

/// The module types' editor for a key: a stream, a JSON document, a time series, a Bloom or cuckoo filter, a
/// count-min sketch, a top-k list, a t-digest, a vector set, a graph or an array. The Browser can host this one view
/// for every type `handles(_:)` says yes to, or each type's own view.
struct RedisModuleTypeEditor: View {
    let context: RedisKeyContext

    /// Whether a type is one of the module types' (and not one of the core types the Browser edits itself).
    static func handles(_ type: RedisKeyType) -> Bool {
        switch type {
        case .stream, .json, .timeSeries, .bloomFilter, .cuckooFilter, .countMinSketch, .topK, .tDigest, .vectorSet, .graph: true
        default: type.rawValue == RedisModuleTypeEditor.arrayType.rawValue
        }
    }

    /// `TYPE`'s name for an array (Redis 8.8's preview type).
    static let arrayType = RedisKeyType(rawValue: "array")

    var body: some View {
        switch context.type {
        case .stream: RedisStreamValueView(context: context)
        case .json: RedisJSONValueView(context: context)
        case .timeSeries: RedisTimeSeriesValueView(context: context)
        case .bloomFilter, .cuckooFilter, .countMinSketch, .topK, .tDigest: RedisProbabilisticValueView(context: context)
        case .vectorSet: RedisVectorSetValueView(context: context)
        case .graph: RedisGraphValueView(context: context)
        default:
            if context.type == Self.arrayType {
                RedisArrayValueView(context: context)
            } else {
                EmptyStateView(symbol: "questionmark.square.dashed", title: "Not a Type PuggleDB Edits",
                               message: "PuggleDB doesn’t know how to show a key of the type “\(context.type.rawValue)”.")
            }
        }
    }
}
