import AppKit
import Combine
import RallyClipKit

@MainActor
final class BatchExporter: ObservableObject {
    struct Progress {
        let id = UUID()
        let name: String
        let position: Int
        let total: Int
        var fraction = 0.0

        var overall: Double { (Double(position - 1) + fraction) / Double(total) }
    }

    struct Result {
        let exported: Int
        let failures: [String]
        let cancelled: Bool
        let folder: URL

        var summary: String {
            "已导出 \(exported) 个 · 失败 \(failures.count) 个" + (cancelled ? " · 已取消剩余任务" : "")
        }
    }

    @Published private(set) var progress: Progress?
    @Published private(set) var error: String?
    @Published var result: Result?
    private let exporter = VideoExporter()
    private var task: Task<Void, Never>?
    var isRunning: Bool { progress != nil }

    func chooseDestination(for matches: [Match], using backend: Backend) -> Bool {
        guard !matches.isEmpty, !isRunning else { return false }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "导出到此处"
        guard panel.runModal() == .OK, let directory = panel.url else { return false }
        start(matches, using: backend, in: directory)
        return true
    }

    func start(_ matches: [Match], using backend: Backend, in directory: URL) {
        guard let first = matches.first, task == nil else { return }
        error = nil
        result = nil
        progress = Progress(name: first.name, position: 1, total: matches.count)
        task = Task { await run(matches, using: backend, in: directory) }
    }

    func cancel() { task?.cancel() }
    func waitUntilFinished() async { await task?.value }

    private func run(_ matches: [Match], using backend: Backend, in directory: URL) async {
        defer { task = nil; progress = nil }
        let folder = directory.appendingPathComponent("RallyClip 批量导出 \(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch {
            self.error = error.localizedDescription
            return
        }

        var exported = 0
        var failures: [String] = []
        for (index, match) in matches.enumerated() {
            if Task.isCancelled { break }
            let item = Progress(name: match.name, position: index + 1, total: matches.count)
            progress = item
            do {
                let points = try await backend.points(match.id).segments
                guard !points.isEmpty else { throw RallyError.message("没有可导出的回合。") }
                let sources = try await backend.sources(match.id)
                let destination = folder.appendingPathComponent(Self.filename(for: match.name, position: item.position))
                try await exporter.export(sources: sources, points: points, to: destination) { [weak self] value in
                    Task { @MainActor [weak self] in
                        guard self?.progress?.id == item.id else { return }
                        self?.progress?.fraction = value
                    }
                }
                exported += 1
            } catch is CancellationError {
                break
            } catch {
                if Task.isCancelled { break }
                failures.append("\(match.name) · \(error.localizedDescription)")
            }
        }

        let result = Result(exported: exported, failures: failures, cancelled: Task.isCancelled, folder: folder)
        self.result = result
        CompletionNotifications.shared.post(title: "批量导出结束", body: result.summary)
    }

    static func filename(for name: String, position: Int) -> String {
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        let namePart = name.components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let safeName = String(namePart.unicodeScalars.prefix(50))
        return "\(String(format: "%03d", position))_\(safeName.isEmpty ? "比赛" : safeName)_points.mp4"
    }
}
