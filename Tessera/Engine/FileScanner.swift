import Foundation
import CoreServices
import CryptoKit

enum FileScannerError: LocalizedError {
    case sourceUnavailable(URL)

    var errorDescription: String? {
        switch self {
        case .sourceUnavailable(let url):
            let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
            return "The selected source “\(name)” is no longer available. Reconnect it or choose another source, then try again."
        }
    }
}

// MARK: - Progress

/// Progress derived from directories scanned vs. directories discovered.
/// Unlike a bytes-vs-volume-used model, this ratio is guaranteed to reach 1.0:
/// every discovered directory is eventually scanned, so the bar can never
/// plateau on unreachable bytes (snapshots, purgeable space, protected files).
struct ScanProgress: Sendable {
    var filesScanned: Int = 0
    var bytesFound: Int64 = 0
    var dirsScanned: Int = 0
    var dirsDiscovered: Int = 1
    var currentPath: String = ""
    /// Short display tail (last 2 components, capped at 48 chars) to avoid
    /// CoreText glyph-cache bloat on rapidly changing 150-char paths during scans.
    var shortCurrentPath: String {
        guard currentPath.count > 48 else { return currentPath }
        return "…" + currentPath.suffix(47)
    }
    /// The volume's used-bytes figure, when scanning a whole volume (0 otherwise).
    /// Used as the denominator for an honest, bytes-based progress fraction.
    var volumeUsedTotal: Int64 = 0
    /// Set on the final tick so the bar reads exactly 100% regardless of metric.
    var isComplete: Bool = false

    /// 0…1 fraction of completion, or nil while the estimate is still too noisy.
    var fraction: Double? {
        if isComplete { return 1.0 }

        // Whole-volume scan: report bytes found against the volume's used bytes.
        // This is what the user compares against ("550 GB of 900 GB"), and unlike
        // a directory-count ratio it can never race ahead of the data actually
        // discovered. Capped just under 1.0 until the final tick, because a little
        // used space is unreachable (snapshots, purgeable, protected files) and is
        // reconciled as "Hidden Space" at the end.
        if volumeUsedTotal > 0 {
            return min(0.99, Double(bytesFound) / Double(volumeUsedTotal))
        }

        // Folder scan: no known byte total, so fall back to directories scanned
        // vs. discovered (guaranteed to reach 1.0 — every dir is eventually seen).
        if dirsScanned >= dirsDiscovered && dirsScanned > 0 { return 1.0 }
        guard dirsDiscovered >= 16 else { return nil }
        return min(1.0, Double(dirsScanned) / Double(dirsDiscovered))
    }
}

// MARK: - FileScanner

/// Parallel breadth-first directory scanner.
///
/// Correctness properties:
///  - never crosses filesystem/mount boundaries (kills network-mount hangs),
///    except the root→data firmlink pair when scanning "/"
///  - skips `/Volumes`, `/System/Volumes`, `/dev`, `/Network` so the data volume
///    is not scanned twice through firmlinks
///  - counts each hard-linked file once (per-link-count, so the dedup set stays tiny)
///  - cooperatively cancellable at directory granularity
///  - adds a synthetic "hidden space" node for bytes the scan cannot see
struct FileScanner: Sendable {

    // MARK: Tuning

    private static let hiddenSpaceThreshold: Int64 = 1 << 30  // 1 GiB

    /// Test-only: allow FSEvents + persisted index for `/tmp` / `/var/folders` test dirs.
    nonisolated(unsafe) static var _enableIndexForTesting = false

    /// Absolute paths never descended into (unless they are the scan root itself).
    private static let skippedPaths: Set<String> = [
        "/Volumes",         // other mounted volumes (incl. network mounts that can block forever)
        "/System/Volumes",  // data volume already reachable through firmlinks; VM/Preboot are hidden space
        "/dev",
        "/Network",
    ]

    // MARK: Public API

    static func scan(
        url: URL,
        cache: FileNode? = nil,
        onProgress: @Sendable @escaping (ScanProgress) -> Void
    ) async throws -> FileNode {
        let rootPath = url.path
        // Incremental re-scan: a directory whose modtime is unchanged since the
        // cached scan has the same listing, so we reuse its whole cached subtree
        // (and skip every getattrlistbulk inside it). Built only when a cache for
        // the same root is supplied.
        let cacheMap = cache.map { buildCacheMap($0) }
        let allowedDevices = Self.allowedDevices(forRoot: rootPath)
        // A removed folder, disconnected share, or unmounted disk cannot produce a
        // trustworthy scan. Previously an lstat failure left this set empty and the
        // scanner published an empty tree, which looked like a permissions problem.
        guard !allowedDevices.isEmpty else {
            throw FileScannerError.sourceUnavailable(url)
        }
        let volumeUsed = volumeUsedBytes(for: url)
        let isVolumeRoot = (try? url.resourceValues(forKeys: [.isVolumeKey]))?.isVolume ?? (rootPath == "/")

        // Warm FSEvents + persisted mmap index fast path: if we have a saved
        // TreeArena for this root and FSEvents history is intact, re-scan only
        // the directories modified since the last scan (< 2s typical).
        if cache == nil,
           let warmNode = tryWarmFSEventsScan(
               url: url, rootPath: rootPath, allowedDevices: allowedDevices,
               volumeUsed: volumeUsed, isVolumeRoot: isVolumeRoot, onProgress: onProgress
           ) {
            return warmNode
        }

        let scanStartEventID = FSEventsGetCurrentEventId()
        let rootName = url.lastPathComponent.isEmpty ? rootPath : url.lastPathComponent
        let arena = TreeArena(rootURL: url, rootName: rootName)
        let rootNode = arena.node(at: 0)

        var progress = ScanProgress(currentPath: rootPath)
        // Only use the volume-bytes denominator for a true volume scan; for a
        // folder we don't know its byte total up front, so leave it 0.
        progress.volumeUsedTotal = isVolumeRoot ? volumeUsed : 0

        let coordinator = ScanCoordinator(
            arena: arena,
            rootNode: rootNode,
            allowedDevices: allowedDevices,
            cacheMap: cacheMap,
            volumeUsed: volumeUsed,
            isVolumeRoot: isVolumeRoot,
            scanStartEventID: scanStartEventID,
            persistURL: cache == nil ? indexFileURL(for: rootPath) : nil,
            progress: progress,
            onProgress: onProgress
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<FileNode, Error>) in
                coordinator.start(continuation: cont)
            }
        } onCancel: {
            coordinator.cancel()
        }
    }

    // MARK: Work units

    private struct HardlinkRef {
        let device: UInt32
        let inode: UInt64
        let childOffset: Int  // index into DirResult.entries
    }

    /// Compact intermediate entry built off-lock from either `[EntryInfo]` or `BREntry`
    /// and flushed into `TreeArena` under the coordinator lock.
    private struct CompactEntry {
        let nameOffset: Int
        let nameLength: Int
        let isDirectory: Bool
        let size: Int64
        let kind: FileNode.Kind
        let modTime: Int64
        let shouldDescend: Bool
        let cachedSubtree: FileNode? // non-nil when reusing an unchanged cached subtree
    }

    /// Per-directory enumeration result, computed on a worker before the worker
    /// takes the shared lock to merge it into `TreeArena`. Reused across directories.
    private struct DirResult {
        var entries: [CompactEntry] = []
        var nameBytes: [UInt8] = []
        var fileCount = 0
        var bytes: Int64 = 0
        var hardlinks: [HardlinkRef] = []
        /// Count of cached subtrees reused unchanged (incremental re-scan).
        var reusedDirs = 0

        mutating func reset() {
            if entries.capacity > 4096 { entries = [] } else { entries.removeAll(keepingCapacity: true) }
            if nameBytes.capacity > 65536 { nameBytes = [] } else { nameBytes.removeAll(keepingCapacity: true) }
            if hardlinks.capacity > 512 { hardlinks = [] } else { hardlinks.removeAll(keepingCapacity: true) }
            fileCount = 0
            bytes = 0
            reusedDirs = 0
        }
    }

    // MARK: Per-directory node construction (shared hot path)

    private static func appendName(_ name: String, to result: inout DirResult) -> (offset: Int, length: Int) {
        let off = result.nameBytes.count
        var copy = name
        copy.withUTF8 { buf in
            result.nameBytes.append(contentsOf: buf)
        }
        return (off, result.nameBytes.count - off)
    }

    /// Build `DirResult` from `[EntryInfo]` (used for cloud-guarded dirs & test seams).
    private static func buildResult(forEntries entries: [EntryInfo], parentPath: String,
                                    allowedDevices: Set<UInt32>,
                                    cacheMap: [String: FileNode]? = nil,
                                    into result: inout DirResult) {
        result.reset()
        result.entries.reserveCapacity(entries.count)
        let checkSkipped = (parentPath == "/" || parentPath == "/System")
        let parentHasSlash = parentPath.hasSuffix("/")

        for entry in entries {
            switch entry.type {
            case .symlink, .other:
                continue

            case .directory:
                if checkSkipped {
                    let childPath = parentHasSlash ? parentPath + entry.name
                                                   : parentPath + "/" + entry.name
                    if skippedPaths.contains(childPath) { continue }
                }
                guard allowedDevices.contains(entry.device) else { continue }

                if entry.isDataless {
                    let (off, len) = appendName(entry.name, to: &result)
                    result.entries.append(CompactEntry(
                        nameOffset: off, nameLength: len, isDirectory: true,
                        size: 0, kind: .cloudOnlyStorage, modTime: 0,
                        shouldDescend: false, cachedSubtree: nil))
                    continue
                }

                let kind: FileNode.Kind = BulkDirScanner.isPackageName(entry.name) ? .package : .regular

                if let cacheMap {
                    let childPath = parentHasSlash ? parentPath + entry.name : parentPath + "/" + entry.name
                    if let cached = cacheMap[childPath],
                       cached.modTime != 0, cached.modTime == entry.modTime,
                       cached.isDirectory, cached.kind == kind {
                        let (off, len) = appendName(entry.name, to: &result)
                        result.entries.append(CompactEntry(
                            nameOffset: off, nameLength: len, isDirectory: true,
                            size: cached.size, kind: kind, modTime: entry.modTime,
                            shouldDescend: false, cachedSubtree: cached))
                        result.reusedDirs += 1
                        continue
                    }
                }

                let (off, len) = appendName(entry.name, to: &result)
                result.entries.append(CompactEntry(
                    nameOffset: off, nameLength: len, isDirectory: true,
                    size: 0, kind: kind, modTime: entry.modTime,
                    shouldDescend: true, cachedSubtree: nil))

            case .file:
                if entry.isDataless { continue }
                let (off, len) = appendName(entry.name, to: &result)
                let idx = result.entries.count
                result.entries.append(CompactEntry(
                    nameOffset: off, nameLength: len, isDirectory: false,
                    size: entry.allocatedSize, kind: .regular, modTime: entry.modTime,
                    shouldDescend: false, cachedSubtree: nil))
                if entry.linkCount > 1, entry.inode > 0 {
                    result.hardlinks.append(HardlinkRef(device: entry.device, inode: entry.inode, childOffset: idx))
                }
                result.fileCount += 1
                result.bytes += entry.allocatedSize
            }
        }
    }

    /// Zero-`EntryInfo`, zero-`String`-for-files fast path directly from `BREntry` buffer.
    private static func buildResult(forBREntries buf: UnsafeBufferPointer<BREntry>, parentPath: String,
                                    allowedDevices: Set<UInt32>,
                                    cacheMap: [String: FileNode]? = nil,
                                    into result: inout DirResult) {
        result.reset()
        result.entries.reserveCapacity(buf.count)
        let checkSkipped = (parentPath == "/" || parentPath == "/System")
        let parentHasSlash = parentPath.hasSuffix("/")
        let datalessMask: UInt32 = 0x40000000
        let testDatalessSuffix = BulkDirScanner._testDatalessSuffix

        for i in 0 ..< buf.count {
            var c = buf[i]
            let ctype = c.type
            if ctype == UInt32(BR_TYPE_LNK) || (ctype != UInt32(BR_TYPE_DIR) && ctype != UInt32(BR_TYPE_REG)) {
                continue
            }

            let (nameLen, isTestDataless) = withUnsafeBytes(of: &c.name) { raw -> (Int, Bool) in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return (0, false) }
                var len = 0
                while len < 256 && base[len] != 0 { len += 1 }
                guard len > 0 else { return (0, false) }
                result.nameBytes.append(contentsOf: UnsafeBufferPointer(start: base, count: len))
                var testDL = false
                if let suffix = testDatalessSuffix {
                    let s = String(decoding: UnsafeBufferPointer(start: base, count: len), as: UTF8.self)
                    testDL = s.hasSuffix(suffix)
                }
                return (len, testDL)
            }
            guard nameLen > 0 else { continue }
            let nameOff = result.nameBytes.count - nameLen
            let isDataless = (c.flags & datalessMask) != 0 || isTestDataless

            if ctype == UInt32(BR_TYPE_DIR) {
                guard allowedDevices.contains(c.devid) else {
                    result.nameBytes.removeLast(nameLen)
                    continue
                }
                if checkSkipped || cacheMap != nil {
                    let nameStr = String(decoding: result.nameBytes[nameOff ..< nameOff + nameLen], as: UTF8.self)
                    let childPath = parentHasSlash ? parentPath + nameStr : parentPath + "/" + nameStr
                    if checkSkipped && skippedPaths.contains(childPath) {
                        result.nameBytes.removeLast(nameLen)
                        continue
                    }
                    if !isDataless, let cacheMap, let cached = cacheMap[childPath] {
                        let kind: FileNode.Kind = BulkDirScanner.isPackageName(nameStr) ? .package : .regular
                        if cached.modTime != 0, cached.modTime == c.mod_time,
                           cached.isDirectory, cached.kind == kind {
                            result.entries.append(CompactEntry(
                                nameOffset: nameOff, nameLength: nameLen, isDirectory: true,
                                size: cached.size, kind: kind, modTime: c.mod_time,
                                shouldDescend: false, cachedSubtree: cached))
                            result.reusedDirs += 1
                            continue
                        }
                    }
                }

                if isDataless {
                    result.entries.append(CompactEntry(
                        nameOffset: nameOff, nameLength: nameLen, isDirectory: true,
                        size: 0, kind: .cloudOnlyStorage, modTime: 0,
                        shouldDescend: false, cachedSubtree: nil))
                    continue
                }

                // Only decode String for package check if name contains '.'
                var kind: FileNode.Kind = .regular
                if result.nameBytes[nameOff ..< nameOff + nameLen].contains(UInt8(ascii: ".")) {
                    let nameStr = String(decoding: result.nameBytes[nameOff ..< nameOff + nameLen], as: UTF8.self)
                    if BulkDirScanner.isPackageName(nameStr) { kind = .package }
                }

                result.entries.append(CompactEntry(
                    nameOffset: nameOff, nameLength: nameLen, isDirectory: true,
                    size: 0, kind: kind, modTime: c.mod_time,
                    shouldDescend: true, cachedSubtree: nil))
            } else {
                if isDataless {
                    result.nameBytes.removeLast(nameLen)
                    continue
                }
                let idx = result.entries.count
                result.entries.append(CompactEntry(
                    nameOffset: nameOff, nameLength: nameLen, isDirectory: false,
                    size: c.alloc_size, kind: .regular, modTime: c.mod_time,
                    shouldDescend: false, cachedSubtree: nil))
                if c.nlink > 1, c.inode > 0 {
                    result.hardlinks.append(HardlinkRef(device: c.devid, inode: c.inode, childOffset: idx))
                }
                result.fileCount += 1
                result.bytes += c.alloc_size
            }
        }
    }

    /// Flush a `DirResult` into `arena` under the coordinator lock and return
    /// `(subdirIndices, hardlinkNodeIndices)`.
    private static func flushResult(_ result: DirResult, into arena: TreeArena, parentIdx: Int32)
        -> (subdirs: [Int32], hardlinks: [(device: UInt32, inode: UInt64, nodeIndex: Int32)])
    {
        var subdirs: [Int32] = []
        var createdIndices: [Int32] = []
        createdIndices.reserveCapacity(result.entries.count)

        result.nameBytes.withUnsafeBufferPointer { nameBuf in
            let base = nameBuf.baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!
            for entry in result.entries {
                let childIdx = arena.appendNode(
                    parent: parentIdx,
                    namePtr: base + entry.nameOffset,
                    nameLen: entry.nameLength,
                    isDirectory: entry.isDirectory,
                    size: entry.size,
                    kind: entry.kind,
                    modTime: entry.modTime
                )
                createdIndices.append(childIdx)
                if entry.shouldDescend {
                    subdirs.append(childIdx)
                } else if let cached = entry.cachedSubtree {
                    copyCachedChildren(of: cached, into: arena, parentIdx: childIdx)
                }
            }
        }

        var hardlinks: [(device: UInt32, inode: UInt64, nodeIndex: Int32)] = []
        hardlinks.reserveCapacity(result.hardlinks.count)
        for ref in result.hardlinks {
            hardlinks.append((ref.device, ref.inode, createdIndices[ref.childOffset]))
        }
        return (subdirs, hardlinks)
    }

    private static func copyCachedChildren(of cached: FileNode, into arena: TreeArena, parentIdx: Int32) {
        var stack: [(source: FileNode, targetIdx: Int32)] = [(cached, parentIdx)]
        while let (src, dstIdx) = stack.popLast() {
            for child in src.children where !child.isSynthetic {
                let cIdx = arena.appendStringNode(
                    parent: dstIdx,
                    name: child.name,
                    isDirectory: child.isDirectory,
                    size: child.size,
                    kind: child.kind,
                    modTime: child.modTime
                )
                if child.isDirectory && child.kind != .cloudOnlyStorage && child.kind != .crossVolume {
                    stack.append((child, cIdx))
                }
            }
        }
    }

    /// Build a path → directory-node map from a prior scan tree, for incremental
    /// re-scan lookups.
    static func buildCacheMap(_ root: FileNode) -> [String: FileNode] {
        var map: [String: FileNode] = [:]
        var stack: [(node: FileNode, path: String)] = [(root, root.url.path)]
        while let (node, path) = stack.popLast() {
            guard node.isDirectory, !node.isSynthetic else { continue }
            map[path] = node
            for child in node.children where child.isDirectory && !child.isSynthetic {
                stack.append((child, path + "/" + child.name))
            }
        }
        return map
    }

    // MARK: Single-threaded driver (benchmark baseline + per-worker unit)

    struct SerialScanStats {
        var dirs = 0
        var files = 0
        var bytes: Int64 = 0
        var enumerateNanos: UInt64 = 0
        var buildNanos: UInt64 = 0
        var recomputeNanos: UInt64 = 0
        var openNanos: UInt64 = 0
        var bulkNanos: UInt64 = 0
        var closeNanos: UInt64 = 0
        var cpuNanos: UInt64 = 0
    }

    @discardableResult
    static func scanSerial(url: URL) -> (root: FileNode, stats: SerialScanStats) {
        let rootPath = url.path
        let allowedDevices = Self.allowedDevices(forRoot: rootPath)
        let rootName = url.lastPathComponent.isEmpty ? rootPath : url.lastPathComponent
        let arena = TreeArena(rootURL: url, rootName: rootName)
        let root = arena.node(at: 0)

        var stack: [Int32] = [0]
        var stats = SerialScanStats()
        let scratch = BulkScratch()
        var result = DirResult()

        br_set_timing(1)
        var cpu0 = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &cpu0)

        while let nodeIdx = stack.popLast() {
            let path = arena.path(at: nodeIdx)
            let t0 = DispatchTime.now().uptimeNanoseconds
            if BulkDirScanner.seamsActive || BulkDirScanner.isHangProne(path) {
                guard let entries = BulkDirScanner.workerEntries(atPath: path, scratch: scratch) else { continue }
                let t1 = DispatchTime.now().uptimeNanoseconds
                stats.enumerateNanos &+= t1 &- t0
                buildResult(forEntries: entries, parentPath: path, allowedDevices: allowedDevices, into: &result)
                let t2 = DispatchTime.now().uptimeNanoseconds
                let flushed = flushResult(result, into: arena, parentIdx: nodeIdx)
                stack.append(contentsOf: flushed.subdirs)
                stats.buildNanos &+= t2 &- t1
            } else {
                BulkDirScanner.withRawBREntries(atPath: path, scratch: scratch) { buf in
                    let t1 = DispatchTime.now().uptimeNanoseconds
                    stats.enumerateNanos &+= t1 &- t0
                    buildResult(forBREntries: buf, parentPath: path, allowedDevices: allowedDevices, into: &result)
                    let t2 = DispatchTime.now().uptimeNanoseconds
                    stats.buildNanos &+= t2 &- t1
                }
                let flushed = flushResult(result, into: arena, parentIdx: nodeIdx)
                stack.append(contentsOf: flushed.subdirs)
            }
            stats.dirs += 1
            stats.files += result.fileCount
            stats.bytes += result.bytes
        }

        let tr = DispatchTime.now().uptimeNanoseconds
        arena.recomputeDirectorySizes()
        stats.recomputeNanos = DispatchTime.now().uptimeNanoseconds &- tr

        var cpu1 = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &cpu1)
        stats.cpuNanos = UInt64(max(0, (cpu1.tv_sec - cpu0.tv_sec) * 1_000_000_000 + (cpu1.tv_nsec - cpu0.tv_nsec)))

        stats.openNanos = br_get_open_ns()
        stats.bulkNanos = br_get_bulk_ns()
        stats.closeNanos = br_get_close_ns()
        br_set_timing(0)
        return (root, stats)
    }

    // MARK: Coordinator — bounded pool of dedicated worker threads over a shared queue

    /// Drives the scan on a fixed pool of long-lived worker threads (NEVER the
    /// Swift cooperative pool — blocking enumeration syscalls run here). Workers
    /// pop directories from a shared, lock-protected queue and push discovered
    /// subdirectories back continuously; there is no per-level barrier, so one
    /// stuck directory occupies one worker while the rest keep progressing.
    ///
    /// Termination is tracked by `pending` (directories discovered but not yet
    /// completed): starts at 1 (the root); each completion does
    /// `pending += childDirCount; pending -= 1`. When `pending` hits 0 the whole
    /// tree is done. A watchdog force-finishes if progress stalls on an
    /// uninterruptible syscall, so the scan ALWAYS terminates.
    private struct DevIno: Hashable {
        let device: UInt32
        let inode: UInt64
    }

    private final class ScanCoordinator: @unchecked Sendable {
        private let cond = NSCondition()

        // Shared mutable state — guarded by `cond`.
        private var queue: [Int32] = []
        private var pending = 1            // the root
        private var cancelled = false
        private var finished = false       // continuation resumed (single-resume guard)
        private var activeWorkers = 0      // workers currently inside a directory
        /// Workers authorized to attach an enumeration result. The watchdog may
        /// only publish the tree when this is zero, otherwise SwiftUI could receive
        /// a tree while a late worker is mutating it.
        private var commitsInProgress = 0
        private var seenInodes = Set<UInt64>()
        private var hardlinkRecords: [TreeArena.HardlinkRecord] = []
        private var progress: ScanProgress

        // Watchdog stall detection (guarded by `cond`).
        private var lastDirsScanned = 0
        private var lastAdvanceAt = DispatchTime.now()

        // Immutable config.
        private let arena: TreeArena
        private let rootNode: FileNode
        private let allowedDevices: Set<UInt32>
        private let cacheMap: [String: FileNode]?
        private let volumeUsed: Int64
        private let isVolumeRoot: Bool
        private let scanStartEventID: UInt64
        private let persistURL: URL?
        private let onProgress: @Sendable (ScanProgress) -> Void
        private let workerCount: Int

        // Progress throttling (guarded by `cond`).
        private var lastReport = DispatchTime.now()
        private static let progressIntervalNanos: UInt64 = 250_000_000  // 250 ms
        private static let stallTimeoutSeconds: Double = 60

        private var continuation: CheckedContinuation<FileNode, Error>?
        private var watchdog: DispatchSourceTimer?

        init(arena: TreeArena, rootNode: FileNode, allowedDevices: Set<UInt32>,
             cacheMap: [String: FileNode]?,
             volumeUsed: Int64, isVolumeRoot: Bool,
             scanStartEventID: UInt64, persistURL: URL?,
             progress: ScanProgress,
             onProgress: @escaping @Sendable (ScanProgress) -> Void) {
            self.arena = arena
            self.rootNode = rootNode
            self.allowedDevices = allowedDevices
            self.cacheMap = cacheMap
            self.volumeUsed = volumeUsed
            self.isVolumeRoot = isVolumeRoot
            self.scanStartEventID = scanStartEventID
            self.persistURL = persistURL
            self.onProgress = onProgress
            self.progress = progress
            self.queue = [0]
            self.queue.reserveCapacity(65536)
            if let override = ProcessInfo.processInfo.environment["SO_SCAN_WORKERS"],
               let n = Int(override), n > 0 {
                self.workerCount = n
            } else {
                // getattrlistbulk dominates the scan (~71% of single-thread time).
                // Some parallelism hides per-read SSD latency, but oversubscribing
                // this sustained, user-initiated work competes with SwiftUI and makes
                // the window appear hung. One worker per active core (capped at 12)
                // keeps interaction responsive while still parallelizing metadata I/O.
                // Override with SO_SCAN_WORKERS.
                let cores = ProcessInfo.processInfo.activeProcessorCount
                self.workerCount = min(max(cores, 4), 8)
            }
        }

        // MARK: Lifecycle

        func start(continuation cont: CheckedContinuation<FileNode, Error>) {
            cond.lock()
            continuation = cont
            // If cancellation already fired before we stored the continuation,
            // resume immediately.
            if cancelled {
                cond.unlock()
                resumeThrowing(CancellationError())
                return
            }
            cond.unlock()

            startWatchdog()
            for _ in 0 ..< workerCount {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.workerLoop()
                }
            }
        }

        func cancel() {
            cond.lock()
            cancelled = true
            cond.broadcast()
            cond.unlock()
        }

        // MARK: Worker loop

        private func workerLoop() {
            // One reusable buffer set, path buffer, and DirResult per worker.
            let scratch = BulkScratch()
            var result = DirResult()
            var pathBuf: [UInt8] = []
            pathBuf.reserveCapacity(1024)
            var indexScratch: [Int32] = []
            indexScratch.reserveCapacity(64)
            while true {
                cond.lock()
                // Wait for work, cancellation, or completion.
                while queue.isEmpty, pending > 0, !cancelled, !finished {
                    cond.wait()
                }
                if cancelled {
                    cond.unlock()
                    resumeThrowing(CancellationError())
                    return
                }
                if finished {
                    cond.unlock()
                    return
                }
                if queue.isEmpty {
                    cond.unlock()
                    maybeFinishNormally()
                    return
                }
                let nodeIdx = queue.removeLast()
                arena.writeCPath(at: nodeIdx, into: &pathBuf, indexScratch: &indexScratch)
                activeWorkers += 1
                cond.unlock()

                enumerate(nodeIdx: nodeIdx, pathBuf: &pathBuf, scratch: scratch, result: &result)

                cond.lock()
                if cancelled {
                    activeWorkers -= 1
                    cond.broadcast()
                    cond.unlock()
                    resumeThrowing(CancellationError())
                    return
                }
                if finished {
                    activeWorkers -= 1
                    cond.unlock()
                    return
                }
                let progressToEmit = merge(result, parentIdx: nodeIdx, pathBuf: pathBuf)
                let shouldRelieve = (progress.dirsScanned & 0x3FFF) == 0
                activeWorkers -= 1
                cond.unlock()
                if shouldRelieve {
                    malloc_zone_pressure_relief(nil, 1 << 30)
                }
                if let progressToEmit { onProgress(progressToEmit) }
            }
        }

        private func enumerate(nodeIdx: Int32, pathBuf: inout [UInt8], scratch: BulkScratch, result: inout DirResult) {
            // Fast check for "/", "/System", "/Mobile Documents", "/Library/CloudStorage"
            // without allocating a String unless needed.
            let len = max(0, pathBuf.count - 1) // exclude NUL
            let isRootOrSys = (len == 1 && pathBuf[0] == UInt8(ascii: "/"))
                || (len == 7 && pathBuf.starts(with: "/System".utf8))
            let isCloud = pathBuf.withUnsafeBufferPointer { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                let s = UnsafePointer<CChar>(OpaquePointer(base))
                return strstr(s, "/Mobile Documents") != nil || strstr(s, "/Library/CloudStorage") != nil
            }
            if BulkDirScanner.seamsActive || isCloud {
                let path = String(decoding: pathBuf.dropLast(), as: UTF8.self)
                guard let entries = BulkDirScanner.workerEntries(atPath: path, scratch: scratch) else {
                    result.reset()
                    return
                }
                FileScanner.buildResult(forEntries: entries, parentPath: path,
                                        allowedDevices: allowedDevices, cacheMap: cacheMap, into: &result)
                return
            }
            let parentPath = (isRootOrSys || cacheMap != nil) ? String(decoding: pathBuf.dropLast(), as: UTF8.self) : "/_"
            pathBuf.withUnsafeBufferPointer { raw in
                let cPath = UnsafePointer<CChar>(OpaquePointer(raw.baseAddress!))
                BulkDirScanner.withRawBREntries(atCPath: cPath, scratch: scratch) { buf in
                    FileScanner.buildResult(forBREntries: buf, parentPath: parentPath,
                                            allowedDevices: allowedDevices, cacheMap: cacheMap, into: &result)
                }
            }
        }

        private func merge(_ result: DirResult, parentIdx: Int32, pathBuf: [UInt8]) -> ScanProgress? {
            let flushed = FileScanner.flushResult(result, into: arena, parentIdx: parentIdx)

            queue.append(contentsOf: flushed.subdirs)
            pending += flushed.subdirs.count
            pending -= 1

            progress.filesScanned += result.fileCount
            progress.bytesFound += result.bytes
            progress.dirsScanned += 1
            progress.dirsDiscovered += flushed.subdirs.count

            // Hard-link dedup against the shared set (under the lock).
            for candidate in flushed.hardlinks {
                let key = (UInt64(candidate.device & 0xFFFF) << 48) | (candidate.inode & 0x0000_FFFF_FFFF_FFFF)
                let rawSize = arena.size(at: candidate.nodeIndex)
                hardlinkRecords.append(TreeArena.HardlinkRecord(nodeIdx: candidate.nodeIndex, devIno: key, rawSize: rawSize))
                if !seenInodes.insert(key).inserted {
                    progress.bytesFound -= rawSize
                    arena.overrideSize(at: candidate.nodeIndex, 0)
                }
            }

            // Wake workers: signal one when a single subdir was added, broadcast on fan-out or completion.
            if pending == 0 || flushed.subdirs.count > 1 {
                cond.broadcast()
            } else if flushed.subdirs.count == 1 {
                cond.signal()
            }

            // Throttled progress emission — only decode currentPath String every 250ms.
            let now = DispatchTime.now()
            if now.uptimeNanoseconds &- lastReport.uptimeNanoseconds >= Self.progressIntervalNanos {
                lastReport = now
                progress.currentPath = String(decoding: pathBuf.dropLast(), as: UTF8.self)
                return progress
            }
            return nil
        }

        // MARK: Completion

        /// Normal completion: pending hit 0. Finalize and resume once.
        private func maybeFinishNormally() {
            cond.lock()
            // Wake any siblings still parked in their wait loop so they exit.
            cond.broadcast()
            if finished || cancelled {
                cond.unlock()
                if cancelled { resumeThrowing(CancellationError()) }
                return
            }
            finished = true
            cond.unlock()
            finalizeAndResume()
        }

        /// Finalize the tree and resume the continuation with the root node.
        /// Runs exactly once (guarded by `finished`).
        private func finalizeAndResume() {
            claimWatchdog()?.cancel()

            // Size cross-mounted volumes (Simulator runtimes, disk images, …) from
            // the mount table before re-aggregating, so their bytes flow up into
            // ancestor totals and out of the opaque "Hidden Space" wedge.
            FileScanner.attachCrossMounts(to: rootNode, rootPath: rootNode.url.path)
            rootNode.recomputeDirectorySizes()
            if let persistURL, (arena.count >= 1000 || FileScanner._enableIndexForTesting), !cancelled {
                arena.savePersisted(to: persistURL, fsEventID: scanStartEventID, hardlinks: hardlinkRecords)
            }
            FileScanner.attachHiddenSpace(to: rootNode, volumeUsed: volumeUsed, isVolumeRoot: isVolumeRoot)

            cond.lock()
            progress.dirsScanned = progress.dirsDiscovered
            progress.isComplete = true
            let snapshot = progress
            let cont = continuation
            continuation = nil
            cond.unlock()

            onProgress(snapshot)
            cont?.resume(returning: rootNode)
        }

        private func resumeThrowing(_ error: Error) {
            claimWatchdog()?.cancel()
            cond.lock()
            let cont = continuation
            continuation = nil
            cond.unlock()
            cont?.resume(throwing: error)
        }

        // MARK: Watchdog

        /// Guarantees termination even if a worker is stuck in an uninterruptible
        /// syscall. If progress hasn't advanced for ~60s while the queue is empty
        /// (all remaining pending dirs are stuck in-flight), force completion with
        /// whatever has been scanned and abandon the stuck worker threads.
        private func startWatchdog() {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + 5, repeating: 5)
            timer.setEventHandler { [weak self] in self?.watchdogTick() }
            cond.lock()
            watchdog = timer
            cond.unlock()
            timer.resume()
        }

        /// Atomically take ownership of the watchdog timer, clearing the shared field
        /// so exactly one caller ever cancels it. `resumeThrowing` races between up to
        /// `workerCount` threads (any worker that observes cancellation calls it), so
        /// an unguarded `watchdog?.cancel(); watchdog = nil` was a genuine data race on
        /// a strong reference — two workers could double-release the timer. The
        /// returned timer is cancelled by the caller *outside* the lock, so we never
        /// call out to libdispatch while holding `cond`.
        private func claimWatchdog() -> DispatchSourceTimer? {
            cond.lock()
            defer { cond.unlock() }
            let timer = watchdog
            watchdog = nil
            return timer
        }

        private func watchdogTick() {
            cond.lock()

            if finished || cancelled {
                cond.unlock()
                if cancelled { resumeThrowing(CancellationError()) }
                return
            }

            // Progress advanced since last tick → reset the stall clock.
            if progress.dirsScanned != lastDirsScanned {
                lastDirsScanned = progress.dirsScanned
                lastAdvanceAt = DispatchTime.now()
                cond.unlock()
                return
            }

            // No advance. Only force-finish if there is no queued work left to do —
            // i.e. the remaining `pending` dirs are all stuck in-flight in workers.
            let stalledNanos = DispatchTime.now().uptimeNanoseconds &- lastAdvanceAt.uptimeNanoseconds
            let stalled = Double(stalledNanos) / 1_000_000_000 >= Self.stallTimeoutSeconds
            guard stalled, pending > 0, queue.isEmpty, commitsInProgress == 0 else {
                cond.unlock()
                return
            }

            finished = true
            cond.broadcast()   // release idle workers (stuck ones are abandoned)
            cond.unlock()
            finalizeAndResume()
        }
    }

    // MARK: Device boundaries

    /// The devices a scan may traverse: the root's own device, plus — when scanning
    /// "/" — the data volume's device, because firmlinks (/Users, /Applications, …)
    /// legitimately cross onto it.
    private static func allowedDevices(forRoot rootPath: String) -> Set<UInt32> {
        var devices = Set<UInt32>()
        var sb = Darwin.stat()
        if Darwin.lstat(rootPath, &sb) == 0 {
            devices.insert(UInt32(bitPattern: sb.st_dev))
        }
        if rootPath == "/" {
            var dataSB = Darwin.stat()
            if Darwin.lstat("/System/Volumes/Data", &dataSB) == 0 {
                devices.insert(UInt32(bitPattern: dataSB.st_dev))
            }
        }
        return devices
    }

    // MARK: Hidden space

    /// Bytes the scan could not observe (APFS local snapshots, purgeable space,
    /// protected files). Shown as a dimmed, non-deletable wedge so the chart total
    /// matches what the Finder reports for the volume.
    private static func attachHiddenSpace(to root: FileNode, volumeUsed: Int64, isVolumeRoot: Bool) {
        guard isVolumeRoot, volumeUsed > 0 else { return }
        let crossVolumeBytes = totalCrossVolumeBytes(root)
        let scannedOnVolume = max(0, root.size - crossVolumeBytes)
        let hidden = volumeUsed - scannedOnVolume
        guard hidden > hiddenSpaceThreshold else { return }
        if let arena = root.arena {
            _ = arena.appendStringNode(parent: root.arenaIndex, name: "Hidden Space",
                                       isDirectory: false, size: hidden, kind: .hiddenSpace, modTime: 0)
            arena.overrideSize(at: root.arenaIndex, arena.size(at: root.arenaIndex) + hidden)
            return
        }
        let node = FileNode(url: root.url, name: "Hidden Space",
                            isDirectory: false, size: hidden, kind: .hiddenSpace)
        root.setChildren(root.children + [node])
        root.overrideSize(root.size + hidden)
    }

    private static func totalCrossVolumeBytes(_ root: FileNode) -> Int64 {
        if let arena = root.arena {
            var total: Int64 = 0
            for i in 0 ..< arena.count {
                let idx = Int32(i)
                if !arena.isDeleted(at: idx), arena.kind(at: idx) == .crossVolume {
                    total += arena.size(at: idx)
                }
            }
            return total
        }
        var total: Int64 = 0
        var stack: [FileNode] = [root]
        while let node = stack.popLast() {
            if node.kind == .crossVolume { total += node.size; continue }
            stack.append(contentsOf: node.children)
        }
        return total
    }

    // MARK: Volume used bytes

    private static func volumeUsedBytes(for url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]
        guard let vals = try? url.resourceValues(forKeys: keys),
              let total = vals.volumeTotalCapacity,
              let available = vals.volumeAvailableCapacity else { return 0 }
        return max(0, Int64(total) - Int64(available))
    }

    // MARK: Cross-mounted volumes

    /// Map of mount-point path → used bytes for every separate volume mounted
    /// strictly inside `rootPath` (Simulator runtimes, disk images, …), read from
    /// the kernel mount table. Excludes the scan's own volume and the hazardous
    /// system mount trees we never surface. Source of truth for cross-mount sizes:
    /// `getattrlistbulk` reports a mount point with its PARENT's device, so the
    /// boundary can't be detected from directory listings — the mount table can.
    private static func crossMounts(under rootPath: String) -> [String: Int64] {
        var out: [String: Int64] = [:]
        var buf: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buf, MNT_NOWAIT)
        guard count > 0, let mnts = buf else { return out }
        // Prefix that a child mount path must start with ("/" stays "/").
        let prefix = rootPath == "/" ? "/" : (rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
        for i in 0 ..< Int(count) {
            let m = mnts[i]
            let mountPath = withUnsafeBytes(of: m.f_mntonname) { raw -> String in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
            guard mountPath.hasPrefix(prefix), mountPath != rootPath else { continue }
            if skippedPaths.contains(where: { mountPath == $0 || mountPath.hasPrefix($0 + "/") }) { continue }
            let used = (Int64(m.f_blocks) - Int64(m.f_bfree)) * Int64(m.f_bsize)
            out[mountPath] = max(0, used)
        }
        return out
    }

    /// Find each cross-mounted volume's (empty) placeholder node in the tree and
    /// reclassify it as a sized `.crossVolume` boundary, so the space shows up
    /// instead of vanishing into "Hidden Space". Must run BEFORE size
    /// re-aggregation so the sizes flow up into ancestor totals.
    private static func attachCrossMounts(to root: FileNode, rootPath: String) {
        let mounts = crossMounts(under: rootPath)
        guard !mounts.isEmpty else { return }
        let prefix = rootPath == "/" ? "/" : (rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
        if let arena = root.arena {
            for (mountPath, used) in mounts {
                let relative = String(mountPath.dropFirst(prefix.count))
                let components = relative.split(separator: "/").map(String.init)
                guard !components.isEmpty else { continue }
                var idx: Int32? = root.arenaIndex
                for name in components {
                    guard let cur = idx else { break }
                    idx = arena.findChild(named: name, under: cur)
                }
                if let targetIdx = idx {
                    arena.reclassifyAsCrossVolume(at: targetIdx, size: used)
                }
            }
            return
        }
        for (mountPath, used) in mounts {
            let relative = String(mountPath.dropFirst(prefix.count))
            let components = relative.split(separator: "/").map(String.init)
            guard !components.isEmpty else { continue }
            var node: FileNode? = root
            for name in components {
                node = node?.children.first { $0.name == name }
                if node == nil { break }
            }
            node?.reclassifyAsCrossVolume(size: used)
        }
    }

    // MARK: - FSEvents + Persisted mmap Index (warm scans)

    static func hasPersistedIndex(for url: URL) -> Bool {
        guard let indexURL = indexFileURL(for: url.path) else { return false }
        return FileManager.default.fileExists(atPath: indexURL.path)
    }

    static func indexFileURL(for rootPath: String) -> URL? {
        let env = ProcessInfo.processInfo.environment
        if env["SO_NO_INDEX"] == "1" || BulkDirScanner.seamsActive { return nil }
        if !_enableIndexForTesting {
            if rootPath.hasPrefix("/var/folders") || rootPath.hasPrefix("/private/var/folders")
                || rootPath.hasPrefix("/tmp") || rootPath.hasPrefix("/private/tmp") {
                return nil
            }
        }
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let digest = SHA256.hash(data: Data(rootPath.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return caches.appendingPathComponent("Tessera/index-\(hex).tessera")
    }

    private final class FSEventsCollector: @unchecked Sendable {
        let sem = DispatchSemaphore(value: 0)
        var changedDirs: [(path: String, recursive: Bool)] = []
        var aborted = false
        var done = false
        let rootPath: String
        init(rootPath: String) { self.rootPath = rootPath }
    }

    private static func queryFSEventsChangedDirs(rootPath: String, since eventID: UInt64) -> [(path: String, recursive: Bool)]? {
        guard eventID != 0 else { return nil }
        let collector = FSEventsCollector(rootPath: rootPath)
        let retained = Unmanaged.passRetained(collector)
        var ctx = FSEventStreamContext(
            version: 0,
            info: retained.toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info else { return }
            let col = Unmanaged<FSEventsCollector>.fromOpaque(info).takeUnretainedValue()
            if col.done || col.aborted { return }
            let paths = unsafeBitCast(eventPaths, to: NSArray.self)
            for i in 0 ..< numEvents {
                let flags = eventFlags[i]
                if (flags & UInt32(kFSEventStreamEventFlagHistoryDone)) != 0 {
                    col.done = true
                    col.sem.signal()
                    return
                }
                if (flags & UInt32(kFSEventStreamEventFlagKernelDropped)) != 0
                    || (flags & UInt32(kFSEventStreamEventFlagUserDropped)) != 0
                    || (flags & UInt32(kFSEventStreamEventFlagEventIdsWrapped)) != 0
                    || (flags & UInt32(kFSEventStreamEventFlagRootChanged)) != 0
                    || (flags & UInt32(kFSEventStreamEventFlagMount)) != 0
                    || (flags & UInt32(kFSEventStreamEventFlagUnmount)) != 0 {
                    col.aborted = true
                    col.sem.signal()
                    return
                }
                if let p = paths[i] as? String {
                    let recursive = (flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs)) != 0
                    if recursive && p == col.rootPath {
                        col.aborted = true
                        col.sem.signal()
                        return
                    }
                    col.changedDirs.append((p, recursive))
                    if col.changedDirs.count > 3000 {
                        col.aborted = true
                        col.sem.signal()
                        return
                    }
                }
            }
        }

        guard let stream = FSEventStreamCreate(
            nil, callback, &ctx, [rootPath] as CFArray,
            eventID, 0.0,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        ) else {
            retained.release()
            return nil
        }

        let q = DispatchQueue(label: "com.tessera.fsevents")
        FSEventStreamSetDispatchQueue(stream, q)
        if !FSEventStreamStart(stream) {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            retained.release()
            return nil
        }

        let timedOut = collector.sem.wait(timeout: .now() + 2.0) == .timedOut
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        retained.release()

        guard !timedOut, collector.done, !collector.aborted else { return nil }
        return collector.changedDirs
    }

    private static func tryWarmFSEventsScan(
        url: URL,
        rootPath: String,
        allowedDevices: Set<UInt32>,
        volumeUsed: Int64,
        isVolumeRoot: Bool,
        onProgress: @Sendable @escaping (ScanProgress) -> Void
    ) -> FileNode? {
        guard let indexURL = indexFileURL(for: rootPath) else { return nil }
        var savedEventID: UInt64 = 0
        var oldHardlinks: [TreeArena.HardlinkRecord] = []
        guard let arena = TreeArena(persistedFile: indexURL, rootURL: url,
                                    expectedEventID: &savedEventID,
                                    hardlinksOut: &oldHardlinks) else {
            return nil
        }
        let canonicalRoot: String = rootPath.withCString { cPath in
            guard let resolved = realpath(cPath, nil) else { return rootPath }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let nextEventID = FSEventsGetCurrentEventId()
        guard let rawChanged = queryFSEventsChangedDirs(rootPath: canonicalRoot, since: savedEventID) else {
            return nil
        }

        // Deduplicate and merge recursive flags per normalized directory path.
        var dirFlags: [String: Bool] = [:]
        for (raw, recursive) in rawChanged {
            let p = raw.count > 1 && raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            if p.contains("/Caches/Tessera") { continue }
            dirFlags[p] = (dirFlags[p] ?? false) || recursive
        }
        let changedDirs = dirFlags
            .map { (path: $0.key, recursive: $0.value) }
            .sorted { $0.path.count < $1.path.count }
        let dirtyPathSet = Set(dirFlags.keys)

        let prefix = canonicalRoot == "/" ? "/" : (canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/")
        let scratch = BulkScratch()
        var result = DirResult()
        var newHardlinks: [TreeArena.HardlinkRecord] = []
        var alreadyRescanned = Set<Int32>()

        for (dirPath, recursive) in changedDirs {
            if skippedPaths.contains(where: { dirPath == $0 || dirPath.hasPrefix($0 + "/") }) { continue }
            guard let (targetIdx, targetPath, forceRec) = resolveTargetNode(
                atPath: dirPath, rootPath: canonicalRoot, prefix: prefix, recursive: recursive, in: arena
            ) else {
                continue
            }
            if alreadyRescanned.contains(targetIdx) { continue }
            if access(targetPath, F_OK) != 0 {
                if targetIdx != 0 {
                    arena.markSubtreeDeleted(at: targetIdx)
                    arena.removeNode(at: targetIdx)
                }
                continue
            }
            alreadyRescanned.insert(targetIdx)
            rescanSubtree(
                dirIdx: targetIdx, dirPath: targetPath,
                forceRecursive: forceRec, dirtyPaths: dirtyPathSet,
                arena: arena, allowedDevices: allowedDevices,
                scratch: scratch, result: &result, newHardlinks: &newHardlinks
            )
        }

        let rootNode = arena.node(at: 0)
        if !changedDirs.isEmpty {
            // Reconcile hardlinks across surviving old nodes + newly scanned nodes.
            var seenInodes = Set<UInt64>()
            var updatedHardlinks: [TreeArena.HardlinkRecord] = []
            updatedHardlinks.reserveCapacity(oldHardlinks.count + newHardlinks.count)

            for rec in oldHardlinks where !arena.isDeleted(at: rec.nodeIdx) {
                let sz = seenInodes.insert(rec.devIno).inserted ? rec.rawSize : 0
                arena.overrideSize(at: rec.nodeIdx, sz)
                updatedHardlinks.append(rec)
            }
            for rec in newHardlinks where !arena.isDeleted(at: rec.nodeIdx) {
                let sz = seenInodes.insert(rec.devIno).inserted ? rec.rawSize : 0
                arena.overrideSize(at: rec.nodeIdx, sz)
                updatedHardlinks.append(rec)
            }

            attachCrossMounts(to: rootNode, rootPath: rootPath)
            arena.recomputeDirectorySizes()
            arena.savePersisted(to: indexURL, fsEventID: nextEventID, hardlinks: updatedHardlinks)
        } else {
            arena.savePersisted(to: indexURL, fsEventID: nextEventID, hardlinks: oldHardlinks)
        }
        attachHiddenSpace(to: rootNode, volumeUsed: volumeUsed, isVolumeRoot: isVolumeRoot)

        var prog = ScanProgress(currentPath: rootPath)
        prog.bytesFound = rootNode.size
        prog.dirsScanned = 1
        prog.dirsDiscovered = 1
        prog.volumeUsedTotal = isVolumeRoot ? volumeUsed : 0
        prog.isComplete = true
        onProgress(prog)
        return rootNode
    }

    /// Resolve `dirPath` in `arena`, falling back to the nearest existing ancestor
    /// (with `forceRecursive = true`) if an intermediate parent directory isn't in `arena` yet.
    private static func resolveTargetNode(
        atPath dirPath: String, rootPath: String, prefix: String, recursive: Bool, in arena: TreeArena
    ) -> (idx: Int32, path: String, forceRecursive: Bool)? {
        if dirPath == rootPath { return (0, rootPath, recursive) }
        guard dirPath.hasPrefix(prefix) else { return nil }
        let rel = dirPath.dropFirst(prefix.count)
        var cur: Int32 = 0
        var curPath = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
        if curPath.isEmpty { curPath = "" }
        for comp in rel.split(separator: "/") {
            let name = String(comp)
            guard let next = arena.findChild(named: name, under: cur) else {
                // Ancestor exists at (cur, curPath); force recursive rescan from it.
                let resolvedPath = curPath.isEmpty ? "/" : curPath
                return (cur, resolvedPath, true)
            }
            cur = next
            curPath += "/" + name
        }
        return (cur, dirPath, recursive)
    }

    private static func rescanSubtree(
        dirIdx: Int32,
        dirPath: String,
        forceRecursive: Bool,
        dirtyPaths: Set<String>,
        arena: TreeArena,
        allowedDevices: Set<UInt32>,
        scratch: BulkScratch,
        result: inout DirResult,
        newHardlinks: inout [TreeArena.HardlinkRecord]
    ) {
        var stack: [(idx: Int32, path: String, recursive: Bool)] = [(dirIdx, dirPath, forceRecursive)]
        while let (curIdx, curPath, curRecursive) = stack.popLast() {
            var existingDirs: [String: Int32] = [:]
            var oldChildren: [Int32] = []
            var c = arena.firstChildIdx(at: curIdx)
            while c >= 0 {
                if !arena.isDeleted(at: c) {
                    if arena.isDirectory(at: c), !arena.isSynthetic(at: c) {
                        existingDirs[arena.name(at: c)] = c
                    } else if !arena.isSynthetic(at: c) {
                        arena.markNodeDeleted(at: c)
                    }
                    oldChildren.append(c)
                }
                c = arena.nextSiblingIdx(at: c)
            }
            arena.clearChildren(of: curIdx)

            if BulkDirScanner.isHangProne(curPath) {
                guard let entries = BulkDirScanner.workerEntries(atPath: curPath, scratch: scratch) else {
                    for old in oldChildren { arena.markSubtreeDeleted(at: old) }
                    continue
                }
                buildResult(forEntries: entries, parentPath: curPath, allowedDevices: allowedDevices, into: &result)
            } else {
                BulkDirScanner.withRawBREntries(atPath: curPath, scratch: scratch) { buf in
                    buildResult(forBREntries: buf, parentPath: curPath, allowedDevices: allowedDevices, into: &result)
                }
            }

            var relinkedSet = Set<Int32>()
            let curHasSlash = curPath.hasSuffix("/")
            var createdIndices: [Int32] = []
            createdIndices.reserveCapacity(result.entries.count)

            result.nameBytes.withUnsafeBufferPointer { nameBuf in
                let base = nameBuf.baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!
                for entry in result.entries {
                    if entry.isDirectory && entry.shouldDescend {
                        let nameStr = String(decoding: UnsafeBufferPointer(start: base + entry.nameOffset, count: entry.nameLength), as: UTF8.self)
                        let childPath = curHasSlash ? curPath + nameStr : curPath + "/" + nameStr
                        if !curRecursive,
                           !dirtyPaths.contains(childPath),
                           let oldIdx = existingDirs[nameStr],
                           arena.modTime(at: oldIdx) != 0,
                           arena.modTime(at: oldIdx) == entry.modTime,
                           arena.kind(at: oldIdx) == entry.kind {
                            arena.relinkChild(oldIdx, under: curIdx)
                            relinkedSet.insert(oldIdx)
                            createdIndices.append(oldIdx)
                            continue
                        }
                        let newIdx = arena.appendNode(
                            parent: curIdx, namePtr: base + entry.nameOffset, nameLen: entry.nameLength,
                            isDirectory: true, size: 0, kind: entry.kind, modTime: entry.modTime
                        )
                        createdIndices.append(newIdx)
                        stack.append((newIdx, childPath, curRecursive))
                    } else {
                        let newIdx = arena.appendNode(
                            parent: curIdx, namePtr: base + entry.nameOffset, nameLen: entry.nameLength,
                            isDirectory: entry.isDirectory, size: entry.size, kind: entry.kind, modTime: entry.modTime
                        )
                        createdIndices.append(newIdx)
                    }
                }
            }

            // Any old child directories that were NOT relinked are now dead; mark their subtrees deleted
            // so stale hardlinks inside them are excluded during reconciliation.
            for (_, oldDirIdx) in existingDirs where !relinkedSet.contains(oldDirIdx) {
                arena.markSubtreeDeleted(at: oldDirIdx)
            }

            for ref in result.hardlinks {
                let nodeIdx = createdIndices[ref.childOffset]
                let key = (UInt64(ref.device & 0xFFFF) << 48) | (ref.inode & 0x0000_FFFF_FFFF_FFFF)
                newHardlinks.append(TreeArena.HardlinkRecord(
                    nodeIdx: nodeIdx, devIno: key, rawSize: arena.size(at: nodeIdx)
                ))
            }
        }
    }
}
