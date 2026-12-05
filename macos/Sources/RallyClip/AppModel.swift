import AppKit
import Foundation
import RallyClipKit
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    struct AnalysisRequest: Identifiable {
        let id = UUID()
        let urls: [URL]
        let name: String
        let isBatch: Bool
    }

    @Published var matches: [Match] = []
    @Published var selected: String?
    @Published var starting = true
    @Published var error: String?
    @Published var job: Job?
    @Published var importing = false
    @Published var search = ""
    @Published var message: String?
    @Published private(set) var pendingAnalyses: [AnalysisRequest] = []
    @Published private(set) var currentAnalysis: AnalysisRequest?
    @Published private(set) var analysisSyncError: String?
    @Published private(set) var cancelRequested = false
    var backend: Backend?
    var canNavigate: (() -> Bool)?
    let service = BackendProcess()
    let batchExporter = BatchExporter()
    private var jobID: String?
    private var monitor: Task<Void, Never>?
    var busy: Bool { importing || currentAnalysis != nil || !pendingAnalyses.isEmpty }

    func navigate(to id: String?) {
        guard id != selected else { return }
        if canNavigate?() != false { selected = id }
    }

    func start() async {
        guard backend == nil else { return }
        starting = true
        do {
            let client = try await service.start()
            matches = try await client.library()
            backend = client
        }
        catch { service.stop(); backend = nil; self.error = error.localizedDescription }
        starting = false
    }
    func reload() async throws {
        guard let backend else { return }
        matches = try await backend.library()
    }
    func chooseImport(folder: Bool, batch: Bool = false) {
        guard backend != nil, !importing, batch || !busy else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = folder; panel.canChooseFiles = !folder
        panel.allowsMultipleSelection = batch
        panel.title = batch ? "选择要批量分析的视频" : folder ? "Choose consecutive camera clips" : "Choose a tennis match"
        panel.prompt = batch ? "加入队列" : "Analyze"
        if !folder { panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie] }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if !folder {
            let urls = panel.urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            enqueue(urls.map {
                AnalysisRequest(urls: [$0], name: $0.deletingPathExtension().lastPathComponent, isBatch: batch)
            })
            return
        }
        // Busy from here, so a second choice cannot start while the folder is listed.
        importing = true; cancelRequested = false
        Task {
            defer { importing = false; if currentAnalysis == nil { cancelRequested = false } }
            do {
                // List off the main actor: a card can hold tens of thousands of files.
                let urls = FolderClips.select(try await Task.detached { try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) }.value)
                guard !urls.isEmpty else { throw RallyError.message("That folder contains no MP4, MOV or M4V clips.") }
                guard !cancelRequested else { return }
                enqueue([AnalysisRequest(urls: urls, name: url.lastPathComponent, isBatch: false)])
            } catch { self.error = error.localizedDescription }
        }
    }

    func enqueue(_ requests: [AnalysisRequest]) {
        guard let backend, !requests.isEmpty else { return }
        pendingAnalyses.append(contentsOf: requests)
        guard monitor == nil else { return }
        monitor = Task { await runAnalysisQueue(backend) }
    }

    func removePendingAnalysis(_ id: UUID) {
        pendingAnalyses.removeAll { $0.id == id }
    }

    func clearPendingAnalyses() {
        pendingAnalyses.removeAll()
    }

    private func runAnalysisQueue(_ backend: Backend) async {
        defer {
            currentAnalysis = nil
            jobID = nil
            cancelRequested = false
            analysisSyncError = nil
            monitor = nil
        }
        var ranBatch = false
        var saved = 0
        var empty = 0
        var cancelled = 0
        var failures: [String] = []
        while !pendingAnalyses.isEmpty, !Task.isCancelled {
            let item = pendingAnalyses.removeFirst()
            currentAnalysis = item
            job = nil
            jobID = nil
            cancelRequested = false
            analysisSyncError = nil
            ranBatch = ranBatch || item.isBatch
            do {
                let status = try await analyze(item, using: backend)
                if status.status == "cancelled" { cancelled += 1; continue }
                guard status.status == "completed" else {
                    throw RallyError.message(status.error ?? "Analysis failed.")
                }
                if status.library_id == nil { empty += 1 } else { saved += 1 }
                do { try await reload() } catch { self.error = error.localizedDescription }
                if !item.isBatch {
                    let body = status.library_id == nil ? "“\(item.name)”未检测到回合。" : item.name
                    CompletionNotifications.shared.post(title: "分析完成", body: body)
                    if pendingAnalyses.isEmpty {
                        if let match = status.library_id { navigate(to: match) }
                        else { message = "Analysis finished. No points were detected." }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                if item.isBatch { failures.append("\(item.name) · \(error.localizedDescription)") }
                else { self.error = error.localizedDescription }
            }
        }
        if ranBatch, !Task.isCancelled {
            let summary = "已保存 \(saved) 场 · 无回合 \(empty) 场 · 失败 \(failures.count) 场 · 已取消 \(cancelled) 场"
            message = (["批量分析结束", summary] + failures).joined(separator: "\n")
            CompletionNotifications.shared.post(title: "批量分析结束", body: summary)
        }
    }

    private func analyze(_ item: AnalysisRequest, using backend: Backend) async throws -> Job {
        let id = try await backend.importMatch(paths: item.urls.map(\.path), name: item.name)
        jobID = id
        if cancelRequested { await cancel(id, using: backend) }
        while true {
            try Task.checkCancellation()
            do {
                let status = try await backend.job(id)
                job = status
                analysisSyncError = nil
                if status.status != "in_progress" {
                    jobID = nil
                    return status
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Wait for a confirmed terminal status before starting the next request.
                analysisSyncError = error.localizedDescription
            }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    func cancel() {
        guard busy, !cancelRequested else { return }
        cancelRequested = true
        if let id = jobID, let backend { Task { await cancel(id, using: backend) } }
    }

    private func cancel(_ id: String, using backend: Backend) async {
        do { try await backend.cancel(id) }
        catch {
            guard jobID == id else { return }
            cancelRequested = false
            self.error = error.localizedDescription
        }
    }
    func rename(_ match: Match) {
        let alert = NSAlert()
        alert.messageText = "Rename Match"
        let field = NSTextField(string: match.name)
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename"); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != match.name else { return }
        Task {
            do {
                try await backend?.rename(match.id, to: name)
                try await reload()
            } catch { self.error = error.localizedDescription }
        }
    }
    func delete(_ match: Match) {
        let alert = NSAlert()
        alert.messageText = "Delete “\(match.name)”?"
        alert.informativeText = "This removes the saved analysis and edits. Original camera files stay in place."
        alert.addButton(withTitle: "Delete"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do {
                try await backend?.delete(match.id)
                if selected == match.id { selected = nil }
                try await reload()
            } catch { self.error = error.localizedDescription }
        }
    }
    func stop() { monitor?.cancel(); batchExporter.cancel(); service.stop() }
}
