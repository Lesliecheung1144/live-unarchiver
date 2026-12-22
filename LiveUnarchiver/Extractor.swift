import Foundation
import ZipArchive
import PLzmaSDK
import UnrarKit

enum ArchiveFormat: String {
    case zip, rar, sevenZ, tar, tarGz, tarBz2, tarXz, tarZst
    var label: String {
        switch self {
        case .zip: return "ZIP"
        case .rar: return "RAR"
        case .sevenZ: return "7z"
        case .tar: return "TAR"
        case .tarGz: return "TAR.GZ"
        case .tarBz2: return "TAR.BZ2"
        case .tarXz: return "TAR.XZ"
        case .tarZst: return "TAR.ZST"
        }
    }
    var isTarFamily: Bool {
        switch self {
        case .tar, .tarGz, .tarBz2, .tarXz, .tarZst: return true
        case .zip, .rar, .sevenZ: return false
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
    var sevenZDecoder: PLzmaSDK.Decoder?
    var sevenZEncoder: PLzmaSDK.Encoder?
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
        if let decoder = sevenZDecoder { try? decoder.abort() }
        if let encoder = sevenZEncoder { try? encoder.abort() }
        onLog("已请求取消…")
    }

    func log(_ s: String) { onLog(s) }
    func progress(_ fraction: Double, _ text: String) {
        onProgress(min(max(fraction, 0), 1), text)
    }
}

enum ArchiveClassifier {
    /// TAR-family extensions, longest first so ".tar.gz" wins over ".tar".
    static let tarExtensions: [(String, ArchiveFormat)] = [
        ("tar.gz", .tarGz), ("tar.bz2", .tarBz2), ("tar.xz", .tarXz),
        ("tar.zst", .tarZst), ("tgz", .tarGz), ("tbz2", .tarBz2),
        ("tbz", .tarBz2), ("txz", .tarXz), ("tzst", .tarZst), ("tar", .tar)
    ]

    /// Returns format + whether this file is the first volume, or nil if not an archive we list.
    static func classify(name: String) -> (ArchiveFormat, Bool)? {
        let n = name.lowercased()
        // TAR family, optionally byte-split: name.tar.gz / name.tar.gz.001 ...
        var tarStem = n
        var tarIsFirst = true
        if n.range(of: #"\.\d{3}$"#, options: .regularExpression) != nil {
            tarIsFirst = n.hasSuffix(".001")
            tarStem = String(n.dropLast(4))
        }
        for (ext, format) in tarExtensions where tarStem.hasSuffix("." + ext) {
            return (format, tarIsFirst)
        }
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
        var lower = n.lowercased()
        if format.isTarFamily {
            if lower.range(of: #"\.\d{3}$"#, options: .regularExpression) != nil {
                n = String(n.dropLast(4))
                lower = n.lowercased()
            }
            for (ext, _) in tarExtensions where lower.hasSuffix("." + ext) {
                let stem = String(n.dropLast(ext.count + 1))
                return stem.isEmpty ? "archive" : stem
            }
            return (n as NSString).deletingPathExtension
        }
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
                 password: String,
                 zipEncodingOption: ZipNameEncodingOption = .auto) throws -> URL {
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
            try extractZip(archive: archive, dest: dest, password: password,
                           encodingOption: zipEncodingOption)
        case .rar:
            try extractRar(archive: archive, dest: dest, password: password)
        case .sevenZ:
            try extractSevenZ(archive: archive, inputFolder: inputFolder, dest: dest, password: password)
        case .tar, .tarGz, .tarBz2, .tarXz, .tarZst:
            if !password.isEmpty {
                session.log("TAR 系列不支持密码，已忽略密码")
            }
            try TarExtractor(session: session).extract(
                archive: archive, inputFolder: inputFolder, dest: dest)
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

    private func extractZip(archive: ArchiveEntry, dest: URL, password: String,
                            encodingOption: ZipNameEncodingOption) throws {
        if archive.name.lowercased().hasSuffix(".zip.001") {
            session.log("分卷 ZIP：尝试打开第一卷（SSZipArchive 对分卷支持有限，失败请反馈）")
        }
        // Diagnostic pass over the central directory (does not load the archive).
        var diagnostic: ZipDiagnostic? = nil
        var detectedEncoding: UInt? = ZipEncoding.nsEncoding(for: encodingOption)
        do {
            let diag = try ZipCentralDirectory.parse(url: archive.url)
            diagnostic = diag
            if encodingOption == .auto {
                detectedEncoding = ZipEncoding.detect(entries: diag.entries)
            }
            for line in diag.logLines(encoding: detectedEncoding) { session.log(line) }
            if encodingOption != .auto {
                session.log("ZIP 文件名编码手动指定: \(encodingOption.label)")
            }
        } catch {
            session.log("ZIP 诊断失败: \(error.localizedDescription)，继续尝试主解压器")
        }

        var completionError: Error?
        let ok = SSZipArchive.unzipFile(
            atPath: archive.url.path,
            toDestination: dest.path,
            overwrite: false,
            password: password,
            progressHandler: { [session] entry, _, entryNumber, total in
                if total > 0 {
                    session.progress(Double(entryNumber) / Double(total), "ZIP \(entryNumber)/\(total) \(entry)")
                }
            },
            completionHandler: { _, _, error in
                completionError = error
            })
        if session.cancelled {
            throw ExtractError.message("已取消（ZIP 无法中途中断，已解出的文件保留）")
        }
        if ok {
            var renamed = 0
            if let diag = diagnostic, let enc = detectedEncoding {
                renamed = ZipRenameFix.renameMojibake(dest: dest, diagnostic: diag,
                                                      encoding: enc) { [session] in session.log($0) }
            }
            if renamed == 0 {
                if encodingOption != .auto, let enc = detectedEncoding {
                    // Manual encoding must work even if the central
                    // directory was unreadable.
                    renamed = ZipRenameFix.renameByScanningDest(dest: dest, encoding: enc) { [session] in session.log($0) }
                } else if encodingOption == .auto,
                          diagnostic == nil || diagnostic!.entries.isEmpty {
                    renamed = ZipRenameFix.detectAndRenameFromDest(dest: dest) { [session] in session.log($0) }
                }
            }
            if renamed == 0, encodingOption == .auto,
               let diag = diagnostic, diag.entries.isEmpty {
                session.log("文件名仍可能乱码：请把编码手动选为 GBK/GB18030 后重新解压")
            }
            return
        }
        let detail = completionError?.localizedDescription ?? "未知错误"
        session.log("主解压器失败: \(detail)，尝试备用解压器（Store/Deflate/Zstandard）")
        guard let diag = diagnostic else {
            throw ExtractError.message("ZIP 解压失败: \(detail)（且中央目录诊断失败，无法用备用解压器）")
        }
        if !password.isEmpty || diag.encryptedCount > 0 {
            throw ExtractError.message("ZIP 解压失败: \(detail)（加密条目 \(diag.encryptedCount) 个，备用解压器不支持加密；请确认密码）")
        }
        // Clear anything the failed attempt left behind, then extract ourselves.
        if let items = try? FileManager.default.contentsOfDirectory(atPath: dest.path) {
            for item in items {
                try? FileManager.default.removeItem(at: dest.appendingPathComponent(item))
            }
        }
        do {
            try ZipFallbackExtractor(session: session).extract(
                archiveURL: archive.url, dest: dest, diagnostic: diag,
                encoding: detectedEncoding ?? String.Encoding.utf8.rawValue)
            session.log("备用解压器解压成功")
        } catch {
            throw ExtractError.message("ZIP 解压失败: 主解压器「\(detail)」；备用解压器「\(error.localizedDescription)」")
        }
    }

    private func extractRar(archive: ArchiveEntry, dest: URL, password: String) throws {
        let rar = try URKArchive(path: archive.url.path)
        rar.password = password.isEmpty ? nil : password
        let progress = Progress(totalUnitCount: 100)
        rar.progress = progress
        session.rarProgress = progress
        let observation = progress.observe(\.fractionCompleted, options: [.new]) { [session] p, _ in
            session.progress(p.fractionCompleted, "RAR \(Int(p.fractionCompleted * 100))%")
        }
        defer {
            observation.invalidate()
            session.rarProgress = nil
        }
        do {
            try rar.extractFiles(to: dest.path, overwrite: false)
        } catch {
            if session.cancelled { throw ExtractError.message("已取消") }
            throw ExtractError.message("RAR 解压失败（密码错误、分卷缺失或文件损坏时常见）: \(error.localizedDescription)")
        }
        if session.cancelled { throw ExtractError.message("已取消") }
    }

    // MARK: - 7z (PLzmaSDK: encrypted + encrypted header, multivolume, file streams, abort)

    private final class SevenZDelegate: PLzmaSDK.DecoderDelegate {
        let session: ExtractSession
        init(session: ExtractSession) { self.session = session }
        func decoder(decoder: PLzmaSDK.Decoder, path: String, progress: Double) {
            session.progress(progress, "7z \(path)")
        }
    }

    private func extractSevenZ(archive: ArchiveEntry, inputFolder: URL, dest: URL, password: String) throws {
        // Collect split volumes name.7z.001, .002, ... in order.
        var volumeURLs: [URL] = [archive.url]
        let lower = archive.name.lowercased()
        if lower.hasSuffix(".7z.001") {
            let prefix = String(archive.name.dropLast(3)) // keeps ".7z."
            var index = 2
            while true {
                let candidateName = prefix + String(format: "%03d", index)
                let candidate = inputFolder.appendingPathComponent(candidateName)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    volumeURLs.append(candidate)
                    index += 1
                } else {
                    break
                }
            }
            session.log("7z 分卷共找到 \(volumeURLs.count) 卷")
        }
        let inStream: PLzmaSDK.InStream
        if volumeURLs.count > 1 {
            let streams = try volumeURLs.map { try PLzmaSDK.InStream(path: PLzmaSDK.Path($0.path)) }
            inStream = try PLzmaSDK.InStream(streams: streams)
        } else {
            inStream = try PLzmaSDK.InStream(path: PLzmaSDK.Path(archive.url.path))
        }
        let delegate = SevenZDelegate(session: session)
        let decoder = try PLzmaSDK.Decoder(stream: inStream, fileType: .sevenZ, delegate: delegate)
        session.sevenZDecoder = decoder
        defer { session.sevenZDecoder = nil }
        if !password.isEmpty {
            try decoder.setPassword(password)
        }
        guard try decoder.open() else {
            throw ExtractError.message("7z 打开失败（密码错误或分卷不完整时常见）")
        }
        let count = try decoder.count()
        session.log("7z 共 \(count) 项")
        let fm = FileManager.default
        let pairs = try PLzmaSDK.ItemOutStreamArray(capacity: count)
        var payload: Int64 = 0
        var skipped = 0
        var usedPaths = Set<String>()
        for i in 0..<count {
            let item = try decoder.item(at: i)
            let rawPath = try item.path().description
            guard let safe = PathSafety.safeRelativePath(rawPath) else {
                session.log("跳过不安全路径: \(rawPath)")
                skipped += 1
                continue
            }
            if item.isDir {
                try? fm.createDirectory(at: dest.appendingPathComponent(safe, isDirectory: true),
                                        withIntermediateDirectories: true)
                continue
            }
            payload += Int64(item.size)
            var relative = safe
            var n = 2
            while usedPaths.contains(relative) || fm.fileExists(atPath: dest.appendingPathComponent(relative).path) {
                let ns = relative as NSString
                let ext = ns.pathExtension
                let stem = ns.deletingPathExtension
                relative = ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
                n += 1
            }
            if relative != safe {
                session.log("重名改名: \(safe) -> \(relative)")
            }
            usedPaths.insert(relative)
            let target = dest.appendingPathComponent(relative)
            try fm.createDirectory(at: target.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            let out = try PLzmaSDK.OutStream(path: PLzmaSDK.Path(target.path))
            try pairs.add(item: item, stream: out)
        }
        session.log("7z 解压后约 \(ByteCountFormatter.string(fromByteCount: payload, countStyle: .file))，跳过 \(skipped) 项")
        warnIfNotEnough(payload: payload, outputFolder: dest.deletingLastPathComponent())
        let ok = try decoder.extract(itemsToStreams: pairs)
        if session.cancelled {
            throw ExtractError.message("已取消")
        }
        if !ok {
            throw ExtractError.message("7z 解压失败（密码错误、分卷缺失或文件损坏时常见）")
        }
    }
}
