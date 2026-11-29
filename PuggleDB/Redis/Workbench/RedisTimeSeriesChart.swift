import Charts
import PuggleDBKit
import SwiftUI

/// `TS.RANGE`, `TS.REVRANGE`, `TS.MRANGE` and `TS.MREVRANGE` samples as a chart: a line (or points) per series, named in
/// the legend, with time across and values up. Lines can be drawn as steps, and the area under them filled. A series of
/// many samples is thinned evenly for drawing (its text view keeps every one).
struct RedisTimeSeriesChart: View {
    let series: [RedisTimeSeriesSeries]
    /// The reply found its series by label (MRANGE), which searches every database of the server.
    var sharesLabels = false
    var fillsHeight = false
    @AppStorage("RedisWorkbenchChartPoints") private var showsPoints = false
    @AppStorage("RedisWorkbenchChartSteps") private var drawsSteps = false
    @AppStorage("RedisWorkbenchChartFill") private var fills = true

    /// The most samples drawn for one series.
    static let maximumDrawnSamples = 1500

    /// A sample to draw: its series, time and value.
    private struct Point: Identifiable {
        let id: Int
        let series: String
        let date: Date
        let value: Double
    }

    private var points: [Point] {
        var points: [Point] = []
        for item in series {
            let samples = item.samples.filter { $0.value.isFinite }
            let step = max(1, samples.count / Self.maximumDrawnSamples)
            let name = item.displayName
            for index in stride(from: 0, to: samples.count, by: step) {
                points.append(Point(id: points.count, series: name, date: samples[index].date, value: samples[index].value))
            }
        }
        return points
    }

    private var sampleCount: Int { series.reduce(0) { $0 + $1.samples.count } }

    var body: some View {
        let points = points
        VStack(alignment: .leading, spacing: 6) {
            if points.isEmpty {
                Text("No samples in this range.").font(.db(12)).foregroundStyle(Theme.textTertiary).frame(maxWidth: .infinity, minHeight: 80)
            } else {
                Chart(points) { point in
                    if showsPoints {
                        PointMark(x: .value("Time", point.date), y: .value("Value", point.value))
                            .foregroundStyle(by: .value("Series", point.series))
                            .symbolSize(18)
                    } else {
                        if fills {
                            AreaMark(x: .value("Time", point.date), y: .value("Value", point.value), series: .value("Series", point.series))
                                .foregroundStyle(by: .value("Series", point.series))
                                .opacity(0.18)
                                .interpolationMethod(drawsSteps ? .stepEnd : .linear)
                        }
                        LineMark(x: .value("Time", point.date), y: .value("Value", point.value), series: .value("Series", point.series))
                            .foregroundStyle(by: .value("Series", point.series))
                            .interpolationMethod(drawsSteps ? .stepEnd : .linear)
                            .lineStyle(StrokeStyle(lineWidth: 1.6))
                    }
                }
                .chartLegend(position: .bottom, alignment: .center)
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                        AxisGridLine()
                        AxisTick()
                        AxisValueLabel(format: .dateTime.hour().minute().second())
                    }
                }
                .frame(height: fillsHeight ? nil : 220)
                .frame(maxHeight: fillsHeight ? .infinity : nil)
                .accessibilityLabel("A chart of \(series.count == 1 ? "1 series" : "\(series.count) series") with \(sampleCount.formatted()) samples")
            }
            HStack(spacing: 12) {
                Picker("Draw as", selection: $showsPoints) {
                    Text("Lines").tag(false)
                    Text("Points").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
                Toggle("Steps", isOn: $drawsSteps).disabled(showsPoints)
                    .help("Draw each value until the next sample, rather than a line between them")
                Toggle("Fill", isOn: $fills).disabled(showsPoints)
                    .help("Fill the area under each line")
                Spacer()
                Text(summary).font(.db(11)).foregroundStyle(Theme.textSecondary)
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .font(.db(11))
            if sharesLabels {
                Text("Series are found by label in every database of the server, not only this one.")
                    .font(.db(10.5))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(10)
    }

    private var summary: String {
        let samples = sampleCount == 1 ? "1 sample" : "\(sampleCount.formatted()) samples"
        return series.count == 1 ? samples : "\(series.count) series, \(samples)"
    }
}
