import Foundation
import ZipArchive

enum ArchiveFormat: String {
    case zip, rar, sevenZ
    var label: String {
        switch self {
        case .zip: return "ZIP"
        case .rar: return "RAR"
        case .sevenZ: return "7z"
        }
    }
}

struct ArchiveEntry: Identifiable, Hashable {
    let id: String
    let url: URL
    let name: String
    let size: Int64
    let format: ArchiveFormat
    let isFirstVolume: Bool
    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

enum ExtractError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let s): return s }
    }
}

/// Thread-safe cancellation + progress plumbing shared by the three engines.
final class ExtractSession {
    private let lock = NSLock()
    private var _cancelled = false
    var cancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _cancelled
    }
    var rarProgress: Progress?
    var sevenZAbort: (() -> Void)?
    let onLog: (String) -> Void
    let onProgress: (Double, String) -> Void

    init(onLog: @escaping (String) -> Void,
         onProgress: @escaping (Double, String) -> Void) {
        self.onLog = onLog
        self.onProgress = onProgress
    }

    func cancel() {
        lock.lock(); _cancelled = true; lock.unlock()
        rarProgress?.cancel()
        sevenZAbort?()
        onLog("已请求取消…")
    }

    func log(_ s: String) { onLog(s) }
    func progress(_ fraction: Double, _ text: String) {
        onProgress(min(max(fraction, 0), 1), text)
    }
}

enum ArchiveClassifier {
    /// Returns format + whether this file is the first volume, or nil if not an archive we list.
    static func classify(name: String) -> (ArchiveFormat, Bool)? {
        let n = name.lowercased()
        // 7z split: name.7z.001 / .002 ...
        if let r = n.range(of: #"\.7z\.(\d{3})$"#, options: .regularExpression) {
            let num = String(n[r]).suffix(3)
            return (.sevenZ, num == "001")
        }
        if n.hasSuffix(".7z") { return (.sevenZ, true) }
        // zip split: name.zip.001, name.z01 ...
        if let r = n.range(of: #"\.zip\.(\d{3})$"#, options: .regularExpression) {
            let num = String(n[r]).suffix(3)
            return (.zip, num == "001")
        }
        if n.range(of: #"\.z\d\d$"#, options: .regularExpression) != nil {
            return (.zip, false)
        }
        if n.hasSuffix(".zip") { return (.zip, true) }
        // rar: name.part1.rar / part01 / part001, name.rar, name.r00 ...
        if let r = n.range(of: #"\.part(\d+)\.rar$"#, options: .regularExpression) {
            let digits = String(n[r]).filter { $0.isNumber }
            return (.rar, Int(digits) == 1)
        }
        if n.range(of: #"\.r\d\d$"#, options: .regularExpression) != nil {
            return (.rar, false)
        }
        if n.hasSuffix(".rar") { return (.rar, true) }
        return nil
    }

    static func baseName(for name: String, format: ArchiveFormat) -> String {
        var n = name
        let lower = n.lowercased()
        for suffix in [".7z.001", ".zip.001"] where lower.hasSuffix(suffix) {
            n = String(n.dropLast(suffix.count))
            return n
        }
        if let r = lower.range(of: #"\.part\d+\.rar$"#, options: .regularExpression) {
            return String(n[..<r.lowerBound])
        }
        return (n as NSString).deletingPathExtension
    }
}

enum PathSafety {
    /// A safe relative path inside the destination, or nil if the entry tries to escape.
    static func safeRelativePath(_ entry: String) -> String? {
        var e = entry.replacingOccurrences(of: "\\", with: "/")
        if e.hasPrefix("/") { return nil }
        // Windows drive like C:/...
        if e.count >= 2, e[e.index(e.startIndex, offsetBy: 1)] == ":" { return nil }
        while e.hasPrefix("./") { e.removeFirst(2) }
        let parts = e.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.isEmpty { return nil }
        if parts.contains("..") { return nil }
        return parts.joined(separator: "/")
    }

    static func isSafe(_ entry: String) -> Bool { safeRelativePath(entry) != nil }

    /// Remove symlinks inside dest that point outside dest. Returns removed count.
    static func removeEscapingSymlinks(in dest: URL, log: (String) -> Void) -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: dest,
                                             includingPropertiesForKeys: [.isSymbolicLinkKey],
                                             options: []) else { return 0 }
        var removed = 0
        let destPath = dest.standardizedFileURL.path
        for case let url as URL in enumerator {
            let isLink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? false
            guard isLink else { continue }
            guard let target = try? fm.destinationOfSymbolicLink(atPath: url.path) else { continue }
            let resolved: String
            if target.hasPrefix("/") {
                resolved = (target as NSString).standardizingPath
            } else {
                resolved = ((url.deletingLastPathComponent().path + "/" + target) as NSString).standardizingPath
            }
            if resolved != destPath && !resolved.hasPrefix(destPath + "/") {
                try? fm.removeItem(at: url)
                removed += 1
                log("已删除指向目录外的符号链接: \(url.lastPathComponent)")
            }
        }
        return removed
    }
}

final class Extractor {
    let session: ExtractSession
    init(session: ExtractSession) { self.session = session }

    /// Extract `archive` into a fresh subfolder of `outputFolder`.
    /// Caller must hold security-scoped access to both folders for the whole call.
    func extract(archive: ArchiveEntry,
                 inputFolder: URL,
                 outputFolder: URL,
                 password: String) throws -> URL {
        let fm = FileManager.default
        let base = ArchiveClassifier.baseName(for: archive.name, format: archive.format)
        var dest = outputFolder.appendingPathComponent(base, isDirectory: true)
        var counter = 2
        while fm.fileExists(atPath: dest.path) {
            dest = outputFolder.appendingPathComponent("\(base)-\(counter)", isDirectory: true)
            counter += 1
        }
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        session.log("输出子文件夹: \(dest.lastPathComponent)")

        checkFreeSpace(outputFolder: outputFolder)

        switch archive.format {
        case .zip:
            try extractZip(archive: archive, dest: dest, password: password)
        case .rar:
            try extractRar(archive: archive, dest: dest, password: password)
        case .sevenZ:
            try extractSevenZ(archive: archive, inputFolder: inputFolder, dest: dest, password: password)
        }

        let removed = PathSafety.removeEscapingSymlinks(in: dest) { [session] in session.log($0) }
        if removed > 0 { session.log("共删除 \(removed) 个危险符号链接") }
        if session.cancelled {
            throw ExtractError.message("已取消（已解出的文件保留在 \(dest.lastPathComponent)）")
        }
        session.progress(1, "完成")
        return dest
    }

    private func checkFreeSpace(outputFolder: URL) {
        if let values = try? outputFolder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let free = values.volumeAvailableCapacityForImportantUsage {
            session.log("输出卷可用空间约 \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file))")
        } else {
            session.log("无法读取输出卷可用空间，继续解压")
        }
    }

    private func warnIfNotEnough(payload: Int64, outputFolder: URL) {
        guard payload > 0,
              let values = try? outputFolder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let free = values.volumeAvailableCapacityForImportantUsage else { return }
        if payload > free {
            session.log("⚠️ 解压后约 \(ByteCountFormatter.string(fromByteCount: payload, countStyle: .file))，可用空间可能不足")
        }
    }

    // MARK: - ZIP (SSZipArchive / minizip-ng: AES + traditional password, zip64, streaming)

    private final class ZipDelegate: NSObject, SSZipArchiveDelegate {
        let session: ExtractSession
        init(session: ExtractSession) { self.session = session }
        func zipArchiveShouldUnzipFile(atIndex fileIndex: Int, totalFiles: Int,
                                       archivePath: String, fileInfo: unz_file_info) -> Bool {
            !session.cancelled
        }
        func zipArchiveProgressEvent(_ loaded: UInt64, total: UInt64) {
            if total > 0 {
                session.progress(Double(loaded) / Double(total),
                                 "ZIP \(ByteCountFormatter.string(fromByteCount: Int64(loaded), countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file))")
            }
        }
    }

    private func extractZip(archive: ArchiveEntry, dest: URL, password: String) throws {
        if archive.name.lowercased().hasSuffix(".zip.001") {
            session.log("分卷 ZIP：尝试打开第一卷（SSZipArchive 对分卷支持有限，失败请反馈）")
        }
        if let payload = try? SSZipArchive.payloadSizeForArchive(atPath: archive.url.path) {
            session.log("ZIP 解压后约 \(ByteCountFormatter.string(fromByteCount: payload.int64Value, countStyle: .file))")
            warnIfNotEnough(payload: payload.int64Value, outputFolder: dest.deletingLastPathComponent())
        }
        let delegate = ZipDelegate(session: session)
        var completionError: Error?
        let ok = try SSZipArchive.unzipFile(
            atPath: archive.url.path,
            toDestination: dest.path,
            preserveAttributes: true,
            overwrite: false,
            symlinksValidWithin: dest.path,
            nestedZipLevel: 0,
            password: password,
            delegate: delegate,
            progressHandler: { [session] entry, _, entryNumber, total in
                if total > 0 {
                    session.progress(Double(entryNumber) / Double(total), "ZIP \(entryNumber)/\(total) \(entry)")
                }
            },
            completionHandler: { _, _, error in
                completionError = error
            })
        if session.cancelled {
            throw ExtractError.message("已取消（ZIP 在文件之间停止，单个大文件解压中无法立即中断）")
        }
        if !ok {
            let detail = completionError?.localizedDescription ?? "未知错误（密码错误或文件损坏/分卷不完整时常见）"
            throw ExtractError.message("ZIP 解压失败: \(detail)")
        }
    }

    // MARK: - RAR (UnrarKit / UnRAR: RAR4/RAR5, password, multivolume, NSProgress cancel)

    private func extractRar(archive: ArchiveEntry, dest: URL, password: String) throws {
        throw ExtractError.message("RAR 引擎临时禁用（编译诊断）")
    }

    // MARK: - 7z (temporarily disabled for build diagnosis)
    private func extractSevenZ(archive: ArchiveEntry, inputFolder: URL, dest: URL, password: String) throws {
        throw ExtractError.message("7z 引擎临时禁用（编译诊断）")
    }
}
