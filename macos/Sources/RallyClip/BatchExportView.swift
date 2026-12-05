import AppKit
import RallyClipKit
import SwiftUI

struct BatchExportButton: View {
    let matches: [Match]
    let backend: Backend?
    @ObservedObject var exporter: BatchExporter
    @State private var showingPicker = false

    var body: some View {
        Button { showingPicker = true } label: { Label("批量导出", systemImage: "square.and.arrow.up.on.square") }
            .disabled(matches.isEmpty || backend == nil || exporter.isRunning)
            .accessibilityIdentifier("batchExport")
            .sheet(isPresented: $showingPicker) {
                if let backend {
                    BatchExportPicker(matches: matches) { selected in
                        exporter.chooseDestination(for: selected, using: backend)
                    }
                }
            }
    }
}

private struct BatchExportPicker: View {
    let matches: [Match]
    let chooseDestination: ([Match]) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("批量导出").font(.title2.bold())
            Text("选择已保存的比赛，每场导出一个 MP4。").foregroundStyle(.secondary)
            HStack {
                Text("已选 \(selection.count) 场").foregroundStyle(.secondary)
                Spacer()
                let allSelected = matches.allSatisfy { selection.contains($0.id) }
                Button(allSelected ? "取消全选" : "全选") {
                    selection = allSelected ? [] : Set(matches.map(\.id))
                }
            }
            List(matches) { match in
                Toggle(isOn: Binding(get: { selection.contains(match.id) }, set: { enabled in
                    if enabled { selection.insert(match.id) } else { selection.remove(match.id) }
                })) {
                    VStack(alignment: .leading) {
                        Text(match.name)
                        Text("\(match.n_segments) 回合 · \(formatTime(match.duration_s))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.toggleStyle(.checkbox)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("选择导出目录…") {
                    if chooseDestination(matches.filter { selection.contains($0.id) }) { dismiss() }
                }.buttonStyle(.borderedProminent)
                    .disabled(!matches.contains { selection.contains($0.id) })
            }
        }.padding(22).frame(width: 510, height: 430)
    }
}

struct BatchExportCard: View {
    @ObservedObject var exporter: BatchExporter
    @State private var showingFailures = false

    var body: some View {
        if let progress = exporter.progress {
            VStack(alignment: .leading, spacing: 6) {
                Text("正在批量导出 · \(progress.position)/\(progress.total)").font(.headline)
                Text(progress.name).lineLimit(1)
                ProgressView(value: progress.overall)
                Button("取消批量导出", role: .cancel) { exporter.cancel() }
            }.font(.caption).padding(10).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        } else if let result = exporter.result {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("批量导出结束").font(.headline)
                    Spacer()
                    Button { exporter.result = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel("关闭导出结果")
                }
                Text(result.summary)
                HStack {
                    Button("在访达查看") { NSWorkspace.shared.open(result.folder) }
                    if !result.failures.isEmpty {
                        Button("失败详情") { showingFailures = true }
                    }
                }
            }.font(.caption).padding(10).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                .alert("导出失败项", isPresented: $showingFailures) {
                    Button("好", role: .cancel) { }
                } message: { Text(result.failures.joined(separator: "\n")) }
        } else if let error = exporter.error {
            Text("无法开始批量导出。\(error)").font(.caption).foregroundStyle(.secondary)
        }
    }
}
