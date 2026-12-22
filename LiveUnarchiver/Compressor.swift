import Foundation
import ZipArchive
import PLzmaSDK
import libzstd
import CryptoKit

// LiveUnarchiver v0.4 — compression.
// ZIP: SSZipArchive instance API (AES password, level, UTF-8 name flag).
// 7z: PLzmaSDK Encoder (password + encrypted header, native multivolume).
// TAR / TAR.GZ / TAR.BZ2 / TAR.ZST: own streaming ustar/pax writer feeding
// zlib (gzip) / bzip2 / zstd, so 1-10GB inputs never load into memory.
// TAR.XZ: stream tar to a temp file in the output folder, then PLzmaSDK xz.
// RAR creation is intentionally absent: RAR is proprietary and there is no
// legally usable open-source RAR encoder (UnrarKit is extract-only).

enum CompressFormat: String, CaseIterable, Identifiable {
    case zip, sevenZ, tar, tarGz, tarBz2, tarXz, tarZst
    var id: String { rawValue }
    var label: String {
        switch self {
        case .zip: return "ZIP"
        case .sevenZ: return "7z"
        case .tar: return "TAR"
        case .tarGz: return "TAR.GZ"
        case .tarBz2: return "TAR.BZ2"
        case .tarXz: return "TAR.XZ"
        case .tarZst: return "TAR.ZST"
        }
    }
    var fileExtension: String {
        switch self {
        case .zip: return "zip"
        case .sevenZ: return "7z"
        case .tar: return "tar"
        case .tarGz: return "tar.gz"
        case .tarBz2: return "tar.bz2"
        case .tarXz: return "tar.xz"
        case .tarZst: return "tar.zst"
        }
    }
    var supportsPassword: Bool { self == .zip || self == .sevenZ }
    var passwordNote: String {
        switch self {
        case .zip: return "密码用 AES 加密（部分系统自带解压器不支持 AES，请用本 app 或 7-Zip 等解压）。"
        case .sevenZ: return "密码加密内容和文件名（加密文件头），没有密码看不到包内目录。"
        default: return "TAR 系列格式本身不支持密码；需要密码请选 ZIP 或 7z。"
        }
    }
}

enum CompressLevel: String, CaseIterable, Identifiable {
    case store, standard, max
    var id: String { rawValue }
    var label: String {
        switch self {
        case .store: return "仅存储（最快）"
        case .standard: return "标准"
        case .max: return "最高压缩（最慢）"
        }
    }
    var zipLevel: Int32 {
        switch self { case .store: return 0; case .standard: return 6; case .max: return 9 }
    }
    var sevenZLevel: UInt8 {
        switch self { case .store: return 0; case .standard: return 5; case .max: return 9 }
    }
    var gzipLevel: Int32 {
        switch self { case .store: return 0; case .standard: return 6; case .max: return 9 }
    }
    var bzip2Level: Int32 {
        // bzip2 has no store mode; 1 is its fastest.
        switch self { case .store: return 1; case .standard: return 6; case .max: return 9 }
    }
    var zstdLevel: Int32 {
        switch self { case .store: return 1; case .standard: return 3; case .max: return 19 }
    }
    var xzLevel: UInt8 {
        switch self { case .store: return 0; case .standard: return 6; case .max: return 9 }
    }
}

enum SplitOption: String, CaseIterable, Identifiable {
    case none, mb100, mb500, gb1, custom
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "不分卷"
        case .mb100: return "100 MB"
        case .mb500: return "500 MB"
        case .gb1: return "1 GB"
        case .custom: return "自定义 MB"
        }
    }
    func bytes(customMB: String) -> Int64 {
        switch self {
        case .none: return 0
        case .mb100: return 100 * 1024 * 1024
        case .mb500: return 500 * 1024 * 1024
        case .gb1: return 1024 * 1024 * 1024
        case .custom:
            let mb = Int64(customMB.trimmingCharacters(in: .whitespaces)) ?? 0
            return mb > 0 ? mb * 1024 * 1024 : 0
        }
    }
}

struct CompressItem {
    let url: URL
    let archivePath: String
    let isDirectory: Bool
    let size: Int64
}

struct CompressOutcome {
    let outputName: String
    let fileCount: Int
    let totalInputBytes: Int64
    let outputBytes: Int64
    let volumeCount: Int
}

final class Compressor {
    let session: ExtractSession
    init(session: ExtractSession) { self.session = session }

    private static let junkNames: Set<String> = [
        ".DS_Store", "Thumbs.db", "desktop.ini", ".Spotlight-V100",
        ".Trashes", ".fseventsd", "__MACOSX", ".AppleDouble", ".LSOverride"
    ]

    // MARK: - Collect inputs (streaming-friendly: only metadata is held)

    func collect(sources: [URL], excludeJunk: Bool) -> (items: [CompressItem], totalBytes: Int64, skipped: Int) {
        let fm = FileManager.default
        var items: [CompressItem] = []
        var usedPaths = Set<String>()
        var total: Int64 = 0
        var skipped = 0

        func uniquePath(_ path: String) -> String {
            if !usedPaths.contains(path) { usedPaths.insert(path); return path }
            let ns = path as NSString
            let ext = ns.pathExtension
            let stem = ns.deletingPathExtension
            var n = 2
            while true {
                let candidate = ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
                if !usedPaths.contains(candidate) {
                    usedPaths.insert(candidate)
                    session.log("重名改名: \(path) -> \(candidate)")
                    return candidate
                }
                n += 1
            }
        }
        func isJunk(_ name: String) -> Bool {
            excludeJunk && (Compressor.junkNames.contains(name) || name.hasPrefix("._"))
        }
        func addFile(_ url: URL, _ archivePath: String) {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                skipped += 1
                session.log("跳过符号链接: \(archivePath)")
                return
            }
            let size = Int64(values?.fileSize ?? 0)
            items.append(CompressItem(url: url, archivePath: uniquePath(archivePath),
                                      isDirectory: false, size: size))
            total += size
        }
        func walk(_ url: URL, _ archivePath: String) {
            let name = url.lastPathComponent
            if isJunk(name) { skipped += 1; return }
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]))
            if isDir?.isSymbolicLink == true {
                skipped += 1
                session.log("跳过符号链接: \(archivePath)")
                return
            }
            if isDir?.isDirectory == true {
                items.append(CompressItem(url: url, archivePath: uniquePath(archivePath),
                                          isDirectory: true, size: 0))
                let children = (try? fm.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: [.isDirectoryKey],
                    options: [])) ?? []
                for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    walk(child, archivePath + "/" + child.lastPathComponent)
                }
            } else {
                addFile(url, archivePath)
            }
        }
        for source in sources {
            walk(source, source.lastPathComponent)
        }
        return (items, total, skipped)
    }

    // MARK: - Entry point

    func compress(sources: [URL], outputFolder: URL, baseName rawBaseName: String,
                  format: CompressFormat, level: CompressLevel, password: String,
                  splitBytes: Int64, excludeJunk: Bool) throws -> CompressOutcome {
        let fm = FileManager.default
        var baseName = rawBaseName.trimmingCharacters(in: .whitespacesAndNewlines)
        baseName = baseName.replacingOccurrences(of: "/", with: "-")
        if baseName.isEmpty { baseName = "archive" }
        // Strip a redundant extension the user typed, e.g. "foo.zip" for ZIP.
        if baseName.lowercased().hasSuffix("." + format.fileExtension) {
            baseName = String(baseName.dropLast(format.fileExtension.count + 1))
            if baseName.isEmpty { baseName = "archive" }
        }
        if !password.isEmpty && !format.supportsPassword {
            session.log("⚠️ \(format.label) 不支持密码，已忽略密码")
        }
        let effectivePassword = format.supportsPassword ? password : ""

        let (items, totalBytes, skipped) = collect(sources: sources, excludeJunk: excludeJunk)
        let fileItems = items.filter { !$0.isDirectory }
        guard !fileItems.isEmpty else {
            throw ExtractError.message("没有可压缩的文件（空文件夹或全部被排除）")
        }
        session.log("待压缩 \(fileItems.count) 个文件，共 \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))，跳过 \(skipped) 项")

        // Unique output name, never overwrite.
        var stem = baseName
        var counter = 2
        func candidateExists(_ s: String) -> Bool {
            let single = outputFolder.appendingPathComponent(s + "." + format.fileExtension)
            let firstVolume = outputFolder.appendingPathComponent(s + "." + format.fileExtension + ".001")
            return fm.fileExists(atPath: single.path) || fm.fileExists(atPath: firstVolume.path)
        }
        while candidateExists(stem) {
            stem = "\(baseName)-\(counter)"
            counter += 1
        }
        let outputURL = outputFolder.appendingPathComponent(stem + "." + format.fileExtension)
        session.log("输出: \(outputURL.lastPathComponent)\(splitBytes > 0 ? "，分卷 \(ByteCountFormatter.string(fromByteCount: splitBytes, countStyle: .file))" : "")")

        var volumeCount = 1
        var producedURLs: [URL] = [outputURL]
        do {
            switch format {
            case .zip:
                try compressZip(items: items, totalBytes: totalBytes, outputURL: outputURL,
                                level: level, password: effectivePassword)
            case .sevenZ:
                producedURLs = try compressSevenZ(items: items, outputFolder: outputFolder,
                                                  stem: stem, outputURL: outputURL,
                                                  level: level, password: effectivePassword,
                                                  splitBytes: splitBytes)
                volumeCount = producedURLs.count
            case .tar, .tarGz, .tarBz2, .tarZst:
                try compressTar(items: items, totalBytes: totalBytes, outputURL: outputURL,
                                format: format, level: level)
            case .tarXz:
                try compressTarXz(items: items, totalBytes: totalBytes, outputFolder: outputFolder,
                                  stem: stem, outputURL: outputURL, level: level)
            }
            if session.cancelled { throw ExtractError.message("已取消") }

            // Verify + hash before any splitting.
            try verify(outputURL: outputURL, format: format, password: effectivePassword,
                       expectedFiles: fileItems.count, split: splitBytes > 0 && format == .sevenZ)
            var outputBytes: Int64 = 0
            for u in producedURLs {
                outputBytes += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
            if splitBytes > 0 && format != .sevenZ {
                // Generic byte split: name.ext.001, .002, ... (7-Zip etc. can
                // open the first volume; otherwise concatenate to restore).
                let parts = try splitFile(outputURL, partSize: splitBytes)
                volumeCount = parts.count
                producedURLs = parts
                session.log("已切分为 \(parts.count) 卷（\(parts.first?.lastPathComponent ?? "") 起）")
            }
            session.progress(1, "完成")
            let shownName = volumeCount > 1
                ? (producedURLs.first?.lastPathComponent ?? outputURL.lastPathComponent)
                : outputURL.lastPathComponent
            return CompressOutcome(outputName: shownName, fileCount: fileItems.count,
                                   totalInputBytes: totalBytes, outputBytes: outputBytes,
                                   volumeCount: volumeCount)
        } catch {
            // Clean up partial output so a failed/cancelled run leaves no junk.
            for u in producedURLs { try? fm.removeItem(at: u) }
            try? fm.removeItem(at: outputURL)
            if session.cancelled {
                throw ExtractError.message("已取消（未完成的压缩包已删除）")
            }
            throw error
        }
    }

    // MARK: - ZIP (SSZipArchive instance API; cancel between files)

    private func compressZip(items: [CompressItem], totalBytes: Int64, outputURL: URL,
                             level: CompressLevel, password: String) throws {
        let archive = SSZipArchive(path: outputURL.path)
        guard archive.open() else {
            throw ExtractError.message("ZIP 创建失败：无法打开输出文件")
        }
        var done: Int64 = 0
        var ok = true
        for item in items {
            if session.cancelled { ok = false; break }
            if item.isDirectory {
                ok = archive.writeFolder(atPath: item.url.path,
                                         withFolderName: item.archivePath,
                                         withPassword: password.isEmpty ? nil : password) && ok
            } else {
                session.progress(totalBytes > 0 ? Double(done) / Double(totalBytes) : 0,
                                 "ZIP \(item.archivePath)")
                ok = archive.writeFile(atPath: item.url.path,
                                       withFileName: item.archivePath,
                                       compressionLevel: level.zipLevel,
                                       password: password.isEmpty ? nil : password,
                                       aes: true) && ok
                done += item.size
            }
        }
        let closed = archive.close()
        if session.cancelled { throw ExtractError.message("已取消") }
        guard ok && closed else {
            throw ExtractError.message("ZIP 压缩失败（磁盘空间不足或源文件被占用时常见）")
        }
        session.log("ZIP 写入完成（等级 \(level.label)\(password.isEmpty ? "" : "，AES 密码")，文件名 UTF-8 标记）")
    }

    // MARK: - 7z (PLzmaSDK Encoder; native multivolume, encrypted header)

    private final class SevenZEncoderDelegate: PLzmaSDK.EncoderDelegate {
        let session: ExtractSession
        init(session: ExtractSession) { self.session = session }
        func encoder(encoder: PLzmaSDK.Encoder, path: String, progress: Double) {
            session.progress(progress, "7z \(path)")
        }
    }

    private func compressSevenZ(items: [CompressItem], outputFolder: URL, stem: String,
                                outputURL: URL, level: CompressLevel, password: String,
                                splitBytes: Int64) throws -> [URL] {
        let outStream: PLzmaSDK.OutStream
        if splitBytes > 0 {
            outStream = try PLzmaSDK.OutMultiStream(
                directoryPath: PLzmaSDK.Path(outputFolder.path),
                partName: stem, partExtension: "7z",
                format: .nameExt00x, partSize: PLzmaSDK.Size(splitBytes))
        } else {
            outStream = try PLzmaSDK.OutStream(path: PLzmaSDK.Path(outputURL.path))
        }
        let delegate = SevenZEncoderDelegate(session: session)
        let encoder = try PLzmaSDK.Encoder(stream: outStream, fileType: .sevenZ,
                                           method: .LZMA2, delegate: delegate)
        session.sevenZEncoder = encoder
        defer { session.sevenZEncoder = nil }
        try encoder.setCompressionLevel(level.sevenZLevel)
        if !password.isEmpty {
            try encoder.setPassword(password)
            try encoder.setShouldEncryptContent(true)
            try encoder.setShouldEncryptHeader(true)
        }
        for item in items where !item.isDirectory {
            if session.cancelled { throw ExtractError.message("已取消") }
            try encoder.add(path: PLzmaSDK.Path(item.url.path), mode: .default,
                            archivePath: PLzmaSDK.Path(item.archivePath))
        }
        guard try encoder.open() else {
            throw ExtractError.message(session.cancelled ? "已取消" : "7z 打开编码器失败")
        }
        let ok = try encoder.compress()
        if session.cancelled { throw ExtractError.message("已取消") }
        guard ok else { throw ExtractError.message("7z 压缩失败（磁盘空间不足时常见）") }
        session.log("7z 写入完成（LZMA2，等级 \(level.label)\(password.isEmpty ? "" : "，密码+加密文件名")）")
        if splitBytes <= 0 { return [outputURL] }
        // Collect produced volumes stem.7z.001, .002, ...
        var volumes: [URL] = []
        var index = 1
        while true {
            let candidate = outputFolder.appendingPathComponent(
                stem + ".7z." + String(format: "%03d", index))
            if FileManager.default.fileExists(atPath: candidate.path) {
                volumes.append(candidate)
                index += 1
            } else { break }
        }
        if volumes.isEmpty {
            throw ExtractError.message("7z 分卷输出未找到（\(stem).7z.001）")
        }
        session.log("7z 分卷共 \(volumes.count) 卷")
        return volumes
    }

    // MARK: - TAR family (own streaming writer)

    private func compressTar(items: [CompressItem], totalBytes: Int64, outputURL: URL,
                             format: CompressFormat, level: CompressLevel) throws {
        let sink = try TarSink(url: outputURL, format: format, level: level)
        do {
            try writeTar(items: items, totalBytes: totalBytes) { data in
                try sink.write(data)
            }
            try sink.finish()
        } catch {
            sink.abort()
            throw error
        }
        session.log("\(format.label) 写入完成（等级 \(level.label)）")
    }

    private func compressTarXz(items: [CompressItem], totalBytes: Int64, outputFolder: URL,
                               stem: String, outputURL: URL, level: CompressLevel) throws {
        // PLzmaSDK xz encodes a single stream; stage the tar in the output
        // folder (never the app container), then remove it.
        let tempURL = outputFolder.appendingPathComponent(stem + ".tar.tmp-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        session.log("TAR.XZ 先生成临时 tar 再 xz 压缩（临时文件在输出目录，完成后自动删除）")
        let sink = try TarSink(url: tempURL, format: .tar, level: level)
        do {
            try writeTar(items: items, totalBytes: totalBytes) { data in try sink.write(data) }
            try sink.finish()
        } catch {
            sink.abort()
            throw error
        }
        if session.cancelled { throw ExtractError.message("已取消") }
        let outStream = try PLzmaSDK.OutStream(path: PLzmaSDK.Path(outputURL.path))
        let delegate = SevenZEncoderDelegate(session: session)
        let encoder = try PLzmaSDK.Encoder(stream: outStream, fileType: .xz,
                                           method: .LZMA2, delegate: delegate)
        session.sevenZEncoder = encoder
        defer { session.sevenZEncoder = nil }
        try encoder.setCompressionLevel(level.xzLevel)
        try encoder.add(path: PLzmaSDK.Path(tempURL.path), mode: .default,
                        archivePath: PLzmaSDK.Path(stem + ".tar"))
        guard try encoder.open() else {
            throw ExtractError.message(session.cancelled ? "已取消" : "XZ 打开编码器失败")
        }
        let ok = try encoder.compress()
        if session.cancelled { throw ExtractError.message("已取消") }
        guard ok else { throw ExtractError.message("TAR.XZ 压缩失败") }
        session.log("TAR.XZ 写入完成（等级 \(level.label)）")
    }

    /// Streams ustar/pax headers + file bodies to `write`. Memory use is one
    /// 1MB chunk regardless of input size.
    private func writeTar(items: [CompressItem], totalBytes: Int64,
                          write: (Data) throws -> Void) throws {
        var done: Int64 = 0
        for item in items {
            if session.cancelled { throw ExtractError.message("已取消") }
            let mtime = Int64((try? item.url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate?.timeIntervalSince1970 ?? 0)
            if item.isDirectory {
                try write(tarHeader(name: item.archivePath + "/", size: 0, mtime: mtime,
                                    typeFlag: UInt8(ascii: "5"), mode: 0o755))
                continue
            }
            session.progress(totalBytes > 0 ? Double(done) / Double(totalBytes) : 0,
                             "TAR \(item.archivePath)")
            try write(tarHeader(name: item.archivePath, size: item.size, mtime: mtime,
                                typeFlag: UInt8(ascii: "0"), mode: 0o644))
            let handle = try FileHandle(forReadingFrom: item.url)
            var remaining = item.size
            while remaining > 0 {
                if session.cancelled {
                    try? handle.close()
                    throw ExtractError.message("已取消")
                }
                let chunk = handle.readData(ofLength: Int(min(Int64(1024 * 1024), remaining)))
                if chunk.isEmpty { break }
                try write(chunk)
                remaining -= Int64(chunk.count)
                done += Int64(chunk.count)
                if totalBytes > 0 {
                    session.progress(Double(done) / Double(totalBytes), "TAR \(item.archivePath)")
                }
            }
            try? handle.close()
            if remaining > 0 {
                // Source shrank while reading; pad so the archive stays valid.
                session.log("⚠️ \(item.archivePath) 读取中变小，已补零保持包结构")
                try write(Data(count: Int(remaining)))
            }
            let padding = (512 - Int(item.size % 512)) % 512
            if padding > 0 { try write(Data(count: padding)) }
        }
        try write(Data(count: 1024)) // two zero blocks: end of archive
    }

    private func tarHeader(name: String, size: Int64, mtime: Int64,
                           typeFlag: UInt8, mode: Int) -> Data {
        // pax extended header for long names / huge sizes; plain ustar else.
        var paxRecords = ""
        if name.utf8.count > 100 {
            paxRecords += paxRecord(key: "path", value: name)
        }
        if size >= 0o77777777777 {
            paxRecords += paxRecord(key: "size", value: String(size))
        }
        var out = Data()
        if !paxRecords.isEmpty {
            let paxData = Data(paxRecords.utf8)
            out.append(ustarBlock(name: "PaxHeaders.0/" + String(name.prefix(20)),
                                  size: Int64(paxData.count), mtime: mtime,
                                  typeFlag: UInt8(ascii: "x"), mode: 0o644))
            out.append(paxData)
            let pad = (512 - paxData.count % 512) % 512
            if pad > 0 { out.append(Data(count: pad)) }
        }
        out.append(ustarBlock(name: name, size: size, mtime: mtime,
                              typeFlag: typeFlag, mode: mode))
        return out
    }

    private func paxRecord(key: String, value: String) -> String {
        let body = " \(key)=\(value)\n"
        var length = body.utf8.count + 1
        while String(length).count + body.utf8.count != length {
            length = String(length).count + body.utf8.count
        }
        return "\(length)\(body)"
    }

    private func ustarBlock(name: String, size: Int64, mtime: Int64,
                            typeFlag: UInt8, mode: Int) -> Data {
        var block = [UInt8](repeating: 0, count: 512)
        func put(_ offset: Int, _ length: Int, _ bytes: [UInt8]) {
            for i in 0..<min(length, bytes.count) { block[offset + i] = bytes[i] }
        }
        func putOctal(_ offset: Int, _ length: Int, _ value: Int64) {
            let s = String(value, radix: 8)
            let padded = String(repeating: "0", count: max(0, length - 1 - s.count)) + s
            put(offset, length - 1, Array(padded.utf8))
            block[offset + length - 1] = 0
        }
        put(0, 100, Array(name.utf8))
        putOctal(100, 8, Int64(mode))
        putOctal(108, 8, 0) // uid
        putOctal(116, 8, 0) // gid
        putOctal(124, 12, min(size, 0o77777777777))
        putOctal(136, 12, mtime)
        for i in 148..<156 { block[i] = UInt8(ascii: " ") } // checksum field
        block[156] = typeFlag
        put(257, 6, Array("ustar".utf8))
        block[263] = UInt8(ascii: "0")
        block[264] = UInt8(ascii: "0")
        let checksum = block.reduce(0) { $0 + Int($1) }
        let cs = String(checksum, radix: 8)
        let padded = String(repeating: "0", count: max(0, 6 - cs.count)) + cs
        put(148, 6, Array(padded.utf8))
        block[154] = 0
        block[155] = UInt8(ascii: " ")
        return Data(block)
    }

    // MARK: - Split + verify

    private func splitFile(_ url: URL, partSize: Int64) throws -> [URL] {
        let fm = FileManager.default
        let total = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        if total <= partSize {
            session.log("成品小于分卷大小，只有一卷，未切分")
            return [url]
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var parts: [URL] = []
        var index = 1
        var remaining = total
        do {
            while remaining > 0 {
                if session.cancelled { throw ExtractError.message("已取消") }
                let partURL = URL(fileURLWithPath: url.path + "." + String(format: "%03d", index))
                fm.createFile(atPath: partURL.path, contents: nil)
                let out = try FileHandle(forWritingTo: partURL)
                var partRemaining = min(partSize, remaining)
                while partRemaining > 0 {
                    let chunk = handle.readData(ofLength: Int(min(Int64(4 * 1024 * 1024), partRemaining)))
                    if chunk.isEmpty { break }
                    out.write(chunk)
                    partRemaining -= Int64(chunk.count)
                    remaining -= Int64(chunk.count)
                }
                try? out.close()
                parts.append(partURL)
                index += 1
            }
        } catch {
            for p in parts { try? fm.removeItem(at: p) }
            throw error
        }
        try fm.removeItem(at: url)
        return parts
    }

    private func verify(outputURL: URL, format: CompressFormat, password: String,
                        expectedFiles: Int, split: Bool) throws {
        switch format {
        case .zip:
            let diag = try ZipCentralDirectory.parse(url: outputURL)
            session.log("校验: ZIP 中央目录 \(diag.entries.count) 项（文件 \(expectedFiles) 个）")
            guard diag.entries.count >= expectedFiles else {
                throw ExtractError.message("校验失败：ZIP 目录项数少于源文件数")
            }
        case .sevenZ:
            // For split 7z the first volume alone may not list; hash only.
            if !split {
                let stream = try PLzmaSDK.InStream(path: PLzmaSDK.Path(outputURL.path))
                let decoder = try PLzmaSDK.Decoder(stream: stream, fileType: .sevenZ, delegate: nil)
                if !password.isEmpty { try decoder.setPassword(password) }
                guard try decoder.open() else {
                    throw ExtractError.message("校验失败：7z 无法重新打开")
                }
                let count = try decoder.count()
                session.log("校验: 7z 可打开，共 \(count) 项（文件 \(expectedFiles) 个）")
                guard Int(count) >= expectedFiles else {
                    throw ExtractError.message("校验失败：7z 项数少于源文件数")
                }
            } else {
                session.log("校验: 7z 分卷包跳过目录校验（第一卷单独无法列目录），只做哈希")
            }
        default:
            session.log("校验: \(format.label) 做 SHA-256 哈希校验")
        }
        if !split || format != .sevenZ {
            let hash = try sha256(of: outputURL)
            session.log("SHA-256: \(hash)")
        }
    }

    private func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            if session.cancelled { throw ExtractError.message("已取消") }
            let chunk = handle.readData(ofLength: 4 * 1024 * 1024)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Streaming sinks for the TAR family

private final class TarSink {
    private var fileHandle: FileHandle?
    private var gzip: GzipWriter?
    private var bzip2: Bzip2Writer?
    private var zstd: ZstdWriter?

    init(url: URL, format: CompressFormat, level: CompressLevel) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        fileHandle = handle
        switch format {
        case .tar:
            break
        case .tarGz:
            gzip = try GzipWriter(level: level.gzipLevel) { data in handle.write(data) }
        case .tarBz2:
            bzip2 = try Bzip2Writer(level: level.bzip2Level) { data in handle.write(data) }
        case .tarZst:
            zstd = try ZstdWriter(level: level.zstdLevel) { data in handle.write(data) }
        default:
            throw ExtractError.message("内部错误：TarSink 不支持 \(format.label)")
        }
    }

    func write(_ data: Data) throws {
        if let gzip = gzip { try gzip.write(data) }
        else if let bzip2 = bzip2 { try bzip2.write(data) }
        else if let zstd = zstd { try zstd.write(data) }
        else { fileHandle?.write(data) }
    }

    func finish() throws {
        try gzip?.finish()
        try bzip2?.finish()
        try zstd?.finish()
        try fileHandle?.close()
        fileHandle = nil
    }

    func abort() {
        gzip?.abort()
        bzip2?.abort()
        zstd?.abort()
        try? fileHandle?.close()
        fileHandle = nil
    }
}

// zlib deflate with gzip wrapper (windowBits 31), via system libz.
private final class GzipWriter {
    private var stream = ZStream()
    private let emit: (Data) -> Void
    private var finished = false

    init(level: Int32, emit: @escaping (Data) -> Void) throws {
        self.emit = emit
        let ret = deflateInit2_(&stream, level, 8 /* Z_DEFLATED */, 31, 8, 0,
                                zlibVersion(), Int32(MemoryLayout<ZStream>.size))
        guard ret == 0 else { throw ExtractError.message("gzip 初始化失败 zlib=\(ret)") }
    }

    func write(_ data: Data) throws {
        try process(data, flush: 0)
    }

    func finish() throws {
        if finished { return }
        finished = true
        try process(Data(), flush: 4 /* Z_FINISH */)
        deflateEnd(&stream)
    }

    func abort() {
        if !finished { finished = true; deflateEnd(&stream) }
    }

    private func process(_ data: Data, flush: Int32) throws {
        // Raw allocated buffers (no unsafe-buffer closure):
        // that call is main-actor isolated in the current SDK and cannot be
        // used from this synchronous nonisolated background context.
        let inPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, data.count))
        defer { inPtr.deallocate() }
        if !data.isEmpty { data.copyBytes(to: inPtr, count: data.count) }
        let outSize = 1024 * 1024
        let outPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: outSize)
        defer { outPtr.deallocate() }
        stream.next_in = inPtr
        stream.avail_in = UInt32(data.count)
        while true {
            stream.next_out = outPtr
            stream.avail_out = UInt32(outSize)
            let ret = deflate(&stream, flush)
            let produced = outSize - Int(stream.avail_out)
            if produced > 0 { emit(Data(bytes: outPtr, count: produced)) }
            if flush == 4 {
                if ret == 1 { break } // Z_STREAM_END
                guard ret == 0 else { throw ExtractError.message("gzip 压缩失败 zlib=\(ret)") }
            } else {
                guard ret == 0 else { throw ExtractError.message("gzip 压缩失败 zlib=\(ret)") }
                if stream.avail_in == 0 { break }
            }
        }
    }
}

// bzip2 via system libbz2 (linked with -lbz2); struct layout matches bz_stream.
struct BzStream {
    var next_in: UnsafeMutablePointer<CChar>? = nil
    var avail_in: UInt32 = 0
    var total_in_hi32: UInt32 = 0
    var total_in_lo32: UInt32 = 0
    var next_out: UnsafeMutablePointer<CChar>? = nil
    var avail_out: UInt32 = 0
    var total_out_hi32: UInt32 = 0
    var total_out_lo32: UInt32 = 0
    var state: UnsafeMutableRawPointer? = nil
    var bzalloc: UnsafeMutableRawPointer? = nil
    var bzfree: UnsafeMutableRawPointer? = nil
    var opaque: UnsafeMutableRawPointer? = nil
}

@_silgen_name("BZ2_bzCompressInit")
func BZ2_bzCompressInit(_ stream: UnsafeMutablePointer<BzStream>, _ blockSize100k: Int32,
                        _ verbosity: Int32, _ workFactor: Int32) -> Int32
@_silgen_name("BZ2_bzCompress")
func BZ2_bzCompress(_ stream: UnsafeMutablePointer<BzStream>, _ action: Int32) -> Int32
@_silgen_name("BZ2_bzCompressEnd")
func BZ2_bzCompressEnd(_ stream: UnsafeMutablePointer<BzStream>) -> Int32

private final class Bzip2Writer {
    private var stream = BzStream()
    private let emit: (Data) -> Void
    private var finished = false

    init(level: Int32, emit: @escaping (Data) -> Void) throws {
        self.emit = emit
        let ret = BZ2_bzCompressInit(&stream, level, 0, 0)
        guard ret == 0 else { throw ExtractError.message("bzip2 初始化失败 code=\(ret)") }
    }

    func write(_ data: Data) throws { try process(data, action: 0 /* BZ_RUN */) }

    func finish() throws {
        if finished { return }
        finished = true
        try process(Data(), action: 2 /* BZ_FINISH */)
        BZ2_bzCompressEnd(&stream)
    }

    func abort() {
        if !finished { finished = true; BZ2_bzCompressEnd(&stream) }
    }

    private func process(_ data: Data, action: Int32) throws {
        // Raw allocated buffers, same reason as GzipWriter.process above.
        let inPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, data.count))
        defer { inPtr.deallocate() }
        if !data.isEmpty { data.copyBytes(to: inPtr, count: data.count) }
        let outSize = 1024 * 1024
        let outPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: outSize)
        defer { outPtr.deallocate() }
        stream.next_in = UnsafeMutableRawPointer(inPtr).assumingMemoryBound(to: CChar.self)
        stream.avail_in = UInt32(data.count)
        while true {
            stream.next_out = UnsafeMutableRawPointer(outPtr).assumingMemoryBound(to: CChar.self)
            stream.avail_out = UInt32(outSize)
            let ret = BZ2_bzCompress(&stream, action)
            let produced = outSize - Int(stream.avail_out)
            if produced > 0 { emit(Data(bytes: outPtr, count: produced)) }
            if action == 2 {
                if ret == 4 { break } // BZ_STREAM_END
                guard ret == 3 else { throw ExtractError.message("bzip2 压缩失败 code=\(ret)") }
            } else {
                guard ret == 1 else { throw ExtractError.message("bzip2 压缩失败 code=\(ret)") }
                if stream.avail_in == 0 { break }
            }
        }
    }
}

// zstd streaming via libzstd (already a dependency for ZIP Zstandard entries).
private final class ZstdWriter {
    private var cctx: OpaquePointer?
    private let emit: (Data) -> Void
    private var finished = false

    init(level: Int32, emit: @escaping (Data) -> Void) throws {
        self.emit = emit
        guard let ctx = ZSTD_createCCtx() else {
            throw ExtractError.message("zstd 初始化失败")
        }
        cctx = ctx
        ZSTD_CCtx_setParameter(ctx, ZSTD_c_compressionLevel, level)
        ZSTD_CCtx_setParameter(ctx, ZSTD_c_checksumFlag, 1)
    }

    func write(_ data: Data) throws { try process(data, end: false) }

    func finish() throws {
        if finished { return }
        finished = true
        try process(Data(), end: true)
        if let ctx = cctx { ZSTD_freeCCtx(ctx); cctx = nil }
    }

    func abort() {
        if !finished {
            finished = true
            if let ctx = cctx { ZSTD_freeCCtx(ctx); cctx = nil }
        }
    }

    private func process(_ data: Data, end: Bool) throws {
        guard let ctx = cctx else { throw ExtractError.message("zstd 已关闭") }
        var input = [UInt8](data)
        let outSize = 1024 * 1024
        var outBuf = [UInt8](repeating: 0, count: outSize)
        var inBuf = ZSTD_inBuffer(src: input, size: input.count, pos: 0)
        while true {
            var out = ZSTD_outBuffer(dst: &outBuf, size: outSize, pos: 0)
            let ret = ZSTD_compressStream2(ctx, &out, &inBuf, end ? ZSTD_e_end : ZSTD_e_continue)
            if ZSTD_isError(ret) != 0 {
                throw ExtractError.message("zstd 压缩失败 code=\(ret)")
            }
            if out.pos > 0 { emit(Data(outBuf[0..<out.pos])) }
            if end {
                if ret == 0 { break }
            } else if inBuf.pos >= inBuf.size {
                break
            }
        }
        withExtendedLifetime(input) {}
    }
}

@_silgen_name("deflateInit2_")
func deflateInit2_(_ stream: UnsafeMutablePointer<ZStream>, _ level: Int32,
                   _ method: Int32, _ windowBits: Int32, _ memLevel: Int32,
                   _ strategy: Int32, _ version: UnsafePointer<CChar>,
                   _ streamSize: Int32) -> Int32
@_silgen_name("deflate")
func deflate(_ stream: UnsafeMutablePointer<ZStream>, _ flush: Int32) -> Int32
@_silgen_name("deflateEnd")
func deflateEnd(_ stream: UnsafeMutablePointer<ZStream>) -> Int32
