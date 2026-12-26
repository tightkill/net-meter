import AppKit
import Charts
import SwiftUI
import UniformTypeIdentifiers

/// 时间线窗口的状态。放在 ObservableObject 里而不是 `@State`：
/// Command Line Tools 的 SDK 不带 SwiftUI 宏插件。
@MainActor
final class TimelineModel: ObservableObject {

    @Published var range: TimelineRange = .today
    @Published var dimension: TimelineDimension = .app
    @Published var metric: TimelineMetric = .down
    @Published var hoverIndex: Int?

    @Published private(set) var series: TimelineSeries?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private let store: Store?
    private var reloadToken = 0

    init(store: Store?) {
        self.store = store
    }

    func reload() {
        guard let store else {
            errorMessage = "数据库不可用"
            return
        }

        reloadToken += 1
        let token = reloadToken
        isLoading = true

        let range = self.range
        let dimension = self.dimension

        Task {
            do {
                let result = try await store.timeline(dimension: dimension, days: range.rawValue)
                await MainActor.run {
                    guard token == self.reloadToken else { return }
                    self.series = result
                    self.errorMessage = nil
                    self.isLoading = false
                }
            } catch {
                await MainActor.run {
                    guard token == self.reloadToken else { return }
                    self.errorMessage = "读取时间线失败：\(error)"
                    self.isLoading = false
                }
            }
        }
    }

    func hoveredIndex(for date: Date) -> Int? {
        guard let series, let first = series.buckets.first else { return nil }
        let offset = date.timeIntervalSince(first)
        guard offset >= 0 else { return 0 }
        let index = Int((offset / series.step).rounded())
        guard index >= 0, index < series.buckets.count else { return nil }
        return index
    }

    func bucketDate(at index: Int) -> Date? {
        guard let series, index >= 0, index < series.buckets.count else { return nil }
        return series.buckets[index]
    }

    func csv() -> String {
        guard let series else { return "" }
        return TimelineCSV.make(series)
    }
}

// MARK: - 视图

struct TimelinePane: View {

    @StateObject private var model: TimelineModel

    init(store: Store?) {
        _model = StateObject(wrappedValue: TimelineModel(store: store))
    }

    private let palette: [Color] = [.accentColor, .orange, .green, .purple, .pink, .teal, .indigo, .gray]

    private var series: TimelineSeries? { model.series }

    var body: some View {
        VStack(spacing: 0) {
            header
            content
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            model.reload()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { break }
                model.reload()
            }
        }
    }

    // MARK: 顶部

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageHeader(title: "时间线", subtitle: "按时间查看流量构成与走势")

            HStack(spacing: 10) {
                Picker("", selection: $model.range) {
                    ForEach(TimelineRange.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)
                .onChange(of: model.range) { _, _ in model.reload() }

                Picker("", selection: $model.dimension) {
                    ForEach(TimelineDimension.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 170)
                .onChange(of: model.dimension) { _, _ in model.reload() }

                Picker("", selection: $model.metric) {
                    ForEach(TimelineMetric.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 114)

                Spacer()

                Button {
                    exportCSV()
                } label: {
                    Label("导出 CSV", systemImage: "square.and.arrow.up")
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 12)
    }

    // MARK: 图表

    @ViewBuilder
    private var content: some View {
        if let series, !series.isEmpty {
            chartCard(series)
        } else {
            EmptyStateView(
                icon: "chart.xyaxis.line",
                title: model.isLoading ? "加载中…" : "这段时间还没有数据",
                message: model.errorMessage ?? "开始上网后，这里会显示流量走势"
            )
        }
    }

    private func chartCard(_ series: TimelineSeries) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(Array(series.series.enumerated()), id: \.offset) { index, serie in
                        HStack(spacing: 5) {
                            Circle()
                                .fill(palette[index % palette.count])
                                .frame(width: 7, height: 7)
                            Text(serie.name)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }

            chart(series)
                .frame(minHeight: 280, maxHeight: .infinity)

            Divider().opacity(0.5)

            footer
        }
        .cardStyle(padding: 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func chart(_ series: TimelineSeries) -> some View {
        Chart {
            ForEach(series.series) { serie in
                ForEach(Array(series.buckets.enumerated()), id: \.offset) { index, date in
                    AreaMark(
                        x: .value("时间", date),
                        y: .value("流量", Double(serie.value(at: index, metric: model.metric))),
                        stacking: .standard
                    )
                    .foregroundStyle(by: .value("系列", serie.name))
                    .interpolationMethod(.monotone)
                }
            }

            if let index = model.hoverIndex, index < series.buckets.count {
                RuleMark(x: .value("选中", series.buckets[index]))
                    .foregroundStyle(Color.primary.opacity(0.3))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
        }
        .chartForegroundStyleScale(
            domain: series.series.map(\.name),
            range: series.series.indices.map { palette[$0 % palette.count] }
        )
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 6)) { value in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.06))
                AxisValueLabel {
                    if let date = value.as(Date.self) {
                        Text(Self.axisLabel(date, range: model.range))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.06))
                AxisValueLabel {
                    if let bytes = value.as(Double.self) {
                        Text(ByteFormat.bytes(UInt64(max(0, bytes))))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { drag in
                                guard let plotFrame = proxy.plotFrame else { return }
                                let origin = geometry[plotFrame].origin
                                let x = drag.location.x - origin.x
                                guard let date: Date = proxy.value(atX: x) else { return }
                                model.hoverIndex = model.hoveredIndex(for: date)
                            }
                            .onEnded { _ in
                                model.hoverIndex = nil
                            }
                    )
            }
        }
    }

    private static func axisLabel(_ date: Date, range: TimelineRange) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        switch range {
        case .today, .week, .month:
            formatter.dateFormat = range == .today ? "HH:mm" : "M/d"
        }
        return formatter.string(from: date)
    }

    // MARK: 底部

    @ViewBuilder
    private var footer: some View {
        if let index = model.hoverIndex, let series, index < series.buckets.count {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    Text(Self.axisLabel(series.buckets[index], range: model.range))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    ForEach(series.series) { serie in
                        let value = serie.value(at: index, metric: model.metric)
                        if value > 0 {
                            Text("\(serie.name) \(ByteFormat.bytes(value))")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        } else if let series {
            HStack {
                Text("共 \(series.series.count) 条曲线 · 每点 \(Self.stepLabel(series.step))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Label("拖动图表查看某一时刻", systemImage: "hand.draw")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        } else {
            Text(model.errorMessage ?? " ")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private static func stepLabel(_ step: TimeInterval) -> String {
        if step >= 3600 {
            let hours = Int(step / 3600)
            return hours == 1 ? "1 小时" : "\(hours) 小时"
        }
        return "\(Int(step / 60)) 分钟"
    }

    // MARK: 导出

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "netmeter-timeline.csv"

        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? model.csv().write(to: url, atomically: true, encoding: .utf8)
    }
}
