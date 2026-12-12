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
        commonPasswords.remove(atOffsets: offsets)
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
        history.remove(atOffsets: offsets)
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
            DispatchQueue.main.async {
                guard let self else { return }
                self.isExtracting = false
                self.session = nil
                UIApplication.shared.isIdleTimerDisabled = false
                self.lastResult = ExtractionResult(success: finalSuccess, message: finalMessage)
                let newLines = Array(self.log.prefix(max(0, self.log.count - logStartCount)).prefix(300))
                let record = HistoryRecord(
                    date: Date(), archiveName: archive.name, formatLabel: archive.format.label,
                    success: finalSuccess, outputName: outputName,
                    message: finalMessage, logLines: newLines)
                self.history.insert(record, at: 0)
                self.saveHistory()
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

// MARK: - Shared bits

struct IconBadge: View {
    let systemName: String
    let color: Color
    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

func formatColor(_ format: ArchiveFormat) -> Color {
    switch format {
    case .zip: return .blue
    case .rar: return .orange
    case .sevenZ: return .purple
    }
}

struct EmptyStateView: View {
    let systemName: String
    let title: String
    let message: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemName)
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .listRowBackground(Color.clear)
    }
}

// MARK: - Extract tab

struct ExtractTab: View {
    @ObservedObject var model: Model
    @State private var showInputPicker = false
    @State private var showOutputPicker = false
    @State private var sheetArchive: ArchiveEntry?
    @State private var showVolumeHint = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { showInputPicker = true } label: {
                        HStack(spacing: 12) {
                            IconBadge(systemName: "folder.fill", color: .blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("输入文件夹").foregroundStyle(.primary)
                                Text(model.hasInputFolder ? model.inputFolderName : "点选压缩包所在文件夹")
                                    .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    }
                    Button { showOutputPicker = true } label: {
                        HStack(spacing: 12) {
                            IconBadge(systemName: "folder.badge.plus", color: .green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("输出目录").foregroundStyle(.primary)
                                Text(model.hasOutputFolder ? model.outputFolderName : "点选解压结果放哪里")
                                    .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    }
                } footer: {
                    Text("结果放进输出目录下以压缩包命名的子文件夹，不进 app 容器。LiveContainer 里请开启「修复文件导入」。")
                }

                Section("压缩包（\(model.archives.count)）") {
                    if model.archives.isEmpty {
                        EmptyStateView(systemName: "archivebox",
                                       title: model.hasInputFolder ? "没有压缩包" : "还没选输入文件夹",
                                       message: model.hasInputFolder
                                           ? "这个文件夹里没有 zip / rar / 7z 文件"
                                           : "先选压缩包所在的文件夹，分卷包的所有分卷要放在同一个文件夹里")
                    }
                    ForEach(model.archives) { item in
                        Button {
                            if item.isFirstVolume {
                                model.selectedID = item.id
                                model.lastResult = nil
                                sheetArchive = item
                            } else {
                                showVolumeHint = true
                            }
                        } label: {
                            HStack(spacing: 12) {
                                IconBadge(systemName: "archivebox.fill", color: formatColor(item.format))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name).foregroundStyle(.primary).lineLimit(2)
                                    Text("\(item.format.label) · \(item.sizeText)")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if !item.isFirstVolume {
                                    Text("后续分卷")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 7).padding(.vertical, 3)
                                        .background(Color.secondary.opacity(0.15), in: Capsule())
                                        .foregroundStyle(.secondary)
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .disabled(model.isExtracting)
                    }
                }

                Section {
                    DisclosureGroup("本次日志") {
                        ForEach(Array(model.log.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("解压")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        model.listArchives()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(!model.hasInputFolder || model.isExtracting)
                    .accessibilityLabel("重新列出压缩包")
                }
            }
            .sheet(isPresented: $showInputPicker) {
                DocumentPicker { model.pickedInputFolder($0) }
            }
            .sheet(isPresented: $showOutputPicker) {
                DocumentPicker { model.pickedOutputFolder($0) }
            }
            .sheet(item: $sheetArchive) { archive in
                ExtractSheet(model: model, archive: archive) {
                    showOutputPicker = true
                }
                .presentationDetents([.medium, .large])
                .interactiveDismissDisabled(model.isExtracting)
            }
            .alert("这是后续分卷", isPresented: $showVolumeHint) {
                Button("好", role: .cancel) {}
            } message: {
                Text("分卷包请选第一卷（.001 / .part1.rar / .rar）解压，其余分卷放在同一个文件夹里即可。")
            }
        }
    }
}

struct ExtractSheet: View {
    @ObservedObject var model: Model
    let archive: ArchiveEntry
    let onPickOutput: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        IconBadge(systemName: "archivebox.fill", color: formatColor(archive.format))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(archive.name).lineLimit(2)
                            Text("\(archive.format.label) · \(archive.sizeText)")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { onPickOutput() }
                    } label: {
                        HStack(spacing: 12) {
                            IconBadge(systemName: "folder.badge.plus", color: .green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("输出目录").foregroundStyle(.primary)
                                Text(model.hasOutputFolder ? model.outputFolderName : "未选择，点这里选")
                                    .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    }
                    .disabled(model.isExtracting)
                }

                Section {
                    SecureField("密码（没有就留空）", text: $model.password)
                        .textContentType(.password)
                        .disabled(model.isExtracting)
                    if archive.format == .zip {
                        Picker("ZIP 文件名编码", selection: $model.zipEncodingOption) {
                            ForEach(ZipNameEncodingOption.allCases) { option in
                                Text(option.label).tag(option)
                            }
                        }
                        .disabled(model.isExtracting)
                    }
                } footer: {
                    if model.password.isEmpty && !model.commonPasswords.isEmpty {
                        Text("密码留空时，会自动尝试设置里的 \(model.commonPasswords.count) 个常用密码。")
                    }
                }

                if model.isExtracting {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: model.progress)
                            HStack {
                                Text(model.progressText)
                                    .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                                Spacer()
                                Text("\(Int(model.progress * 100))%")
                                    .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                        Button("取消解压", role: .destructive) { model.cancelExtraction() }
                    } footer: {
                        Text("解压时请保持 app 在前台，大文件需要一些时间。")
                    }
                } else if let result = model.lastResult {
                    Section {
                        Label {
                            Text(result.message)
                        } icon: {
                            Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(result.success ? Color.green : Color.red)
                        }
                    }
                }

                if !model.isExtracting {
                    Section {
                        Button {
                            model.startExtraction()
                        } label: {
                            Text("开始解压")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                        }
                        .disabled(!model.hasOutputFolder)
                    }
                }
            }
            .navigationTitle("解压")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .disabled(model.isExtracting)
                }
            }
        }
    }
}

// MARK: - History tab

struct HistoryTab: View {
    @ObservedObject var model: Model

    var body: some View {
        NavigationStack {
            List {
                if model.history.isEmpty {
                    EmptyStateView(systemName: "clock.arrow.circlepath",
                                   title: "还没有解压记录",
                                   message: "解压过的压缩包会记录在这里，点开可以看当次日志")
                }
                ForEach(model.history) { record in
                    NavigationLink {
                        HistoryDetail(record: record)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: record.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(record.success ? Color.green : Color.red)
                                .font(.title3)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(record.archiveName).lineLimit(1)
                                Text("\(record.formatLabel) · \(record.date.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .onDelete { model.deleteHistory(at: $0) }
            }
            .navigationTitle("历史")
            .toolbar {
                if !model.history.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("清空", role: .destructive) { model.clearHistory() }
                    }
                }
            }
        }
    }
}

struct HistoryDetail: View {
    let record: HistoryRecord

    var body: some View {
        List {
            Section {
                LabeledContent("压缩包", value: record.archiveName)
                LabeledContent("格式", value: record.formatLabel)
                LabeledContent("时间", value: record.date.formatted(date: .abbreviated, time: .standard))
                LabeledContent("结果", value: record.success ? "成功" : "失败")
                if !record.outputName.isEmpty {
                    LabeledContent("输出文件夹", value: record.outputName)
                }
                Text(record.message).font(.footnote).foregroundStyle(.secondary)
            }
            Section("日志") {
                if record.logLines.isEmpty {
                    Text("无日志").foregroundStyle(.secondary)
                }
                ForEach(Array(record.logLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle("解压记录")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Settings tab

struct SettingsTab: View {
    @ObservedObject var model: Model
    @State private var newPassword = ""

    private var versionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.3.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? version : "\(version) (\(build))"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("ZIP 文件名编码", selection: $model.zipEncodingOption) {
                        ForEach(ZipNameEncodingOption.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                } header: {
                    Text("解压")
                } footer: {
                    Text("默认「自动」会判断 UTF-8 / GBK / Shift-JIS / Big5。中文名乱码时可手动指定。")
                }

                Section {
                    ForEach(Array(model.commonPasswords.enumerated()), id: \.offset) { _, password in
                        HStack(spacing: 12) {
                            IconBadge(systemName: "key.fill", color: .orange)
                            Text(String(repeating: "•", count: min(max(password.count, 4), 16)))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { model.removeCommonPasswords(at: $0) }
                    if model.commonPasswords.count < 5 {
                        HStack {
                            SecureField("添加常用密码", text: $newPassword)
                                .textContentType(.password)
                            Button("添加") {
                                model.addCommonPassword(newPassword)
                                newPassword = ""
                            }
                            .disabled(newPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                } header: {
                    Text("常用密码（\(model.commonPasswords.count)/5）")
                } footer: {
                    Text("只保存在本机 app 内，不上传不同步。解压时密码留空会自动尝试（最多 5 个），左滑可删除。")
                }

                Section("关于") {
                    LabeledContent("版本", value: versionText)
                    LabeledContent("支持格式", value: "zip / rar / 7z")
                    Text("在 LiveContainer 里使用时，请为本 app 开启「修复文件导入」，否则选不了文件夹。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
        }
    }
}

// MARK: - Root

struct ContentView: View {
    @StateObject private var model = Model()

    var body: some View {
        TabView {
            ExtractTab(model: model)
                .tabItem { Label("解压", systemName: "archivebox.fill") }
            HistoryTab(model: model)
                .tabItem { Label("历史", systemName: "clock.arrow.circlepath") }
            SettingsTab(model: model)
                .tabItem { Label("设置", systemName: "gearshape.fill") }
        }
    }
}

// v0.3.0 native UI + icon

// v0.3.0
