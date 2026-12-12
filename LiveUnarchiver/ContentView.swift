import SwiftUI
import UIKit
import UniformTypeIdentifiers

// LiveUnarchiver v0.3 — iOS 原生风格 UI（解压 / 历史 / 设置）
// Pick an input folder (archives + volumes live there), pick an output folder,
// extract zip / rar / 7z into a fresh subfolder of the output folder.
// Nothing is copied into the app container. In LiveContainer this requires
// the per-app "Fix File Picker" (修复文件导入) setting to be enabled.
// Extraction engines live in Extractor.swift / ZipFix.swift and are unchanged.

struct HistoryRecord: Identifiable, Codable {
    var id: UUID = UUID()
    var date: Date
    var archiveName: String
    var formatLabel: String
    var success: Bool
    var outputName: String
    var message: String
    var logLines: [String]
}

struct ExtractionResult: Identifiable {
    let id = UUID()
    let success: Bool
    let message: String
}

final class Model: ObservableObject {
    @Published var log: [String] = []
    @Published var inputFolderName: String = "未选择"
    @Published var inputFolderPath: String = ""
    @Published var outputFolderName: String = "未选择"
    @Published var outputFolderPath: String = ""
    @Published var archives: [ArchiveEntry] = []
    @Published var selectedID: String?
    @Published var password: String = ""
    @Published var zipEncodingOption: ZipNameEncodingOption = .auto {
        didSet { UserDefaults.standard.set(zipEncodingOption.rawValue, forKey: "zipEncodingOption") }
    }
    @Published var isExtracting = false
    @Published var progress: Double = 0
    @Published var progressText: String = ""
    @Published var lastResult: ExtractionResult?
    @Published var history: [HistoryRecord] = []
    @Published var commonPasswords: [String] = []

    private var inputFolderURL: URL?
    private var outputFolderURL: URL?
    private var session: ExtractSession?

    var selectedArchive: ArchiveEntry? {
        archives.first { $0.id == selectedID }
    }
    var hasInputFolder: Bool { inputFolderURL != nil }
    var hasOutputFolder: Bool { outputFolderURL != nil }

    init() {
        if let raw = UserDefaults.standard.string(forKey: "zipEncodingOption"),
           let option = ZipNameEncodingOption(rawValue: raw) {
            zipEncodingOption = option
        }
        commonPasswords = UserDefaults.standard.stringArray(forKey: "commonPasswords") ?? []
        loadHistory()
        restoreBookmark(key: "inputFolderBookmark", label: "输入文件夹") { [weak self] url in
            self?.inputFolderURL = url
            self?.inputFolderName = url.lastPathComponent
            self?.inputFolderPath = url.path
            self?.listArchives()
        }
        restoreBookmark(key: "outputFolderBookmark", label: "输出目录") { [weak self] url in
            self?.outputFolderURL = url
            self?.outputFolderName = url.lastPathComponent
            self?.outputFolderPath = url.path
        }
        addLog("LiveUnarchiver v0.3.0（zip / rar / 7z，ZIP 编码判断+备用解压器）")
        addLog("LiveContainer 里请确认已开启「修复文件导入」")
    }

    func addLog(_ s: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        let line = "[\(df.string(from: Date()))] \(s)"
        if Thread.isMainThread {
            log.insert(line, at: 0)
        } else {
            DispatchQueue.main.async { [weak self] in self?.log.insert(line, at: 0) }
        }
    }

    // MARK: - Folder picking

    func pickedInputFolder(_ url: URL) {
        handlePickedFolder(url, label: "输入文件夹", key: "inputFolderBookmark") { [weak self] u in
            self?.inputFolderURL = u
            self?.inputFolderName = u.lastPathComponent
            self?.inputFolderPath = u.path
            self?.listArchives()
        }
    }

    func pickedOutputFolder(_ url: URL) {
        handlePickedFolder(url, label: "输出目录", key: "outputFolderBookmark") { [weak self] u in
            self?.outputFolderURL = u
            self?.outputFolderName = u.lastPathComponent
            self?.outputFolderPath = u.path
        }
    }

    private func handlePickedFolder(_ url: URL, label: String, key: String, assign: (URL) -> Void) {
        addLog("\(label): \(url.lastPathComponent)")
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try url.bookmarkData(options: .minimalBookmark,
                                            includingResourceValuesForKeys: nil,
                                            relativeTo: nil)
            UserDefaults.standard.set(data, forKey: key)
        } catch {
            addLog("\(label) bookmark 保存失败: \(error.localizedDescription)")
        }
        assign(url)
    }

    private func restoreBookmark(key: String, label: String, assign: (URL) -> Void) {
        guard let data = UserDefaults.standard.data(forKey: key) else { return }
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
            addLog("\(label) 已恢复: \(url.lastPathComponent)\(stale ? "（bookmark 已过期，建议重新选择）" : "")")
            assign(url)
        } catch {
            addLog("\(label) bookmark 恢复失败，请重新选择")
        }
    }

    func listArchives() {
        guard let folder = inputFolderURL else {
            addLog("还没选输入文件夹")
            return
        }
        let ok = folder.startAccessingSecurityScopedResource()
        defer { if ok { folder.stopAccessingSecurityScopedResource() } }
        do {
            let urls = try FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
                options: [.skipsHiddenFiles])
            var entries: [ArchiveEntry] = []
            for u in urls {
                let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                if isDir { continue }
                guard let (format, isFirst) = ArchiveClassifier.classify(name: u.lastPathComponent) else { continue }
                let size = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                entries.append(ArchiveEntry(id: u.path, url: u, name: u.lastPathComponent,
                                            size: Int64(size), format: format, isFirstVolume: isFirst))
            }
            archives = entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            if selectedArchive == nil { selectedID = archives.first(where: { $0.isFirstVolume })?.id }
            addLog("输入文件夹共 \(urls.count) 项，压缩包/分卷 \(archives.count) 个")
        } catch {
            addLog("列目录失败: \(error.localizedDescription)")
        }
    }

    // MARK: - Common passwords (stored on this device only, never logged)

    func addCommonPassword(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, commonPasswords.count < 5,
              !commonPasswords.contains(trimmed) else { return }
        commonPasswords.append(trimmed)
        UserDefaults.standard.set(commonPasswords, forKey: "commonPasswords")
    }

    func removeCommonPasswords(at offsets: IndexSet) {
        for i in offsets.sorted(by: >) { commonPasswords.remove(at: i) }
        UserDefaults.standard.set(commonPasswords, forKey: "commonPasswords")
    }

    // MARK: - History (local only, capped)

    private func loadHistory() {
        guard let data = UserDefaults.standard.data(forKey: "historyRecords"),
              let records = try? JSONDecoder().decode([HistoryRecord].self, from: data) else { return }
        history = records
    }

    private func saveHistory() {
        if let data = try? JSONEncoder().encode(Array(history.prefix(50))) {
            UserDefaults.standard.set(data, forKey: "historyRecords")
        }
    }

    func deleteHistory(at offsets: IndexSet) {
        for i in offsets.sorted(by: >) { history.remove(at: i) }
        saveHistory()
    }

    func clearHistory() {
        history.removeAll()
        saveHistory()
    }

    // MARK: - Extraction

    func startExtraction() {
        guard !isExtracting else { return }
        guard let archive = selectedArchive else {
            addLog("先点选一个压缩包")
            return
        }
        guard archive.isFirstVolume else {
            addLog("这是分卷的后续卷，请选第一卷（.001 / .part1.rar / .rar）")
            return
        }
        guard let input = inputFolderURL, let output = outputFolderURL else {
            addLog("先选输入文件夹和输出目录")
            return
        }
        isExtracting = true
        lastResult = nil
        progress = 0
        progressText = "准备中…"
        UIApplication.shared.isIdleTimerDisabled = true
        let enteredPassword = password
        let candidates: [String] = enteredPassword.isEmpty
            ? [""] + commonPasswords
            : [enteredPassword]
        let zipEncodingOption = self.zipEncodingOption
        let logStartCount = log.count
        let session = ExtractSession(
            onLog: { [weak self] s in self?.addLog(s) },
            onProgress: { [weak self] fraction, text in
                DispatchQueue.main.async {
                    self?.progress = fraction
                    self?.progressText = text
                }
            })
        self.session = session
        addLog("开始解压 \(archive.name)（\(archive.format.label)，\(archive.sizeText)）")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let inOK = input.startAccessingSecurityScopedResource()
            let outOK = output.startAccessingSecurityScopedResource()
            defer {
                if inOK { input.stopAccessingSecurityScopedResource() }
                if outOK { output.stopAccessingSecurityScopedResource() }
            }
            var finalSuccess = false
            var finalMessage = ""
            var outputName = ""
            for (index, candidate) in candidates.enumerated() {
                if session.cancelled { break }
                if index > 0 {
                    self?.addLog("自动尝试常用密码 \(index)/\(candidates.count - 1)…")
                    DispatchQueue.main.async {
                        self?.progress = 0
                        self?.progressText = "尝试常用密码…"
                    }
                }
                let before = Set((try? FileManager.default.contentsOfDirectory(atPath: output.path)) ?? [])
                do {
                    let dest = try Extractor(session: session).extract(
                        archive: archive, inputFolder: input, outputFolder: output, password: candidate,
                        zipEncodingOption: zipEncodingOption)
                    finalSuccess = true
                    outputName = dest.lastPathComponent
                    finalMessage = "解压完成：\(dest.lastPathComponent)（在输出目录里）"
                    self?.addLog("✅ \(finalMessage)")
                    break
                } catch {
                    finalMessage = error.localizedDescription
                    let isLast = index == candidates.count - 1
                    if !isLast && !session.cancelled {
                        // Remove only what this failed attempt created, then retry.
                        let after = Set((try? FileManager.default.contentsOfDirectory(atPath: output.path)) ?? [])
                        for name in after.subtracting(before) {
                            try? FileManager.default.removeItem(at: output.appendingPathComponent(name))
                        }
                        self?.addLog("本次尝试失败，清理残留后继续…")
                    } else {
                        self?.addLog("❌ \(finalMessage)")
                    }
                }
            }
            if session.cancelled && !finalSuccess {
                finalMessage = "已取消"
            }
            DispatchQueue.main.async { [weak self] in
                guard let strongSelf = self else { return }
                strongSelf.isExtracting = false
                strongSelf.session = nil
                UIApplication.shared.isIdleTimerDisabled = false
                strongSelf.lastResult = ExtractionResult(success: finalSuccess, message: finalMessage)
                let newLines = Array(strongSelf.log.prefix(max(0, strongSelf.log.count - logStartCount)).prefix(300))
                let record = HistoryRecord(
                    date: Date(), archiveName: archive.name, formatLabel: archive.format.label,
                    success: finalSuccess, outputName: outputName,
                    message: finalMessage, logLines: newLines)
                strongSelf.history.insert(record, at: 0)
                strongSelf.saveHistory()
            }
        }
    }

    func cancelExtraction() {
        session?.cancel()
    }
}

struct DocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let u = urls.first { onPick(u) }
        }
    }
}

// MARK: - Views (bisect stub)
struct ContentView: View {
    @StateObject private var model = Model()
    var body: some View {
        TabView {
            Text("解压 \(model.archives.count)").tabItem { Label("解压", systemName: "archivebox.fill") }
            Text("历史 \(model.history.count)").tabItem { Label("历史", systemName: "clock") }
            Text("设置").tabItem { Label("设置", systemName: "gearshape.fill") }
        }
    }
}
