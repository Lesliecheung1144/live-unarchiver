import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Permanent deletion with progress (v0.5).
//
// Why this exists: deleting a big extracted folder (tens of thousands of
// small files) in the Files app is slow, shows no progress, and lands in
// "Recently Deleted" where it has to be deleted a second time.
// Direct unlink/rmdir deletes permanently — nothing goes to Recently
// Deleted — so this engine scans the selected items first
// (count + total size, for the confirmation sheet), then removes them one
// by one, deepest first, reporting throttled progress.
//
// Safety rules:
// - Only direct children of the folder the user picked can be deleted.
//   The picked folder itself is never a target.
// - Symbolic links are removed as links; their targets are never followed.
// - Hidden files inside a selected folder are included, so the folder can
//   actually become empty and be removed.
// - Folders are removed with rmdir (empty only), never recursively: a file
//   added to the folder after the scan is not silently deleted with it,
//   the folder simply stays and is reported as not deleted.
// - Cancellation stops between items: what is deleted stays deleted, the
//   rest stays put, and the outcome says exactly how far it got.
// - A failure on one item does not stop the others; failures are counted
//   and the first few are reported.
//
// Performance (v0.5.4): a 62k-item game folder crashed the app at the end
// of the scan. The scan built a URL + URLResourceValues per item and the
// final sort recomputed `url.pathComponents` (an array of strings) on
// every one of ~1M comparisons; on a background thread those autoreleased
// objects are never drained until the block ends, so memory ballooned
// until the system killed the app. The scan now walks with
// opendir/readdir/lstat and stores plain path strings with the depth
// recorded as it goes, so the deepest-first sort compares integers only.

struct DeleteCandidate: Identifiable, Hashable {
    let id: String // full path
    let url: URL
    let name: String
    let isDirectory: Bool
    let fileSize: Int64 // files only; 0 for folders (recursive size comes from the scan)

    var subtitle: String {
        if isDirectory { return "文件夹" }
        return ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }
}

struct DeleteItem {
    let path: String
    let depth: Int // recorded during the scan; sorting must never recompute it
    let isDirectory: Bool
    let size: Int64 // file bytes; 0 for folders and links

    var name: String { (path as NSString).lastPathComponent }
    var parentPath: String { (path as NSString).deletingLastPathComponent }
}

struct DeletePlan {
    let parentName: String
    let topNames: [String]
    let items: [DeleteItem] // deepest first, so folders are empty when removed
    let fileCount: Int
    let directoryCount: Int
    let totalBytes: Int64

    var totalCount: Int { items.count }
    var totalSizeText: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

struct DeleteOutcome {
    let deletedCount: Int
    let totalCount: Int
    let freedBytes: Int64
    let failureCount: Int
    let firstFailures: [String]
    let cancelled: Bool

    var remainingCount: Int { totalCount - deletedCount }
    var freedSizeText: String {
        ByteCountFormatter.string(fromByteCount: freedBytes, countStyle: .file)
    }
}

enum DeleterError: LocalizedError {
    case message(String)
    case cancelled
    var errorDescription: String? {
        switch self {
        case .message(let s): return s
        case .cancelled: return "已取消"
        }
    }
}

/// Thread-safe cancellation flag for scan + delete (ExtractSession also
/// carries decoder handles this feature does not need).
final class DeleteCancelFlag {
    private let lock = NSLock()
    private var _cancelled = false
    var cancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _cancelled
    }
    func cancel() {
        lock.lock(); _cancelled = true; lock.unlock()
    }
}

enum Deleter {

    /// Recursively count everything under the selected direct children of
    /// `parent`. Throws (deleting nothing) if a target is not a direct
    /// child, has vanished, or cannot be listed.
    static func scan(parent: URL,
                     targets: [DeleteCandidate],
                     cancelFlag: DeleteCancelFlag,
                     onScanProgress: (Int, Int64) -> Void) throws -> DeletePlan {
        let parentPath = parent.standardizedFileURL.path
        guard parentPath != "/" else {
            throw DeleterError.message("不能对根目录做删除操作")
        }
        guard !targets.isEmpty else {
            throw DeleterError.message("先勾选要删除的项目")
        }
        for target in targets {
            let targetParent = target.url.standardizedFileURL.deletingLastPathComponent().path
            guard targetParent == parentPath, !target.name.isEmpty,
                  target.name != ".", target.name != ".." else {
                throw DeleterError.message("「\(target.name)」不在所选文件夹的直接下层，已中止（没有删任何东西）")
            }
        }

        var items: [DeleteItem] = []
        items.reserveCapacity(8192)
        var fileCount = 0
        var directoryCount = 0
        var totalBytes: Int64 = 0
        // Depth is carried along the walk so the final sort never has to
        // split paths apart again (that was the 62k-item crash).
        var stack: [(path: String, depth: Int)] = targets.map {
            ($0.url.path, $0.url.path.filter { $0 == "/" }.count)
        }
        var lastReport = Date.distantPast

        while let (path, depth) = stack.popLast() {
            if cancelFlag.cancelled { throw DeleterError.cancelled }
            // lstat, not stat: a symlink is counted (and later removed)
            // as a link, never followed to its target. It also reads the
            // item as it is now, not as the candidate list cached it.
            var st = stat()
            guard lstat(path, &st) == 0 else {
                throw DeleterError.message(
                    "统计失败：「\((path as NSString).lastPathComponent)」读不到（\(String(cString: strerror(errno)))），已中止，没有删任何东西")
            }
            switch st.st_mode & S_IFMT {
            case S_IFLNK:
                items.append(DeleteItem(path: path, depth: depth,
                                        isDirectory: false, size: 0))
                fileCount += 1
            case S_IFDIR:
                items.append(DeleteItem(path: path, depth: depth,
                                        isDirectory: true, size: 0))
                directoryCount += 1
                // No skipping hidden files: they must go too, or the
                // folder never becomes empty.
                guard let dir = opendir(path) else {
                    throw DeleterError.message(
                        "统计失败：文件夹「\((path as NSString).lastPathComponent)」打不开（\(String(cString: strerror(errno)))），已中止，没有删任何东西")
                }
                errno = 0
                while let entry = readdir(dir) {
                    let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                        String(cString: UnsafeRawPointer(ptr)
                            .assumingMemoryBound(to: CChar.self))
                    }
                    if name == "." || name == ".." { continue }
                    stack.append((path + "/" + name, depth + 1))
                }
                let readError = errno
                closedir(dir)
                if readError != 0 {
                    throw DeleterError.message(
                        "统计失败：文件夹「\((path as NSString).lastPathComponent)」读到一半出错（\(String(cString: strerror(readError)))），已中止，没有删任何东西")
                }
            default:
                let size = Int64(st.st_size)
                items.append(DeleteItem(path: path, depth: depth,
                                        isDirectory: false, size: size))
                fileCount += 1
                totalBytes += size
            }
            if items.count % 500 == 0 || Date().timeIntervalSince(lastReport) >= 0.2 {
                lastReport = Date()
                onScanProgress(items.count, totalBytes)
            }
        }
        onScanProgress(items.count, totalBytes)

        // Deepest first: children are gone before their folder is removed.
        // Depth was recorded during the walk, so this compares integers
        // only — no path splitting inside the comparator.
        items.sort { $0.depth > $1.depth }
        return DeletePlan(parentName: parent.lastPathComponent,
                          topNames: targets.map { $0.name },
                          items: items,
                          fileCount: fileCount,
                          directoryCount: directoryCount,
                          totalBytes: totalBytes)
    }

    /// Remove every item in the plan, reporting progress at most ~10x/sec
    /// so UI updates never slow the deletion itself down.
    ///
    /// Deliberately NOT FileManager.removeItem: that deletes folders
    /// recursively, which would silently take files added after the scan
    /// (never counted, never confirmed) and would re-delete children whose
    /// own deletion already failed, corrupting the counts. unlink removes
    /// exactly one file/link; rmdir removes exactly one empty folder.
    static func delete(plan: DeletePlan,
                       cancelFlag: DeleteCancelFlag,
                       onProgress: (Double, String) -> Void) -> DeleteOutcome {
        var deleted = 0
        var freed: Int64 = 0
        var failures: [String] = []
        var failureCount = 0
        // Folders that cannot become empty because something inside them
        // failed. A failure marks its parent; a skipped folder marks its
        // own parent in turn, so this stays O(1) per item even when tens
        // of thousands of items fail.
        var blockedFolders: Set<String> = []
        var attempted = 0
        var lastReport = Date.distantPast

        // Extracted game folders often carry read-only directory
        // permissions (0555): listing works, but unlink inside fails with
        // EACCES because the parent folder is not writable. That is how a
        // folder can become undeletable even in the Files app trash.
        // Restore write permission on every folder in the plan first;
        // these items are already confirmed for permanent deletion.
        var permissionNote: String?
        for item in plan.items where item.isDirectory {
            if cancelFlag.cancelled { break }
            let errors = makeWritable(item.path, isDirectory: true)
            if permissionNote == nil, let first = errors.first {
                permissionNote = "改权限失败「\(item.name)」：\(first)"
                    + "（\(diagnostics(item.path))）"
            }
        }
        if let permissionNote = permissionNote {
            failures.append(permissionNote)
        }

        for item in plan.items {
            if cancelFlag.cancelled { break }
            attempted += 1
            // A folder whose child could not be deleted cannot become
            // empty; skip it instead of failing every ancestor in turn.
            // It still counts as remaining, just not as another failure.
            if item.isDirectory, blockedFolders.contains(item.path) {
                blockedFolders.insert(item.parentPath)
            } else if let errorText = removeOne(item) {
                failureCount += 1
                blockedFolders.insert(item.parentPath)
                if failures.count < 10 {
                    failures.append("\(item.name)：\(errorText)")
                }
            } else {
                deleted += 1
                freed += item.size
            }
            if attempted % 200 == 0 || Date().timeIntervalSince(lastReport) >= 0.1 {
                lastReport = Date()
                let fraction = plan.totalCount > 0
                    ? Double(attempted) / Double(plan.totalCount) : 1
                onProgress(fraction,
                           "已删 \(deleted)/\(plan.totalCount) 个，已释放 "
                           + ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))
            }
        }
        let cancelled = cancelFlag.cancelled && attempted < plan.totalCount
        onProgress(cancelled && plan.totalCount > 0
                   ? Double(attempted) / Double(plan.totalCount) : 1,
                   "已删 \(deleted)/\(plan.totalCount) 个，已释放 "
                   + ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))
        return DeleteOutcome(deletedCount: deleted,
                             totalCount: plan.totalCount,
                             freedBytes: freed,
                             failureCount: failureCount,
                             firstFailures: failures,
                             cancelled: cancelled)
    }

    /// Delete exactly one item. Returns nil on success, or a short error
    /// description. Folders go through rmdir (empty only — a folder that
    /// gained files after the scan fails with ENOTEMPTY and stays), files
    /// and links through unlink (fails if the path became a folder since
    /// the scan, instead of recursing into it).
    private static func removeOne(_ item: DeleteItem) -> String? {
        if let code = attemptRemove(item) {
            // Read-only parent folder or locked file: restore write
            // permission on the item and its parent, then retry once.
            if code == EACCES || code == EPERM {
                _ = makeWritable(item.parentPath, isDirectory: true)
                _ = makeWritable(item.path, isDirectory: item.isDirectory)
                if attemptRemove(item) == nil { return nil }
                // Last resort: coordinated deletion through the system
                // file provider, which can succeed where raw unlink is
                // refused. Files only, or folders verified empty first,
                // so nothing unconfirmed is removed recursively.
                if coordinatedRemove(item) { return nil }
                return describe(code)
                    + "（父文件夹 \(diagnostics(item.parentPath))）"
            }
            return describe(code)
        }
        return nil
    }

    private static func coordinatedRemove(_ item: DeleteItem) -> Bool {
        #if canImport(Darwin)
        if item.isDirectory {
            let children = try? FileManager.default.contentsOfDirectory(
                atPath: item.path)
            guard children?.isEmpty == true else { return false }
        }
        var coordinatorError: NSError?
        var removed = false
        NSFileCoordinator().coordinate(
            writingItemAt: URL(fileURLWithPath: item.path), options: .forDeleting,
            error: &coordinatorError) { url in
            removed = (try? FileManager.default.removeItem(at: url)) != nil
        }
        return removed
        #else
        return false
        #endif
    }

    /// Permission/owner/flags snapshot for failure logs, e.g.
    /// "mode=0555 uid=501 flags=0 writable=false".
    private static func diagnostics(_ path: String) -> String {
        var st = stat()
        guard stat(path, &st) == 0 else { return "stat 失败" }
        let mode = String(st.st_mode & 0o7777, radix: 8)
        let writable = FileManager.default.isWritableFile(atPath: path)
        #if canImport(Darwin)
        let flags = st.st_flags
        #else
        let flags = 0
        #endif
        return "mode=0\(mode) uid=\(st.st_uid) flags=\(flags) writable=\(writable)"
    }

    /// Returns nil on success, or the errno on failure.
    private static func attemptRemove(_ item: DeleteItem) -> Int32? {
        let result = item.path.withCString { cPath in
            item.isDirectory ? rmdir(cPath) : unlink(cPath)
        }
        return result == 0 ? nil : errno
    }

    private static func describe(_ code: Int32) -> String {
        if code == ENOTEMPTY {
            return "文件夹不为空（统计后可能又新增了文件），已保留"
        }
        return String(cString: strerror(code))
    }

    /// Clear the immutable lock and restore owner write permission,
    /// via syscalls directly. Returns error descriptions (empty on
    /// success) so failures can be logged instead of swallowed.
    @discardableResult
    private static func makeWritable(_ path: String, isDirectory: Bool) -> [String] {
        var errors: [String] = []
        let mode: mode_t = isDirectory ? 0o755 : 0o644
        path.withCString { cPath in
            #if canImport(Darwin)
            if chflags(cPath, 0) != 0 {
                errors.append("chflags: \(String(cString: strerror(errno)))")
            }
            #endif
            if chmod(cPath, mode) != 0 {
                errors.append("chmod: \(String(cString: strerror(errno)))")
            }
        }
        return errors
    }
}
