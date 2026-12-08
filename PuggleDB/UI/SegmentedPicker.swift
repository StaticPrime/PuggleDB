import AppKit
import SwiftUI

/// A segmented control, in place of `Picker` with `.pickerStyle(.segmented)`, that never takes more room than it's given
/// while its segments' labels fit side by side.
///
/// SwiftUI's segmented picker makes every segment as wide as the widest one. Where that's wider than the room it has, it's
/// squeezed to fit as it first shows, but once it's clicked it takes its full width anyway and pushes everything beside it
/// out of the way: in a sheet's scrolling column, the whole column slid sideways, cut off on both sides. This one takes its
/// natural width when there's room, exactly as SwiftUI's does, and otherwise the room it's offered, its segments then
/// narrowed toward their labels' widths. Its title shows beside it as a `Picker`'s does (in a `Form` too), and
/// `.labelsHidden()`, `.disabled(_:)`, `.controlSize(_:)` and `.help(_:)` work on it as they do on a `Picker`.
struct SegmentedPicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(value: Value, label: String)]

    /// The segments in order, each a value and its label.
    init(_ title: String, selection: Binding<Value>, options: [(value: Value, label: String)]) {
        self.title = title
        _selection = selection
        self.options = options
    }

    /// A segment for each value, labeled by `label`.
    init(_ title: String, selection: Binding<Value>, options: some Sequence<Value>, label: (Value) -> String) {
        self.init(title, selection: selection, options: options.map { (value: $0, label: label($0)) })
    }

    var body: some View {
        LabeledContent {
            SegmentedControl(title: title, selection: $selection, options: options)
        } label: {
            Text(title)
        }
    }
}

/// The control itself: AppKit's, with its width decided here rather than by its intrinsic size.
private struct SegmentedControl<Value: Hashable>: NSViewRepresentable {
    let title: String
    @Binding var selection: Value
    let options: [(value: Value, label: String)]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: [], trackingMode: .selectOne, target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        control.segmentDistribution = .fillEqually
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        let options = options
        let selection = $selection
        context.coordinator.choose = { index in
            if options.indices.contains(index) { selection.wrappedValue = options[index].value }
        }
        let labels = options.map(\.label)
        let size = NSControl.ControlSize(context.environment.controlSize)
        if control.segmentCount != labels.count || labels.indices.contains(where: { control.label(forSegment: $0) != labels[$0] })
            || control.controlSize != size {
            control.segmentCount = labels.count
            for (index, label) in labels.enumerated() { control.setLabel(label, forSegment: index) }
            control.controlSize = size
            control.font = .systemFont(ofSize: NSFont.systemFontSize(for: size))
            context.coordinator.measure(control)
        }
        let index = options.firstIndex { $0.value == selection.wrappedValue } ?? -1
        if control.selectedSegment != index { control.selectedSegment = index }
        control.isEnabled = context.environment.isEnabled
        control.setAccessibilityLabel(title)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView control: NSSegmentedControl, context: Context) -> CGSize? {
        let coordinator = context.coordinator
        if coordinator.naturalWidth == 0 { coordinator.measure(control) }
        let natural = coordinator.naturalWidth
        let width = proposal.width.map { min(natural, max($0, coordinator.compactWidth)) } ?? natural
        return CGSize(width: width, height: coordinator.height)
    }

    final class Coordinator: NSObject {
        var choose: (Int) -> Void = { _ in }
        /// Its width with every segment as wide as the widest, as SwiftUI's segmented picker has it.
        var naturalWidth: CGFloat = 0
        /// Its width with each segment as wide as its own label: the least it's given.
        var compactWidth: CGFloat = 0
        var height: CGFloat = 0

        func measure(_ control: NSSegmentedControl) {
            control.segmentDistribution = .fit
            compactWidth = control.intrinsicContentSize.width
            control.segmentDistribution = .fillEqually
            naturalWidth = max(control.intrinsicContentSize.width, compactWidth)
            height = control.intrinsicContentSize.height
        }

        @objc func changed(_ control: NSSegmentedControl) {
            choose(control.selectedSegment)
        }
    }
}

private extension NSControl.ControlSize {
    init(_ size: SwiftUI.ControlSize) {
        switch size {
        case .mini: self = .mini
        case .small: self = .small
        case .large: self = .large
        default: self = .regular
        }
    }
}
