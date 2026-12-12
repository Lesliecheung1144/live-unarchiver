import Foundation
import Compression
import libzstd
import zlib

// ZIP diagnostics, filename-encoding detection/rename, and a fallback
// streaming extractor for archives SSZipArchive (minizip, zlib codec only,
// CP437 filename decoding for DOS-made entries) cannot open.

enum ZipNameEncodingOption: String, CaseIterable, Identifiable {
    case auto, utf8, gb18030, shiftJIS, big5
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "自动"
        case .utf8: return "UTF-8"
        case .gb18030: return "GBK/GB18030"
        case .shiftJIS: return "Shift-JIS"
        case .big5: return "Big5"
        }
    }
}

enum ZipEncoding {
    // CFStringEncoding values (avoid importing CoreFoundation constants by name in Swift).
    static let cp437 = CFStringConvertEncodingToNSStringEncoding(0x0400)      // DOSLatinUS
    static let gb18030 = CFStringConvertEncodingToNSStringEncoding(0x0632)    // GB_18030_2000
    static let shiftJIS = CFStringConvertEncodingToNSStringEncoding(0x0A01)   // ShiftJIS
    static let big5 = CFStringConvertEncodingToNSStringEncoding(0x0A03)       // Big5

    static func nsEncoding(for option: ZipNameEncodingOption) -> UInt? {
        switch option {
        case .auto: return nil
        case .utf8: return String.Encoding.utf8.rawValue
        case .gb18030: return gb18030
        case .shiftJIS: return shiftJIS
        case .big5: return big5
        }
    }

    static func label(for nsEncoding: UInt) -> String {
        switch nsEncoding {
        case String.Encoding.utf8.rawValue: return "UTF-8"
        case gb18030: return "GBK/GB18030"
        case shiftJIS: return "Shift-JIS"
        case big5: return "Big5"
        case cp437: return "CP437"
        default: return "encoding \(nsEncoding)"
        }
    }

    static func decode(_ bytes: Data, encoding: UInt) -> String? {
        NSString(data: bytes, encoding: encoding) as String?
    }

    private static func score(_ s: String) -> Int {
        var score = 0
        for scalar in s.unicodeScalars {
            let v = scalar.value
            switch v {
            case 0x4E00...0x9FFF, 0x3400...0x4DBF: score += 3       // CJK
            case 0x3040...0x30FF: score += 3                          // kana
            case 0xAC00...0xD7AF: score += 3                          // hangul
            case 0x20...0x7E: score += 0                              // ASCII neutral
            case 0x2500...0x25FF, 0x00A0...0x00FF: score -= 4         // box/Latin-1 mojibake signs
            case 0xFFFD, 0xE000...0xF8FF: score -= 10                 // replacement / private use
            default:
                if v < 0x20 { score -= 10 } else { score -= 1 }
            }
        }
        return score
    }

    /// Pick the most plausible filename encoding for the whole archive.
    static func detect(entries: [ZipEntryInfo]) -> UInt {
        let nonASCII = entries.filter { $0.nameBytes.contains(where: { $0 >= 0x80 }) }
        if nonASCII.isEmpty { return String.Encoding.utf8.rawValue }
        if nonASCII.allSatisfy({ $0.flags & 0x800 != 0 }) {
            return String.Encoding.utf8.rawValue
        }
        let candidates: [UInt] = [String.Encoding.utf8.rawValue, gb18030, shiftJIS, big5]
        var best: UInt = String.Encoding.utf8.rawValue
        var bestScore = Int.min
        for enc in candidates {
            var total = 0
            var ok = true
            for e in nonASCII {
                guard let s = decode(e.nameBytes, encoding: enc) else { ok = false; break }
                total += score(s)
            }
            if !ok { total -= 1000 }
            // Slight preference order for ties: UTF-8 > GB18030 > Shift-JIS > Big5
            if total > bestScore {
                bestScore = total
                best = enc
            }
        }
        return best
    }
}

struct ZipEntryInfo {
    let nameBytes: Data
    let method: UInt16
    let actualMethod: UInt16   // for WinZip AES (method 99) this is the real method
    let flags: UInt16
    let crc: UInt32
    let compressedSize: Int64
    let uncompressedSize: Int64
    let localHeaderOffset: Int64
    let versionMadeBy: UInt16
    let externalAttrs: UInt32
    var isDirectory: Bool {
        nameBytes.last == 0x2F || nameBytes.last == 0x5C
    }
    var isEncrypted: Bool { flags & 0x1 != 0 || method == 99 }
    var isUTF8Flag: Bool { flags & 0x800 != 0 }
}

struct ZipDiagnostic {
    let entries: [ZipEntryInfo]
    let totalEntries: Int64
    let isZip64: Bool
    let prependedOffset: Int64
    let diskNumber: UInt32

    var methodHistogram: [(UInt16, Int)] {
        var counts: [UInt16: Int] = [:]
        for e in entries { counts[e.actualMethod, default: 0] += 1 }
        return counts.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }
    var encryptedCount: Int { entries.filter { $0.isEncrypted }.count }
    var utf8FlagCount: Int { entries.filter { $0.isUTF8Flag }.count }

    static func methodName(_ m: UInt16) -> String {
        switch m {
        case 0: return "Store"
        case 8: return "Deflate"
        case 9: return "Deflate64"
        case 12: return "BZip2"
        case 14: return "LZMA"
        case 93: return "Zstandard"
        case 95: return "XZ"
        case 98: return "PPMd"
        case 99: return "WinZip AES"
        default: return "未知方法"
        }
    }

    func logLines(encoding: UInt) -> [String] {
        var lines: [String] = []
        let methods = methodHistogram
            .map { "\($0.0) \(ZipDiagnostic.methodName($0.0))×\($0.1)" }
            .joined(separator: ", ")
        lines.append("ZIP 诊断: 条目 \(totalEntries)（中央目录读到 \(entries.count)），压缩方法 [\(methods)]，加密条目 \(encryptedCount)，UTF-8 文件名标记 \(utf8FlagCount)，zip64=\(isZip64 ? "是" : "否")，前置偏移 \(prependedOffset)，磁盘号 \(diskNumber)")
        if let first = entries.first {
            let name = ZipEncoding.decode(first.nameBytes, encoding: encoding) ?? "<无法解码>"
            lines.append("ZIP 首条目: \(name) 方法=\(first.actualMethod) \(ZipDiagnostic.methodName(first.actualMethod)) 加密=\(first.isEncrypted ? "是" : "否") UTF8标记=\(first.isUTF8Flag ? "是" : "否") 压缩后=\(first.compressedSize) 解压后=\(first.uncompressedSize)")
        }
        lines.append("ZIP 文件名编码判断: \(ZipEncoding.label(for: encoding))")
        return lines
    }
}

enum ZipCentralDirectory {
    private static func u16(_ d: Data, _ o: Int) -> UInt16 {
        UInt16(d[o]) | (UInt16(d[o + 1]) << 8)
    }
    private static func u32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24)
    }
    private static func u64(_ d: Data, _ o: Int) -> UInt64 {
        UInt64(u32(d, o)) | (UInt64(u32(d, o + 4)) << 32)
    }

    static func parse(url: URL) throws -> ZipDiagnostic {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        let fileSize = Int64(try fh.seekToEnd())
        let tailLen = min(fileSize, 66000)
        try fh.seek(toOffset: UInt64(fileSize - tailLen))
        let tail = fh.readData(ofLength: Int(tailLen))
        // Find End Of Central Directory, scanning backwards.
        var eocdPos: Int? = nil
        if tail.count >= 22 {
            var i = tail.count - 22
            while i >= 0 {
                if u32(tail, i) == 0x06054b50 {
                    let commentLen = Int(u16(tail, i + 20))
                    if i + 22 + commentLen == tail.count {
                        eocdPos = i
                        break
                    }
                }
                i -= 1
            }
        }
        guard let eocd = eocdPos else {
            throw ExtractError.message("ZIP 诊断: 找不到中央目录结束记录（可能不是 ZIP，或是分卷的后续卷）")
        }
        let eocdAbs = fileSize - tailLen + Int64(eocd)
        var diskNumber = UInt32(u16(tail, eocd + 4))
        var totalEntries = Int64(u16(tail, eocd + 10))
        var cdSize = Int64(u32(tail, eocd + 12))
        var cdOffset = Int64(u32(tail, eocd + 16))
        var isZip64 = false
        if totalEntries == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF || diskNumber == 0xFFFF {
            isZip64 = true
            // Zip64 EOCD locator sits 20 bytes before EOCD.
            let locAbs = eocdAbs - 20
            guard locAbs >= 0 else { throw ExtractError.message("ZIP 诊断: zip64 定位记录缺失") }
            try fh.seek(toOffset: UInt64(locAbs))
            let loc = fh.readData(ofLength: 20)
            guard loc.count == 20, u32(loc, 0) == 0x07064b50 else {
                throw ExtractError.message("ZIP 诊断: zip64 定位记录无效")
            }
            let zip64EocdOffset = Int64(u64(loc, 8))
            try fh.seek(toOffset: UInt64(zip64EocdOffset))
            let rec = fh.readData(ofLength: 56)
            guard rec.count >= 56, u32(rec, 0) == 0x06064b50 else {
                throw ExtractError.message("ZIP 诊断: zip64 中央目录记录无效")
            }
            diskNumber = u32(rec, 16)
            totalEntries = Int64(u64(rec, 32))
            cdSize = Int64(u64(rec, 40))
            cdOffset = Int64(u64(rec, 48))
        }
        let prepended = (eocdAbs - cdSize) - cdOffset
        let cdStart = cdOffset + max(prepended, 0)
        guard cdStart >= 0, cdSize >= 0, cdStart + cdSize <= fileSize else {
            throw ExtractError.message("ZIP 诊断: 中央目录位置异常 offset=\(cdOffset) size=\(cdSize) 文件大小=\(fileSize)")
        }
        // Stream the central directory in chunks; it is normally small
        // compared with the archive, but cap what we hold in memory.
        let cdToRead = min(cdSize, 256 * 1024 * 1024)
        try fh.seek(toOffset: UInt64(cdStart))
        var cd = Data()
        var remaining = cdToRead
        while remaining > 0 {
            let chunk = fh.readData(ofLength: Int(min(remaining, 4 * 1024 * 1024)))
            if chunk.isEmpty { break }
            cd.append(chunk)
            remaining -= Int64(chunk.count)
        }
        var entries: [ZipEntryInfo] = []
        var p = 0
        while p + 46 <= cd.count {
            guard u32(cd, p) == 0x02014b50 else { break }
            let versionMadeBy = u16(cd, p + 4)
            let flags = u16(cd, p + 8)
            let method = u16(cd, p + 10)
            let crc = u32(cd, p + 16)
            var comp = Int64(u32(cd, p + 20))
            var uncomp = Int64(u32(cd, p + 24))
            let nameLen = Int(u16(cd, p + 28))
            let extraLen = Int(u16(cd, p + 30))
            let commentLen = Int(u16(cd, p + 32))
            var diskStart = UInt32(u16(cd, p + 34))
            let externalAttrs = u32(cd, p + 38)
            var localOffset = Int64(u32(cd, p + 42))
            let nameStart = p + 46
            guard nameStart + nameLen + extraLen + commentLen <= cd.count else { break }
            let nameBytes = cd.subdata(in: nameStart..<(nameStart + nameLen))
            let extra = cd.subdata(in: (nameStart + nameLen)..<(nameStart + nameLen + extraLen))
            var actualMethod = method
            // Parse extra fields: zip64 (0x0001) and WinZip AES (0x9901).
            var q = 0
            while q + 4 <= extra.count {
                let tag = u16(extra, q)
                let len = Int(u16(extra, q + 2))
                let body = q + 4
                guard body + len <= extra.count else { break }
                if tag == 0x0001 {
                    var r = body
                    if uncomp == 0xFFFFFFFF, r + 8 <= body + len { uncomp = Int64(u64(extra, r)); r += 8 }
                    if comp == 0xFFFFFFFF, r + 8 <= body + len { comp = Int64(u64(extra, r)); r += 8 }
                    if localOffset == 0xFFFFFFFF, r + 8 <= body + len { localOffset = Int64(u64(extra, r)); r += 8 }
                    if diskStart == 0xFFFF, r + 4 <= body + len { diskStart = u32(extra, r) }
                } else if tag == 0x9901, len >= 7 {
                    actualMethod = u16(extra, body + 5)
                }
                q = body + len
            }
            _ = diskStart
            entries.append(ZipEntryInfo(
                nameBytes: nameBytes, method: method, actualMethod: actualMethod,
                flags: flags, crc: crc, compressedSize: comp, uncompressedSize: uncomp,
                localHeaderOffset: localOffset, versionMadeBy: versionMadeBy,
                externalAttrs: externalAttrs))
            p = nameStart + nameLen + extraLen + commentLen
        }
        return ZipDiagnostic(entries: entries, totalEntries: totalEntries,
                             isZip64: isZip64, prependedOffset: prepended,
                             diskNumber: diskNumber)
    }
}

enum ZipRenameFix {
    /// SSZipArchive decodes DOS-made, non-UTF8 names as CP437. Predict that
    /// mojibake path from the raw bytes and rename it to the correctly
    /// decoded name after extraction. Deepest paths first.
    static func renameMojibake(dest: URL, diagnostic: ZipDiagnostic,
                               encoding: UInt, log: (String) -> Void) -> Int {
        if encoding == String.Encoding.utf8.rawValue { return 0 }
        let fm = FileManager.default
        var pairs: [(from: String, to: String)] = []
        for e in diagnostic.entries {
            guard e.nameBytes.contains(where: { $0 >= 0x80 }) else { continue }
            guard let correct = ZipEncoding.decode(e.nameBytes, encoding: encoding),
                  let mojibake = ZipEncoding.decode(e.nameBytes, encoding: ZipEncoding.cp437),
                  correct != mojibake,
                  let safeCorrect = PathSafety.safeRelativePath(correct),
                  let safeMoji = PathSafety.safeRelativePath(mojibake) else { continue }
            pairs.append((safeMoji, safeCorrect))
        }
        // Deepest first so parent folders are renamed after their children.
        pairs.sort { $0.from.filter { $0 == "/" }.count > $1.from.filter { $0 == "/" }.count }
        var renamed = 0
        var seen = Set<String>()
        for pair in pairs {
            if seen.contains(pair.from) { continue }
            seen.insert(pair.from)
            let fromURL = dest.appendingPathComponent(pair.from)
            let toURL = dest.appendingPathComponent(pair.to)
            guard fm.fileExists(atPath: fromURL.path),
                  !fm.fileExists(atPath: toURL.path) else { continue }
            do {
                try fm.createDirectory(at: toURL.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                try fm.moveItem(at: fromURL, to: toURL)
                renamed += 1
            } catch {
                log("改名失败 \(pair.from) -> \(pair.to): \(error.localizedDescription)")
            }
        }
        if renamed > 0 {
            log("已按 \(ZipEncoding.label(for: encoding)) 修正 \(renamed) 个乱码文件名")
        }
        return renamed
    }
}

// MARK: - Fallback streaming extractor (unencrypted entries only)

final class ZipFallbackExtractor {
    let session: ExtractSession
    init(session: ExtractSession) { self.session = session }

    func extract(archiveURL: URL, dest: URL, diagnostic: ZipDiagnostic, encoding: UInt) throws {
        if diagnostic.encryptedCount > 0 {
            throw ExtractError.message("ZIP 有 \(diagnostic.encryptedCount) 个加密条目，备用解压器不支持加密（密码/AES 请走主解压器）")
        }
        let unsupported = diagnostic.methodHistogram
            .map { $0.0 }
            .filter { ![0, 8, 12, 14, 93, 95].contains($0) }
        if !unsupported.isEmpty {
            let desc = unsupported.map { "\($0) \(ZipDiagnostic.methodName($0))" }.joined(separator: ", ")
            throw ExtractError.message("ZIP 含不支持的压缩方法: \(desc)")
        }
        let fh = try FileHandle(forReadingFrom: archiveURL)
        defer { try? fh.close() }
        let fm = FileManager.default
        let total = max(diagnostic.entries.count, 1)
        var usedPaths = Set<String>()
        for (index, entry) in diagnostic.entries.enumerated() {
            if session.cancelled { throw ExtractError.message("已取消") }
            guard let rawName = ZipEncoding.decode(entry.nameBytes, encoding: encoding) else {
                session.log("跳过无法解码文件名的条目 #\(index + 1)")
                continue
            }
            guard let safe = PathSafety.safeRelativePath(rawName) else {
                if !entry.isDirectory { session.log("跳过不安全路径: \(rawName)") }
                continue
            }
            if entry.isDirectory {
                try? fm.createDirectory(at: dest.appendingPathComponent(safe, isDirectory: true),
                                        withIntermediateDirectories: true)
                continue
            }
            var relative = safe
            var n = 2
            while usedPaths.contains(relative) || fm.fileExists(atPath: dest.appendingPathComponent(relative).path) {
                let ns = relative as NSString
                let ext = ns.pathExtension
                relative = ext.isEmpty ? "\(ns.deletingPathExtension)-\(n)" : "\(ns.deletingPathExtension)-\(n).\(ext)"
                n += 1
            }
            usedPaths.insert(relative)
            let target = dest.appendingPathComponent(relative)
            try fm.createDirectory(at: target.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            session.progress(Double(index) / Double(total), "ZIP备用 \(index + 1)/\(total) \(relative)")
            try extractEntry(fh: fh, entry: entry, diagnostic: diagnostic, target: target)
        }
        session.progress(1, "完成")
    }

    private func extractEntry(fh: FileHandle, entry: ZipEntryInfo,
                              diagnostic: ZipDiagnostic, target: URL) throws {
        let localPos = entry.localHeaderOffset + max(diagnostic.prependedOffset, 0)
        try fh.seek(toOffset: UInt64(localPos))
        let header = fh.readData(ofLength: 30)
        guard header.count == 30 else {
            throw ExtractError.message("ZIP 本地文件头读取失败: \(target.lastPathComponent)")
        }
        let sig = UInt32(header[0]) | (UInt32(header[1]) << 8) | (UInt32(header[2]) << 16) | (UInt32(header[3]) << 24)
        guard sig == 0x04034b50 else {
            throw ExtractError.message("ZIP 本地文件头签名异常 \(String(sig, radix: 16)): \(target.lastPathComponent)")
        }
        let nameLen = Int(UInt16(header[26]) | (UInt16(header[27]) << 8))
        let extraLen = Int(UInt16(header[28]) | (UInt16(header[29]) << 8))
        let dataPos = localPos + 30 + Int64(nameLen) + Int64(extraLen)
        try fh.seek(toOffset: UInt64(dataPos))

        FileManager.default.createFile(atPath: target.path, contents: nil)
        let out = try FileHandle(forWritingTo: target)
        defer { try? out.close() }
        var remaining = entry.compressedSize
        var written: Int64 = 0

        func nextChunk() -> Data {
            if remaining <= 0 { return Data() }
            let want = Int(min(remaining, 1024 * 1024))
            let d = fh.readData(ofLength: want)
            remaining -= Int64(d.count)
            return d
        }
        func write(_ d: Data) {
            if d.isEmpty { return }
            out.write(d)
            written += Int64(d.count)
        }

        switch entry.actualMethod {
        case 0:
            while true {
                if session.cancelled { throw ExtractError.message("已取消") }
                let d = nextChunk()
                if d.isEmpty { break }
                write(d)
            }
        case 8:
            try inflateRaw(nextChunk: nextChunk, write: write)
        case 93:
            try zstdDecompress(nextChunk: nextChunk, write: write)
        case 12:
            try bzip2Decompress(nextChunk: nextChunk, write: write)
        case 14, 95:
            try appleCompressionDecompress(algorithm: COMPRESSION_LZMA,
                                           nextChunk: nextChunk, write: write,
                                           method: entry.actualMethod)
        default:
            throw ExtractError.message("ZIP 不支持的压缩方法 \(entry.actualMethod) \(ZipDiagnostic.methodName(entry.actualMethod))")
        }
        if entry.uncompressedSize > 0, written != entry.uncompressedSize {
            throw ExtractError.message("ZIP 条目大小不符 \(target.lastPathComponent): 期望 \(entry.uncompressedSize)，实际 \(written)")
        }
    }

    private func inflateRaw(nextChunk: () -> Data, write: (Data) -> Void) throws {
        var stream = z_stream()
        let version = String(cString: zlibVersion())
        var ret = inflateInit2_(&stream, -15, version, Int32(MemoryLayout<z_stream>.size))
        guard ret == Z_OK else { throw ExtractError.message("zlib 初始化失败 \(ret)") }
        defer { inflateEnd(&stream) }
        let outSize = 1024 * 1024
        var outBuf = [UInt8](repeating: 0, count: outSize)
        var input = nextChunk()
        while true {
            if session.cancelled { throw ExtractError.message("已取消") }
            if stream.avail_in == 0 {
                if input.isEmpty { break }
                input.withUnsafeMutableBytes { raw in
                    stream.next_in = raw.baseAddress?.assumingMemoryBound(to: Bytef.self)
                    stream.avail_in = uInt(input.count)
                    repeat {
                        stream.next_out = &outBuf
                        stream.avail_out = uInt(outSize)
                        ret = inflate(&stream, Z_NO_FLUSH)
                        let produced = outSize - Int(stream.avail_out)
                        if produced > 0 { write(Data(outBuf[0..<produced])) }
                    } while stream.avail_out == 0 && ret == Z_OK
                }
                if ret == Z_STREAM_END { break }
                guard ret == Z_OK || ret == Z_BUF_ERROR else {
                    throw ExtractError.message("Deflate 解压失败 zlib=\(ret)")
                }
                input = nextChunk()
            }
        }
    }

    private func zstdDecompress(nextChunk: () -> Data, write: (Data) -> Void) throws {
        guard let dctx = ZSTD_createDCtx() else {
            throw ExtractError.message("zstd 初始化失败")
        }
        defer { ZSTD_freeDCtx(dctx) }
        let outSize = 1024 * 1024
        var outBuf = [UInt8](repeating: 0, count: outSize)
        while true {
            if session.cancelled { throw ExtractError.message("已取消") }
            let input = nextChunk()
            if input.isEmpty { break }
            var inBuf = ZSTD_inBuffer(src: nil, size: 0, pos: 0)
            input.withUnsafeBytes { raw in
                inBuf.src = raw.baseAddress
                inBuf.size = input.count
                inBuf.pos = 0
                while inBuf.pos < inBuf.size {
                    var out = ZSTD_outBuffer(dst: &outBuf, size: outSize, pos: 0)
                    let ret = ZSTD_decompressStream(dctx, &out, &inBuf)
                    if ZSTD_isError(ret) != 0 {
                        // Surfaced after the closure via size check; log here.
                        session.log("zstd 解压错误码 \(ret)")
                        inBuf.pos = inBuf.size
                        break
                    }
                    if out.pos > 0 { write(Data(outBuf[0..<out.pos])) }
                    if ret == 0 { break } // frame fully decoded
                }
            }
        }
    }

    private func bzip2Decompress(nextChunk: () -> Data, write: (Data) -> Void) throws {
        var stream = BzStream()
        var ret = BZ2_bzDecompressInit(&stream, 0, 0)
        guard ret == 0 else { throw ExtractError.message("bzip2 初始化失败 \(ret)") }
        defer { BZ2_bzDecompressEnd(&stream) }
        let outSize = 1024 * 1024
        var outBuf = [CChar](repeating: 0, count: outSize)
        while true {
            if session.cancelled { throw ExtractError.message("已取消") }
            if stream.avail_in == 0 {
                let input = nextChunk()
                if input.isEmpty { break }
                var bytes = [CChar](repeating: 0, count: input.count)
                bytes.withUnsafeMutableBytes { dst in
                    input.copyBytes(to: dst)
                }
                stream.next_in = &bytes
                stream.avail_in = UInt32(input.count)
                while stream.avail_in > 0 {
                    stream.next_out = &outBuf
                    stream.avail_out = UInt32(outSize)
                    ret = BZ2_bzDecompress(&stream)
                    let produced = outSize - Int(stream.avail_out)
                    if produced > 0 {
                        write(Data(outBuf[0..<produced].map { UInt8(bitPattern: $0) }))
                    }
                    if ret == 4 { return } // BZ_STREAM_END
                    guard ret == 0 else {
                        throw ExtractError.message("BZip2 解压失败 \(ret)")
                    }
                    if produced == 0 && stream.avail_in > 0 { break }
                }
                // Keep `bytes` alive until consumed above; next loop refills.
                withExtendedLifetime(bytes) {}
            }
        }
    }

    private func appleCompressionDecompress(algorithm: compression_algorithm,
                                            nextChunk: () -> Data,
                                            write: (Data) -> Void,
                                            method: UInt16) throws {
        var stream = compression_stream(dst_ptr: nil, dst_size: 0, src_ptr: nil, src_size: 0, state: nil)
        let status = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, algorithm)
        guard status == COMPRESSION_STATUS_OK else {
            throw ExtractError.message("方法 \(method) \(ZipDiagnostic.methodName(method)) 解码器初始化失败")
        }
        defer { compression_stream_destroy(&stream) }
        let outSize = 1024 * 1024
        var outBuf = [UInt8](repeating: 0, count: outSize)
        var input = nextChunk()
        // ZIP LZMA (method 14) prefixes a 4-byte header before the LZMA stream.
        if method == 14, input.count > 4 {
            input = input.subdata(in: 4..<input.count)
        }
        while true {
            if session.cancelled { throw ExtractError.message("已取消") }
            let isLast = input.isEmpty
            var result = COMPRESSION_STATUS_OK
            input.withUnsafeBytes { raw in
                stream.src_ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                stream.src_size = input.count
                repeat {
                    stream.dst_ptr = &outBuf
                    stream.dst_size = outSize
                    result = compression_stream_process(
                        &stream, isLast ? compression_stream_flags(COMPRESSION_STREAM_FINALIZE) : 0)
                    let produced = outSize - stream.dst_size
                    if produced > 0 { write(Data(outBuf[0..<produced])) }
                } while stream.dst_size == 0 && result == COMPRESSION_STATUS_OK
            }
            if result == COMPRESSION_STATUS_END { break }
            guard result == COMPRESSION_STATUS_OK else {
                throw ExtractError.message("方法 \(method) \(ZipDiagnostic.methodName(method)) 解压失败（系统 LZMA 解码器不兼容此流）")
            }
            if isLast { break }
            input = nextChunk()
        }
    }
}

// bzip2 C API (system libbz2, linked via OTHER_LDFLAGS -lbz2).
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

@_silgen_name("BZ2_bzDecompressInit")
func BZ2_bzDecompressInit(_ stream: UnsafeMutablePointer<BzStream>,
                          _ verbosity: Int32, _ small: Int32) -> Int32
@_silgen_name("BZ2_bzDecompress")
func BZ2_bzDecompress(_ stream: UnsafeMutablePointer<BzStream>) -> Int32
@_silgen_name("BZ2_bzDecompressEnd")
func BZ2_bzDecompressEnd(_ stream: UnsafeMutablePointer<BzStream>) -> Int32
