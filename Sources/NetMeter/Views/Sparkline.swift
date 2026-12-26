import SwiftUI

/// 60 秒实时曲线：下行实线、上行细线，共用同一纵向刻度，带面积渐变。
struct Sparkline: View {
    let points: [RatePoint]
    var showsGrid: Bool = true
    var lineWidth: CGFloat = 1.8

    var body: some View {
        Canvas { context, size in
            guard points.count > 1 else {
                var baseline = Path()
                baseline.move(to: CGPoint(x: 0, y: size.height - 1))
                baseline.addLine(to: CGPoint(x: size.width, y: size.height - 1))
                context.stroke(
                    baseline,
                    with: .color(.primary.opacity(0.1)),
                    style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                )
                return
            }

            let inset: CGFloat = 4
            let plotHeight = max(size.height - inset * 2, 1)
            let maxValue = max(points.reduce(0) { max($0, max($1.down, $1.up)) }, 1)
            let stepX = size.width / CGFloat(points.count - 1)

            if showsGrid {
                for line in 1...3 {
                    let y = inset + plotHeight * CGFloat(line) / 4
                    var grid = Path()
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                    context.stroke(
                        grid,
                        with: .color(.primary.opacity(0.05)),
                        style: StrokeStyle(lineWidth: 0.5)
                    )
                }
            }

            // 上行先用浅色打底，下行覆盖其上，重叠时仍能分辨两条线。
            let layers: [(values: [Double], color: Color)] = [
                (points.map(\.up), Theme.up.opacity(0.85)),
                (points.map(\.down), Theme.down)
            ]

            for layer in layers {
                let plotPoints: [CGPoint] = layer.values.enumerated().map { index, value in
                    CGPoint(
                        x: CGFloat(index) * stepX,
                        y: inset + plotHeight * (1 - CGFloat(value / maxValue))
                    )
                }

                var area = Path()
                area.move(to: CGPoint(x: 0, y: size.height))
                for point in plotPoints {
                    area.addLine(to: point)
                }
                area.addLine(to: CGPoint(x: size.width, y: size.height))
                area.closeSubpath()
                context.fill(
                    area,
                    with: .linearGradient(
                        Gradient(colors: [layer.color.opacity(0.26), layer.color.opacity(0.01)]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: 0, y: size.height)
                    )
                )

                context.stroke(
                    Self.smoothPath(plotPoints),
                    with: .color(layer.color),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
                )

                if let last = plotPoints.last {
                    let dot = Path(ellipseIn: CGRect(x: last.x - 2.4, y: last.y - 2.4, width: 4.8, height: 4.8))
                    context.fill(dot, with: .color(layer.color))
                }
            }
        }
        .accessibilityLabel("最近 \(points.count) 秒的上下行速率曲线")
    }

    private static func smoothPath(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        for index in 1..<(points.count - 1) {
            let current = points[index]
            let next = points[index + 1]
            let mid = CGPoint(x: (current.x + next.x) / 2, y: (current.y + next.y) / 2)
            path.addQuadCurve(to: mid, control: current)
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }
}
