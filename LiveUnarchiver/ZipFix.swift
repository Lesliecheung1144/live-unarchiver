import Foundation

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
        throw ExtractError.message("备用解压器诊断桩")
    }
}
