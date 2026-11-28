import Foundation

/// A histogram of about 10 bars whose edges are round numbers, so they read well on an axis: the bars are 1, 2 or 5
/// times a power of ten wide, and start at a multiple of their width. Integers get whole-number bars, and when there
/// are 10 integers or fewer, a bar each.
///
/// Each bar holds the values from its lower edge up to its upper one, the last bar its upper edge too. When the values
/// were sampled (`NumberTally` keeps 100,000), the counts are the sample's scaled to every value, rounded so they still
/// add up.
enum NiceHistogram {
    static let targetBuckets = 10
    private static let multipliers: [Int64] = [1, 2, 5]

    static func buckets(_ numbers: NumberTally, integers: Bool) -> [ValueStatistics.Bucket] {
        buckets(samples: numbers.samples, total: numbers.count, minimum: numbers.minimum, maximum: numbers.maximum, integers: integers)
    }

    static func buckets(samples: [Double], total: Int, minimum: Double, maximum: Double, integers: Bool) -> [ValueStatistics.Bucket] {
        guard total > 0, !samples.isEmpty, minimum.isFinite, maximum.isFinite else { return [] }
        guard minimum < maximum else { return [ValueStatistics.Bucket(lower: minimum, upper: maximum, count: total)] }
        let layout = Layout(minimum: minimum, maximum: maximum, integers: integers) ?? Layout(evenlyFrom: minimum, to: maximum)
        var counts = Array(repeating: 0, count: layout.count)
        for value in samples {
            counts[layout.bucket(of: value)] += 1
        }
        if samples.count != total { counts = scaled(counts, to: total) }
        return (0..<layout.count).map { index in
            ValueStatistics.Bucket(lower: layout.edge(index), upper: layout.edge(index + 1), count: counts[index])
        }
    }

    /// Where the bars fall: `count` bars, the first starting at `firstIndex` widths from zero.
    private struct Layout {
        /// The width is `multiplier` times ten to `exponent`; nil for bars of equal width that aren't round.
        var multiplier: Int64?
        var exponent = 0
        var firstIndex: Int64 = 0
        var count: Int
        /// For bars of equal width that aren't round.
        var start = 0.0
        var width = 0.0

        /// The narrowest round width that needs no more than `targetBuckets` bars; nil when none can be made exactly
        /// (values so large, or so close together for their size, that their edges can't be written).
        init?(minimum: Double, maximum: Double, integers: Bool) {
            let span = maximum - minimum
            guard span.isFinite, span > 0 else { return nil }
            if integers, span < Double(NiceHistogram.targetBuckets) {
                multiplier = 1
                exponent = 0
                firstIndex = Int64(minimum)
                count = Int(span) + 1
                return
            }
            var exponent = Int((span / Double(NiceHistogram.targetBuckets)).log10Floor)
            if integers { exponent = max(exponent, 0) }
            for _ in 0..<4 {
                for multiplier in NiceHistogram.multipliers {
                    let width = Layout.width(multiplier, exponent)
                    guard width > 0, width.isFinite else { continue }
                    let low = Layout.snapped(minimum / width).rounded(.down)
                    let high = Layout.snapped(maximum / width).rounded(.up)
                    guard abs(low) < 1e15, abs(high) < 1e15 else { return nil }
                    let bars = Int(high - low)
                    if bars >= 1, bars <= NiceHistogram.targetBuckets {
                        self.multiplier = multiplier
                        self.exponent = exponent
                        firstIndex = Int64(low)
                        count = bars
                        return
                    }
                }
                exponent += 1
            }
            return nil
        }

        init(evenlyFrom minimum: Double, to maximum: Double) {
            count = NiceHistogram.targetBuckets
            start = minimum
            width = maximum / Double(count) - minimum / Double(count)
        }

        /// The edge before bar `index` (the last bar's upper edge at `count`).
        func edge(_ index: Int) -> Double {
            guard let multiplier else { return index == count ? start + width * Double(count) : start + width * Double(index) }
            // Written as a whole number over an exact power of ten, so 0.3 is 0.3 and not 0.30000000000000004.
            let units = Double((firstIndex + Int64(index)) * multiplier)
            return exponent >= 0 ? units * Layout.powerOfTen(exponent) : units / Layout.powerOfTen(-exponent)
        }

        /// The bar a value falls in: values on an edge go in the bar it starts, the largest in the last bar.
        func bucket(of value: Double) -> Int {
            let position: Double
            if let multiplier {
                let index = Layout.snapped(value / Layout.width(multiplier, exponent)).rounded(.down)
                position = index - Double(firstIndex)
            } else {
                position = width > 0 ? ((value - start) / width).rounded(.down) : 0
            }
            guard position.isFinite else { return 0 }
            return min(max(Int(position), 0), count - 1)
        }

        static func width(_ multiplier: Int64, _ exponent: Int) -> Double {
            exponent >= 0 ? Double(multiplier) * powerOfTen(exponent) : Double(multiplier) / powerOfTen(-exponent)
        }

        /// The powers of ten a Double holds exactly.
        private static let exactPowers: [Double] = (0...22).reduce(into: []) { powers, exponent in
            powers.append(exponent == 0 ? 1 : powers[exponent - 1] * 10)
        }

        /// Ten to a power: exact up to 10^22, the largest power of ten a Double holds exactly.
        static func powerOfTen(_ exponent: Int) -> Double {
            exponent < exactPowers.count ? exactPowers[exponent] : pow(10, Double(exponent))
        }

        /// A quotient that division left a hair off a whole number (0.3 / 0.1 is 2.9999999999999996), moved onto it.
        static func snapped(_ value: Double) -> Double {
            let nearest = value.rounded()
            return abs(value - nearest) <= 1e-9 * max(1, abs(value)) ? nearest : value
        }
    }

    /// Counts of a sample scaled to `total`, each rounded down and the rest handed to the largest remainders, so they
    /// add up to `total`.
    private static func scaled(_ counts: [Int], to total: Int) -> [Int] {
        let sampled = counts.reduce(0, +)
        guard sampled > 0 else { return counts }
        let exact = counts.map { Double($0) * Double(total) / Double(sampled) }
        var result = exact.map { Int($0.rounded(.down)) }
        let remainders = exact.enumerated().map { ($0.offset, $0.element - $0.element.rounded(.down)) }.sorted { $0.1 > $1.1 }
        var left = total - result.reduce(0, +)
        for (index, _) in remainders where left > 0 {
            result[index] += 1
            left -= 1
        }
        return result
    }
}

extension Double {
    /// The whole part of the base-10 logarithm of a positive number.
    fileprivate var log10Floor: Double {
        Foundation.log10(self).rounded(.down)
    }
}
