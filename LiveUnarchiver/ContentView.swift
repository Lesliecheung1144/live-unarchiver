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

// MARK: - Views (conservative SwiftUI, iOS 16; bodies split into small
// structs so the type checker never sees one huge expression)

struct IconBadge: View {
    let systemName: String
    let color: Color
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7).fill(color).frame(width: 30, height: 30)
            Image(systemName: systemName).font(.system(size: 15, weight: .semibold)).foregroundColor(.white)
        }
    }
}

func formatColor(_ format: ArchiveFormat) -> Color {
    switch format {
    case .zip: return Color.blue
    case .rar: return Color.orange
    case .sevenZ: return Color.purple
    }
}

struct FolderRow: View {
    let title: String
    let subtitle: String
    let systemName: String
    let color: Color
    var body: some View {
        HStack(spacing: 12) {
            IconBadge(systemName: systemName, color: color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundColor(.primary)
                Text(subtitle).font(.footnote).foregroundColor(.secondary).lineLimit(1)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.footnote).foregroundColor(.secondary)
        }
    }
}

struct ArchiveRow: View {
    let item: ArchiveEntry
    var body: some View {
        HStack(spacing: 12) {
            IconBadge(systemName: "archivebox.fill", color: formatColor(item.format))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).foregroundColor(.primary).lineLimit(2)
                Text(item.format.label + " · " + item.sizeText).font(.footnote).foregroundColor(.secondary)
            }
            Spacer()
            if item.isFirstVolume {
                Image(systemName: "chevron.right").font(.footnote).foregroundColor(.secondary)
            } else {
                Text("后续分卷").font(.caption2).foregroundColor(.secondary)
            }
        }
    }
}

struct LogLinesView: View {
    let lines: [String]
    var body: some View {
        ForEach(Array(lines.enumerated()), id: \.offset) { pair in
            Text(pair.element).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
        }
    }
}

struct FolderSection: View {
    @ObservedObject var model: Model
    @Binding var showInputPicker: Bool
    @Binding var showOutputPicker: Bool
    var body: some View {
        Section(header: Text("文件夹")) {
            Button(action: { showInputPicker = true }) {
                FolderRow(title: "输入文件夹",
                          subtitle: model.hasInputFolder ? model.inputFolderName : "点选压缩包所在文件夹",
                          systemName: "folder.fill", color: Color.blue)
            }
            Button(action: { showOutputPicker = true }) {
                FolderRow(title: "输出目录",
                          subtitle: model.hasOutputFolder ? model.outputFolderName : "点选解压结果放哪里",
                          systemName: "folder.badge.plus", color: Color.green)
            }
            Text("结果放进输出目录下以压缩包命名的子文件夹，不进 app 容器。LiveContainer 里请开启「修复文件导入」。")
                .font(.footnote).foregroundColor(.secondary)
        }
    }
}

struct ArchiveListSection: View {
    @ObservedObject var model: Model
    @Binding var sheetArchive: ArchiveEntry?
    @Binding var showVolumeHint: Bool
    var body: some View {
        Section(header: Text("压缩包（\(model.archives.count)）")) {
            if model.archives.isEmpty {
                Text(model.hasInputFolder ? "这个文件夹里没有 zip / rar / 7z 文件" : "先选压缩包所在的文件夹，分卷包的所有分卷要放在同一个文件夹里")
                    .foregroundColor(.secondary)
            }
            ForEach(model.archives) { item in
                Button(action: {
                    if item.isFirstVolume {
                        model.selectedID = item.id
                        model.lastResult = nil
                        sheetArchive = item
                    } else {
                        showVolumeHint = true
                    }
                }) {
                    ArchiveRow(item: item)
                }
                .disabled(model.isExtracting)
            }
        }
    }
}

struct ExtractTab: View {
    @ObservedObject var model: Model
    @State private var showInputPicker = false
    @State private var showOutputPicker = false
    @State private var sheetArchive: ArchiveEntry?
    @State private var showVolumeHint = false

    var body: some View {
        NavigationView {
            List {
                FolderSection(model: model, showInputPicker: $showInputPicker,
                              showOutputPicker: $showOutputPicker)
                ArchiveListSection(model: model, sheetArchive: $sheetArchive,
                                   showVolumeHint: $showVolumeHint)
                Section(header: Text("本次日志")) {
                    LogLinesView(lines: model.log)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("解压")
            .navigationBarItems(trailing: refreshButton)
            .sheet(isPresented: $showInputPicker) {
                DocumentPicker { model.pickedInputFolder($0) }
            }
            .sheet(isPresented: $showOutputPicker) {
                DocumentPicker { model.pickedOutputFolder($0) }
            }
            .sheet(item: $sheetArchive) { archive in
                ExtractSheet(model: model, archive: archive)
            }
            .alert(isPresented: $showVolumeHint) {
                Alert(title: Text("这是后续分卷"),
                      message: Text("分卷包请选第一卷（.001 / .part1.rar / .rar）解压，其余分卷放在同一个文件夹里即可。"),
                      dismissButton: .default(Text("好")))
            }
        }
        .navigationViewStyle(.stack)
    }

    private var refreshButton: some View {
        Button(action: { model.listArchives() }) {
            Image(systemName: "arrow.clockwise")
        }
        .disabled(!model.hasInputFolder || model.isExtracting)
    }
}

struct ExtractOptionsSection: View {
    @ObservedObject var model: Model
    let archive: ArchiveEntry
    var body: some View {
        Section(header: Text("选项")) {
            SecureField("密码（没有就留空）", text: $model.password)
                .disabled(model.isExtracting)
            if archive.format == .zip {
                Picker("ZIP 文件名编码", selection: $model.zipEncodingOption) {
                    ForEach(ZipNameEncodingOption.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .disabled(model.isExtracting)
            }
            if model.password.isEmpty && !model.commonPasswords.isEmpty {
                Text("密码留空时，会自动尝试设置里的 \(model.commonPasswords.count) 个常用密码。")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
    }
}

struct ExtractProgressSection: View {
    @ObservedObject var model: Model
    var body: some View {
        Section(header: Text("解压中")) {
            ProgressView(value: model.progress)
            HStack {
                Text(model.progressText).font(.footnote).foregroundColor(.secondary).lineLimit(2)
                Spacer()
                Text("\(Int(model.progress * 100))%").font(.footnote).foregroundColor(.secondary)
            }
            Button(action: { model.cancelExtraction() }) {
                Text("取消解压").foregroundColor(.red)
            }
            Text("解压时请保持 app 在前台，大文件需要一些时间。")
                .font(.footnote).foregroundColor(.secondary)
        }
    }
}

struct ExtractResultSection: View {
    let result: ExtractionResult
    var body: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundColor(result.success ? Color.green : Color.red)
                Text(result.message)
            }
        }
    }
}

struct ExtractSheet: View {
    @ObservedObject var model: Model
    let archive: ArchiveEntry
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        NavigationView {
            List {
                Section {
                    ArchiveRow(item: archive)
                    HStack(spacing: 12) {
                        IconBadge(systemName: "folder.badge.plus", color: Color.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("输出目录")
                            Text(model.hasOutputFolder ? model.outputFolderName : "未选择，请先关闭面板在解压页选择")
                                .font(.footnote).foregroundColor(.secondary).lineLimit(1)
                        }
                    }
                }
                ExtractOptionsSection(model: model, archive: archive)
                if model.isExtracting {
                    ExtractProgressSection(model: model)
                } else {
                    if let result = model.lastResult {
                        ExtractResultSection(result: result)
                    }
                    Section {
                        Button(action: { model.startExtraction() }) {
                            Text("开始解压").font(.headline).frame(maxWidth: .infinity)
                        }
                        .disabled(!model.hasOutputFolder)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("解压")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarItems(leading: closeButton)
        }
        .navigationViewStyle(.stack)
    }

    private var closeButton: some View {
        Button("关闭") { presentationMode.wrappedValue.dismiss() }
            .disabled(model.isExtracting)
    }
}

struct HistoryRow: View {
    let record: HistoryRecord
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: record.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundColor(record.success ? Color.green : Color.red)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.archiveName).lineLimit(1)
                Text(record.formatLabel + " · " + dateText(record.date))
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
    }
}

struct HistoryTab: View {
    @ObservedObject var model: Model

    var body: some View {
        NavigationView {
            List {
                if model.history.isEmpty {
                    Text("还没有解压记录。解压过的压缩包会记录在这里，点开可以看当次日志。")
                        .foregroundColor(.secondary)
                }
                ForEach(model.history) { record in
                    NavigationLink(destination: HistoryDetail(record: record)) {
                        HistoryRow(record: record)
                    }
                }
                .onDelete { offsets in model.deleteHistory(at: offsets) }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("历史")
            .navigationBarItems(trailing: clearButton)
        }
        .navigationViewStyle(.stack)
    }

    private var clearButton: some View {
        Button("清空") { model.clearHistory() }
            .disabled(model.history.isEmpty)
    }
}

func dateText(_ date: Date) -> String {
    let df = DateFormatter()
    df.dateStyle = .medium
    df.timeStyle = .short
    return df.string(from: date)
}

struct InfoRow: View {
    let title: String
    let value: String
    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundColor(.secondary).multilineTextAlignment(.trailing)
        }
    }
}

struct HistoryDetail: View {
    let record: HistoryRecord

    var body: some View {
        List {
            Section {
                InfoRow(title: "压缩包", value: record.archiveName)
                InfoRow(title: "格式", value: record.formatLabel)
                InfoRow(title: "时间", value: dateText(record.date))
                InfoRow(title: "结果", value: record.success ? "成功" : "失败")
                if !record.outputName.isEmpty {
                    InfoRow(title: "输出文件夹", value: record.outputName)
                }
                Text(record.message).font(.footnote).foregroundColor(.secondary)
            }
            Section(header: Text("日志")) {
                if record.logLines.isEmpty {
                    Text("无日志").foregroundColor(.secondary)
                }
                LogLinesView(lines: record.logLines)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("解压记录")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct CommonPasswordsSection: View {
    @ObservedObject var model: Model
    @Binding var newPassword: String
    var body: some View {
        Section(header: Text("常用密码（\(model.commonPasswords.count)/5）")) {
            ForEach(Array(model.commonPasswords.enumerated()), id: \.offset) { pair in
                HStack(spacing: 12) {
                    IconBadge(systemName: "key.fill", color: Color.orange)
                    Text(String(repeating: "•", count: min(max(pair.element.count, 4), 16)))
                        .foregroundColor(.secondary)
                }
            }
            .onDelete { offsets in model.removeCommonPasswords(at: offsets) }
            if model.commonPasswords.count < 5 {
                HStack {
                    SecureField("添加常用密码", text: $newPassword)
                    Button("添加") {
                        model.addCommonPassword(newPassword)
                        newPassword = ""
                    }
                    .disabled(newPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            Text("只保存在本机 app 内，不上传不同步。解压时密码留空会自动尝试（最多 5 个），左滑可删除。")
                .font(.footnote).foregroundColor(.secondary)
        }
    }
}

struct SettingsTab: View {
    @ObservedObject var model: Model
    @State private var newPassword = ""

    var versionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.3.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? version : version + " (" + build + ")"
    }

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("解压")) {
                    Picker("ZIP 文件名编码", selection: $model.zipEncodingOption) {
                        ForEach(ZipNameEncodingOption.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    Text("默认「自动」会判断 UTF-8 / GBK / Shift-JIS / Big5。中文名乱码时可手动指定。")
                        .font(.footnote).foregroundColor(.secondary)
                }
                CommonPasswordsSection(model: model, newPassword: $newPassword)
                Section(header: Text("关于")) {
                    InfoRow(title: "版本", value: versionText)
                    InfoRow(title: "支持格式", value: "zip / rar / 7z")
                    Text("在 LiveContainer 里使用时，请为本 app 开启「修复文件导入」，否则选不了文件夹。")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("设置")
        }
        .navigationViewStyle(.stack)
    }
}

struct ContentView: View {
    @StateObject private var model = Model()

    var body: some View {
        TabView {
            ExtractTab(model: model)
                .tabItem { Label("解压", systemImage: "archivebox.fill") }
            HistoryTab(model: model)
                .tabItem { Label("历史", systemImage: "clock.arrow.circlepath") }
            SettingsTab(model: model)
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
        }
    }
}
