import SwiftUI

/// How much room the detail area has, so pages can arrange themselves for a small window
/// as well as for full screen (as in Holiday Planner and Finance Tracker). Holding only
/// the width class means resizing redraws a page when its arrangement changes, not on
/// every frame.
struct PageMetrics: Equatable {
    enum Width { case compact, regular, wide }

    var width = Width.regular

    /// Pages stop growing here and stay centred, so lines and cards don't stretch across
    /// a full-screen window.
    static let maxContentWidth: CGFloat = 1500

    init() {}

    init(detailSize: CGSize) {
        let content = detailSize.width - 48
        width = content < 720 ? .compact : content < 1300 ? .regular : .wide
    }

    var isCompact: Bool { width == .compact }
    var isWide: Bool { width == .wide }
}

extension EnvironmentValues {
    @Entry var pageMetrics = PageMetrics()
}

private struct PageMetricsReader: ViewModifier {
    @State private var metrics = PageMetrics()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: PageMetrics.self) { PageMetrics(detailSize: $0.size) } action: { metrics = $0 }
            .environment(\.pageMetrics, metrics)
    }
}

extension View {
    /// Measures this view (the detail column) and hands its width class to the pages in it.
    func pageMetrics() -> some View { modifier(PageMetricsReader()) }

    /// A page's content: at most `PageMetrics.maxContentWidth` wide, centred beyond that.
    func pageContentWidth() -> some View {
        frame(maxWidth: PageMetrics.maxContentWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
    }
}

/// Cards side by side, top-aligned, or stacked when the page is compact.
struct CardRow<Content: View>: View {
    @Environment(\.pageMetrics) private var metrics
    var spacing: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        let layout = metrics.isCompact
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
            : AnyLayout(HStackLayout(alignment: .top, spacing: spacing))
        layout { content }
    }
}

/// Equal-width items in balanced rows: as many columns as fit, never more than items, and
/// evened out (four items where three fit become two rows of two). Each row is as tall as
/// its tallest item.
struct EvenGrid: Layout {
    var minItemWidth: CGFloat = 180
    var spacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = finite(proposal.width)
            ?? CGFloat(subviews.count) * minItemWidth + CGFloat(max(subviews.count - 1, 0)) * spacing
        let heights = rowHeights(width: width, subviews: subviews)
        return CGSize(width: width, height: heights.reduce(0, +) + CGFloat(max(heights.count - 1, 0)) * spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let columns = columnCount(subviews.count, width: bounds.width)
        let itemWidth = itemWidth(columns: columns, width: bounds.width)
        var y = bounds.minY
        for (row, height) in rowHeights(width: bounds.width, subviews: subviews).enumerated() {
            for column in 0..<columns {
                let index = row * columns + column
                guard index < subviews.count else { break }
                subviews[index].place(at: CGPoint(x: bounds.minX + CGFloat(column) * (itemWidth + spacing), y: y),
                                      anchor: .topLeading, proposal: ProposedViewSize(width: itemWidth, height: height))
            }
            y += height + spacing
        }
    }

    func columnCount(_ count: Int, width: CGFloat) -> Int {
        guard count > 0 else { return 1 }
        let fitting = min(count, max(1, Int((width + spacing) / (minItemWidth + spacing))))
        let rows = (count + fitting - 1) / fitting
        return (count + rows - 1) / rows
    }

    private func itemWidth(columns: Int, width: CGFloat) -> CGFloat {
        max((width - CGFloat(columns - 1) * spacing) / CGFloat(columns), 0)
    }

    private func rowHeights(width: CGFloat, subviews: Subviews) -> [CGFloat] {
        let columns = columnCount(subviews.count, width: width)
        let proposal = ProposedViewSize(width: itemWidth(columns: columns, width: width), height: nil)
        return stride(from: 0, to: subviews.count, by: columns).map { start in
            subviews[start..<min(start + columns, subviews.count)].map { $0.sizeThatFits(proposal).height }.max() ?? 0
        }
    }

    private func finite(_ value: CGFloat?) -> CGFloat? {
        value.flatMap { $0.isFinite ? $0 : nil }
    }
}
