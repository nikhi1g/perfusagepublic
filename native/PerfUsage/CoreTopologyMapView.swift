import Foundation
import SwiftUI

public struct CoreTopologyMapView: View {
    public let coreUtilizations: [Double]
    public let trailingCoreUtilizations: [[Double]]
    public let coreCategories: [CoreCategory]

    public init(coreUtilizations: [Double],
                trailingCoreUtilizations: [[Double]] = [],
                coreCategories: [CoreCategory] = []) {
        self.coreUtilizations = coreUtilizations
        self.trailingCoreUtilizations = trailingCoreUtilizations
        self.coreCategories = coreCategories
    }

    public var body: some View {
        CoreBarMap(
            coreUtilizations: coreUtilizations.map { min(max($0 / 100, 0), 1) },
            trailingCoreUtilizations: trailingCoreUtilizations.map { sample in
                sample.map { min(max($0 / 100, 0), 1) }
            },
            coreCategories: coreCategories)
    }
}

private struct CoreBarMap: View {
    let coreUtilizations: [Double]
    let trailingCoreUtilizations: [[Double]]
    let coreCategories: [CoreCategory]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if coreUtilizations.isEmpty {
            Text("No core samples yet")
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(0.12))
        } else {
            GeometryReader { geo in
                let count = coreUtilizations.count
                let gap: CGFloat = 2
                let slotWidth = (geo.size.width - CGFloat(count - 1) * gap)
                    / CGFloat(count)
                let graphHeight = max(4, geo.size.height - 8)

                ZStack(alignment: .topLeading) {
                    ForEach(Array(coreUtilizations.enumerated()), id: \.offset) { item in
                        let index = item.offset
                        let util = min(max(item.element, 0), 1)
                        let category = index < coreCategories.count
                            ? coreCategories[index] : .performance
                        let barWidth = max(2, slotWidth)
                        let fillHeight = max(2, graphHeight * CGFloat(util))
                        let x = CGFloat(index) * (slotWidth + gap)
                        let previousSamples = trailingCoreUtilizations
                            .dropLast()
                            .filter { $0.count == count }

                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(.primary.opacity(0.10))
                                .frame(width: barWidth, height: graphHeight)
                            ForEach(Array(previousSamples.enumerated()),
                                    id: \.offset) { sample in
                                let trailHeight = max(
                                    2,
                                    graphHeight * CGFloat(sample.element[index]))
                                let fade = 0.08 + 0.28
                                    * Double(sample.offset + 1)
                                    / Double(previousSamples.count)
                                RoundedRectangle(cornerRadius: 3,
                                                 style: .continuous)
                                    .fill(coreColor(category).opacity(fade))
                                    .frame(width: barWidth,
                                           height: trailHeight)
                            }
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(coreColor(category))
                                .frame(width: barWidth, height: fillHeight)
                        }
                        .frame(width: barWidth, height: graphHeight,
                               alignment: .bottom)
                        .position(x: x + barWidth / 2,
                                  y: 4 + graphHeight / 2)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .animation(.timingCurve(0.22, 0.61, 0.36, 1.0, duration: 0.45),
                           value: coreUtilizations)
            }
        }
    }

    private func coreColor(_ category: CoreCategory) -> Color {
        if colorScheme == .dark {
            return category == .superCore
                ? Color(red: 0.34, green: 0.67, blue: 0.35) // success.fg
                : Color(red: 0.33, green: 0.61, blue: 0.96) // accent.fg
        }
        return category == .superCore
            ? Color(red: 0.10, green: 0.50, blue: 0.22) // success.fg
            : Color(red: 0.04, green: 0.41, blue: 0.85) // accent.fg
    }
}

extension Notification.Name {
    static let coreTopologyPanelVisibilityChanged =
        Notification.Name("CoreTopologyPanelVisibilityChanged")
}
