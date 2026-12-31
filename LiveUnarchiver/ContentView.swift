import SwiftUI
import UIKit
import UniformTypeIdentifiers

// LiveUnarchiver v0.5 — iOS 原生风格 UI（解压 / 压缩 / 删除 / 历史 / 设置）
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
    var kind: String? // "解压" / "压缩" / "删除"; nil for records from v0.3 and earlier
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
    // Compression state
    @Published var compressSources: [URL] = []
    @Published var compressBaseName: String = ""
    @Published var compressFormat: CompressFormat = .zip
    @Published var compressLevel: CompressLevel = .standard
    @Published var compressPassword: String = ""
    @Published var splitOption: SplitOption = .none
    @Published var splitCustomMB: String = "200"
    @Published var excludeJunk: Bool = true
    @Published var isCompressing = false
    @Published var compressProgress: Double = 0
    @Published var compressProgressText: String = ""
    @Published var compressResult: ExtractionResult?
    // Deletion state (permanent, with progress; see Deleter.swift)
    @Published var deleteFolderName: String = "未选择"
    @Published var deleteFolderPath: String = ""
    @Published var deleteCurrentName: String = "" // subfolder being browsed; "" = picked folder itself
    @Published var deleteCandidates: [DeleteCandidate] = []
    @Published var selectedDeleteIDs: Set<String> = []
    @Published var isScanningDelete = false
    @Published var deleteScanText: String = ""
    @Published var showDeleteConfirm = false
    @Published var isDeleting = false
    @Published var deleteProgress: Double = 0
    @Published var deleteProgressText: String = ""
    @Published var deleteResult: ExtractionResult?

    private var inputFolderURL: URL?
    private var outputFolderURL: URL?
    private var deleteFolderURL: URL? // picked folder; its security scope covers subfolders
    private var deleteCurrentURL: URL? // browsed subfolder under deleteFolderURL; nil = the picked folder
    private var session: ExtractSession?
    private var compressSession: ExtractSession?
    private var deleteCancelFlag: DeleteCancelFlag?
    private(set) var pendingDeletePlan: DeletePlan?

    var selectedArchive: ArchiveEntry? {
        archives.first { $0.id == selectedID }
    }
    var hasInputFolder: Bool { inputFolderURL != nil }
    var hasOutputFolder: Bool { outputFolderURL != nil }
    var hasDeleteFolder: Bool { deleteFolderURL != nil }
    var isDeleteBusy: Bool { isScanningDelete || isDeleting }
    var isInDeleteSubfolder: Bool { deleteCurrentURL != nil }
    private var currentDeleteURL: URL? { deleteCurrentURL ?? deleteFolderURL }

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
        restoreBookmark(key: "deleteFolderBookmark", label: "删除所在文件夹") { [weak self] url in
            self?.deleteFolderURL = url
            self?.deleteFolderName = url.lastPathComponent
            self?.deleteFolderPath = url.path
            self?.listDeleteCandidates()
        }
        addLog("LiveUnarchiver v0.5.2（解压 zip / rar / 7z / tar 系列；压缩 zip / 7z / tar 系列；永久删除带进度）")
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

    func pickedDeleteFolder(_ url: URL) {
        handlePickedFolder(url, label: "删除所在文件夹", key: "deleteFolderBookmark") { [weak self] u in
            self?.deleteFolderURL = u
            self?.deleteFolderName = u.lastPathComponent
            self?.deleteFolderPath = u.path
            self?.deleteCurrentURL = nil
            self?.deleteCurrentName = ""
            self?.selectedDeleteIDs = []
            self?.deleteResult = nil
            self?.listDeleteCandidates()
        }
    }

    /// Borrow the already-picked input/output folder as the delete parent
    /// (extracted folders live in the output folder, archives in the input
    /// folder). In-memory only; picking a folder in the delete tab is what
    /// gets remembered across launches.
    func useInputFolderForDelete() {
        guard let url = inputFolderURL else { return }
        adoptDeleteFolder(url, label: "输入文件夹")
    }

    func useOutputFolderForDelete() {
        guard let url = outputFolderURL else { return }
        adoptDeleteFolder(url, label: "输出目录")
    }

    private func adoptDeleteFolder(_ url: URL, label: String) {
        deleteFolderURL = url
        deleteFolderName = url.lastPathComponent
        deleteFolderPath = url.path
        deleteCurrentURL = nil
        deleteCurrentName = ""
        selectedDeleteIDs = []
        deleteResult = nil
        addLog("删除所在文件夹: \(url.lastPathComponent)（借用\(label)）")
        listDeleteCandidates()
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
        guard !isDeleteBusy else {
            addLog("正在删除，等删除结束再解压")
            return
        }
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
        // TAR has no password support; never waste attempts on it.
        let candidates: [String] = archive.format.isTarFamily
            ? [""]
            : (enteredPassword.isEmpty ? [""] + commonPasswords : [enteredPassword])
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
                    message: finalMessage, logLines: newLines, kind: "解压")
                strongSelf.history.insert(record, at: 0)
                strongSelf.saveHistory()
            }
        }
    }

    func cancelExtraction() {
        session?.cancel()
    }

    // MARK: - Compression

    func pickedCompressSources(_ urls: [URL]) {
        compressSources = urls
        compressResult = nil
        if compressBaseName.isEmpty, let first = urls.first {
            compressBaseName = (first.lastPathComponent as NSString).deletingPathExtension
        }
        addLog("压缩源已选 \(urls.count) 项: \(urls.map { $0.lastPathComponent }.joined(separator: ", "))")
    }

    func removeCompressSource(at offsets: IndexSet) {
        for i in offsets.sorted(by: >) { compressSources.remove(at: i) }
    }

    func startCompression() {
        guard !isCompressing else { return }
        guard !isDeleteBusy else {
            addLog("正在删除，等删除结束再压缩")
            return
        }
        guard !compressSources.isEmpty else {
            addLog("先选要压缩的文件或文件夹")
            return
        }
        guard let output = outputFolderURL else {
            addLog("先选输出目录")
            return
        }
        let sources = compressSources
        let format = compressFormat
        let level = compressLevel
        let password = compressPassword
        let splitBytes = splitOption.bytes(customMB: splitCustomMB)
        if splitOption == .custom && splitBytes <= 0 {
            addLog("自定义分卷大小无效，请输入 MB 数")
            return
        }
        let baseName = compressBaseName
        let excludeJunk = self.excludeJunk
        isCompressing = true
        compressResult = nil
        compressProgress = 0
        compressProgressText = "准备中…"
        UIApplication.shared.isIdleTimerDisabled = true
        let logStartCount = log.count
        let session = ExtractSession(
            onLog: { [weak self] s in self?.addLog(s) },
            onProgress: { [weak self] fraction, text in
                DispatchQueue.main.async {
                    self?.compressProgress = fraction
                    self?.compressProgressText = text
                }
            })
        compressSession = session
        addLog("开始压缩为 \(format.label)（\(level.label)\(password.isEmpty || !format.supportsPassword ? "" : "，带密码")）")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var accessed: [URL] = []
            for u in sources + [output] {
                if u.startAccessingSecurityScopedResource() { accessed.append(u) }
            }
            defer { accessed.forEach { $0.stopAccessingSecurityScopedResource() } }
            var finalSuccess = false
            var finalMessage = ""
            var outputName = ""
            do {
                let outcome = try Compressor(session: session).compress(
                    sources: sources, outputFolder: output, baseName: baseName,
                    format: format, level: level, password: password,
                    splitBytes: splitBytes, excludeJunk: excludeJunk)
                finalSuccess = true
                outputName = outcome.outputName
                let ratio = outcome.totalInputBytes > 0
                    ? Int(Double(outcome.outputBytes) / Double(outcome.totalInputBytes) * 100) : 0
                finalMessage = "压缩完成：\(outcome.outputName)"
                    + (outcome.volumeCount > 1 ? "（共 \(outcome.volumeCount) 卷）" : "")
                    + "，\(ByteCountFormatter.string(fromByteCount: outcome.totalInputBytes, countStyle: .file))"
                    + " → \(ByteCountFormatter.string(fromByteCount: outcome.outputBytes, countStyle: .file))"
                    + "（\(ratio)%）"
                self?.addLog("✅ \(finalMessage)")
            } catch {
                finalMessage = error.localizedDescription
                self?.addLog("❌ \(finalMessage)")
            }
            DispatchQueue.main.async { [weak self] in
                guard let strongSelf = self else { return }
                strongSelf.isCompressing = false
                strongSelf.compressSession = nil
                UIApplication.shared.isIdleTimerDisabled = false
                strongSelf.compressResult = ExtractionResult(success: finalSuccess, message: finalMessage)
                let newLines = Array(strongSelf.log.prefix(max(0, strongSelf.log.count - logStartCount)).prefix(300))
                let record = HistoryRecord(
                    date: Date(),
                    archiveName: outputName.isEmpty ? baseName + "." + format.fileExtension : outputName,
                    formatLabel: format.label, success: finalSuccess,
                    outputName: outputName, message: finalMessage,
                    logLines: newLines, kind: "压缩")
                strongSelf.history.insert(record, at: 0)
                strongSelf.saveHistory()
            }
        }
    }

    func cancelCompression() {
        compressSession?.cancel()
    }

    // MARK: - Permanent deletion (with progress, never via Recently Deleted)

    func listDeleteCandidates() {
        guard let root = deleteFolderURL, let folder = currentDeleteURL else { return }
        // Security scope lives on the picked folder and covers everything
        // under it, including browsed subfolders such as .Trash.
        let ok = root.startAccessingSecurityScopedResource()
        defer { if ok { root.stopAccessingSecurityScopedResource() } }
        do {
            // Hidden items included: they take space too, and hiding them
            // would leave folders that can never be fully removed. This is
            // also what makes .Trash visible when the picked folder is the
            // local File Provider Storage root.
            let urls = try FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
                options: [])
            var candidates: [DeleteCandidate] = []
            for u in urls {
                let values = try? u.resourceValues(
                    forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
                let isDir = values?.isDirectory == true && values?.isSymbolicLink != true
                candidates.append(DeleteCandidate(
                    id: u.path, url: u, name: u.lastPathComponent,
                    isDirectory: isDir,
                    fileSize: isDir ? 0 : Int64(values?.fileSize ?? 0)))
            }
            candidates.sort {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            deleteCandidates = candidates
            selectedDeleteIDs = selectedDeleteIDs.intersection(Set(candidates.map { $0.id }))
            addLog("删除所在文件夹「\(folder.lastPathComponent)」共 \(candidates.count) 项")
        } catch {
            addLog("列删除目录失败: \(error.localizedDescription)")
        }
    }

    func selectAllDeleteCandidates() {
        selectedDeleteIDs = Set(deleteCandidates
            .filter { $0.name != ".Trash" }
            .map { $0.id })
        deleteResult = nil
    }

    func clearDeleteSelection() {
        selectedDeleteIDs = []
        deleteResult = nil
    }

    func toggleDeleteSelection(_ candidate: DeleteCandidate) {
        // Never delete the trash folder itself; enter it and delete the
        // stuck items inside instead.
        if candidate.name == ".Trash" {
            addLog(".Trash 是废纸篓目录本身，不要删它；点右侧「进入」，在里面勾选要彻底删掉的项目")
            return
        }
        if selectedDeleteIDs.contains(candidate.id) {
            selectedDeleteIDs.remove(candidate.id)
        } else {
            selectedDeleteIDs.insert(candidate.id)
        }
        deleteResult = nil
    }

    func enterDeleteSubfolder(_ candidate: DeleteCandidate) {
        guard candidate.isDirectory, !isDeleteBusy else { return }
        deleteCurrentURL = candidate.url
        deleteCurrentName = candidate.name
        selectedDeleteIDs = []
        deleteResult = nil
        addLog("进入子文件夹「\(candidate.name)」")
        listDeleteCandidates()
    }

    func goUpDeleteFolder() {
        guard let current = deleteCurrentURL, let root = deleteFolderURL, !isDeleteBusy else { return }
        let parent = current.deletingLastPathComponent()
        if parent.standardizedFileURL.path == root.standardizedFileURL.path {
            deleteCurrentURL = nil
            deleteCurrentName = ""
        } else {
            deleteCurrentURL = parent
            deleteCurrentName = parent.lastPathComponent
        }
        selectedDeleteIDs = []
        deleteResult = nil
        addLog("返回上一级「\(deleteCurrentName.isEmpty ? deleteFolderName : deleteCurrentName)」")
        listDeleteCandidates()
    }

    /// Phase 1: recursive count/size of the selection, then the
    /// confirmation sheet. Nothing is deleted in this phase.
    func startDeleteScan() {
        guard !isDeleteBusy else { return }
        guard !isExtracting && !isCompressing else {
            addLog("正在解压/压缩，等它结束再删除")
            return
        }
        guard let root = deleteFolderURL, let folder = currentDeleteURL else {
            addLog("先选要删的东西所在的文件夹")
            return
        }
        let targets = deleteCandidates.filter { selectedDeleteIDs.contains($0.id) }
        guard !targets.isEmpty else {
            addLog("先勾选要删除的项目")
            return
        }
        isScanningDelete = true
        deleteResult = nil
        pendingDeletePlan = nil
        deleteScanText = "统计中…"
        UIApplication.shared.isIdleTimerDisabled = true
        let flag = DeleteCancelFlag()
        deleteCancelFlag = flag
        addLog("统计要删除的 \(targets.count) 项: \(targets.map { $0.name }.joined(separator: ", "))")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = root.startAccessingSecurityScopedResource()
            defer { if ok { root.stopAccessingSecurityScopedResource() } }
            do {
                let plan = try Deleter.scan(parent: folder, targets: targets, cancelFlag: flag) { count, bytes in
                    DispatchQueue.main.async {
                        self?.deleteScanText = "已统计 \(count) 个项目，"
                            + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let strongSelf = self else { return }
                    strongSelf.isScanningDelete = false
                    UIApplication.shared.isIdleTimerDisabled = false
                    strongSelf.pendingDeletePlan = plan
                    strongSelf.addLog("统计完成: \(plan.fileCount) 个文件、\(plan.directoryCount) 个文件夹，合计 \(plan.totalSizeText)")
                    strongSelf.showDeleteConfirm = true
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { [weak self] in
                    guard let strongSelf = self else { return }
                    strongSelf.isScanningDelete = false
                    UIApplication.shared.isIdleTimerDisabled = false
                    strongSelf.deleteResult = ExtractionResult(success: false, message: message)
                    strongSelf.addLog("❌ \(message)")
                    strongSelf.listDeleteCandidates()
                }
            }
        }
    }

    func cancelPendingDelete() {
        pendingDeletePlan = nil
        showDeleteConfirm = false
        addLog("已取消删除，没有删任何东西")
    }

    /// Phase 2: the user confirmed on the sheet. Permanent removal,
    /// one item at a time, with progress.
    func confirmDelete() {
        guard !isDeleting, let plan = pendingDeletePlan, let folder = deleteFolderURL else { return }
        showDeleteConfirm = false
        isDeleting = true
        deleteResult = nil
        deleteProgress = 0
        deleteProgressText = "准备删除…"
        UIApplication.shared.isIdleTimerDisabled = true
        let flag = DeleteCancelFlag()
        deleteCancelFlag = flag
        let logStartCount = log.count
        addLog("开始永久删除 \(plan.topNames.joined(separator: ", "))（共 \(plan.totalCount) 个项目，\(plan.totalSizeText)）")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = folder.startAccessingSecurityScopedResource()
            defer { if ok { folder.stopAccessingSecurityScopedResource() } }
            let outcome = Deleter.delete(plan: plan, cancelFlag: flag) { fraction, text in
                DispatchQueue.main.async {
                    self?.deleteProgress = fraction
                    self?.deleteProgressText = text
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let strongSelf = self else { return }
                strongSelf.isDeleting = false
                strongSelf.pendingDeletePlan = nil
                UIApplication.shared.isIdleTimerDisabled = false
                let success = !outcome.cancelled && outcome.failureCount == 0
                var message: String
                if outcome.cancelled {
                    message = "已取消删除：删掉了 \(outcome.deletedCount)/\(outcome.totalCount) 个项目，释放 \(outcome.freedSizeText)，剩下 \(outcome.remainingCount) 个"
                        + (outcome.failureCount > 0 ? "（其中 \(outcome.failureCount) 个试过没删掉）" : "没动")
                } else if outcome.failureCount > 0 {
                    message = "删掉了 \(outcome.deletedCount)/\(outcome.totalCount) 个项目，释放 \(outcome.freedSizeText)；\(outcome.failureCount) 个没删掉（可能正被占用，或统计后又新增了文件），刷新列表后可再试"
                } else {
                    message = "已永久删除 \(plan.topNames.joined(separator: ", "))，共 \(outcome.deletedCount) 个项目，释放 \(outcome.freedSizeText)，不进「最近删除」"
                }
                strongSelf.deleteResult = ExtractionResult(success: success, message: message)
                strongSelf.addLog((success ? "✅ " : "⚠️ ") + message)
                for failure in outcome.firstFailures {
                    strongSelf.addLog("没删掉: \(failure)")
                }
                let namesSummary = plan.topNames.count > 3
                    ? plan.topNames.prefix(3).joined(separator: ", ") + " 等 \(plan.topNames.count) 项"
                    : plan.topNames.joined(separator: ", ")
                let newLines = Array(strongSelf.log.prefix(max(0, strongSelf.log.count - logStartCount)).prefix(300))
                let record = HistoryRecord(
                    date: Date(), archiveName: namesSummary, formatLabel: "永久删除",
                    success: success, outputName: plan.parentName,
                    message: message, logLines: newLines, kind: "删除")
                strongSelf.history.insert(record, at: 0)
                strongSelf.saveHistory()
                strongSelf.selectedDeleteIDs = []
                strongSelf.listDeleteCandidates()
            }
        }
    }

    func cancelDelete() {
        deleteCancelFlag?.cancel()
        addLog("已请求取消删除…")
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

struct MultiDocumentPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = true
        return picker
    }

    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if !urls.isEmpty { onPick(urls) }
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
    case .tar: return Color.teal
    case .tarGz: return Color.green
    case .tarBz2: return Color.indigo
    case .tarXz: return Color.pink
    case .tarZst: return Color.cyan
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
                Text(model.hasInputFolder ? "这个文件夹里没有 zip / rar / 7z / tar 系列文件" : "先选压缩包所在的文件夹，分卷包的所有分卷要放在同一个文件夹里")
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
            if archive.format.isTarFamily {
                Text("TAR 系列格式本身不支持密码，直接解压即可。")
                    .font(.footnote).foregroundColor(.secondary)
            } else {
                SecureField("密码（没有就留空）", text: $model.password)
                    .disabled(model.isExtracting)
            }
            if archive.format == .zip {
                Picker("ZIP 文件名编码", selection: $model.zipEncodingOption) {
                    ForEach(ZipNameEncodingOption.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .disabled(model.isExtracting)
            }
            if !archive.format.isTarFamily && model.password.isEmpty && !model.commonPasswords.isEmpty {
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


struct CompressSourceSection: View {
    @ObservedObject var model: Model
    @Binding var showSourcePicker: Bool
    var body: some View {
        Section(header: Text("要压缩的文件（\(model.compressSources.count) 项）")) {
            if model.compressSources.isEmpty {
                Text("点下面按钮多选文件或文件夹，原文件不会被移动或复制进 app。")
                    .foregroundColor(.secondary)
            }
            ForEach(Array(model.compressSources.enumerated()), id: \.offset) { pair in
                HStack(spacing: 12) {
                    IconBadge(systemName: "doc.fill", color: Color.blue)
                    Text(pair.element.lastPathComponent).lineLimit(2)
                }
            }
            .onDelete { offsets in model.removeCompressSource(at: offsets) }
            Button(action: { showSourcePicker = true }) {
                FolderRow(title: "选择文件 / 文件夹", subtitle: "可多选，文件夹会整包包含",
                          systemName: "plus.circle.fill", color: Color.blue)
            }
            .disabled(model.isCompressing)
        }
    }
}

struct CompressOptionsSection: View {
    @ObservedObject var model: Model
    var body: some View {
        Section(header: Text("压缩选项")) {
            HStack {
                Text("包名")
                TextField("包名", text: $model.compressBaseName)
                    .multilineTextAlignment(.trailing)
                    .disabled(model.isCompressing)
                Text("." + model.compressFormat.fileExtension).foregroundColor(.secondary)
            }
            Picker("格式", selection: $model.compressFormat) {
                ForEach(CompressFormat.allCases) { format in
                    Text(format.label).tag(format)
                }
            }
            .disabled(model.isCompressing)
            Picker("压缩等级", selection: $model.compressLevel) {
                ForEach(CompressLevel.allCases) { level in
                    Text(level.label).tag(level)
                }
            }
            .disabled(model.isCompressing)
            Picker("分卷", selection: $model.splitOption) {
                ForEach(SplitOption.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .disabled(model.isCompressing)
            if model.splitOption == .custom {
                HStack {
                    Text("每卷大小")
                    TextField("MB", text: $model.splitCustomMB)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .disabled(model.isCompressing)
                    Text("MB").foregroundColor(.secondary)
                }
            }
            Toggle("排除垃圾文件（.DS_Store 等）", isOn: $model.excludeJunk)
                .disabled(model.isCompressing)
            if model.splitOption != .none {
                Text(model.compressFormat == .sevenZ
                     ? "7z 原生分卷，生成 .7z.001、.002…，选第一卷即可解压。"
                     : "生成 .001、.002… 切分卷，在本 app 选第一卷即可解压，也可用 7-Zip 等打开第一卷。")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Text("RAR 是专有格式，没有合法可用的开源压缩库，所以不能创建 RAR（解压 RAR 不受影响）；需要高压缩率或密码请用 7z。")
                .font(.footnote).foregroundColor(.secondary)
        }
    }
}

struct CompressPasswordSection: View {
    @ObservedObject var model: Model
    var body: some View {
        Section(header: Text("密码")) {
            if model.compressFormat.supportsPassword {
                SecureField("密码（没有就留空）", text: $model.compressPassword)
                    .disabled(model.isCompressing)
                if !model.commonPasswords.isEmpty {
                    ForEach(Array(model.commonPasswords.enumerated()), id: \.offset) { pair in
                        Button("使用常用密码 \(pair.offset + 1)（\(pair.element.count) 位）") {
                            model.compressPassword = pair.element
                        }
                        .disabled(model.isCompressing)
                    }
                    if !model.compressPassword.isEmpty {
                        Button("清除密码") { model.compressPassword = "" }
                            .disabled(model.isCompressing)
                    }
                }
            }
            Text(model.compressFormat.passwordNote)
                .font(.footnote).foregroundColor(.secondary)
        }
    }
}

struct CompressProgressSection: View {
    @ObservedObject var model: Model
    var body: some View {
        Section(header: Text("压缩中")) {
            ProgressView(value: model.compressProgress)
            HStack {
                Text(model.compressProgressText).font(.footnote).foregroundColor(.secondary).lineLimit(2)
                Spacer()
                Text("\(Int(model.compressProgress * 100))%").font(.footnote).foregroundColor(.secondary)
            }
            Button(action: { model.cancelCompression() }) {
                Text("取消压缩").foregroundColor(.red)
            }
            Text("压缩时请保持 app 在前台，大文件需要一些时间。ZIP 在文件之间响应取消，单个大文件压缩中取消会在该文件完成后生效。")
                .font(.footnote).foregroundColor(.secondary)
        }
    }
}


struct CompressOutputSection: View {
    @ObservedObject var model: Model
    @Binding var showOutputPicker: Bool
    var body: some View {
        Section(header: Text("输出")) {
            Button(action: { showOutputPicker = true }) {
                FolderRow(title: "输出目录",
                          subtitle: model.hasOutputFolder ? model.outputFolderName : "点选压缩包放哪里",
                          systemName: "folder.badge.plus", color: Color.green)
            }
            .disabled(model.isCompressing)
            Text("压缩包直接写进输出目录，不进 app 容器。重名会自动加 -2、-3，不覆盖已有文件。")
                .font(.footnote).foregroundColor(.secondary)
        }
    }
}

struct CompressActionSection: View {
    @ObservedObject var model: Model
    var body: some View {
        if model.isCompressing {
            CompressProgressSection(model: model)
        } else {
            if let result = model.compressResult {
                ExtractResultSection(result: result)
            }
            Section {
                Button(action: { model.startCompression() }) {
                    Text("开始压缩").font(.headline).frame(maxWidth: .infinity)
                }
                .disabled(model.compressSources.isEmpty || !model.hasOutputFolder)
            }
        }
    }
}

struct CompressTab: View {
    @ObservedObject var model: Model
    @State private var showSourcePicker = false
    @State private var showOutputPicker = false

    var body: some View {
        NavigationView {
            List {
                CompressSourceSection(model: model, showSourcePicker: $showSourcePicker)
                CompressOutputSection(model: model, showOutputPicker: $showOutputPicker)
                CompressOptionsSection(model: model)
                CompressPasswordSection(model: model)
                CompressActionSection(model: model)
                Section(header: Text("本次日志")) {
                    LogLinesView(lines: model.log)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("压缩")
            .sheet(isPresented: $showSourcePicker) {
                MultiDocumentPicker { model.pickedCompressSources($0) }
            }
            .sheet(isPresented: $showOutputPicker) {
                DocumentPicker { model.pickedOutputFolder($0) }
            }
        }
        .navigationViewStyle(.stack)
    }
}

struct DeleteCandidateRow: View {
    let candidate: DeleteCandidate
    let selected: Bool
    let onToggle: () -> Void
    let onEnter: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            Button(action: onToggle) {
                HStack(spacing: 12) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22))
                        .foregroundColor(selected ? Color.red : Color.secondary)
                    IconBadge(systemName: candidate.isDirectory ? "folder.fill" : "doc.fill",
                              color: candidate.isDirectory ? Color.blue : Color.gray)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(candidate.name).foregroundColor(.primary).lineLimit(2)
                        Text(candidate.name == ".Trash" ? "废纸篓目录，点右侧进入" : candidate.subtitle)
                            .font(.footnote).foregroundColor(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
            Spacer()
            if candidate.isDirectory {
                Button(action: onEnter) {
                    HStack(spacing: 2) {
                        Text("进入")
                        Image(systemName: "chevron.right").font(.footnote)
                    }
                    .foregroundColor(.blue)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct DeleteFolderSection: View {
    @ObservedObject var model: Model
    @Binding var showFolderPicker: Bool
    var body: some View {
        Section(header: Text("所在文件夹")) {
            Button(action: { showFolderPicker = true }) {
                FolderRow(title: "选择所在文件夹",
                          subtitle: model.hasDeleteFolder
                            ? (model.isInDeleteSubfolder
                               ? model.deleteFolderName + " / " + model.deleteCurrentName
                               : model.deleteFolderName)
                            : "点选要删的东西在哪个文件夹里",
                          systemName: "folder.fill", color: Color.red)
            }
            .disabled(model.isDeleteBusy)
            if model.isInDeleteSubfolder {
                Button(action: { model.goUpDeleteFolder() }) {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                        Text("返回上一级（当前在「\(model.deleteCurrentName)」里）")
                    }
                }
                .disabled(model.isDeleteBusy)
            }
            if model.hasInputFolder {
                Button("用输入文件夹（\(model.inputFolderName)）") {
                    model.useInputFolderForDelete()
                }
                .disabled(model.isDeleteBusy)
            }
            if model.hasOutputFolder {
                Button("用输出目录（\(model.outputFolderName)）") {
                    model.useOutputFolderForDelete()
                }
                .disabled(model.isDeleteBusy)
            }
            Text(model.deleteCurrentName == ".Trash"
                 ? "你现在在废纸篓目录 .Trash 里面：勾选卡住的项目彻底删掉，不要动 .Trash 本身。删除是永久的，无法恢复。"
                 : "选要删的东西所在的文件夹，在下面勾选它；文件夹可点右侧「进入」往里走。删除是永久的：直接从本机移除，不进「最近删除」，无法恢复。")
                .font(.footnote).foregroundColor(.secondary)
        }
    }
}

struct DeleteListSection: View {
    @ObservedObject var model: Model
    var body: some View {
        Section(header: Text("项目（\(model.deleteCandidates.count)）· 已选 \(model.selectedDeleteIDs.count)")) {
            if model.deleteCandidates.isEmpty {
                Text(model.hasDeleteFolder ? "这个文件夹是空的" : "先选所在文件夹，这里会列出里面的文件和文件夹，点选勾上要删的（可多选）")
                    .foregroundColor(.secondary)
            } else {
                HStack {
                    Button("全选") { model.selectAllDeleteCandidates() }
                    Spacer()
                    Button("取消全选") { model.clearDeleteSelection() }
                        .foregroundColor(.secondary)
                }
                .disabled(model.isDeleteBusy)
            }
            ForEach(model.deleteCandidates) { candidate in
                DeleteCandidateRow(candidate: candidate,
                                   selected: model.selectedDeleteIDs.contains(candidate.id),
                                   onToggle: { model.toggleDeleteSelection(candidate) },
                                   onEnter: { model.enterDeleteSubfolder(candidate) })
                    .disabled(model.isDeleteBusy)
            }
        }
    }
}

struct DeleteActionSection: View {
    @ObservedObject var model: Model
    var body: some View {
        if model.isScanningDelete {
            Section(header: Text("统计中")) {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(model.deleteScanText).font(.footnote).foregroundColor(.secondary)
                }
                Button(action: { model.cancelDelete() }) {
                    Text("取消统计").foregroundColor(.red)
                }
                Text("正在数文件个数和总大小，还没有删任何东西。")
                    .font(.footnote).foregroundColor(.secondary)
            }
        } else if model.isDeleting {
            Section(header: Text("删除中")) {
                ProgressView(value: model.deleteProgress)
                HStack {
                    Text(model.deleteProgressText).font(.footnote).foregroundColor(.secondary).lineLimit(2)
                    Spacer()
                    Text("\(Int(model.deleteProgress * 100))%").font(.footnote).foregroundColor(.secondary)
                }
                Button(action: { model.cancelDelete() }) {
                    Text("取消删除").foregroundColor(.red)
                }
                Text("请保持 app 在前台。取消的话，已删的删了，剩下的留着。")
                    .font(.footnote).foregroundColor(.secondary)
            }
        } else {
            if let result = model.deleteResult {
                ExtractResultSection(result: result)
            }
            Section {
                Button(action: { model.startDeleteScan() }) {
                    Text("统计并删除（已选 \(model.selectedDeleteIDs.count) 项）")
                        .font(.headline).foregroundColor(.red).frame(maxWidth: .infinity)
                }
                .disabled(model.selectedDeleteIDs.isEmpty)
                Text("先统计文件数和总大小，确认后才开始删。")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
    }
}

struct DeleteConfirmSheet: View {
    @ObservedObject var model: Model

    var body: some View {
        NavigationView {
            List {
                if let plan = model.pendingDeletePlan {
                    Section(header: Text("将永久删除")) {
                        ForEach(Array(plan.topNames.enumerated()), id: \.offset) { pair in
                            HStack(spacing: 12) {
                                IconBadge(systemName: "trash.fill", color: Color.red)
                                Text(pair.element).lineLimit(2)
                            }
                        }
                        InfoRow(title: "所在文件夹", value: plan.parentName)
                        InfoRow(title: "文件", value: "\(plan.fileCount) 个")
                        InfoRow(title: "文件夹", value: "\(plan.directoryCount) 个")
                        InfoRow(title: "合计", value: plan.totalSizeText)
                    }
                    Section {
                        Text("这是永久删除：直接从本机移除，不进「最近删除」，删完无法恢复。若选的是 iCloud 文件夹，云端也会一起删。")
                            .foregroundColor(.red)
                        Button(action: { model.confirmDelete() }) {
                            Text("永久删除").font(.headline).foregroundColor(.red)
                                .frame(maxWidth: .infinity)
                        }
                        Button(action: { model.cancelPendingDelete() }) {
                            Text("取消").frame(maxWidth: .infinity)
                        }
                    }
                } else {
                    Text("没有待确认的删除").foregroundColor(.secondary)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("确认删除")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
    }
}

struct DeleteTab: View {
    @ObservedObject var model: Model
    @State private var showFolderPicker = false

    var body: some View {
        NavigationView {
            List {
                DeleteFolderSection(model: model, showFolderPicker: $showFolderPicker)
                DeleteListSection(model: model)
                DeleteActionSection(model: model)
                Section(header: Text("本次日志")) {
                    LogLinesView(lines: model.log)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("删除")
            .navigationBarItems(trailing: refreshButton)
            .sheet(isPresented: $showFolderPicker) {
                DocumentPicker { model.pickedDeleteFolder($0) }
            }
            .sheet(isPresented: $model.showDeleteConfirm, onDismiss: {
                // Swipe-to-dismiss must clean up like the 取消 button does;
                // confirming sets isDeleting first, so it is not affected.
                if !model.isDeleting && model.pendingDeletePlan != nil {
                    model.cancelPendingDelete()
                }
            }) {
                DeleteConfirmSheet(model: model)
            }
        }
        .navigationViewStyle(.stack)
    }

    private var refreshButton: some View {
        Button(action: { model.listDeleteCandidates() }) {
            Image(systemName: "arrow.clockwise")
        }
        .disabled(!model.hasDeleteFolder || model.isDeleteBusy)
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
                Text((record.kind ?? "解压") + " · " + record.formatLabel + " · " + dateText(record.date))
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
                    Text("还没有记录。解压、压缩和删除都会记录在这里，点开可以看当次日志。")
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
                InfoRow(title: "类型", value: record.kind ?? "解压")
                InfoRow(title: record.kind == "删除" ? "删除对象" : "压缩包", value: record.archiveName)
                InfoRow(title: "格式", value: record.formatLabel)
                InfoRow(title: "时间", value: dateText(record.date))
                InfoRow(title: "结果", value: record.success ? "成功" : "失败")
                if !record.outputName.isEmpty {
                    InfoRow(title: record.kind == "删除" ? "所在文件夹" : "输出文件夹", value: record.outputName)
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
        .navigationTitle("记录详情")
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
            Text("只保存在本机 app 内，不上传不同步。解压时密码留空会自动尝试（最多 5 个）；压缩时可在压缩页从常用密码中选取。左滑可删除。")
                .font(.footnote).foregroundColor(.secondary)
        }
    }
}

struct SettingsTab: View {
    @ObservedObject var model: Model
    @State private var newPassword = ""

    var versionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.5.2"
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
                    InfoRow(title: "支持格式", value: "解压 zip/rar/7z/tar，压缩 zip/7z/tar，永久删除带进度")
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
            CompressTab(model: model)
                .tabItem { Label("压缩", systemImage: "shippingbox.fill") }
            DeleteTab(model: model)
                .tabItem { Label("删除", systemImage: "trash.fill") }
            HistoryTab(model: model)
                .tabItem { Label("历史", systemImage: "clock.arrow.circlepath") }
            SettingsTab(model: model)
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
        }
    }
}
