import Foundation

// MARK: - Entry info

struct EntryInfo {
    var name: String
    var type: EntryType
    var inode: UInt64
    var device: UInt32
    var linkCount: UInt32
    var allocatedSize: Int64
    var flags: UInt32
    /// Directory modification time (tv_sec). Bumps when entries are added/removed/
    /// renamed — the version signal for incremental re-scan.
    var modTime: Int64 = 0

    /// SF_DATALESS (0x40000000): the item is online-only / not materialized.
    /// For files this means ~0 local disk; for directories it means descending
    /// would force a slow provider round-trip.
    var isDataless: Bool { (flags & 0x40000000) != 0 }

    enum EntryType { case file, directory, symlink, other }
}

// MARK: - Package extensions

private let packageExtensions: Set<String> = [
    "app", "bundle", "framework", "plugin", "kext",
    "docx", "xlsx", "pptx", "pages", "numbers", "key",
    "pkg", "xpc", "qlgenerator", "prefpane", "mdimporter",
    "driver", "dext", "systemextension", "appex",
]

// MARK: - BulkScratch

/// Per-thread reusable buffers for one directory enumeration. Allocated once and
/// reused across every directory a thread visits, so the scan stops paying a
/// fresh ~MB allocation (and the page faults that come with touching cold pages)
/// for each of a million directories. One instance per worker; never shared
/// between threads concurrently.
final class BulkScratch {
    /// Initial per-worker entry buffer capacity; `br_scan_directory_all` grows
    /// dynamically on heap only for rare directories with more entries.
    static let entryCapacity = 1024
    /// Kernel listing buffer for getattrlistbulk. 64 KB fits ~750+ entries per syscall.
    static let readBufferBytes = 64 * 1024

    let entryBuffer: UnsafeMutableBufferPointer<BREntry>
    let readBuffer: UnsafeMutableRawPointer

    init() {
        entryBuffer = UnsafeMutableBufferPointer<BREntry>.allocate(capacity: BulkScratch.entryCapacity)
        readBuffer = UnsafeMutableRawPointer.allocate(byteCount: BulkScratch.readBufferBytes, alignment: 16)
    }

    deinit {
        entryBuffer.deallocate()
        readBuffer.deallocate()
    }
}

/// Small thread-safe pool of `BulkScratch` instances for the cloud/deadline path
/// so scanning Mobile Documents / CloudStorage never allocates a fresh scratch
/// buffer per directory.
private enum ScratchPool {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var pool: [BulkScratch] = []

    static func withScratch<T>(_ body: (BulkScratch) -> T) -> T {
        let scratch: BulkScratch
        lock.lock()
        if let s = pool.popLast() {
            scratch = s
        } else {
            scratch = BulkScratch()
        }
        lock.unlock()

        defer {
            lock.lock()
            if pool.count < 16 { pool.append(scratch) }
            lock.unlock()
        }
        return body(scratch)
    }
}

// MARK: - BulkDirScanner

enum BulkDirScanner {

    // MARK: - Test seams (test-only)
    //
    // Read through a lock. These seams exist to exercise the timeout path, which
    // deliberately ABANDONS a sacrificial enumeration thread — that thread outlives
    // the test and keeps reading these globals after the test's `defer` clears them,
    // so an unsynchronized `nonisolated(unsafe)` read/write here is a genuine data
    // race (TSan flags it). The lock is uncontended in production (nothing ever sets
    // these) and costs ~20ns per directory, far below the enumeration syscall it
    // guards. They must not be touched by production code.
    private static let seamLock = NSLock()

    /// When set, `entries(atPath:)` sleeps for `seconds` if the path ends with
    /// `pathSuffix` — used to exercise the timeout/sacrificial-thread path.
    nonisolated(unsafe) private static var _testDelayStorage: (pathSuffix: String, seconds: Double)?
    static var _testDelay: (pathSuffix: String, seconds: Double)? {
        get { seamLock.lock(); defer { seamLock.unlock() }; return _testDelayStorage }
        set { seamLock.lock(); _testDelayStorage = newValue; seamLock.unlock() }
    }

    /// When set, `timedEntries` uses this timeout instead of its default.
    nonisolated(unsafe) private static var _timeoutSecondsOverrideStorage: Double?
    static var _timeoutSecondsOverride: Double? {
        get { seamLock.lock(); defer { seamLock.unlock() }; return _timeoutSecondsOverrideStorage }
        set { seamLock.lock(); _timeoutSecondsOverrideStorage = newValue; seamLock.unlock() }
    }

    /// When set, any entry whose `name` ends with this suffix is treated as
    /// dataless (SF_DATALESS bit forced on) — lets the cloud/dataless logic be
    /// tested without a real iCloud/FileProvider mount. Applied in
    /// `entries(atPath:)` after the listing is built, so both the C bridge and
    /// the FileManager fallback honor it.
    nonisolated(unsafe) static var _testDatalessSuffix: String? = nil

    /// Holds the syscall result across the sacrificial-thread / waiter boundary.
    /// The DispatchSemaphore signal/wait pair establishes the happens-before, but
    /// the lock keeps it free of data-race diagnostics and safe if abandoned.
    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [EntryInfo]?
        var value: [EntryInfo]? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    /// Directories under a cloud-sync provider are the *only* ones whose
    /// `getattrlistbulk` can block uninterruptibly in the kernel — iCloud Drive
    /// ("Mobile Documents") and third-party FileProvider services mounted under
    /// "~/Library/CloudStorage". Local APFS directories never hang (and other
    /// devices are excluded by the scanner's mount-boundary gate), so they must
    /// not pay for the sacrificial-thread guard — that overhead, multiplied over
    /// millions of directories, is what made full-disk scans crawl.
    static func isHangProne(_ path: String) -> Bool {
        path.contains("/Mobile Documents") || path.contains("/Library/CloudStorage")
    }

    /// Enumerate a directory, guarding only the directories that can actually
    /// hang. Local directories are read directly on the calling worker (fast,
    /// zero dispatch). Cloud/FileProvider directories go through a sacrificial
    /// thread with a hard deadline: the syscall runs on one GCD worker while a
    /// second waits on it with a timeout and abandons it if it never returns.
    ///
    /// Returns nil only when a guarded directory blows its deadline (caller skips
    /// it). Crucially there is no per-directory Swift `Task`/timer: an uncancelled
    /// timer per directory accumulates into hundreds of thousands of live timers
    /// on a large scan and throttles the whole concurrency runtime.
    static func timedEntries(atPath path: String, timeoutSeconds: Double = 5) async -> [EntryInfo]? {
        // Fast path: local directory, read inline. Test seams force the guarded
        // path so the timeout/abandon logic stays exercised by the suite.
        if _testDelay == nil, _timeoutSecondsOverride == nil, !isHangProne(path) {
            return entries(atPath: path)
        }

        let timeout = _timeoutSecondsOverride ?? timeoutSeconds
        return await withCheckedContinuation { (cont: CheckedContinuation<[EntryInfo]?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(returning: entriesWithDeadline(atPath: path, timeoutSeconds: timeout))
            }
        }
    }

    /// Whether the test seams are active. When they are, EVERY directory must go
    /// through the deadline path so the timeout/abandon logic stays exercised (and
    /// the `_testDelay`/`_timeoutSecondsOverride` semantics tests 10 & 11 rely on
    /// keep working).
    static var seamsActive: Bool { _testDelay != nil || _timeoutSecondsOverride != nil }

    /// Worker-thread enumeration of a directory. Reads inline (fast, zero
    /// dispatch) for local directories; for hang-prone cloud/FileProvider
    /// directories — or whenever a test seam is active — it goes through a hard
    /// deadline and returns nil if the directory blows it (caller skips it).
    ///
    /// MUST be called from a dedicated worker thread, never the Swift cooperative
    /// pool: the deadline path blocks the calling thread while it waits.
    static func workerEntries(atPath path: String, scratch: BulkScratch) -> [EntryInfo]? {
        if seamsActive {
            let timeout = _timeoutSecondsOverride ?? (isHangProne(path) ? 1 : 5)
            return entriesWithDeadline(atPath: path, timeoutSeconds: timeout)
        }
        if isHangProne(path) {
            // Cloud/FileProvider dir: run on a sacrificial thread with its own
            // pooled buffers.
            return entriesWithDeadline(atPath: path, timeoutSeconds: 1)
        }
        return entries(atPath: path, scratch: scratch)
    }

    /// Synchronous, worker-thread-callable enumeration with a hard deadline.
    /// Runs `entries(atPath:)` on a sacrificial GCD worker and waits on a
    /// semaphore: on timeout it returns nil and ABANDONS the helper (the hung
    /// syscall keeps running on its own thread but never blocks the caller).
    ///
    /// Must NOT be called from the Swift cooperative pool — the wait blocks the
    /// calling thread, so callers are the scanner's dedicated worker threads (or
    /// `timedEntries`, which hops onto a global queue first).
    static func entriesWithDeadline(atPath path: String, timeoutSeconds: Double) -> [EntryInfo]? {
        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox()
        DispatchQueue.global(qos: .userInitiated).async {
            box.value = ScratchPool.withScratch { entries(atPath: path, scratch: $0) }
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            return nil           // abandon the hung worker
        }
        return box.value
    }

    /// Zero-allocation package extension check (avoids `NSString` bridging on
    /// every directory entry).
    static func isPackageName(_ name: String) -> Bool {
        let utf8 = name.utf8
        guard let dot = utf8.lastIndex(of: UInt8(ascii: ".")) else { return false }
        let afterDot = utf8.index(after: dot)
        guard afterDot < utf8.endIndex else { return false }
        let extLen = utf8.distance(from: afterDot, to: utf8.endIndex)
        guard extLen >= 3 && extLen <= 15 else { return false }
        let ext = String(decoding: utf8[afterDot...], as: UTF8.self)
        // Fast ASCII lowercase only when needed
        for b in ext.utf8 where b >= 65 && b <= 90 {
            return packageExtensions.contains(ext.lowercased())
        }
        return packageExtensions.contains(ext)
    }

    /// Convenience for callers without a reusable scratch (tests, the cloud
    /// deadline path). Reuses a pooled scratch buffer.
    static func entries(atPath path: String) -> [EntryInfo] {
        ScratchPool.withScratch { entries(atPath: path, scratch: $0) }
    }

    static func entries(atPath path: String, scratch: BulkScratch) -> [EntryInfo] {
        // Test-only delay hook (see `_testDelay`).
        if let delay = _testDelay, path.hasSuffix(delay.pathSuffix) {
            Thread.sleep(forTimeInterval: delay.seconds)
        }

        let list = rawEntries(atPath: path, scratch: scratch)

        // Test-only dataless hook (see `_testDatalessSuffix`): force the
        // SF_DATALESS bit on any entry whose name matches, so the cloud logic can
        // be exercised without a real online-only mount. Applied uniformly here so
        // both the C bridge and the readdir fallback honor it.
        guard let suffix = _testDatalessSuffix else { return list }
        return list.map { entry in
            guard entry.name.hasSuffix(suffix) else { return entry }
            var e = entry
            e.flags |= 0x40000000   // SF_DATALESS
            return e
        }
    }

    /// Scan `path` into `BRDirBuffer` using `getattrlistbulk` (growing dynamically
    /// for huge directories) and falling back to `opendir`/`readdir`+`fstatat` only
    /// when `getattrlistbulk` fails. Invokes `body` with the raw `BREntry` buffer
    /// (zero `[EntryInfo]` / `String` allocation).
    static func withRawBREntries<T>(atPath path: String, scratch: BulkScratch,
                                    _ body: (UnsafeBufferPointer<BREntry>) -> T) -> T {
        path.withCString { cPath in
            withRawBREntries(atCPath: cPath, scratch: scratch, body)
        }
    }

    static func withRawBREntries<T>(atCPath cPath: UnsafePointer<CChar>, scratch: BulkScratch,
                                    _ body: (UnsafeBufferPointer<BREntry>) -> T) -> T {
        var dirBuf = BRDirBuffer()
        let cEntries = scratch.entryBuffer
        var count = br_scan_directory_all(
            cPath,
            cEntries.baseAddress, Int32(BulkScratch.entryCapacity),
            scratch.readBuffer, Int32(BulkScratch.readBufferBytes),
            &dirBuf
        )
        if count < 0 {
            count = br_scan_directory_fallback(
                cPath,
                cEntries.baseAddress, Int32(BulkScratch.entryCapacity),
                &dirBuf
            )
        }
        defer { br_free_dir_buffer(&dirBuf) }
        guard count > 0, let base = dirBuf.entries else {
            return body(UnsafeBufferPointer(start: nil, count: 0))
        }
        return body(UnsafeBufferPointer(start: base, count: Int(count)))
    }

    private static func rawEntries(atPath path: String, scratch: BulkScratch) -> [EntryInfo] {
        withRawBREntries(atPath: path, scratch: scratch) { buf in
            var out: [EntryInfo] = []
            out.reserveCapacity(buf.count)
            for i in 0 ..< buf.count {
                if let e = swiftEntry(from: buf[i]) {
                    out.append(e)
                }
            }
            return out
        }
    }

    // MARK: - BREntry → EntryInfo

    private static func swiftEntry(from c: BREntry) -> EntryInfo? {
        var c = c
        let name = withUnsafeBytes(of: &c.name) { buf -> String in
            guard let base = buf.baseAddress else { return "" }
            return String(cString: base.assumingMemoryBound(to: CChar.self))
        }
        guard !name.isEmpty else { return nil }

        let entryType: EntryInfo.EntryType
        switch c.type {
        case UInt32(BR_TYPE_DIR): entryType = .directory
        case UInt32(BR_TYPE_LNK): entryType = .symlink
        case UInt32(BR_TYPE_REG): entryType = .file
        default: entryType = .other
        }

        return EntryInfo(
            name: name,
            type: entryType,
            inode: c.inode,
            device: c.devid,
            linkCount: c.nlink,
            allocatedSize: c.alloc_size,
            flags: c.flags,
            modTime: c.mod_time
        )
    }

    // MARK: - Fallback

    private static func fallbackEntries(atPath path: String) -> [EntryInfo] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []

        return names.compactMap { name -> EntryInfo? in
            var sb = Darwin.stat()
            guard Darwin.lstat(path + "/" + name, &sb) == 0 else { return nil }
            let mode = sb.st_mode & S_IFMT

            let entryType: EntryInfo.EntryType
            if mode == S_IFLNK {
                entryType = .symlink
            } else if mode == S_IFDIR {
                entryType = .directory
            } else if mode == S_IFREG {
                entryType = .file
            } else {
                entryType = .other
            }

            return EntryInfo(
                name: name,
                type: entryType,
                inode: UInt64(sb.st_ino),
                device: UInt32(bitPattern: sb.st_dev),
                linkCount: UInt32(sb.st_nlink),
                allocatedSize: Int64(sb.st_blocks) * 512,
                flags: sb.st_flags,
                modTime: Int64(sb.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(sb.st_mtimespec.tv_nsec)
            )
        }
    }
}
