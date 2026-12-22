import Foundation
import PLzmaSDK
import libzstd

// LiveUnarchiver v0.4.1 — TAR-family extraction (the mirror of the v0.4
// TAR compressor, so archives this app creates can be opened by it).
// TAR / TAR.GZ / TAR.BZ2 / TAR.ZST: own streaming ustar/pax/GNU reader fed
// by zlib (gzip) / bzip2 / zstd, one chunk in memory regardless of size.
// TAR.XZ: PLzmaSDK decodes xz to a temp tar in the output folder (never the
// app container), then the same tar reader runs; the temp file is removed.
// Byte-split volumes (name.tar.gz.001, .002, ...) are concatenated in order.
// TAR has no password support; that is a format limit, surfaced in the UI.

/// Pull-based byte stream. `nextChunk` returns empty Data at end of stream.
private protocol TarByteSource: AnyObject {
    /// Compressed bytes consumed from the underlying files so far.
    var consumedInput: Int64 { get }
    func nextChunk() throws -> Data
}

/// Concatenates split volumes (or a single file) in order.
private final class VolumeSource: TarByteSource {
    private let urls: [URL]
    private var index = 0
    private var handle: FileHandle?
    private(set) var consumedInput: Int64 = 0
    let totalInput: Int64

    init(urls: [URL]) {
        self.urls = urls
        self.totalInput = urls.reduce(Int64(0)) {
            $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    func nextChunk() throws -> Data {
        while true {
            if handle == nil {
                guard index < urls.count else { return Data() }
                handle = try FileHandle(forReadingFrom: urls[index])
                index += 1
            }
            let data = handle!.readData(ofLength: 1024 * 1024)
            if data.isEmpty {
                try? handle!.close()
                handle = nil
                continue
            }
            consumedInput += Int64(data.count)
            return data
        }
    }

    func close() {
        try? handle?.close()
        handle = nil
    }
}

/// gzip via zlib inflate with gzip wrapper (windowBits 31); concatenated
/// gzip members are handled by re-initialising at each stream end.
private final class GzipSource: TarByteSource {
    private let inner: VolumeSource
    private let session: ExtractSession
    private var stream = ZStream()
    private var streamActive = false
    private var input = Data()
    private var inputOffset = 0
    private var innerEOF = false
    private var finished = false
    var consumedInput: Int64 { inner.consumedInput }

    init(inner: VolumeSource, session: ExtractSession) throws {
        self.inner = inner
        self.session = session
        try startStream()
    }

    private func startStream() throws {
        stream = ZStream()
        let version = String(cString: zlibVersion())
        let ret = inflateInit2_(&stream, 31, version, Int32(MemoryLayout<ZStream>.size))
        guard ret == 0 else { throw ExtractError.message("gzip 初始化失败 zlib=\(ret)") }
        streamActive = true
    }

    func nextChunk() throws -> Data {
        if finished { return Data() }
        let outSize = 1024 * 1024
        var outBuf = [UInt8](repeating: 0, count: outSize)
        while true {
            if session.cancelled { throw ExtractError.message("已取消") }
            if inputOffset >= input.count {
                if innerEOF {
                    // No more input and inflate wants more: truncated gzip.
                    if streamActive { inflateEnd(&stream); streamActive = false }
                    finished = true
                    throw ExtractError.message("TAR.GZ 数据不完整（分卷缺失或文件损坏）")
                }
                input = try inner.nextChunk()
                inputOffset = 0
                if input.isEmpty { innerEOF = true; continue }
            }
            var inBytes = [UInt8](repeating: 0, count: input.count - inputOffset)
            input.copyBytes(to: &inBytes,
                            from: inputOffset..<(input.count))
            stream.next_in = UnsafeMutablePointer(mutating: inBytes)
            stream.avail_in = UInt32(inBytes.count)
            stream.next_out = UnsafeMutablePointer(mutating: outBuf)
            stream.avail_out = UInt32(outSize)
            let ret = inflate(&stream, 0)
            let usedIn = inBytes.count - Int(stream.avail_in)
            inputOffset += usedIn
            let produced = outSize - Int(stream.avail_out)
            withExtendedLifetime(inBytes) {}
            if ret == 1 { // Z_STREAM_END: one gzip member done
                inflateEnd(&stream)
                streamActive = false
                if inputOffset < input.count || !innerEOF {
                    // Peek: another member may follow. Only restart when
                    // there really is more data; trailing zero padding is
                    // tolerated by checking the next bytes on demand.
                    if inputOffset >= input.count {
                        input = try inner.nextChunk()
                        inputOffset = 0
                        if input.isEmpty {
                            innerEOF = true
                            finished = true
                            return Data(outBuf[0..<produced])
                        }
                    }
                    let rest = input[inputOffset...]
                    if rest.allSatisfy({ $0 == 0 }) && innerEOF {
                        finished = true
                        return Data(outBuf[0..<produced])
                    }
                    try startStream()
                    if produced > 0 { return Data(outBuf[0..<produced]) }
                    continue
                }
                finished = true
                return Data(outBuf[0..<produced])
            }
            guard ret == 0 else {
                throw ExtractError.message("TAR.GZ 解压失败 zlib=\(ret)（文件损坏或不是 gzip）")
            }
            if produced > 0 { return Data(outBuf[0..<produced]) }
            // Produced nothing: needs more input, loop refills.
        }
    }

    func close() {
        if streamActive { inflateEnd(&stream); streamActive = false }
        inner.close()
    }
}

// bzip2 decompress via system libbz2 (linked with -lbz2); BzStream layout
// is shared with the compressor in Compressor.swift.
@_silgen_name("BZ2_bzDecompressInit")
func BZ2_bzDecompressInit(_ stream: UnsafeMutablePointer<BzStream>,
                          _ verbosity: Int32, _ small: Int32) -> Int32
@_silgen_name("BZ2_bzDecompress")
func BZ2_bzDecompress(_ stream: UnsafeMutablePointer<BzStream>) -> Int32
@_silgen_name("BZ2_bzDecompressEnd")
func BZ2_bzDecompressEnd(_ stream: UnsafeMutablePointer<BzStream>) -> Int32

private final class Bzip2Source: TarByteSource {
    private let inner: VolumeSource
    private let session: ExtractSession
    private var stream = BzStream()
    private var streamActive = false
    private var input = Data()
    private var inputOffset = 0
    private var innerEOF = false
    private var finished = false
    var consumedInput: Int64 { inner.consumedInput }

    init(inner: VolumeSource, session: ExtractSession) throws {
        self.inner = inner
        self.session = session
        try startStream()
    }

    private func startStream() throws {
        stream = BzStream()
        let ret = BZ2_bzDecompressInit(&stream, 0, 0)
        guard ret == 0 else { throw ExtractError.message("bzip2 初始化失败 code=\(ret)") }
        streamActive = true
    }

    func nextChunk() throws -> Data {
        if finished { return Data() }
        let outSize = 1024 * 1024
        var outBuf = [UInt8](repeating: 0, count: outSize)
        while true {
            if session.cancelled { throw ExtractError.message("已取消") }
            if inputOffset >= input.count {
                if innerEOF {
                    if streamActive { BZ2_bzDecompressEnd(&stream); streamActive = false }
                    finished = true
                    throw ExtractError.message("TAR.BZ2 数据不完整（分卷缺失或文件损坏）")
                }
                input = try inner.nextChunk()
                inputOffset = 0
                if input.isEmpty { innerEOF = true; continue }
            }
            var inBytes = [UInt8](repeating: 0, count: input.count - inputOffset)
            input.copyBytes(to: &inBytes, from: inputOffset..<input.count)
            stream.next_in = UnsafeMutableRawPointer(UnsafeMutablePointer(mutating: inBytes))
                .assumingMemoryBound(to: CChar.self)
            stream.avail_in = UInt32(inBytes.count)
            stream.next_out = UnsafeMutableRawPointer(UnsafeMutablePointer(mutating: outBuf))
                .assumingMemoryBound(to: CChar.self)
            stream.avail_out = UInt32(outSize)
            let ret = BZ2_bzDecompress(&stream)
            let usedIn = inBytes.count - Int(stream.avail_in)
            inputOffset += usedIn
            let produced = outSize - Int(stream.avail_out)
            withExtendedLifetime(inBytes) {}
            if ret == 4 { // BZ_STREAM_END; concatenated streams may follow
                BZ2_bzDecompressEnd(&stream)
                streamActive = false
                if inputOffset >= input.count && !innerEOF {
                    input = try inner.nextChunk()
                    inputOffset = 0
                    if input.isEmpty { innerEOF = true }
                }
                if inputOffset < input.count {
                    try startStream()
                    if produced > 0 { return Data(outBuf[0..<produced]) }
                    continue
                }
                finished = true
                return Data(outBuf[0..<produced])
            }
            guard ret == 0 else { // BZ_OK
                throw ExtractError.message("TAR.BZ2 解压失败 code=\(ret)（文件损坏或不是 bzip2）")
            }
            if produced > 0 { return Data(outBuf[0..<produced]) }
        }
    }

    func close() {
        if streamActive { BZ2_bzDecompressEnd(&stream); streamActive = false }
        inner.close()
    }
}

/// zstd streaming decompression; multiple frames are handled by libzstd.
private final class ZstdSource: TarByteSource {
    private let inner: VolumeSource
    private let session: ExtractSession
    private var dctx: OpaquePointer?
    private var input = Data()
    private var inputOffset = 0
    private var innerEOF = false
    private var finished = false
    var consumedInput: Int64 { inner.consumedInput }

    init(inner: VolumeSource, session: ExtractSession) throws {
        self.inner = inner
        self.session = session
        guard let ctx = ZSTD_createDCtx() else {
            throw ExtractError.message("zstd 初始化失败")
        }
        dctx = ctx
    }

    func nextChunk() throws -> Data {
        if finished { return Data() }
        guard let ctx = dctx else { return Data() }
        let outSize = 1024 * 1024
        var outBuf = [UInt8](repeating: 0, count: outSize)
        while true {
            if session.cancelled { throw ExtractError.message("已取消") }
            if inputOffset >= input.count {
                if innerEOF {
                    finished = true
                    return Data()
                }
                input = try inner.nextChunk()
                inputOffset = 0
                if input.isEmpty { innerEOF = true; continue }
            }
            var inBytes = [UInt8](repeating: 0, count: input.count - inputOffset)
            input.copyBytes(to: &inBytes, from: inputOffset..<input.count)
            var inBuf = ZSTD_inBuffer(src: inBytes, size: inBytes.count, pos: 0)
            var out = ZSTD_outBuffer(dst: &outBuf, size: outSize, pos: 0)
            let ret = ZSTD_decompressStream(ctx, &out, &inBuf)
            inputOffset += inBuf.pos
            withExtendedLifetime(inBytes) {}
            if ZSTD_isError(ret) != 0 {
                throw ExtractError.message("TAR.ZST 解压失败 code=\(ret)（文件损坏或不是 zstd）")
            }
            if out.pos > 0 { return Data(outBuf[0..<out.pos]) }
            // No output yet: needs more input, loop refills. If input was
            // not consumed at all and nothing produced, avoid spinning.
            if inBuf.pos == 0 && inputOffset < input.count {
                throw ExtractError.message("TAR.ZST 解压停滞（文件损坏）")
            }
        }
    }

    func close() {
        if let ctx = dctx { ZSTD_freeDCtx(ctx); dctx = nil }
        inner.close()
    }
}

/// Buffered reader over a TarByteSource: exact reads for headers, chunked
/// reads for file bodies, all streaming.
private final class TarReader {
    private let source: TarByteSource
    private var buffer = Data()
    private var offset = 0
    private var sourceEOF = false
    var consumedInput: Int64 { source.consumedInput }

    init(source: TarByteSource) { self.source = source }

    private func fill(minimum: Int) throws {
        while buffer.count - offset < minimum && !sourceEOF {
            if offset > 0 {
                buffer.removeSubrange(0..<offset)
                offset = 0
            }
            let chunk = try source.nextChunk()
            if chunk.isEmpty {
                sourceEOF = true
            } else {
                buffer.append(chunk)
            }
        }
    }

    /// Exactly `count` bytes, nil at clean EOF before any byte, throws on
    /// a partial (truncated) read.
    func readExact(_ count: Int) throws -> Data? {
        try fill(minimum: count)
        let available = buffer.count - offset
        if available == 0 { return nil }
        guard available >= count else {
            throw ExtractError.message("TAR 数据不完整（分卷缺失或文件损坏）")
        }
        let out = buffer.subdata(in: offset..<(offset + count))
        offset += count
        return out
    }

    /// Up to `max` bytes for streaming a file body; empty only at EOF.
    func readChunk(max: Int) throws -> Data {
        try fill(minimum: 1)
        let available = buffer.count - offset
        if available == 0 { return Data() }
        let take = min(available, max)
        let out = buffer.subdata(in: offset..<(offset + take))
        offset += take
        return out
    }

    func skip(_ count: Int64, session: ExtractSession) throws {
        var remaining = count
        while remaining > 0 {
            if session.cancelled { throw ExtractError.message("已取消") }
            let chunk = try readChunk(max: Int(min(Int64(1024 * 1024), remaining)))
            if chunk.isEmpty {
                throw ExtractError.message("TAR 数据不完整（分卷缺失或文件损坏）")
            }
            remaining -= Int64(chunk.count)
        }
    }
}

final class TarExtractor {
    let session: ExtractSession
    init(session: ExtractSession) { self.session = session }

    /// Extract a TAR-family archive into `dest` (already created).
    /// Caller holds security-scoped access to input/output folders.
    func extract(archive: ArchiveEntry, inputFolder: URL, dest: URL) throws {
        let volumes = collectVolumes(archive: archive, inputFolder: inputFolder)
        if volumes.count > 1 {
            session.log("\(archive.format.label) 分卷共找到 \(volumes.count) 卷，按顺序拼接")
        }
        switch archive.format {
        case .tar:
            let source = VolumeSource(urls: volumes)
            defer { source.close() }
            try extractTar(reader: TarReader(source: source),
                           totalInput: source.totalInput, dest: dest,
                           formatLabel: archive.format.label)
        case .tarGz:
            let source = try GzipSource(inner: VolumeSource(urls: volumes), session: session)
            defer { source.close() }
            try extractTar(reader: TarReader(source: source),
                           totalInput: volumesTotal(volumes), dest: dest,
                           formatLabel: archive.format.label)
        case .tarBz2:
            let source = try Bzip2Source(inner: VolumeSource(urls: volumes), session: session)
            defer { source.close() }
            try extractTar(reader: TarReader(source: source),
                           totalInput: volumesTotal(volumes), dest: dest,
                           formatLabel: archive.format.label)
        case .tarZst:
            let source = try ZstdSource(inner: VolumeSource(urls: volumes), session: session)
            defer { source.close() }
            try extractTar(reader: TarReader(source: source),
                           totalInput: volumesTotal(volumes), dest: dest,
                           formatLabel: archive.format.label)
        case .tarXz:
            try extractTarXz(volumes: volumes, dest: dest)
        default:
            throw ExtractError.message("内部错误：TarExtractor 不支持 \(archive.format.label)")
        }
    }

    private func volumesTotal(_ volumes: [URL]) -> Int64 {
        volumes.reduce(Int64(0)) {
            $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    /// name.tar.gz.001 -> [.001, .002, ...] while siblings exist.
    private func collectVolumes(archive: ArchiveEntry, inputFolder: URL) -> [URL] {
        let name = archive.name
        guard name.lowercased().hasSuffix(".001") else { return [archive.url] }
        let prefix = String(name.dropLast(3)) // keeps trailing dot
        var volumes: [URL] = [archive.url]
        var index = 2
        while true {
            let candidate = inputFolder.appendingPathComponent(
                prefix + String(format: "%03d", index))
            if FileManager.default.fileExists(atPath: candidate.path) {
                volumes.append(candidate)
                index += 1
            } else {
                break
            }
        }
        return volumes
    }

    // MARK: - TAR.XZ via PLzmaSDK temp tar

    private final class XzDelegate: PLzmaSDK.DecoderDelegate {
        let session: ExtractSession
        init(session: ExtractSession) { self.session = session }
        func decoder(decoder: PLzmaSDK.Decoder, path: String, progress: Double) {
            session.progress(progress * 0.5, "TAR.XZ 解压 xz…")
        }
    }

    private func extractTarXz(volumes: [URL], dest: URL) throws {
        // Temp tar lives in the output folder (never the app container)
        // and is always removed, mirroring the TAR.XZ compressor.
        let tempURL = dest.deletingLastPathComponent()
            .appendingPathComponent(".LiveUnarchiver-" + UUID().uuidString + ".tar")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        session.log("TAR.XZ 先解出临时 tar 再解包（临时文件在输出目录，完成后自动删除）")

        let inStream: PLzmaSDK.InStream
        if volumes.count > 1 {
            let streams = try volumes.map { try PLzmaSDK.InStream(path: PLzmaSDK.Path($0.path)) }
            inStream = try PLzmaSDK.InStream(streams: streams)
        } else {
            inStream = try PLzmaSDK.InStream(path: PLzmaSDK.Path(volumes[0].path))
        }
        let delegate = XzDelegate(session: session)
        let decoder = try PLzmaSDK.Decoder(stream: inStream, fileType: .xz, delegate: delegate)
        session.sevenZDecoder = decoder
        defer { session.sevenZDecoder = nil }
        guard try decoder.open() else {
            throw ExtractError.message("TAR.XZ 打开失败（分卷不完整或文件损坏时常见）")
        }
        let count = try decoder.count()
        guard count > 0 else {
            throw ExtractError.message("TAR.XZ 打开失败：xz 流里没有内容")
        }
        let item = try decoder.item(at: 0)
        let pairs = try PLzmaSDK.ItemOutStreamArray(capacity: 1)
        let out = try PLzmaSDK.OutStream(path: PLzmaSDK.Path(tempURL.path))
        try pairs.add(item: item, stream: out)
        let ok = try decoder.extract(itemsToStreams: pairs)
        if session.cancelled { throw ExtractError.message("已取消") }
        guard ok else {
            throw ExtractError.message("TAR.XZ 解压失败（分卷缺失或文件损坏时常见）")
        }
        let source = VolumeSource(urls: [tempURL])
        defer { source.close() }
        try extractTar(reader: TarReader(source: source),
                       totalInput: source.totalInput, dest: dest,
                       formatLabel: "TAR.XZ", progressBase: 0.5, progressScale: 0.5)
    }

    // MARK: - Tar stream parsing

    private func extractTar(reader: TarReader, totalInput: Int64, dest: URL,
                            formatLabel: String,
                            progressBase: Double = 0, progressScale: Double = 1) throws {
        let fm = FileManager.default
        let destPath = dest.standardizedFileURL.path
        var freeSpace: Int64 = 0
        if let values = try? dest.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let free = values.volumeAvailableCapacityForImportantUsage {
            freeSpace = free
        }
        var warnedSpace = false
        var payload: Int64 = 0
        var fileCount = 0
        var dirCount = 0
        var linkCount = 0
        var skipped = 0
        var usedPaths = Set<String>()
        var pendingPax: [String: String] = [:]
        var pendingLongName: String?
        var pendingLongLink: String?
        var sawAnyEntry = false

        func reportProgress(_ text: String) {
            let fraction = totalInput > 0
                ? Double(reader.consumedInput) / Double(totalInput) : 0
            session.progress(progressBase + progressScale * min(max(fraction, 0), 1), text)
        }
        func uniqueRelative(_ safe: String) -> String {
            var relative = safe
            var n = 2
            while usedPaths.contains(relative)
                    || fm.fileExists(atPath: dest.appendingPathComponent(relative).path) {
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
            return relative
        }
        /// True if any existing parent component of dest/relative is a
        /// symlink resolving outside dest (write-through attack).
        func parentEscapes(_ relative: String) -> Bool {
            let parts = relative.split(separator: "/").map(String.init)
            var current = dest
            for part in parts.dropLast() {
                current = current.appendingPathComponent(part)
                let isLink = (try? current.resourceValues(forKeys: [.isSymbolicLinkKey]))?
                    .isSymbolicLink ?? false
                guard isLink,
                      let target = try? fm.destinationOfSymbolicLink(atPath: current.path)
                else { continue }
                let resolved: String
                if target.hasPrefix("/") {
                    resolved = (target as NSString).standardizingPath
                } else {
                    resolved = ((current.deletingLastPathComponent().path + "/" + target)
                        as NSString).standardizingPath
                }
                if resolved != destPath && !resolved.hasPrefix(destPath + "/") {
                    return true
                }
            }
            return false
        }

        while true {
            if session.cancelled { throw ExtractError.message("已取消") }
            let header: Data?
            do {
                header = try reader.readExact(512)
            } catch {
                if !sawAnyEntry {
                    throw ExtractError.message("\(formatLabel) 解压失败：\(error.localizedDescription)")
                }
                throw error
            }
            guard let block = header else {
                if !sawAnyEntry {
                    throw ExtractError.message("\(formatLabel) 是空文件或不是有效的 tar 包")
                }
                session.log("⚠️ tar 流提前结束（无结束标记），已解出内容保留")
                break
            }
            if block.allSatisfy({ $0 == 0 }) { break } // end-of-archive
            guard checksumValid(block) else {
                if !sawAnyEntry {
                    throw ExtractError.message("\(formatLabel) 不是有效的 tar 包（文件头校验失败）")
                }
                throw ExtractError.message("\(formatLabel) 文件头校验失败（包已损坏或分卷缺失）")
            }
            sawAnyEntry = true

            let typeFlag = block[156]
            var size = numericField(block, offset: 124, length: 12)
            let mode = numericField(block, offset: 100, length: 8)
            let mtime = numericField(block, offset: 136, length: 12)
            var name = stringField(block, offset: 0, length: 100)
            let prefix = stringField(block, offset: 345, length: 155)
            if !prefix.isEmpty && isUstar(block) {
                name = prefix + "/" + name
            }
            var linkName = stringField(block, offset: 157, length: 100)
            if let long = pendingLongName { name = long; pendingLongName = nil }
            if let long = pendingLongLink { linkName = long; pendingLongLink = nil }
            if let paxPath = pendingPax["path"] { name = paxPath }
            if let paxLink = pendingPax["linkpath"] { linkName = paxLink }
            if let paxSize = pendingPax["size"], let value = Int64(paxSize) { size = value }
            let isPaxOrGnuMeta = typeFlag == UInt8(ascii: "x") || typeFlag == UInt8(ascii: "g")
                || typeFlag == UInt8(ascii: "L") || typeFlag == UInt8(ascii: "K")
            if !isPaxOrGnuMeta { pendingPax = [:] }
            if size < 0 {
                throw ExtractError.message("\(formatLabel) 条目大小异常: \(name)")
            }
            let padding = (512 - Int(size % 512)) % 512

            switch typeFlag {
            case UInt8(ascii: "x"), UInt8(ascii: "g"):
                // pax extended / global header: small metadata body.
                let body = try readMetaBody(reader: reader, size: size, padding: padding,
                                            formatLabel: formatLabel)
                let records = parsePax(body)
                if typeFlag == UInt8(ascii: "x") {
                    pendingPax = records
                }
                continue
            case UInt8(ascii: "L"):
                let body = try readMetaBody(reader: reader, size: size, padding: padding,
                                            formatLabel: formatLabel)
                pendingLongName = decodeName(body)
                continue
            case UInt8(ascii: "K"):
                let body = try readMetaBody(reader: reader, size: size, padding: padding,
                                            formatLabel: formatLabel)
                pendingLongLink = decodeName(body)
                continue
            case UInt8(ascii: "5"):
                try reader.skip(size + Int64(padding), session: session)
                if let safe = PathSafety.safeRelativePath(name), !parentEscapes(safe) {
                    try? fm.createDirectory(at: dest.appendingPathComponent(safe, isDirectory: true),
                                            withIntermediateDirectories: true)
                    dirCount += 1
                } else if PathSafety.safeRelativePath(name) != nil {
                    session.log("跳过经符号链接逃逸的目录: \(name)")
                    skipped += 1
                }
                continue
            case UInt8(ascii: "2"):
                try reader.skip(size + Int64(padding), session: session)
                guard let safe = PathSafety.safeRelativePath(name) else {
                    session.log("跳过不安全路径: \(name)")
                    skipped += 1
                    continue
                }
                // Only create symlinks that stay inside dest; escaping
                // ones are dropped here instead of after extraction.
                let resolved: String
                if linkName.hasPrefix("/") {
                    resolved = (linkName as NSString).standardizingPath
                } else {
                    let parent = (safe as NSString).deletingLastPathComponent
                    let base = parent.isEmpty ? destPath : destPath + "/" + parent
                    resolved = ((base + "/" + linkName) as NSString).standardizingPath
                }
                guard resolved == destPath || resolved.hasPrefix(destPath + "/"),
                      !parentEscapes(safe) else {
                    session.log("跳过指向目录外的符号链接: \(safe) -> \(linkName)")
                    skipped += 1
                    continue
                }
                let relative = uniqueRelative(safe)
                let target = dest.appendingPathComponent(relative)
                try fm.createDirectory(at: target.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                do {
                    try fm.createSymbolicLink(atPath: target.path,
                                              withDestinationPath: linkName)
                    linkCount += 1
                } catch {
                    session.log("符号链接创建失败: \(safe)（\(error.localizedDescription)）")
                    skipped += 1
                }
                continue
            case UInt8(ascii: "1"):
                try reader.skip(size + Int64(padding), session: session)
                guard let safe = PathSafety.safeRelativePath(name),
                      let linkSafe = PathSafety.safeRelativePath(linkName) else {
                    session.log("跳过不安全硬链接: \(name) -> \(linkName)")
                    skipped += 1
                    continue
                }
                let source = dest.appendingPathComponent(linkSafe)
                let sourceIsLink = (try? source.resourceValues(forKeys: [.isSymbolicLinkKey]))?
                    .isSymbolicLink ?? false
                guard fm.fileExists(atPath: source.path), !sourceIsLink,
                      !parentEscapes(safe) else {
                    session.log("跳过硬链接（目标未解出）: \(safe) -> \(linkName)")
                    skipped += 1
                    continue
                }
                let relative = uniqueRelative(safe)
                let target = dest.appendingPathComponent(relative)
                try fm.createDirectory(at: target.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                do {
                    try fm.linkItem(at: source, to: target)
                    linkCount += 1
                } catch {
                    session.log("硬链接创建失败: \(safe)（\(error.localizedDescription)）")
                    skipped += 1
                }
                continue
            case 0, UInt8(ascii: "0"), UInt8(ascii: "7"):
                break // regular file, handled below
            default:
                // Char/block device, FIFO, GNU sparse, etc.: skip body.
                session.log("跳过不支持的条目类型 '\(Character(UnicodeScalar(typeFlag)))': \(name)")
                skipped += 1
                try reader.skip(size + Int64(padding), session: session)
                continue
            }

            // Regular file.
            guard let safe = PathSafety.safeRelativePath(name) else {
                session.log("跳过不安全路径: \(name)")
                skipped += 1
                try reader.skip(size + Int64(padding), session: session)
                continue
            }
            if parentEscapes(safe) {
                session.log("跳过经符号链接逃逸的文件: \(name)")
                skipped += 1
                try reader.skip(size + Int64(padding), session: session)
                continue
            }
            payload += size
            if !warnedSpace && freeSpace > 0 && payload > freeSpace {
                warnedSpace = true
                session.log("⚠️ 已解压数据约 \(ByteCountFormatter.string(fromByteCount: payload, countStyle: .file))，可用空间可能不足")
            }
            let relative = uniqueRelative(safe)
            let target = dest.appendingPathComponent(relative)
            try fm.createDirectory(at: target.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            reportProgress("\(formatLabel) \(relative)")
            fm.createFile(atPath: target.path, contents: nil)
            let out = try FileHandle(forWritingTo: target)
            var remaining = size
            do {
                while remaining > 0 {
                    if session.cancelled { throw ExtractError.message("已取消") }
                    let chunk = try reader.readChunk(
                        max: Int(min(Int64(1024 * 1024), remaining)))
                    if chunk.isEmpty {
                        throw ExtractError.message("\(formatLabel) 数据不完整（分卷缺失或文件损坏）: \(relative)")
                    }
                    out.write(chunk)
                    remaining -= Int64(chunk.count)
                    if size >= 16 * 1024 * 1024 {
                        reportProgress("\(formatLabel) \(relative)")
                    }
                }
                try reader.skip(Int64(padding), session: session)
            } catch {
                try? out.close()
                throw error
            }
            try? out.close()
            if mtime > 0 {
                try? fm.setAttributes(
                    [.modificationDate: Date(timeIntervalSince1970: TimeInterval(mtime))],
                    ofItemAtPath: target.path)
            }
            if mode > 0 {
                // Keep rwx bits only; drop setuid/setgid/sticky.
                try? fm.setAttributes(
                    [.posixPermissions: NSNumber(value: Int(mode & 0o777))],
                    ofItemAtPath: target.path)
            }
            fileCount += 1
        }
        if fileCount == 0 && dirCount == 0 && linkCount == 0 {
            throw ExtractError.message("\(formatLabel) 包里没有可解出的文件（跳过 \(skipped) 项）")
        }
        session.log("\(formatLabel) 解压完成：文件 \(fileCount) 个，目录 \(dirCount) 个，链接 \(linkCount) 个，跳过 \(skipped) 项，共约 \(ByteCountFormatter.string(fromByteCount: payload, countStyle: .file))")
    }

    // MARK: - Header field helpers

    private func readMetaBody(reader: TarReader, size: Int64, padding: Int,
                              formatLabel: String) throws -> Data {
        guard size <= 16 * 1024 * 1024 else {
            throw ExtractError.message("\(formatLabel) 元数据条目过大（\(size) 字节），包可能损坏")
        }
        var body = Data()
        var remaining = size
        while remaining > 0 {
            let chunk = try reader.readChunk(max: Int(min(Int64(1024 * 1024), remaining)))
            if chunk.isEmpty {
                throw ExtractError.message("\(formatLabel) 数据不完整（分卷缺失或文件损坏）")
            }
            body.append(chunk)
            remaining -= Int64(chunk.count)
        }
        try reader.skip(Int64(padding), session: session)
        return body
    }

    /// pax records: "<len> <key>=<value>\n" repeated; len includes itself.
    private func parsePax(_ body: Data) -> [String: String] {
        var records: [String: String] = [:]
        var offset = 0
        while offset < body.count {
            // Length digits up to the first space.
            var spaceIndex: Int?
            var i = offset
            while i < body.count && i - offset < 20 {
                if body[i] == UInt8(ascii: " ") { spaceIndex = i; break }
                i += 1
            }
            guard let space = spaceIndex,
                  let lengthText = String(data: body.subdata(in: offset..<space),
                                          encoding: .ascii),
                  let length = Int(lengthText), length > 0,
                  offset + length <= body.count else { break }
            let record = body.subdata(in: (space + 1)..<(offset + length))
            if let text = String(data: record, encoding: .utf8) {
                let trimmed = text.hasSuffix("\n") ? String(text.dropLast()) : text
                if let eq = trimmed.firstIndex(of: "=") {
                    let key = String(trimmed[..<eq])
                    let value = String(trimmed[trimmed.index(after: eq)...])
                    records[key] = value
                }
            }
            offset += length
        }
        return records
    }

    private func checksumValid(_ block: Data) -> Bool {
        let stored = numericField(block, offset: 148, length: 8)
        var unsigned: Int64 = 0
        var signed: Int64 = 0
        for i in 0..<512 {
            let byte: UInt8 = (148..<156).contains(i) ? UInt8(ascii: " ") : block[i]
            unsigned += Int64(byte)
            signed += Int64(Int8(bitPattern: byte))
        }
        return stored == unsigned || stored == signed
    }

    private func isUstar(_ block: Data) -> Bool {
        // magic "ustar" at 257 (POSIX "ustar\0" or GNU "ustar ").
        let magic: [UInt8] = [0x75, 0x73, 0x74, 0x61, 0x72]
        for i in 0..<5 where block[257 + i] != magic[i] { return false }
        return true
    }

    /// Octal field, or GNU base-256 binary when the high bit is set.
    private func numericField(_ block: Data, offset: Int, length: Int) -> Int64 {
        if block[offset] & 0x80 != 0 {
            var value: Int64 = Int64(block[offset] & 0x7F)
            for i in 1..<length {
                value = (value << 8) | Int64(block[offset + i])
                if value < 0 { return Int64.max }
            }
            return value
        }
        var value: Int64 = 0
        for i in 0..<length {
            let byte = block[offset + i]
            if byte == 0 || byte == UInt8(ascii: " ") {
                if value > 0 { break }
                continue
            }
            guard byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "7") else { break }
            value = value * 8 + Int64(byte - UInt8(ascii: "0"))
        }
        return value
    }

    private func stringField(_ block: Data, offset: Int, length: Int) -> String {
        var end = offset
        while end < offset + length && block[end] != 0 { end += 1 }
        return decodeName(block.subdata(in: offset..<end))
    }

    /// Tar names are UTF-8 in practice (and in this app's own compressor);
    /// fall back to GB18030 for old Windows-made tars with GBK names.
    private func decodeName(_ data: Data) -> String {
        var bytes = data
        while bytes.last == 0 { bytes.removeLast() }
        if let s = String(data: bytes, encoding: .utf8) { return s }
        if let s = ZipEncoding.decode(bytes, encoding: ZipEncoding.gb18030) { return s }
        return String(decoding: bytes, as: UTF8.self)
    }
}
