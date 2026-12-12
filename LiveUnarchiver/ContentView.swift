import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Minimal prototype: verify document-picker behaviour inside LiveContainer.
// It does NOT extract archives yet. It only checks:
//  1. Can we pick a folder (input folder containing archives / volumes)?
//  2. Can we pick an output folder and write a test file into it?
//  3. Can we pick a single file in place (asCopy = false), or is it copied to Inbox?
//  4. Do security-scoped bookmarks survive relaunch?

struct PickedItem: Identifiable {
    let id = UUID()
    let name: String
    let sizeText: String
    let path: String
}

final class Model: ObservableObject {
    @Published var log: [String] = []
    @Published var inputFolderPath: String = "未选择"
    @Published var outputFolderPath: String = "未选择"
    @Published var archives: [PickedItem] = []

    private var inputFolderURL: URL?
    private var outputFolderURL: URL?

    init() {
        restoreBookmark(key: "inputFolderBookmark", label: "输入文件夹") { [weak self] url in
            self?.inputFolderURL = url
            self?.inputFolderPath = url.path
            self?.listArchives()
        }
        restoreBookmark(key: "outputFolderBookmark", label: "输出目录") { [weak self] url in
            self?.outputFolderURL = url
            self?.outputFolderPath = url.path
        }
        addLog("App 容器 Documents: \(documentsPath())")
        addLog("App 容器 Inbox 参考路径: \(documentsPath())/../Inbox")
    }

    func addLog(_ s: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        log.insert("[\(df.string(from: Date()))] \(s)", at: 0)
    }

    private func documentsPath() -> String {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path ?? "?"
    }

    // MARK: - Folder picking results

    func pickedInputFolder(_ url: URL) {
        handlePickedFolder(url, label: "输入文件夹", key: "inputFolderBookmark") { [weak self] u in
            self?.inputFolderURL = u
            self?.inputFolderPath = u.path
            self?.listArchives()
        }
    }

    func pickedOutputFolder(_ url: URL) {
        handlePickedFolder(url, label: "输出目录", key: "outputFolderBookmark") { [weak self] u in
            self?.outputFolderURL = u
            self?.outputFolderPath = u.path
        }
    }

    private func handlePickedFolder(_ url: URL, label: String, key: String, assign: (URL) -> Void) {
        addLog("\(label) 选择返回: \(url.path)")
        let ok = url.startAccessingSecurityScopedResource()
        addLog("\(label) startAccessingSecurityScopedResource = \(ok)")
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try url.bookmarkData(options: .minimalBookmark,
                                            includingResourceValuesForKeys: nil,
                                            relativeTo: nil)
            UserDefaults.standard.set(data, forKey: key)
            addLog("\(label) bookmark 已保存 (\(data.count) bytes)")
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
            addLog("\(label) bookmark 恢复: \(url.path) stale=\(stale)")
            assign(url)
        } catch {
            addLog("\(label) bookmark 恢复失败: \(error.localizedDescription)")
        }
    }

    func pickedSingleFile(_ url: URL) {
        addLog("单文件选择返回: \(url.path)")
        if url.path.contains("/Inbox/") {
            addLog("⚠️ 文件被复制到了 Inbox（copy mode），不是原地打开")
        } else {
            addLog("✅ 文件路径不在 Inbox，看起来是原地打开")
        }
        let ok = url.startAccessingSecurityScopedResource()
        addLog("单文件 startAccessingSecurityScopedResource = \(ok)")
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber {
            addLog("单文件大小: \(ByteCountFormatter.string(fromByteCount: size.int64Value, countStyle: .file))")
        }
    }

    // MARK: - Listing + write test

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
            let exts = ["zip", "rar", "7z"]
            let matched = urls.filter { u in
                let name = u.lastPathComponent.lowercased()
                return exts.contains(u.pathExtension.lowercased())
                    || name.contains(".zip.") || name.contains(".rar.") || name.contains(".7z.")
                    || name.hasSuffix(".part1.rar") || name.range(of: #"\.r\d\d$"#, options: .regularExpression) != nil
                    || name.range(of: #"\.z\d\d$"#, options: .regularExpression) != nil
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            archives = matched.map { u in
                let size = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                return PickedItem(name: u.lastPathComponent,
                                  sizeText: ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file),
                                  path: u.path)
            }
            addLog("输入文件夹共 \(urls.count) 项，其中压缩包/分卷 \(archives.count) 个")
        } catch {
            addLog("列目录失败: \(error.localizedDescription)")
        }
    }

    func writeTestFile() {
        guard let folder = outputFolderURL else {
            addLog("还没选输出目录")
            return
        }
        let ok = folder.startAccessingSecurityScopedResource()
        addLog("写测试 startAccessingSecurityScopedResource = \(ok)")
        defer { if ok { folder.stopAccessingSecurityScopedResource() } }
        let target = folder.appendingPathComponent("LiveUnarchiver-test.txt")
        let text = "LiveUnarchiver write test\n\(Date())\noutput: \(folder.path)\n"
        var coordError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &coordError) { u in
            do { try text.write(to: u, atomically: true, encoding: .utf8) }
            catch { writeError = error }
        }
        if let e = coordError {
            addLog("❌ 写测试文件协调失败: \(e.localizedDescription)")
        } else if let e = writeError {
            addLog("❌ 写测试文件失败: \(e.localizedDescription)")
        } else {
            addLog("✅ 测试文件已写入: \(target.path)")
            if target.path.hasPrefix(documentsPath()) {
                addLog("⚠️ 注意：这个路径在 App 容器 Documents 里面")
            } else {
                addLog("✅ 这个路径不在 App 容器里，是你指定的目录")
            }
        }
    }
}

struct DocumentPicker: UIViewControllerRepresentable {
    enum Kind { case folder, file }
    let kind: Kind
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = kind == .folder ? [.folder] : [.item]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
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

struct ContentView: View {
    @StateObject private var model = Model()
    @State private var showInputPicker = false
    @State private var showOutputPicker = false
    @State private var showFilePicker = false

    var body: some View {
        NavigationView {
            List {
                Section("1. 选压缩包所在文件夹") {
                    Text(model.inputFolderPath).font(.footnote).textSelection(.enabled)
                    Button("选择输入文件夹") { showInputPicker = true }
                    Button("重新列出压缩包") { model.listArchives() }
                }
                Section("压缩包 / 分卷 (\(model.archives.count))") {
                    if model.archives.isEmpty {
                        Text("暂无，先选输入文件夹").foregroundColor(.secondary)
                    }
                    ForEach(model.archives) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                            Text(item.sizeText).font(.footnote).foregroundColor(.secondary)
                        }
                    }
                }
                Section("2. 选输出目录并写测试文件") {
                    Text(model.outputFolderPath).font(.footnote).textSelection(.enabled)
                    Button("选择输出目录") { showOutputPicker = true }
                    Button("往输出目录写测试文件") { model.writeTestFile() }
                }
                Section("3. 单文件选择测试") {
                    Button("选择单个文件（原地打开）") { showFilePicker = true }
                    Text("看日志里路径是否被复制到 Inbox").font(.footnote).foregroundColor(.secondary)
                }
                Section("日志") {
                    ForEach(Array(model.log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("LiveUnarchiver 原型")
            .sheet(isPresented: $showInputPicker) {
                DocumentPicker(kind: .folder) { model.pickedInputFolder($0) }
            }
            .sheet(isPresented: $showOutputPicker) {
                DocumentPicker(kind: .folder) { model.pickedOutputFolder($0) }
            }
            .sheet(isPresented: $showFilePicker) {
                DocumentPicker(kind: .file) { model.pickedSingleFile($0) }
            }
        }
    }
}
