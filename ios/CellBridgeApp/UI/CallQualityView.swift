import SwiftUI
import Charts
import CoreTransferable
import UniformTypeIdentifiers

extension CallQualityExport: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        // Encode the snapshot only when requested by the system share sheet.
        // No export file or second database needs to be kept on the phone.
        DataRepresentation(exportedContentType: .json) { snapshot in
            try await Task.detached(priority: .utility) {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.withoutEscapingSlashes]
                return try encoder.encode(snapshot)
            }.value
        }
        .suggestedFileName { "AirCall-\($0.trace).json" }
    }
}

private extension CallQualityPhase {
    var label: String {
        switch self {
        case .dialing: "拨号"
        case .ringing: "振铃"
        case .active: "接通后"
        case .held: "保持"
        case .ended: "结束"
        }
    }
}

private enum QualityMetric: String, CaseIterable {
    case rtt = "往返", loss = "丢包", jitter = "抖动", buffer = "缓冲"

    var unit: String { self == .loss ? "%" : "ms" }

    func value(_ row: CallQuality, previous: CallQuality?) -> Double? {
        switch self {
        case .rtt: return row.effectiveRttMs.map(Double.init)
        case .loss: return previous.flatMap { row.lossPct(since: $0) }
        case .jitter: return row.jitter_ms.map(Double.init)
        case .buffer: return row.buffer_ms.map(Double.init)
        }
    }
}

private struct QualityPoint: Identifiable {
    let id: Int
    let seconds: Double
    let value: Double
    let series: Int
}

// Process all samples for the summary. Keep each time bucket's worst observation
// in the plot so a short burst is still visible in a long call.
private struct QualityLeg {
    let summary: CallQualitySummary
    let localAudio: LocalAudioSummary?
    let peakQueue: Int?
    let peakTX: Int?
    let points: [QualityMetric: [QualityPoint]]

    init(_ samples: [CallQuality], origin: Int64, phase: CallQualityPhase?) {
        let selection = QualitySeries(samples, phase: phase)
        let rows = selection.rows
        summary = CallQualitySummary(series: selection)
        localAudio = samples.first?.source == "ios" ? LocalAudioSummary(selection) : nil
        peakQueue = rows.compactMap(\.queue_ms).max()
        peakTX = rows.compactMap(\.tx_queue_ms).max()
        var series: [QualityMetric: [QualityPoint]] = [:]
        let width = max(1, (rows.count + 239) / 240)
        for metric in QualityMetric.allCases {
            var points: [QualityPoint] = []
            var previous: CallQuality?
            var segment = 0
            for (index, row) in rows.enumerated() {
                if selection.boundaries.contains(index) {
                    previous = nil
                    segment += 1
                }
                defer { previous = row }
                guard let time = row.sampled_at_ms, let y = metric.value(row, previous: previous) else {
                    segment += 1
                    continue
                }
                if let prev = previous, time - (prev.sampled_at_ms ?? time) > 5500 || row.stream_epoch != prev.stream_epoch {
                    segment += 1
                }
                let point = QualityPoint(id: index, seconds: Double(time - origin) / 1000, value: y, series: segment)
                if let last = points.last, last.id / width == index / width {
                    if y > last.value { points[points.count - 1] = point }
                } else {
                    points.append(point)
                }
            }
            series[metric] = points
        }
        points = series
    }
}

private struct QualityReport {
    let phone, gateway, fromPhone, fromGateway: QualityLeg
    let start: Int64
    let end: Int64
    let phases: [CallQualityPhase]
    var crossNode: Bool { fromPhone.summary.latest != nil || fromGateway.summary.latest != nil }

    init(_ samples: [CallQuality], phase: CallQualityPhase?) {
        // Route events are point observations, not RTP windows or extra legs.
        let rows = samples.filter { $0.source != "ios_audio" }
        let groups = Dictionary(grouping: rows, by: \.source)
        let available = Set(rows.compactMap(\.phase))
        phases = CallQualityPhase.allCases.filter { available.contains($0.rawValue) }
        let origin = rows.first { phase == nil || $0.phase == phase?.rawValue }?.sampled_at_ms ?? 0
        start = origin
        end = rows.last { phase == nil || $0.phase == phase?.rawValue }?.sampled_at_ms ?? 0
        phone = QualityLeg(groups["ios"] ?? [], origin: origin, phase: phase)
        gateway = QualityLeg(groups["android"] ?? [], origin: origin, phase: phase)
        fromPhone = QualityLeg(groups["relay_ios"] ?? [], origin: origin, phase: phase)
        fromGateway = QualityLeg(groups["relay_android"] ?? [], origin: origin, phase: phase)
    }
}

struct CallQualityView: View {
    let state: BridgeAppState
    let callID: String
    let live: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var report: QualityReport?
    @State private var metric: QualityMetric = .rtt
    @State private var phase: CallQualityPhase?
    @State private var rows: [CallQuality] = []

    var body: some View {
        NavigationStack {
            Group {
                if let report {
                    List {
                        if report.start > 0 {
                            trend(report)
                            receivers(report)
                            if let local = report.phone.localAudio { phoneAudio(local) }
                            if report.crossNode { trunk(report) }
                            if report.gateway.summary.latest != nil { gatewayAudio(report.gateway) }
                        } else {
                            ContentUnavailableView(live ? "等待媒体采样" : "暂无质量记录",
                                systemImage: "waveform.path.ecg",
                                description: Text(live ? "建立音频连接后约每一到两秒更新一次。" : "仅显示此 iPhone 在通话期间保存的样本。"))
                                .listRowBackground(Color.clear)
                        }
                        QualityDiagnostics(callID: callID, rows: rows)
                    }
                    .listStyle(.insetGrouped)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(live ? "实时通话质量" : "通话质量")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task(id: callID) { await loadHistory() }
            .onChange(of: phase) { _, selection in
                report = QualityReport(rows, phase: selection)
            }
        }
    }

    private func loadHistory() async {
        phase = nil
        report = nil
        rows = []
        repeat {
            // Audio notifications and stats use the capture time. They may arrive
            // after an already stored relay row on a busy main thread.
            let since = max(0, (rows.last?.sampled_at_ms ?? 0) - 5_000)
            let batch = await state.qualityHistory(for: callID, since: since)
            guard !Task.isCancelled else { return }
            if !batch.isEmpty || report == nil {
                while let last = rows.last?.sampled_at_ms, last >= since { rows.removeLast() }
                rows.append(contentsOf: batch)
                report = QualityReport(rows, phase: phase)
            }
            guard live else { return }
            try? await Task.sleep(for: .seconds(2))
        } while !Task.isCancelled
    }

    private func trend(_ report: QualityReport) -> some View {
        Section {
            if !report.phases.isEmpty {
                Picker("通话阶段", selection: $phase) {
                    Text("全程").tag(nil as CallQualityPhase?)
                    ForEach(report.phases, id: \.self) { item in
                        Text(item.label).tag(Optional(item))
                    }
                }
                .pickerStyle(.menu)
            }
            Picker("趋势指标", selection: $metric) {
                ForEach(QualityMetric.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .listRowSeparator(.hidden)
            QualityTrend(report: report, metric: metric)
                .frame(height: 180)
        } header: {
            HStack {
                Text("质量趋势 · " + metric.unit).textCase(nil)
                Spacer()
                Text("采样跨度 \((report.end - report.start) / 1000) 秒")
            }
        } footer: {
            Text(phase != nil
                 ? "横轴从本阶段首个样本起算。首个样本用作计数基线，丢包、缓冲和排队只统计同一阶段的完整采样窗口。"
                 : metric == .loss
                    ? "曲线按相邻样本的收包与丢包增量计算。下方列出累计丢包率。"
                    : "横轴为首次采样后的秒数，可能包含振铃。往返时间分段测量，无法直接代表听到声音的延迟。")
        }
    }

    private func phoneAudio(_ audio: LocalAudioSummary) -> some View {
        Section {
            LabeledContent("麦克风最大回调间隔", value: time(audio.inputGap))
            LabeledContent("播放最大回调间隔", value: time(audio.outputGap))
            LabeledContent("本地播放排队峰值", value: time(audio.peakQueue))
            LabeledContent("麦克风累计补静音", value: time(audio.fill))
            LabeledContent("播放累计追帧", value: time(audio.compressed))
            LabeledContent("播放累计丢弃", value: time(audio.discarded))
            if let errors = audio.errors, errors > 0 {
                LabeledContent("音频设备错误", value: count(errors))
            }
        } header: {
            Text("iPhone 音频设备").textCase(nil)
        } footer: {
            Text("这里单独统计系统音频回调和本地播放队列。切换免提时可能短暂补静音或加快播放，累计值无法直接换算成听到的卡顿时长。")
        }
    }

    private func receivers(_ report: QualityReport) -> some View {
        let a = report.phone.summary
        let b = report.gateway.summary
        return Section {
            tableHeader("接收端", "iPhone", "安卓网关")
            row("平均往返", ms(a.avgRttMs), ms(b.avgRttMs))
            row("最高往返", ms(a.maxRttMs), ms(b.maxRttMs))
            row("接收丢包率", pct(a.lossPct), pct(b.lossPct))
            row("收到的包", count(a.received), count(b.received))
            row("丢失的包", count(a.lost), count(b.lost))
            row("平均抖动", ms(a.avgJitterMs), ms(b.avgJitterMs))
            row("平均缓冲", ms(a.avgBufferMs), ms(b.avgBufferMs))
            row("最高缓冲", ms(a.maxBufferMs), ms(b.maxBufferMs))
            if a.avgTargetMs != nil || b.avgTargetMs != nil {
                row("目标缓冲", ms(a.avgTargetMs), ms(b.avgTargetMs))
            }
            if a.avgAcceleratedPct != nil || b.avgAcceleratedPct != nil {
                row("加速追帧", pct(a.avgAcceleratedPct), pct(b.avgAcceleratedPct))
            }
            row("音频补偿", pct(a.avgConcealmentPct), pct(b.avgConcealmentPct))
            row("发送端反馈丢包", pct(a.remoteLossPct), pct(b.remoteLossPct))
            path("iPhone", a.latest?.transport)
            path("安卓网关", b.latest?.transport)
        } header: {
            Text("两端音频")
        } footer: {
            Text("iPhone 接收对方的声音，安卓网关接收你的声音。最高缓冲取各采样窗口均值中的最大值。加速追帧和音频补偿分别表示移除和补齐的采样比例。横线表示缺少数据。")
        }
    }

    private func trunk(_ report: QualityReport) -> some View {
        let a = report.fromPhone.summary
        let b = report.fromGateway.summary
        return Section {
            tableHeader("跨节点转发", "往安卓", "往 iPhone")
            row("平均往返", ms(a.avgRttMs), ms(b.avgRttMs))
            row("最长排队", time(report.fromPhone.peakQueue), time(report.fromGateway.peakQueue))
            row("已发送", count(a.sent), count(b.sent))
            row("队列丢弃", count(a.dropped), count(b.dropped))
            row("发送失败", count(a.writeErrors), count(b.writeErrors))
            row("接收写入失败", count(b.rxErrors), count(a.rxErrors))
        } header: {
            Text("节点间链路")
        } footer: {
            Text("排队时间只计算中继内部等待。队列主动丢弃过期音频，避免播放积压的声音。")
        }
    }

    @ViewBuilder private func gatewayAudio(_ leg: QualityLeg) -> some View {
        Section("安卓音频队列") {
            tableHeader("方向", "往 iPhone", "往蜂窝")
            row("最长排队", time(leg.peakQueue), time(leg.peakTX))
            row("丢弃帧数", count(leg.summary.dropped), count(leg.summary.txDropped))
            LabeledContent("蜂窝写入异常", value: count(leg.summary.writeErrors))
                .font(.subheadline)
        }
        if let latest = leg.summary.latest, latest.route_switches != nil || latest.rx_fill_frames != nil ||
            latest.tx_skipped != nil || latest.tx_write_max_ms != nil || latest.rx_gap_ms != nil {
            Section {
                LabeledContent("音源切换次数", value: count(leg.summary.routeSwitches))
                if phase == nil {
                    LabeledContent("最长切换耗时", value: time(leg.summary.maxSwitchMs))
                }
                LabeledContent("原始音频最长间隔", value: time(leg.summary.maxGapMs))
                LabeledContent("蜂窝写入最长耗时", value: time(leg.summary.maxWriteMs))
                LabeledContent("下行补静音帧数", value: count(leg.summary.fillFrames))
                LabeledContent("主动跳过的上行帧", value: count(leg.summary.skippedFrames))
            } header: {
                Text("网关音频切换")
            } footer: {
                Text("补静音用于保持下行节奏。接通前或保持时跳过的帧不计入队列丢弃。最长切换耗时只在全程显示。")
            }
            .font(.subheadline)
            .monospacedDigit()
        }
    }

    private func tableHeader(_ title: String, _ a: String, _ b: String) -> some View {
        row(title, a, b).fontWeight(.semibold).foregroundStyle(.secondary)
    }

    private func row(_ title: String, _ a: String, _ b: String) -> some View {
        HStack(spacing: 5) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
            Text(a).frame(maxWidth: .infinity, alignment: .trailing)
            Text(b).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.subheadline)
        .monospacedDigit()
    }

    @ViewBuilder private func path(_ device: String, _ route: String?) -> some View {
        if let route {
            LabeledContent(device + " 路径", value: route.replacingOccurrences(of: "->", with: " → "))
                .font(.footnote)
        }
    }

    private func pct(_ n: Double?) -> String { n.map { String(format: "%.2f%%", $0) } ?? "—" }
    private func ms(_ n: Double?) -> String { n.map { String(format: "%.0f ms", $0) } ?? "—" }
    private func time(_ n: Int?) -> String { n.map { "\($0) ms" } ?? "—" }
    private func count(_ n: Int?) -> String { n.map(String.init) ?? "—" }
}

private struct QualityDiagnostics: View {
    let callID: String
    let rows: [CallQuality]
    @State private var copied = false

    var body: some View {
        let snapshot = CallQualityExport(callID: callID, samples: rows)
        Section {
            Button {
                UIPasteboard.general.string = snapshot.trace
                copied = true
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(copied ? "已复制诊断编号" : "诊断编号（Trace）")
                            .font(.subheadline)
                        Text(verbatim: snapshot.trace)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .contentShape(Rectangle())
            }
            .accessibilityLabel(copied ? "已复制诊断编号" : "复制诊断编号")
            .accessibilityValue(Text(verbatim: snapshot.trace))
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.6))
                if !Task.isCancelled { copied = false }
            }
            if !rows.isEmpty {
                ShareLink(item: snapshot, preview: SharePreview("AirCall 通话质量")) {
                    Label("导出脱敏样本（JSON）", systemImage: "square.and.arrow.up")
                }
            }
        } header: {
            Text("通话诊断")
        } footer: {
            Text(rows.isEmpty
                 ? "可用诊断编号在服务器上查找本次通话的日志。"
                 : "导出各阶段的诊断编号、采样时间、音频路由变化、连接路径和质量指标。不会包含号码、设备名称、IP 地址或通话音频。")
        }
    }
}

private struct QualityTrend: View {
    let report: QualityReport
    let metric: QualityMetric

    var body: some View {
        let phone = report.phone.points[metric] ?? []
        let gateway = report.gateway.points[metric] ?? []
        let peer = metric == .rtt ? (report.fromPhone.points[metric] ?? []) : []
        if phone.isEmpty && gateway.isEmpty && peer.isEmpty {
            ContentUnavailableView("暂无可用样本", systemImage: "chart.xyaxis.line")
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Chart {
                    line(phone, name: "iPhone")
                    line(gateway, name: "安卓网关")
                    line(peer, name: "节点间")
                }
                .chartForegroundStyleScale(["iPhone": Color.blue, "安卓网关": Color.orange, "节点间": Color.teal])
                .chartXScale(domain: 0...max(2, Double(report.end - report.start) / 1000))
                .chartLegend(.hidden)
                HStack(spacing: 12) {
                    if !phone.isEmpty { legend("iPhone", .blue) }
                    if !gateway.isEmpty { legend("安卓网关", .orange) }
                    if !peer.isEmpty { legend("节点间", .teal) }
                }
            }
        }
    }

    private func legend(_ title: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ChartContentBuilder private func line(_ points: [QualityPoint], name: String) -> some ChartContent {
        ForEach(points) { point in
            LineMark(x: .value("秒", point.seconds), y: .value(metric.rawValue, point.value),
                     series: .value("分段", name + String(point.series)))
                .foregroundStyle(by: .value("来源", name))
                .symbol(.circle)
                .symbolSize(points.count < 40 ? 16 : 4)
        }
    }
}
