import Foundation
import libzstd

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
    /// Returns nil when there are no entries to judge from (central
    /// directory unreadable) instead of pretending UTF-8.
    static func detect(entries: [ZipEntryInfo]) -> UInt? {
        if entries.isEmpty { return nil }
        let nonASCII = entries.filter { $0.nameBytes.contains(where: { $0 >= 0x80 }) }
        if nonASCII.isEmpty { return String.Encoding.utf8.rawValue }
        if nonASCII.allSatisfy({ $0.flags & 0x800 != 0 }) {
            return String.Encoding.utf8.rawValue
        }
        return detect(nameBytesList: nonASCII.map { $0.nameBytes })
    }

    static func detect(nameBytesList: [Data]) -> UInt? {
        let nonASCII = nameBytesList.filter { $0.contains(where: { $0 >= 0x80 }) }
        if nonASCII.isEmpty { return nil }
        let candidates: [UInt] = [String.Encoding.utf8.rawValue, gb18030, shiftJIS, big5]
        var best: UInt = String.Encoding.utf8.rawValue
        var bestScore = Int.min
        for enc in candidates {
            var total = 0
            var ok = true
            for bytes in nonASCII {
                guard let s = decode(bytes, encoding: enc) else { ok = false; break }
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

    func logLines(encoding: UInt?) -> [String] {
        var lines: [String] = []
        let methods = methodHistogram
            .map { "\($0.0) \(ZipDiagnostic.methodName($0.0))×\($0.1)" }
            .joined(separator: ", ")
        lines.append("ZIP 诊断: 条目 \(totalEntries)（中央目录读到 \(entries.count)），压缩方法 [\(methods)]，加密条目 \(encryptedCount)，UTF-8 文件名标记 \(utf8FlagCount)，zip64=\(isZip64 ? "是" : "否")，前置偏移 \(prependedOffset)，磁盘号 \(diskNumber)")
        if let first = entries.first {
            let name = encoding.flatMap { ZipEncoding.decode(first.nameBytes, encoding: $0) } ?? "<无法解码>"
            lines.append("ZIP 首条目: \(name) 方法=\(first.actualMethod) \(ZipDiagnostic.methodName(first.actualMethod)) 加密=\(first.isEncrypted ? "是" : "否") UTF8标记=\(first.isUTF8Flag ? "是" : "否") 压缩后=\(first.compressedSize) 解压后=\(first.uncompressedSize)")
        }
        if let encoding {
            lines.append("ZIP 文件名编码判断: \(ZipEncoding.label(for: encoding))")
        } else {
            lines.append("ZIP 文件名编码判断: 失败（中央目录读到 \(entries.count) 条目，无样本；解压后将按乱码文件名再判断，仍不行请手动选 GBK 重试）")
        }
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
        // The gap between the central directory and EOCD is NOT always a
        // prepended stub: zip64 EOCD record+locator (56+20=76 bytes) or a
        // digital-signature record can sit there even when EOCD fields are
        // not saturated, and some tools adjust offsets for a stub while
        // others do not. So try every plausible CD start and keep the one
        // that parses the most entries; effective prepended offset is then
        // derived from the winning start (used for local header offsets).
        let naivePrepended = (eocdAbs - cdSize) - cdOffset
        func readRegion(start: Int64, length: Int64) -> Data {
            guard start >= 0, length > 0, start < fileSize else { return Data() }
            let toRead = min(length, fileSize - start, 256 * 1024 * 1024)
            try? fh.seek(toOffset: UInt64(start))
            var data = Data()
            var remaining = toRead
            while remaining > 0 {
                let chunk = fh.readData(ofLength: Int(min(remaining, 4 * 1024 * 1024)))
                if chunk.isEmpty { break }
                data.append(chunk)
                remaining -= Int64(chunk.count)
            }
            return data
        }
        func parseEntries(cd: Data) -> [ZipEntryInfo] {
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
            return entries
        }
        var candidates: [Int64] = []
        for c in [cdOffset + max(naivePrepended, 0), cdOffset, eocdAbs - cdSize] {
            if c >= 0, c < fileSize, !candidates.contains(c) { candidates.append(c) }
        }
        var bestEntries: [ZipEntryInfo] = []
        var bestStart: Int64? = nil
        for c in candidates {
            let parsed = parseEntries(cd: readRegion(start: c, length: max(cdSize, 46)))
            if parsed.count > bestEntries.count {
                bestEntries = parsed
                bestStart = c
            }
            if Int64(bestEntries.count) == totalEntries { break }
        }
        if bestEntries.isEmpty {
            // Last resort: scan for central-directory signatures in the
            // region before EOCD and parse from each plausible start.
            let regionStart = max(0, eocdAbs - max(cdSize, 0) - 1024 * 1024)
            let region = readRegion(start: regionStart, length: eocdAbs - regionStart)
            var i = 0
            var attempts = 0
            while i + 4 <= region.count, attempts < 64 {
                if u32(region, i) == 0x02014b50 {
                    attempts += 1
                    let parsed = parseEntries(cd: region.subdata(in: i..<region.count))
                    if parsed.count > bestEntries.count {
                        bestEntries = parsed
                        bestStart = regionStart + Int64(i)
                    }
                    if Int64(bestEntries.count) == totalEntries { break }
                }
                i += 1
            }
        }
        let effectivePrepended = bestStart.map { $0 - cdOffset } ?? naivePrepended
        return ZipDiagnostic(entries: bestEntries, totalEntries: totalEntries,
                             isZip64: isZip64, prependedOffset: effectivePrepended,
                             diskNumber: diskNumber)
    }
}

enum ZipRenameFix {
    /// Move `from` to `to`, merging directories instead of giving up when
    /// the target already exists. Renaming a file first auto-creates the
    /// correctly named parent folder, so the mojibake folder itself then
    /// collides with it; without merging, ASCII-named children that were
    /// never in the rename list stay behind in a duplicate mojibake
    /// folder. Conflicting files are kept under a `-2`/`-3` suffix,
    /// never overwritten. Returns how many items were moved/merged.
    @discardableResult
    static func mergeMove(from fromURL: URL, to toURL: URL,
                          log: (String) -> Void) -> Int {
        let fm = FileManager.default
        var fromIsDir: ObjCBool = false
        guard fm.fileExists(atPath: fromURL.path, isDirectory: &fromIsDir) else { return 0 }
        if fromURL.standardizedFileURL.path == toURL.standardizedFileURL.path { return 0 }
        var toIsDir: ObjCBool = false
        let toExists = fm.fileExists(atPath: toURL.path, isDirectory: &toIsDir)
        if !toExists {
            do {
                try fm.createDirectory(at: toURL.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                try fm.moveItem(at: fromURL, to: toURL)
                return 1
            } catch {
                log("改名失败 \(fromURL.lastPathComponent) -> \(toURL.lastPathComponent): \(error.localizedDescription)")
                return 0
            }
        }
        if fromIsDir.boolValue && toIsDir.boolValue {
            var moved = 0
            let children = (try? fm.contentsOfDirectory(
                at: fromURL, includingPropertiesForKeys: nil)) ?? []
            for child in children {
                moved += mergeMove(from: child,
                                   to: toURL.appendingPathComponent(child.lastPathComponent),
                                   log: log)
            }
            // Remove the mojibake folder once emptied; if something could
            // not be moved, keep it and say so rather than deleting data.
            let remaining = (try? fm.contentsOfDirectory(atPath: fromURL.path)) ?? []
            if remaining.isEmpty {
                do {
                    try fm.removeItem(at: fromURL)
                    moved += 1
                } catch {
                    log("删除空的乱码文件夹失败 \(fromURL.lastPathComponent): \(error.localizedDescription)")
                }
            } else {
                log("乱码文件夹 \(fromURL.lastPathComponent) 仍有 \(remaining.count) 项未能合并，已保留")
            }
            return moved
        }
        // File (or file-vs-folder) conflict: keep both, suffix the mover.
        var candidate = toURL
        var n = 2
        while fm.fileExists(atPath: candidate.path) {
            let ext = toURL.pathExtension
            let base = toURL.deletingPathExtension().lastPathComponent
            let name = ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)"
            candidate = toURL.deletingLastPathComponent().appendingPathComponent(name)
            n += 1
        }
        do {
            try fm.moveItem(at: fromURL, to: candidate)
            log("目标已存在，\(fromURL.lastPathComponent) 改存为 \(candidate.lastPathComponent)（未覆盖）")
            return 1
        } catch {
            log("改名失败 \(fromURL.lastPathComponent) -> \(candidate.lastPathComponent): \(error.localizedDescription)")
            return 0
        }
    }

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
            // Also pair every ancestor folder: archives often have no
            // explicit directory entry, and ASCII-named files inside a
            // mojibake folder are not rename pairs themselves, so the
            // folder must be merged explicitly or it is left behind.
            let mojiParts = safeMoji.split(separator: "/").map(String.init)
            let correctParts = safeCorrect.split(separator: "/").map(String.init)
            if mojiParts.count == correctParts.count, mojiParts.count > 1 {
                for depth in 1..<mojiParts.count {
                    let mojiAncestor = mojiParts[0..<depth].joined(separator: "/")
                    let correctAncestor = correctParts[0..<depth].joined(separator: "/")
                    if mojiAncestor != correctAncestor {
                        pairs.append((mojiAncestor, correctAncestor))
                    }
                }
            }
        }
        // Deepest first so parent folders are renamed after their children;
        // mergeMove handles the target folder already existing by then.
        // Depth precomputed once per pair: counting slashes inside the
        // comparator re-scans both paths on every comparison.
        pairs = pairs
            .map { (depth: $0.from.filter { $0 == "/" }.count, pair: $0) }
            .sorted { $0.depth > $1.depth }
            .map { $0.pair }
        var renamed = 0
        var seen = Set<String>()
        for pair in pairs {
            if seen.contains(pair.from) { continue }
            seen.insert(pair.from)
            let fromURL = dest.appendingPathComponent(pair.from)
            let toURL = dest.appendingPathComponent(pair.to)
            guard fm.fileExists(atPath: fromURL.path) else { continue }
            renamed += mergeMove(from: fromURL, to: toURL, log: log)
        }
        if renamed > 0 {
            log("已按 \(ZipEncoding.label(for: encoding)) 修正 \(renamed) 个乱码文件名")
        }
        return renamed
    }

    /// Fallback that needs no central directory: walk the extracted tree,
    /// re-encode each non-ASCII name component as CP437 to recover the
    /// original bytes, decode with the target encoding, rename. Names
    /// that are already correct CJK cannot be CP437-encoded, so they are
    /// left untouched. Deepest first.
    static func renameByScanningDest(dest: URL, encoding: UInt,
                                     log: (String) -> Void) -> Int {
        if encoding == String.Encoding.utf8.rawValue { return 0 }
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: dest,
                                             includingPropertiesForKeys: nil) else { return 0 }
        var urls: [URL] = []
        for case let url as URL in enumerator { urls.append(url) }
        // Depth precomputed once per URL: pathComponents inside the
        // comparator rebuilds a string array per comparison and crashed
        // the delete scan on a 62k-item folder (v0.5.4).
        urls = urls
            .map { (depth: $0.path.filter { $0 == "/" }.count, url: $0) }
            .sorted { $0.depth > $1.depth }
            .map { $0.url }
        var renamed = 0
        for url in urls {
            let name = url.lastPathComponent
            guard name.unicodeScalars.contains(where: { $0.value >= 0x80 }),
                  let bytes = (name as NSString).data(using: ZipEncoding.cp437,
                                                      allowLossyConversion: false),
                  bytes.contains(where: { $0 >= 0x80 }),
                  let correct = ZipEncoding.decode(bytes, encoding: encoding),
                  correct != name,
                  !correct.contains("/"),
                  correct.unicodeScalars.contains(where: {
                      (0x4E00...0x9FFF).contains($0.value) || (0x3040...0x30FF).contains($0.value)
                  }) else { continue }
            let toURL = url.deletingLastPathComponent().appendingPathComponent(correct)
            guard fm.fileExists(atPath: url.path) else { continue }
            renamed += mergeMove(from: url, to: toURL, log: log)
        }
        if renamed > 0 {
            log("已按 \(ZipEncoding.label(for: encoding)) 扫描修正 \(renamed) 个乱码文件名")
        }
        return renamed
    }

    /// Auto-detect from the extracted mojibake names themselves (used when
    /// the central directory gave no samples), then rename if non-UTF8.
    static func detectAndRenameFromDest(dest: URL, log: (String) -> Void) -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: dest,
                                             includingPropertiesForKeys: nil) else { return 0 }
        var samples: [Data] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if name.unicodeScalars.contains(where: { $0.value >= 0x80 }),
               let bytes = (name as NSString).data(using: ZipEncoding.cp437,
                                                   allowLossyConversion: false),
               bytes.contains(where: { $0 >= 0x80 }) {
                samples.append(bytes)
            }
        }
        guard let detected = ZipEncoding.detect(nameBytesList: samples) else {
            log("ZIP 文件名编码判断: 失败（解压结果里也没有可判断的乱码文件名样本）")
            return 0
        }
        log("ZIP 文件名编码判断（按解压后乱码名）: \(ZipEncoding.label(for: detected))")
        if detected == String.Encoding.utf8.rawValue { return 0 }
        return renameByScanningDest(dest: dest, encoding: detected, log: log)
    }
}

// MARK: - Fallback streaming extractor (unencrypted entries only)

final class ZipFallbackExtractor {
    let session: ExtractSession
    init(session: ExtractSession) { self.session = session }

    func extract(archiveURL: URL, dest: URL, diagnostic: ZipDiagnostic, encoding: UInt) throws {
        if diagnostic.encryptedCount > 0 {
            throw ExtractError.message("ZIP 有 \(diagnostic.encryptedCount) 个加密条目，备用解压器不支持加密")
        }
        let unsupported = diagnostic.methodHistogram.map { $0.0 }
            .filter { ![0, 8, 93].contains($0) }
        if !unsupported.isEmpty {
            let desc = unsupported.map { "\($0) \(ZipDiagnostic.methodName($0))" }.joined(separator: ", ")
            throw ExtractError.message("ZIP 含备用解压器暂不支持的压缩方法: \(desc)（请回传此日志）")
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
            throw ExtractError.message("ZIP 本地文件头签名异常: \(target.lastPathComponent)")
        }
        let nameLen = Int(UInt16(header[26]) | (UInt16(header[27]) << 8))
        let extraLen = Int(UInt16(header[28]) | (UInt16(header[29]) << 8))
        try fh.seek(toOffset: UInt64(localPos + 30 + Int64(nameLen) + Int64(extraLen)))
        FileManager.default.createFile(atPath: target.path, contents: nil)
        let out = try FileHandle(forWritingTo: target)
        defer { try? out.close() }
        var remaining = entry.compressedSize
        var written: Int64 = 0
        func nextChunk() -> Data {
            if remaining <= 0 { return Data() }
            let d = fh.readData(ofLength: Int(min(remaining, 1024 * 1024)))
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
        default:
            throw ExtractError.message("ZIP 不支持的压缩方法 \(entry.actualMethod) \(ZipDiagnostic.methodName(entry.actualMethod))")
        }
        if entry.uncompressedSize > 0, written != entry.uncompressedSize {
            throw ExtractError.message("ZIP 条目大小不符 \(target.lastPathComponent): 期望 \(entry.uncompressedSize)，实际 \(written)")
        }
    }

    private func inflateRaw(nextChunk: () -> Data, write: (Data) -> Void) throws {
        var stream = ZStream()
        let version = String(cString: zlibVersion())
        var ret = inflateInit2_(&stream, -15, version, Int32(MemoryLayout<ZStream>.size))
        guard ret == 0 else { throw ExtractError.message("zlib 初始化失败 \(ret)") }
        defer { inflateEnd(&stream) }
        let outSize = 1024 * 1024
        var outBuf = [UInt8](repeating: 0, count: outSize)
        while true {
            if session.cancelled { throw ExtractError.message("已取消") }
            let input = nextChunk()
            if input.isEmpty { break }
            var inBytes = [UInt8](repeating: 0, count: input.count)
            input.copyBytes(to: &inBytes, count: input.count)
            stream.next_in = UnsafeMutablePointer(mutating: inBytes)
            stream.avail_in = UInt32(input.count)
            while stream.avail_in > 0 {
                stream.next_out = UnsafeMutablePointer(mutating: outBuf)
                stream.avail_out = UInt32(outSize)
                ret = inflate(&stream, 0)
                let produced = outSize - Int(stream.avail_out)
                if produced > 0 { write(Data(outBuf[0..<produced])) }
                if ret == 1 { return } // Z_STREAM_END
                guard ret == 0 else {
                    throw ExtractError.message("Deflate 解压失败 zlib=\(ret)")
                }
                if produced == 0 { break }
            }
            withExtendedLifetime(inBytes) {}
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
            var inBytes = [UInt8](repeating: 0, count: input.count)
            input.copyBytes(to: &inBytes, count: input.count)
            var inBuf = ZSTD_inBuffer(src: inBytes, size: inBytes.count, pos: 0)
            while inBuf.pos < inBuf.size {
                var out = ZSTD_outBuffer(dst: &outBuf, size: outSize, pos: 0)
                let ret = ZSTD_decompressStream(dctx, &out, &inBuf)
                if ZSTD_isError(ret) != 0 {
                    throw ExtractError.message("Zstandard 解压失败 code=\(ret)")
                }
                if out.pos > 0 { write(Data(outBuf[0..<out.pos])) }
                if ret == 0 { break }
            }
            withExtendedLifetime(inBytes) {}
        }
    }
}

// zlib C API via system libz (linked with -lz); struct layout matches z_stream.
struct ZStream {
    var next_in: UnsafeMutablePointer<UInt8>? = nil
    var avail_in: UInt32 = 0
    var total_in: UInt = 0
    var next_out: UnsafeMutablePointer<UInt8>? = nil
    var avail_out: UInt32 = 0
    var total_out: UInt = 0
    var msg: UnsafeMutablePointer<CChar>? = nil
    var state: UnsafeMutableRawPointer? = nil
    var zalloc: UnsafeMutableRawPointer? = nil
    var zfree: UnsafeMutableRawPointer? = nil
    var opaque: UnsafeMutableRawPointer? = nil
    var data_type: Int32 = 0
    var adler: UInt = 0
    var reserved: UInt = 0
}

@_silgen_name("zlibVersion")
func zlibVersion() -> UnsafePointer<CChar>
@_silgen_name("inflateInit2_")
func inflateInit2_(_ stream: UnsafeMutablePointer<ZStream>, _ windowBits: Int32,
                   _ version: UnsafePointer<CChar>, _ streamSize: Int32) -> Int32
@_silgen_name("inflate")
func inflate(_ stream: UnsafeMutablePointer<ZStream>, _ flush: Int32) -> Int32
@_silgen_name("inflateEnd")
func inflateEnd(_ stream: UnsafeMutablePointer<ZStream>) -> Int32
