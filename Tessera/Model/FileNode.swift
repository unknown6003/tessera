import Foundation

/// Compact chunked-arena storage for a scanned file tree (~35 bytes/node + exact
/// UTF-8 filename bytes, with ZERO Swift Array 2x doubling and ZERO per-node mallocs).
/// After scanning finishes, `TreeArena` is immutable except for `removeNode(at:)` on
/// the main actor; UI and search results materialize `FileNode` handles lazily only
/// for the small subset of nodes actually displayed or returned.
final class TreeArena: @unchecked Sendable {
    private static let flagIsDir: UInt8     = 0x01
    private static let flagKindShift: UInt8 = 1
    private static let flagKindMask: UInt8  = 0x0E
    private static let flagDeleted: UInt8   = 0x10

    private static let chunkShift = 16
    private static let chunkSize  = 1 << chunkShift   // 65,536 nodes
    private static let chunkMask  = chunkSize - 1

    private static let nameBlockShift = 21
    private static let nameBlockSize  = 1 << nameBlockShift // 2 MB
    private static let nameBlockMask  = nameBlockSize - 1

    private final class NodeChunk {
        let sizes: UnsafeMutablePointer<Int64>
        let modTimes: UnsafeMutablePointer<Int64>
        let parents: UnsafeMutablePointer<Int32>
        let firstChild: UnsafeMutablePointer<Int32>
        let nextSibling: UnsafeMutablePointer<Int32>
        let nameOffsets: UnsafeMutablePointer<UInt32>
        let nameLengths: UnsafeMutablePointer<UInt16>
        let flags: UnsafeMutablePointer<UInt8>

        init() {
            let n = TreeArena.chunkSize
            sizes       = .allocate(capacity: n)
            modTimes    = .allocate(capacity: n)
            parents     = .allocate(capacity: n)
            firstChild  = .allocate(capacity: n)
            nextSibling = .allocate(capacity: n)
            nameOffsets = .allocate(capacity: n)
            nameLengths = .allocate(capacity: n)
            flags       = .allocate(capacity: n)
        }

        deinit {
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

    private var chunks: [NodeChunk] = []
    private var nameBlocks: [UnsafeMutablePointer<UInt8>] = []
    private var nameBlockUsed: Int = 0
    private(set) var count: Int = 0

    let rootURL: URL

    private struct WeakBox {
        weak var node: FileNode?
    }
    private let materializeLock = NSLock()
    private var materialized: [Int32: WeakBox] = [:]

    init(rootURL: URL, rootName: String) {
        self.rootURL = rootURL
        chunks.append(NodeChunk())
        nameBlocks.append(.allocate(capacity: Self.nameBlockSize))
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

    deinit {
        for blk in nameBlocks { blk.deallocate() }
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
            chunks.append(NodeChunk())
        }
        let chunk = chunks[cIdx]
        count += 1

        let clampedLen = min(nameLen, Int(UInt16.max))
        if nameBlockUsed + clampedLen > Self.nameBlockSize {
            nameBlocks.append(.allocate(capacity: Self.nameBlockSize))
            nameBlockUsed = 0
        }
        let bIdx = nameBlocks.count - 1
        let bOff = nameBlockUsed
        if clampedLen > 0 {
            nameBlocks[bIdx].advanced(by: bOff).update(from: namePtr, count: clampedLen)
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
        let ptr = nameBlocks[packed >> Self.nameBlockShift].advanced(by: packed & Self.nameBlockMask)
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

    /// Bottom-up aggregation in O(N) using the invariant that `parent < child`.
    func recomputeDirectorySizes() {
        guard count > 0 else { return }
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
        let ptr = nameBlocks[packed >> Self.nameBlockShift].advanced(by: (packed & Self.nameBlockMask) + len - 4)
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
