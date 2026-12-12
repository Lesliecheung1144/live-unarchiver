import SwiftUI
import UIKit
import UniformTypeIdentifiers

// LiveUnarchiver v0.2
// Pick an input folder (archives + volumes live there), pick an output folder,
// extract zip / rar / 7z into a fresh subfolder of the output folder.
// Nothing is copied into the app container. In LiveContainer this requires
// the per-app "Fix File Picker" (修复文件导入) setting to be enabled.

final class Model: ObservableObject {
    @Published var log: [String] = []
    @Published var inputFolderPath: String = "未选择"
    @Published var outputFolderPath: String = "未选择"
    @Published var archives: [ArchiveEntry] = []
    @Published var selectedID: String?
    @Published var password: String = ""
    @Published var zipEncodingOption: ZipNameEncodingOption = .auto
    @Published var isExtracting = false
    @Published var progress: Double = 0
    @Published var progressText: String = ""

    private var inputFolderURL: URL?
    private var outputFolderURL: URL?
    private var session: ExtractSession?

    var selectedArchive: ArchiveEntry? {
        archives.first { $0.id == selectedID }
    }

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
        addLog("LiveUnarchiver v0.2.2（zip / rar / 7z，ZIP 编码判断+备用解压器）")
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
        progress = 0
        progressText = "准备中…"
        UIApplication.shared.isIdleTimerDisabled = true
        let password = self.password
        let zipEncodingOption = self.zipEncodingOption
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
            do {
                let dest = try Extractor(session: session).extract(
                    archive: archive, inputFolder: input, outputFolder: output, password: password,
                    zipEncodingOption: zipEncodingOption)
                self?.addLog("✅ 解压完成: \(dest.lastPathComponent)（在输出目录里）")
            } catch {
                self?.addLog("❌ \(error.localizedDescription)")
            }
            DispatchQueue.main.async {
                self?.isExtracting = false
                self?.session = nil
                UIApplication.shared.isIdleTimerDisabled = false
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

struct ContentView: View {
    @StateObject private var model = Model()
    @State private var showInputPicker = false
    @State private var showOutputPicker = false

    var body: some View {
        NavigationView {
            List {
                Section("1. 压缩包所在文件夹") {
                    Text(model.inputFolderPath).font(.footnote).textSelection(.enabled)
                    Button("选择输入文件夹") { showInputPicker = true }
                        .disabled(model.isExtracting)
                    Button("重新列出压缩包") { model.listArchives() }
                        .disabled(model.isExtracting)
                }
                Section("2. 点选要解压的压缩包 (\(model.archives.count))") {
                    if model.archives.isEmpty {
                        Text("暂无，先选输入文件夹").foregroundColor(.secondary)
                    }
                    ForEach(model.archives) { item in
                        Button {
                            model.selectedID = item.id
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name).foregroundColor(.primary)
                                    Text("\(item.format.label) · \(item.sizeText)\(item.isFirstVolume ? "" : " · 后续分卷")")
                                        .font(.footnote).foregroundColor(.secondary)
                                }
                                Spacer()
                                if model.selectedID == item.id {
                                    Image(systemName: "checkmark.circle.fill").foregroundColor(.accentColor)
                                }
                            }
                        }
                        .disabled(model.isExtracting)
                    }
                }
                Section("3. 输出目录（结果放进同名子文件夹）") {
                    Text(model.outputFolderPath).font(.footnote).textSelection(.enabled)
                    Button("选择输出目录") { showOutputPicker = true }
                        .disabled(model.isExtracting)
                }
                Section("4. 解压") {
                    SecureField("密码（没有就留空）", text: $model.password)
                        .disabled(model.isExtracting)
                    Picker("ZIP 文件名编码", selection: $model.zipEncodingOption) {
                        ForEach(ZipNameEncodingOption.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .disabled(model.isExtracting)
                    if model.isExtracting {
                        ProgressView(value: model.progress)
                        Text(model.progressText).font(.footnote).foregroundColor(.secondary)
                        Button("取消解压", role: .destructive) { model.cancelExtraction() }
                    } else {
                        Button("开始解压") { model.startExtraction() }
                            .disabled(model.selectedArchive == nil)
                    }
                    Text("解压时请保持 app 在前台，大文件需要一些时间")
                        .font(.footnote).foregroundColor(.secondary)
                }
                Section("日志") {
                    ForEach(Array(model.log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("LiveUnarchiver")
            .sheet(isPresented: $showInputPicker) {
                DocumentPicker { model.pickedInputFolder($0) }
            }
            .sheet(isPresented: $showOutputPicker) {
                DocumentPicker { model.pickedOutputFolder($0) }
            }
        }
    }
}
