import Foundation
import CoreServices

/// Manages an unlinked temporary file backing `mmap(MAP_SHARED)` regions for `TreeArena`.
/// File-backed `MAP_SHARED` pages can be cleaned/paged by the OS (`msync` + `madvise`)
/// instead of counting permanently against anonymous `phys_footprint`.
private final class MmapBacking: @unchecked Sendable {
    private let fd: Int32
    private var fileSize: off_t = 0
    private var mappings: [(ptr: UnsafeMutableRawPointer, len: Int)] = []

    init?() {
        let tmpl = NSTemporaryDirectory() + "tessera-arena-XXXXXX"
        var cStr = Array(tmpl.utf8CString)
        let fd = cStr.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return mkstemp(base)
        }
        guard fd >= 0 else { return nil }
        // Unlink immediately so the kernel reclaims the file on close or crash.
        cStr.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress { unlink(base) }
        }
        self.fd = fd
    }

    deinit {
        for m in mappings {
            munmap(m.ptr, m.len)
        }
        close(fd)
    }

    func allocateRegion(byteCount: Int) -> UnsafeMutableRawPointer? {
        let pageSize = Int(getpagesize())
        let aligned = (byteCount + pageSize - 1) & ~(pageSize - 1)
        let offset = fileSize
        let newSize = offset + off_t(aligned)
        guard ftruncate(fd, newSize) == 0 else { return nil }
        guard let ptr = mmap(nil, aligned, PROT_READ | PROT_WRITE, MAP_SHARED, fd, offset),
              ptr != MAP_FAILED else {
            return nil
        }
        fileSize = newSize
        mappings.append((ptr, aligned))
        return ptr
    }

    func releaseDirty(_ ptr: UnsafeMutableRawPointer, byteCount: Int) {
        let pageSize = Int(getpagesize())
        let aligned = (byteCount + pageSize - 1) & ~(pageSize - 1)
        msync(ptr, aligned, MS_SYNC)
        madvise(ptr, aligned, MADV_DONTNEED)
    }

    func releaseAllDirty() {
        for m in mappings {
            msync(m.ptr, m.len, MS_SYNC)
            madvise(m.ptr, m.len, MADV_DONTNEED)
        }
    }
}

/// Compact chunked-arena storage for a scanned file tree, backed by `mmap(MAP_SHARED)`
/// on an unlinked temp file so large trees (millions of nodes) stay well under 100 MB
/// physical footprint.
final class TreeArena: @unchecked Sendable {
    private static let flagIsDir: UInt8     = 0x01
    private static let flagKindShift: UInt8 = 1
    private static let flagKindMask: UInt8  = 0x0E
    private static let flagDeleted: UInt8   = 0x10

    private static let chunkShift = 14
    private static let chunkSize  = 1 << chunkShift   // 16,384 nodes
    private static let chunkMask  = chunkSize - 1

    private static let nameBlockShift = 19
    private static let nameBlockSize  = 1 << nameBlockShift // 512 KB
    private static let nameBlockMask  = nameBlockSize - 1

    private final class NodeChunk {
        let basePtr: UnsafeMutableRawPointer?
        let isMmap: Bool
        let sizes: UnsafeMutablePointer<Int64>
        let modTimes: UnsafeMutablePointer<Int64>
        let parents: UnsafeMutablePointer<Int32>
        let firstChild: UnsafeMutablePointer<Int32>
        let nextSibling: UnsafeMutablePointer<Int32>
        let nameOffsets: UnsafeMutablePointer<UInt32>
        let nameLengths: UnsafeMutablePointer<UInt16>
        let flags: UnsafeMutablePointer<UInt8>

        static var totalByteCount: Int {
            let n = TreeArena.chunkSize
            return n * (8 + 8 + 4 + 4 + 4 + 4 + 2 + 1)
        }

        init(sizes: UnsafeMutablePointer<Int64>, modTimes: UnsafeMutablePointer<Int64>,
             parents: UnsafeMutablePointer<Int32>, firstChild: UnsafeMutablePointer<Int32>,
             nextSibling: UnsafeMutablePointer<Int32>, nameOffsets: UnsafeMutablePointer<UInt32>,
             nameLengths: UnsafeMutablePointer<UInt16>, flags: UnsafeMutablePointer<UInt8>) {
            self.basePtr = nil
            self.isMmap = true
            self.sizes = sizes
            self.modTimes = modTimes
            self.parents = parents
            self.firstChild = firstChild
            self.nextSibling = nextSibling
            self.nameOffsets = nameOffsets
            self.nameLengths = nameLengths
            self.flags = flags
        }

        init(backing: MmapBacking?) {
            let n = TreeArena.chunkSize
            if let backing, let raw = backing.allocateRegion(byteCount: Self.totalByteCount) {
                self.basePtr = raw
                self.isMmap = true
                var cursor = raw
                sizes       = cursor.bindMemory(to: Int64.self, capacity: n);  cursor += n * 8
                modTimes    = cursor.bindMemory(to: Int64.self, capacity: n);  cursor += n * 8
                parents     = cursor.bindMemory(to: Int32.self, capacity: n);  cursor += n * 4
                firstChild  = cursor.bindMemory(to: Int32.self, capacity: n);  cursor += n * 4
                nextSibling = cursor.bindMemory(to: Int32.self, capacity: n);  cursor += n * 4
                nameOffsets = cursor.bindMemory(to: UInt32.self, capacity: n); cursor += n * 4
                nameLengths = cursor.bindMemory(to: UInt16.self, capacity: n); cursor += n * 2
                flags       = cursor.bindMemory(to: UInt8.self, capacity: n)
            } else {
                self.basePtr = nil
                self.isMmap = false
                sizes       = .allocate(capacity: n)
                modTimes    = .allocate(capacity: n)
                parents     = .allocate(capacity: n)
                firstChild  = .allocate(capacity: n)
                nextSibling = .allocate(capacity: n)
                nameOffsets = .allocate(capacity: n)
                nameLengths = .allocate(capacity: n)
                flags       = .allocate(capacity: n)
            }
        }

        deinit {
            guard !isMmap else { return }
            sizes.deallocate()
            modTimes.deallocate()
            parents.deallocate()
            firstChild.deallocate()
            nextSibling.deallocate()
            nameOffsets.deallocate()
            nameLengths.deallocate()
            flags.deallocate()
        }
    }

    private let backing: MmapBacking?
    private let loadedFileMapping: (ptr: UnsafeMutableRawPointer, len: Int)?
    private var chunks: [NodeChunk] = []
    private var nameBlocks: [(ptr: UnsafeMutablePointer<UInt8>, isMmap: Bool)] = []
    private var nameBlockUsed: Int = 0
    private(set) var count: Int = 0
    var hasRelinkedNodes = false

    let rootURL: URL

    private struct WeakBox {
        weak var node: FileNode?
    }
    private let materializeLock = NSLock()
    private var materialized: [Int32: WeakBox] = [:]

    private func allocNameBlock() -> (ptr: UnsafeMutablePointer<UInt8>, isMmap: Bool) {
        if let backing, let raw = backing.allocateRegion(byteCount: Self.nameBlockSize) {
            return (raw.bindMemory(to: UInt8.self, capacity: Self.nameBlockSize), true)
        }
        return (.allocate(capacity: Self.nameBlockSize), false)
    }

    init(rootURL: URL, rootName: String) {
        self.rootURL = rootURL
        self.loadedFileMapping = nil
        let mmapBacking = MmapBacking()
        self.backing = mmapBacking
        chunks.append(NodeChunk(backing: mmapBacking))
        nameBlocks.append(allocNameBlock())
        _ = rootName.utf8CString.withUnsafeBytes { raw in
            let len = max(0, raw.count - 1)
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return appendNode(
                parent: -1,
                namePtr: ptr,
                nameLen: len,
                isDirectory: true,
                size: 0,
                kind: .regular,
                modTime: 0
            )
        }
    }

    struct HardlinkRecord: Sendable {
        var nodeIdx: Int32
        var devIno: UInt64
        var rawSize: Int64
    }

    private static let cacheMagic: UInt64 = 0x5445535345524133 // "TESSERA3"
    private static let cacheFooterMagic: UInt64 = 0x454E445445535333 // "ENDTESS3"
    private static let cacheVersion: UInt32 = 2
    private static let headerBytes = 96

    static func volumeUUIDBytes(forPath path: String) -> (UInt64, UInt64) {
        var sb = Darwin.stat()
        guard Darwin.lstat(path, &sb) == 0,
              let cfUUID = FSEventsCopyUUIDForDevice(dev_t(sb.st_dev)) else {
            return (0, 0)
        }
        let bytes = CFUUIDGetUUIDBytes(cfUUID)
        var lo: UInt64 = 0
        var hi: UInt64 = 0
        withUnsafeBytes(of: bytes) { raw in
            lo = raw.load(fromByteOffset: 0, as: UInt64.self)
            hi = raw.load(fromByteOffset: 8, as: UInt64.self)
        }
        return (lo, hi)
    }

    static func currentFDAGranted() -> UInt32 {
        Darwin.access("/Library/Application Support/com.apple.TCC/TCC.db", R_OK) == 0 ? 1 : 0
    }

    private static func fnv1a64(_ ptr: UnsafePointer<UInt8>, count: Int) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for i in 0 ..< count {
            h ^= UInt64(ptr[i])
            h &*= 0x100000001b3
        }
        return h
    }

    private static func pathHash64(_ path: String) -> UInt64 {
        var s = path
        return s.withUTF8 { buf in
            guard let base = buf.baseAddress else { return 0 }
            return fnv1a64(base, count: buf.count)
        }
    }

    /// Load a previously persisted `TreeArena` via `mmap(MAP_PRIVATE)` (clean pages
    /// use 0 dirty footprint; edits copy-on-write). Validates magic, version,
    /// rootPath hash, volume UUID, uid, FDA state, header checksum, and footer magic.
    init?(persistedFile url: URL, rootURL: URL,
          expectedEventID: inout UInt64,
          hardlinksOut: inout [HardlinkRecord]) {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        var st = Darwin.stat()
        guard fstat(fd, &st) == 0, st.st_size >= off_t(Self.headerBytes + 8) else {
            close(fd); return nil
        }
        let fileLen = Int(st.st_size)
        guard let raw = mmap(nil, fileLen, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0),
              raw != MAP_FAILED else {
            close(fd); return nil
        }
        close(fd)

        let magic         = raw.load(fromByteOffset: 0, as: UInt64.self)
        let version       = raw.load(fromByteOffset: 8, as: UInt32.self)
        let nodeCount     = Int(raw.load(fromByteOffset: 12, as: Int32.self))
        let chunkCount    = Int(raw.load(fromByteOffset: 16, as: Int32.self))
        let blockCount    = Int(raw.load(fromByteOffset: 20, as: Int32.self))
        let blockUsed     = Int(raw.load(fromByteOffset: 24, as: Int32.self))
        let uid           = raw.load(fromByteOffset: 28, as: UInt32.self)
        let savedEventID  = raw.load(fromByteOffset: 32, as: UInt64.self)
        let uuidLo        = raw.load(fromByteOffset: 40, as: UInt64.self)
        let uuidHi        = raw.load(fromByteOffset: 48, as: UInt64.self)
        let rootHash      = raw.load(fromByteOffset: 56, as: UInt64.self)
        let fdaFlag       = raw.load(fromByteOffset: 64, as: UInt32.self)
        let hlCount       = Int(raw.load(fromByteOffset: 68, as: Int32.self))
        let savedChecksum = raw.load(fromByteOffset: 72, as: UInt64.self)

        let computedChecksum = Self.fnv1a64(raw.assumingMemoryBound(to: UInt8.self), count: 72)
        let (curLo, curHi) = Self.volumeUUIDBytes(forPath: rootURL.path)
        let curRootHash = Self.pathHash64(rootURL.path)
        let curFDA = Self.currentFDAGranted()

        let hlBytes = hlCount * MemoryLayout<HardlinkRecord>.stride
        let expectedLen = Self.headerBytes
            + chunkCount * NodeChunk.totalByteCount
            + blockCount * Self.nameBlockSize
            + hlBytes
            + 8 // footerMagic

        guard magic == Self.cacheMagic, version == Self.cacheVersion,
              savedChecksum == computedChecksum,
              uid == getuid(),
              fdaFlag == curFDA,
              rootHash == curRootHash,
              uuidLo == curLo, uuidHi == curHi,
              (uuidLo != 0 || uuidHi != 0),
              nodeCount > 0, chunkCount > 0, blockCount > 0, hlCount >= 0,
              fileLen == expectedLen,
              raw.load(fromByteOffset: fileLen - 8, as: UInt64.self) == Self.cacheFooterMagic else {
            munmap(raw, fileLen)
            return nil
        }

        expectedEventID = savedEventID
        self.rootURL = rootURL
        self.loadedFileMapping = (raw, fileLen)
        self.backing = MmapBacking()
        self.count = nodeCount
        self.nameBlockUsed = blockUsed

        var cursor = raw + Self.headerBytes
        let n = Self.chunkSize
        for _ in 0 ..< chunkCount {
            let sizes       = cursor.bindMemory(to: Int64.self, capacity: n);  cursor += n * 8
            let modTimes    = cursor.bindMemory(to: Int64.self, capacity: n);  cursor += n * 8
            let parents     = cursor.bindMemory(to: Int32.self, capacity: n);  cursor += n * 4
            let firstChild  = cursor.bindMemory(to: Int32.self, capacity: n);  cursor += n * 4
            let nextSibling = cursor.bindMemory(to: Int32.self, capacity: n);  cursor += n * 4
            let nameOffsets = cursor.bindMemory(to: UInt32.self, capacity: n); cursor += n * 4
            let nameLengths = cursor.bindMemory(to: UInt16.self, capacity: n); cursor += n * 2
            let flags       = cursor.bindMemory(to: UInt8.self, capacity: n);  cursor += n
            chunks.append(NodeChunk(
                sizes: sizes, modTimes: modTimes, parents: parents,
                firstChild: firstChild, nextSibling: nextSibling,
                nameOffsets: nameOffsets, nameLengths: nameLengths, flags: flags
            ))
        }
        for _ in 0 ..< blockCount {
            nameBlocks.append((cursor.bindMemory(to: UInt8.self, capacity: Self.nameBlockSize), true))
            cursor += Self.nameBlockSize
        }
        if hlCount > 0 {
            let hlPtr = cursor.bindMemory(to: HardlinkRecord.self, capacity: hlCount)
            hardlinksOut = Array(UnsafeBufferPointer(start: hlPtr, count: hlCount))
        } else {
            hardlinksOut = []
        }
    }

    func savePersisted(to url: URL, fsEventID: UInt64, hardlinks: [HardlinkRecord]) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = url.appendingPathExtension("tmp.\(getpid())")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { return }

        let (uuidLo, uuidHi) = Self.volumeUUIDBytes(forPath: rootURL.path)
        let rootHash = Self.pathHash64(rootURL.path)
        let fdaFlag = Self.currentFDAGranted()

        var header = [UInt8](repeating: 0, count: Self.headerBytes)
        header.withUnsafeMutableBytes { buf in
            buf.storeBytes(of: Self.cacheMagic, toByteOffset: 0, as: UInt64.self)
            buf.storeBytes(of: Self.cacheVersion, toByteOffset: 8, as: UInt32.self)
            buf.storeBytes(of: Int32(count), toByteOffset: 12, as: Int32.self)
            buf.storeBytes(of: Int32(chunks.count), toByteOffset: 16, as: Int32.self)
            buf.storeBytes(of: Int32(nameBlocks.count), toByteOffset: 20, as: Int32.self)
            buf.storeBytes(of: Int32(nameBlockUsed), toByteOffset: 24, as: Int32.self)
            buf.storeBytes(of: getuid(), toByteOffset: 28, as: UInt32.self)
            buf.storeBytes(of: fsEventID, toByteOffset: 32, as: UInt64.self)
            buf.storeBytes(of: uuidLo, toByteOffset: 40, as: UInt64.self)
            buf.storeBytes(of: uuidHi, toByteOffset: 48, as: UInt64.self)
            buf.storeBytes(of: rootHash, toByteOffset: 56, as: UInt64.self)
            buf.storeBytes(of: fdaFlag, toByteOffset: 64, as: UInt32.self)
            buf.storeBytes(of: Int32(hardlinks.count), toByteOffset: 68, as: Int32.self)
            let csum = Self.fnv1a64(buf.baseAddress!.assumingMemoryBound(to: UInt8.self), count: 72)
            buf.storeBytes(of: csum, toByteOffset: 72, as: UInt64.self)
        }
        func writeAll(_ ptr: UnsafeRawPointer, _ len: Int) -> Bool {
            var off = 0
            while off < len {
                let w = Darwin.write(fd, ptr + off, len - off)
                if w <= 0 { return false }
                off += w
            }
            return true
        }

        var ok = header.withUnsafeBytes { writeAll($0.baseAddress!, Self.headerBytes) }
        let n = Self.chunkSize
        for chunk in chunks where ok {
            ok = writeAll(chunk.sizes, n * 8)
                && writeAll(chunk.modTimes, n * 8)
                && writeAll(chunk.parents, n * 4)
                && writeAll(chunk.firstChild, n * 4)
                && writeAll(chunk.nextSibling, n * 4)
                && writeAll(chunk.nameOffsets, n * 4)
                && writeAll(chunk.nameLengths, n * 2)
                && writeAll(chunk.flags, n)
        }
        for blk in nameBlocks where ok {
            ok = writeAll(blk.ptr, Self.nameBlockSize)
        }
        if ok && !hardlinks.isEmpty {
            ok = hardlinks.withUnsafeBytes { buf in
                writeAll(buf.baseAddress!, buf.count)
            }
        }
        if ok {
            var footer = Self.cacheFooterMagic
            ok = withUnsafeBytes(of: &footer) { writeAll($0.baseAddress!, 8) }
        }
        close(fd)
        if ok {
            _ = Darwin.rename(tmp.path, url.path)
        } else {
            unlink(tmp.path)
        }
    }

    deinit {
        for blk in nameBlocks where !blk.isMmap { blk.ptr.deallocate() }
        if let m = loadedFileMapping {
            munmap(m.ptr, m.len)
        }
    }

    @inline(__always)
    private static func encodeKind(_ kind: FileNode.Kind) -> UInt8 {
        let raw: UInt8
        switch kind {
        case .regular:          raw = 0
        case .package:          raw = 1
        case .hiddenSpace:      raw = 2
        case .aggregate:        raw = 3
        case .cloudOnlyStorage: raw = 4
        case .crossVolume:      raw = 5
        }
        return raw << flagKindShift
    }

    @inline(__always)
    private static func decodeKind(_ f: UInt8) -> FileNode.Kind {
        switch (f & flagKindMask) >> flagKindShift {
        case 1: return .package
        case 2: return .hiddenSpace
        case 3: return .aggregate
        case 4: return .cloudOnlyStorage
        case 5: return .crossVolume
        default: return .regular
        }
    }

    @inline(__always)
    func appendNode(parent: Int32, namePtr: UnsafePointer<UInt8>, nameLen: Int,
                    isDirectory: Bool, size: Int64, kind: FileNode.Kind, modTime: Int64) -> Int32 {
        let idx = Int32(count)
        let cIdx = count >> Self.chunkShift
        let cOff = count & Self.chunkMask
        if cIdx >= chunks.count {
            if cIdx > 0 && (cIdx & 7) == 0 {
                backing?.releaseAllDirty()
            }
            chunks.append(NodeChunk(backing: backing))
        }
        let chunk = chunks[cIdx]
        count += 1

        let clampedLen = min(nameLen, Int(UInt16.max))
        if nameBlockUsed + clampedLen > Self.nameBlockSize {
            if let prev = nameBlocks.last, prev.isMmap {
                backing?.releaseDirty(prev.ptr, byteCount: Self.nameBlockSize)
            }
            nameBlocks.append(allocNameBlock())
            nameBlockUsed = 0
        }
        let bIdx = nameBlocks.count - 1
        let bOff = nameBlockUsed
        if clampedLen > 0 {
            nameBlocks[bIdx].ptr.advanced(by: bOff).update(from: namePtr, count: clampedLen)
            nameBlockUsed += clampedLen
        }

        chunk.nameOffsets[cOff] = UInt32((bIdx << Self.nameBlockShift) | bOff)
        chunk.nameLengths[cOff] = UInt16(clampedLen)
        chunk.sizes[cOff]       = size
        chunk.modTimes[cOff]    = modTime
        chunk.parents[cOff]     = parent
        chunk.firstChild[cOff]  = -1

        if parent >= 0 {
            let p = Int(parent)
            let pChunk = chunks[p >> Self.chunkShift]
            let pOff = p & Self.chunkMask
            chunk.nextSibling[cOff] = pChunk.firstChild[pOff]
            pChunk.firstChild[pOff] = idx
        } else {
            chunk.nextSibling[cOff] = -1
        }

        var f: UInt8 = Self.encodeKind(kind)
        if isDirectory { f |= Self.flagIsDir }
        chunk.flags[cOff] = f
        return idx
    }

    func appendStringNode(parent: Int32, name: String, isDirectory: Bool,
                          size: Int64, kind: FileNode.Kind, modTime: Int64) -> Int32 {
        var copy = name
        return copy.withUTF8 { buf in
            let ptr = buf.baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!
            return appendNode(parent: parent, namePtr: ptr, nameLen: buf.count,
                              isDirectory: isDirectory, size: size, kind: kind, modTime: modTime)
        }
    }

    @inline(__always) func size(at idx: Int32) -> Int64 {
        let i = Int(idx); return chunks[i >> Self.chunkShift].sizes[i & Self.chunkMask]
    }
    @inline(__always) func modTime(at idx: Int32) -> Int64 {
        let i = Int(idx); return chunks[i >> Self.chunkShift].modTimes[i & Self.chunkMask]
    }
    @inline(__always) func parent(at idx: Int32) -> Int32 {
        let i = Int(idx); return chunks[i >> Self.chunkShift].parents[i & Self.chunkMask]
    }
    @inline(__always) func firstChildIdx(at idx: Int32) -> Int32 {
        let i = Int(idx); return chunks[i >> Self.chunkShift].firstChild[i & Self.chunkMask]
    }
    @inline(__always) func nextSiblingIdx(at idx: Int32) -> Int32 {
        let i = Int(idx); return chunks[i >> Self.chunkShift].nextSibling[i & Self.chunkMask]
    }
    @inline(__always) private func flag(at idx: Int32) -> UInt8 {
        let i = Int(idx); return chunks[i >> Self.chunkShift].flags[i & Self.chunkMask]
    }
    @inline(__always) func isDirectory(at idx: Int32) -> Bool { (flag(at: idx) & Self.flagIsDir) != 0 }
    @inline(__always) func kind(at idx: Int32) -> FileNode.Kind { Self.decodeKind(flag(at: idx)) }
    @inline(__always) func isDeleted(at idx: Int32) -> Bool { (flag(at: idx) & Self.flagDeleted) != 0 }
    @inline(__always) func isSynthetic(at idx: Int32) -> Bool {
        ((flag(at: idx) & Self.flagKindMask) >> Self.flagKindShift) >= 2
    }

    func name(at idx: Int32) -> String {
        let i = Int(idx)
        let chunk = chunks[i >> Self.chunkShift]
        let cOff = i & Self.chunkMask
        let len = Int(chunk.nameLengths[cOff])
        guard len > 0 else { return "" }
        let packed = Int(chunk.nameOffsets[cOff])
        let ptr = nameBlocks[packed >> Self.nameBlockShift].ptr.advanced(by: packed & Self.nameBlockMask)
        return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
    }

    func path(at idx: Int32) -> String {
        if idx == 0 { return rootURL.path }
        var components: [String] = []
        var cur = idx
        while cur > 0 {
            components.append(name(at: cur))
            cur = parent(at: cur)
        }
        var out = rootURL.path
        if out.hasSuffix("/") { out.removeLast() }
        for comp in components.reversed() {
            out += "/"
            out += comp
        }
        return out.isEmpty ? "/" : out
    }

    /// Write NUL-terminated UTF-8 path for `idx` into `buf` using `indexScratch`
    /// without allocating any `String` or `[String]` on the hot scan path.
    func writeCPath(at idx: Int32, into buf: inout [UInt8], indexScratch: inout [Int32]) {
        buf.removeAll(keepingCapacity: true)
        indexScratch.removeAll(keepingCapacity: true)
        var cur = idx
        while cur > 0 {
            indexScratch.append(cur)
            cur = parent(at: cur)
        }
        var rootStr = rootURL.path
        rootStr.withUTF8 { rbuf in
            if rbuf.count > 1 && rbuf.last == UInt8(ascii: "/") {
                buf.append(contentsOf: rbuf.dropLast())
            } else if rbuf.count == 1 && rbuf[0] == UInt8(ascii: "/") {
                // "/" root: don't append, each component adds "/"
            } else {
                buf.append(contentsOf: rbuf)
            }
        }
        for i in stride(from: indexScratch.count - 1, through: 0, by: -1) {
            let nodeIdx = Int(indexScratch[i])
            let chunk = chunks[nodeIdx >> Self.chunkShift]
            let cOff = nodeIdx & Self.chunkMask
            let len = Int(chunk.nameLengths[cOff])
            let packed = Int(chunk.nameOffsets[cOff])
            let ptr = nameBlocks[packed >> Self.nameBlockShift].ptr.advanced(by: packed & Self.nameBlockMask)
            buf.append(UInt8(ascii: "/"))
            buf.append(contentsOf: UnsafeBufferPointer(start: ptr, count: len))
        }
        if buf.isEmpty { buf.append(UInt8(ascii: "/")) }
        buf.append(0)
    }

    func url(at idx: Int32) -> URL {
        if idx == 0 { return rootURL }
        return URL(fileURLWithPath: path(at: idx), isDirectory: isDirectory(at: idx))
    }

    func overrideSize(at idx: Int32, _ newSize: Int64) {
        let i = Int(idx)
        chunks[i >> Self.chunkShift].sizes[i & Self.chunkMask] = newSize
    }

    func reclassifyAsCrossVolume(at idx: Int32, size newSize: Int64) {
        let i = Int(idx)
        let chunk = chunks[i >> Self.chunkShift]
        let cOff = i & Self.chunkMask
        chunk.flags[cOff] = (chunk.flags[cOff] & ~Self.flagKindMask) | Self.encodeKind(.crossVolume)
        chunk.sizes[cOff] = newSize
        chunk.firstChild[cOff] = -1
    }

    func clearChildren(of parentIdx: Int32) {
        let p = Int(parentIdx)
        chunks[p >> Self.chunkShift].firstChild[p & Self.chunkMask] = -1
    }

    func relinkChild(_ childIdx: Int32, under parentIdx: Int32) {
        hasRelinkedNodes = true
        let c = Int(childIdx)
        let p = Int(parentIdx)
        let cChunk = chunks[c >> Self.chunkShift]
        let cOff = c & Self.chunkMask
        let pChunk = chunks[p >> Self.chunkShift]
        let pOff = p & Self.chunkMask
        cChunk.parents[cOff] = parentIdx
        cChunk.nextSibling[cOff] = pChunk.firstChild[pOff]
        pChunk.firstChild[pOff] = childIdx
    }

    /// Bottom-up aggregation in O(N). Uses fast linear reverse pass when `parent < child`
    /// holds; falls back to iterative post-order when FSEvents relinking broke index order.
    func recomputeDirectorySizes() {
        guard count > 0 else { return }
        if hasRelinkedNodes {
            var order: [Int32] = []
            order.reserveCapacity(count / 4)
            var stack: [Int32] = [0]
            while let idx = stack.popLast() {
                if isDeleted(at: idx) { continue }
                if isDirectory(at: idx) && kind(at: idx) != .crossVolume {
                    order.append(idx)
                    var c = firstChildIdx(at: idx)
                    while c >= 0 {
                        if !isDeleted(at: c) { stack.append(c) }
                        c = nextSiblingIdx(at: c)
                    }
                }
            }
            for idx in order.reversed() {
                var sum: Int64 = 0
                var c = firstChildIdx(at: idx)
                while c >= 0 {
                    if !isDeleted(at: c) { sum &+= size(at: c) }
                    c = nextSiblingIdx(at: c)
                }
                overrideSize(at: idx, sum)
            }
            backing?.releaseAllDirty()
            return
        }
        for i in 0 ..< count {
            let chunk = chunks[i >> Self.chunkShift]
            let cOff = i & Self.chunkMask
            let f = chunk.flags[cOff]
            if (f & Self.flagIsDir) != 0 && Self.decodeKind(f) != .crossVolume {
                chunk.sizes[cOff] = 0
            }
        }
        for i in stride(from: count - 1, through: 1, by: -1) {
            let chunk = chunks[i >> Self.chunkShift]
            let cOff = i & Self.chunkMask
            if (chunk.flags[cOff] & Self.flagDeleted) == 0 {
                let p = Int(chunk.parents[cOff])
                if p >= 0 {
                    chunks[p >> Self.chunkShift].sizes[p & Self.chunkMask] &+= chunk.sizes[cOff]
                }
            }
        }
        backing?.releaseAllDirty()
    }

    func markNodeDeleted(at idx: Int32) {
        let i = Int(idx)
        chunks[i >> Self.chunkShift].flags[i & Self.chunkMask] |= Self.flagDeleted
    }

    func markSubtreeDeleted(at rootIdx: Int32) {
        var stack: [Int32] = [rootIdx]
        while let idx = stack.popLast() {
            if isDeleted(at: idx) { continue }
            markNodeDeleted(at: idx)
            var c = firstChildIdx(at: idx)
            while c >= 0 {
                stack.append(c)
                c = nextSiblingIdx(at: c)
            }
        }
    }

    func removeNode(at idx: Int32) {
        let i = Int(idx)
        let chunk = chunks[i >> Self.chunkShift]
        let cOff = i & Self.chunkMask
        guard (chunk.flags[cOff] & Self.flagDeleted) == 0 else { return }
        let delta = chunk.sizes[cOff]
        chunk.flags[cOff] |= Self.flagDeleted
        var p = chunk.parents[cOff]
        while p >= 0 {
            let pi = Int(p)
            let pChunk = chunks[pi >> Self.chunkShift]
            let pOff = pi & Self.chunkMask
            pChunk.sizes[pOff] -= delta
            p = pChunk.parents[pOff]
        }
    }

    func childIndices(of idx: Int32) -> [Int32] {
        var out: [Int32] = []
        var c = firstChildIdx(at: idx)
        while c >= 0 {
            if !isDeleted(at: c) { out.append(c) }
            c = nextSiblingIdx(at: c)
        }
        return out
    }

    func hasChildren(at idx: Int32) -> Bool {
        var c = firstChildIdx(at: idx)
        while c >= 0 {
            if !isDeleted(at: c) { return true }
            c = nextSiblingIdx(at: c)
        }
        return false
    }

    func findChild(named target: String, under parentIdx: Int32) -> Int32? {
        var c = firstChildIdx(at: parentIdx)
        while c >= 0 {
            if !isDeleted(at: c) && name(at: c) == target {
                return c
            }
            c = nextSiblingIdx(at: c)
        }
        return nil
    }

    /// Zero-allocation ASCII case-insensitive suffix check for installer files.
    @inline(__always)
    func hasInstallerExtension(at idx: Int32) -> Bool {
        let i = Int(idx)
        let chunk = chunks[i >> Self.chunkShift]
        let cOff = i & Self.chunkMask
        let len = Int(chunk.nameLengths[cOff])
        guard len >= 5 else { return false } // at least "x.dmg"
        let packed = Int(chunk.nameOffsets[cOff])
        let ptr = nameBlocks[packed >> Self.nameBlockShift].ptr.advanced(by: (packed & Self.nameBlockMask) + len - 4)
        guard ptr[0] == UInt8(ascii: ".") else { return false }
        @inline(__always) func lower(_ b: UInt8) -> UInt8 { (b >= 65 && b <= 90) ? (b + 32) : b }
        let b1 = lower(ptr[1]), b2 = lower(ptr[2]), b3 = lower(ptr[3])
        return (b1 == 100 && b2 == 109 && b3 == 103) // dmg
            || (b1 == 112 && b2 == 107 && b3 == 103) // pkg
            || (b1 == 105 && b2 == 115 && b3 == 111) // iso
    }

    func node(at idx: Int32) -> FileNode {
        materializeLock.lock()
        if let existing = materialized[idx]?.node {
            materializeLock.unlock()
            return existing
        }
        let created = FileNode(arena: self, index: idx)
        materialized[idx] = WeakBox(node: created)
        materializeLock.unlock()
        return created
    }
}

/// A node in the on-disk file tree.
/// `size` is the on-disk allocated size (512-byte blocks × 512), aggregated for directories.
final class FileNode: Identifiable, @unchecked Sendable {

    /// What this node represents.
    enum Kind: Sendable {
        case regular
        /// A directory the Finder presents as a single file (.app, .framework, …).
        case package
        /// Synthetic node representing space the scan could not see
        /// (APFS snapshots, purgeable space, protected files). Not deletable.
        case hiddenSpace
        /// Synthetic aggregation node ("Other") used by the chart. Not deletable.
        case aggregate
        /// A dataless (online-only) directory left unscanned: its contents are not
        /// materialized, occupy ~0 local disk, and descending would force a slow
        /// provider round-trip. Boundary node; not deletable.
        case cloudOnlyStorage
        /// A separate volume mounted *inside* the scanned tree (e.g. an Xcode
        /// Simulator runtime/device under /Library/Developer/CoreSimulator). The
        /// scanner can't descend across the device boundary, so its size is read
        /// from the mounted filesystem (statfs) and shown as a labeled boundary
        /// node — turning otherwise-invisible "hidden" space into something the
        /// user can see and reclaim with the right tool. Not file-deletable.
        case crossVolume
    }

    /// Backing arena for scanned trees (nil for manually-constructed/test nodes).
    let arena: TreeArena?
    let arenaIndex: Int32

    private let _name: String
    private let _isDirectory: Bool
    private var _kind: Kind
    private let _modTime: Int64
    private var _size: Int64
    private var _children: [FileNode]?
    private weak var _parent: FileNode?
    private let explicitURL: URL?

    var name: String { arena != nil ? arena!.name(at: arenaIndex) : _name }
    var isDirectory: Bool { arena != nil ? arena!.isDirectory(at: arenaIndex) : _isDirectory }
    var kind: Kind { arena != nil ? arena!.kind(at: arenaIndex) : _kind }
    /// Modification time in epoch NANOSECONDS (tv_sec·1e9 + tv_nsec); 0 when unavailable.
    var modTime: Int64 { arena != nil ? arena!.modTime(at: arenaIndex) : _modTime }
    /// Allocated on-disk size in bytes. For directories this is the recursive total.
    var size: Int64 { arena != nil ? arena!.size(at: arenaIndex) : _size }

    var children: [FileNode] {
        if let cached = _children { return cached }
        guard let arena else { return [] }
        let indices = arena.childIndices(of: arenaIndex)
        let built = indices.map { arena.node(at: $0) }
        _children = built
        return built
    }

    var parent: FileNode? {
        get {
            if let arena {
                let p = arena.parent(at: arenaIndex)
                return p >= 0 ? arena.node(at: p) : nil
            }
            return _parent
        }
        set {
            _parent = newValue
        }
    }

    /// Total nodes in the backing arena (1 for standalone nodes).
    var totalArenaNodes: Int { arena?.count ?? 1 }

    /// Identity for SwiftUI diffing and dedup.
    var id: ObjectIdentifier { ObjectIdentifier(self) }

    /// File-system location, reconstructed on demand.
    var url: URL {
        if let arena { return arena.url(at: arenaIndex) }
        if let explicitURL { return explicitURL }
        if let _parent { return _parent.url.appendingPathComponent(_name, isDirectory: _isDirectory) }
        return URL(fileURLWithPath: _name)
    }

    /// Arena-backed initializer (used lazily for UI/search/display).
    fileprivate init(arena: TreeArena, index: Int32) {
        self.arena = arena
        self.arenaIndex = index
        self._name = ""
        self._isDirectory = false
        self._kind = .regular
        self._modTime = 0
        self._size = 0
        self._children = nil
        self.explicitURL = nil
    }

    /// Hot-path initializer for standalone/test nodes.
    init(name: String, isDirectory: Bool, size: Int64, kind: Kind = .regular, modTime: Int64 = 0) {
        self.arena = nil
        self.arenaIndex = -1
        self._name = name
        self._isDirectory = isDirectory
        self._kind = kind
        self._size = size
        self._children = []
        self.explicitURL = nil
        self._modTime = modTime
    }

    /// Initializer for nodes that own an explicit location (synthetic nodes, test fixtures).
    init(url: URL, name: String, isDirectory: Bool, size: Int64,
         kind: Kind = .regular, children: [FileNode] = [], modTime: Int64 = 0) {
        self.arena = nil
        self.arenaIndex = -1
        self.explicitURL = url
        self._name = name
        self._isDirectory = isDirectory
        self._kind = kind
        self._size = size
        self._children = children
        self._modTime = modTime
    }

    /// True for synthetic nodes that must never be trashed or revealed in Finder.
    var isSynthetic: Bool { kind == .hiddenSpace || kind == .aggregate || kind == .cloudOnlyStorage || kind == .crossVolume }

    /// Children sorted largest-first.
    var sortedChildren: [FileNode] { children.sorted { $0.size > $1.size } }

    /// Set children. Does not aggregate sizes — call `recomputeDirectorySizes()`
    /// on the root once the whole tree is assembled.
    func setChildren(_ newChildren: [FileNode]) {
        _children = newChildren
        for child in newChildren { child._parent = self }
    }

    /// Used by the scanner to zero out duplicate hard links after the fact.
    func overrideSize(_ newSize: Int64) {
        if let arena {
            arena.overrideSize(at: arenaIndex, newSize)
        } else {
            _size = newSize
        }
    }

    /// Turn this node (an empty mount-point directory the scan couldn't descend)
    /// into a labeled cross-mounted-volume boundary with its measured size, taken
    /// from the mount table. Called once during finalization, before size
    /// re-aggregation, so the size propagates up into ancestor totals.
    func reclassifyAsCrossVolume(size newSize: Int64) {
        if let arena {
            arena.reclassifyAsCrossVolume(at: arenaIndex, size: newSize)
            _children = []
        } else {
            _kind = .crossVolume
            _size = newSize
            _children = []
        }
    }

    /// Recompute aggregated sizes for every directory in the subtree.
    func recomputeDirectorySizes() {
        if let arena, arenaIndex == 0 {
            arena.recomputeDirectorySizes()
            return
        }
        var order: [FileNode] = []
        var stack: [FileNode] = [self]
        while let node = stack.popLast() {
            if node.isDirectory, node.kind != .crossVolume {
                order.append(node)
                stack.append(contentsOf: node.children)
            }
        }
        for node in order.reversed() {
            node._size = node.children.reduce(0) { $0 + $1.size }
        }
    }

    /// Remove a child node (after deletion). Propagates size reduction up the tree.
    func remove(_ node: FileNode) {
        if let arena, node.arena === arena {
            arena.removeNode(at: node.arenaIndex)
            _children?.removeAll { $0.id == node.id }
            return
        }
        let delta = node.size
        _children?.removeAll { $0.id == node.id }
        propagateSizeChange(-delta)
    }

    private func propagateSizeChange(_ delta: Int64) {
        _size += delta
        _parent?.propagateSizeChange(delta)
    }
}
