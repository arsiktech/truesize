import Darwin
import Foundation

public struct ScanOptions: Sendable {
    public var root: String
    /// Files at or above this many allocated bytes get their own node; smaller
    /// files are summed into one "smaller files" node per folder.
    public var fileNodeThreshold: Int64 = 1 << 20
    /// The kernel's metadata path saturates around 6 threads; more only burns system CPU (measured).
    public var workers: Int = min(6, max(2, ProcessInfo.processInfo.activeProcessorCount))
    /// Absolute paths not to descend into.
    public var excluded: Set<String> = []

    public init(root: String) { self.root = root }

    /// Whole Data volume, skipping folders that are other mounts or automount points.
    public static func dataVolume() -> ScanOptions {
        var o = ScanOptions(root: "/System/Volumes/Data")
        o.excluded = ["/System/Volumes/Data/Volumes", "/System/Volumes/Data/home",
                      "/System/Volumes/Data/System/Volumes"]
        return o
    }
}

/// Thread-safe live counters for a running scan.
public final class ScanProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var _files: Int64 = 0
    private var _dirs: Int64 = 0
    private var _bytes: Int64 = 0
    private var _current = ""
    private var _cancelled = false
    public init() {}

    public struct Snapshot: Sendable { public var files: Int64; public var dirs: Int64; public var bytes: Int64; public var current: String }
    public func snapshot() -> Snapshot { lock.lock(); defer { lock.unlock() }; return .init(files: _files, dirs: _dirs, bytes: _bytes, current: _current) }
    public func cancel() { lock.lock(); _cancelled = true; lock.unlock() }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
    func add(files: Int64, dirs: Int64, bytes: Int64, current: String?) {
        lock.lock(); _files += files; _dirs += dirs; _bytes += bytes; if let current { _current = current }; lock.unlock()
    }
}

public enum ScanError: Error, Sendable { case cannotOpenRoot(errno: Int32), cancelled }

/// Parallel getattrlistbulk walk that builds a `ScanTree`.
public enum Scanner {
    // MARK: per-directory result (built without the lock)
    struct FileRec { var name: String; var alloc: Int64; var priv: Int64; var logical: Int64; var mtime: Int64; var flags: NodeFlags }
    struct LinkRec { var inode: UInt64; var links: UInt32; var alloc: Int64; var priv: Int64; var logical: Int64; var mtime: Int64; var big: Int; var name: String? }
    struct CloneRec { var cloneID: UInt64; var refs: UInt32; var shared: Int64; var big: Int }
    struct DirResult {
        var node: NodeIndex
        var path: String
        var subdirs: [(name: String, mtime: Int64, package: Bool)] = []
        var files: [FileRec] = []
        var links: [LinkRec] = []
        var clones: [CloneRec] = []
        var smallDisk: Int64 = 0, smallReclaim: Int64 = 0, smallVisible: Int64 = 0, smallCount: Int64 = 0, smallNewest: Int64 = 0
        var smallFlags: NodeFlags = []
        var hasStfolder = false
        var unreadable = false
        var mountPoint = false
        var fileTotal: Int64 = 0
    }

    static let packageSuffixes = [".app", ".photoslibrary", ".bundle", ".framework", ".xcarchive", ".sparsebundle",
                                  ".utm", ".pvm", ".vmwarevm", ".musiclibrary", ".tvlibrary", ".fcpbundle", ".imovielibrary",
                                  ".logicx", ".band", ".xcodeproj", ".xcworkspace", ".playground", ".plugin", ".kext"]

    static func scanDirectory(_ reader: BulkReader, node: NodeIndex, path: String, rootDev: Int32, threshold: Int64) -> DirResult {
        var r = DirResult(node: node, path: path)
        var checkedDev = false
        do {
            try reader.read(directory: path) { e in
                if r.mountPoint { return }
                if !checkedDev {
                    checkedDev = true
                    if e.devID != rootDev { r.mountPoint = true; return }
                }
                if e.error != 0 { r.unreadable = true; return }
                if e.isDirectory {
                    let name = e.name
                    if e.isFirmlink { return }
                    r.subdirs.append((name, e.mtime, packageSuffixes.contains { name.hasSuffix($0) }))
                    return
                }
                // .stfolder is a Syncthing marker directory or file
                if e.nameBytes.count == 9, e.name == ".stfolder" { r.hasStfolder = true }
                let alloc = e.allocSize
                let logical = e.logicalSize
                let priv = min(alloc, e.privateSize ?? alloc)
                r.fileTotal += 1
                var f: NodeFlags = []
                if e.isSparse || (logical > alloc * 4 && logical - alloc > 64 << 20 && !e.isDataless) { f.insert(.sparse) }
                if e.isDataless { f.insert(.dataless) }
                if e.isPurgeable { f.insert(.purgeable) }
                if e.maySharesBlocks && priv < alloc { f.insert(.sharesBlocks) }
                let big = alloc >= threshold || logical >= 256 << 20
                var bigIndex = -1
                if e.linkCount > 1 && e.isRegular {
                    f.insert(.hardLinked)
                    // sizes are added at merge time so the inode is counted once
                    if big { r.files.append(FileRec(name: e.name, alloc: 0, priv: 0, logical: 0, mtime: e.mtime, flags: f)); bigIndex = r.files.count - 1 }
                    else { r.smallCount += 1; r.smallNewest = max(r.smallNewest, e.mtime); r.smallFlags.formUnion(f) }
                    r.links.append(LinkRec(inode: e.fileID, links: e.linkCount, alloc: alloc, priv: priv, logical: logical, mtime: e.mtime, big: bigIndex, name: nil))
                    return
                }
                if big {
                    r.files.append(FileRec(name: e.name, alloc: alloc, priv: priv, logical: logical, mtime: e.mtime, flags: f))
                    bigIndex = r.files.count - 1
                } else {
                    r.smallDisk += alloc; r.smallReclaim += priv; r.smallVisible += logical; r.smallCount += 1
                    r.smallNewest = max(r.smallNewest, e.mtime); r.smallFlags.formUnion(f)
                }
                if e.maySharesBlocks && priv < alloc {
                    r.clones.append(CloneRec(cloneID: e.cloneRefCount >= 2 ? e.cloneID : 0, refs: e.cloneRefCount, shared: alloc - priv, big: bigIndex))
                }
            }
        } catch {
            r.unreadable = true
        }
        return r
    }

    // MARK: shared builder state, guarded by `cond`
    final class Builder: @unchecked Sendable {
        let cond = NSCondition()
        let tree: ScanTree
        var queue: [(NodeIndex, String)] = []
        var active = 0
        var waiting = 0
        var smallDisk: [NodeIndex: (disk: Int64, reclaim: Int64, visible: Int64, count: Int64, newest: Int64, flags: NodeFlags)] = [:]
        var inodeFirst: [UInt64: Bool] = [:]
        var linkGroups: [UInt64: (links: UInt32, priv: Int64, owners: [NodeIndex])] = [:]
        var cloneGroups: [UInt64: (refs: UInt32, shared: Int64, owners: [NodeIndex])] = [:]
        var partialOwners: [(NodeIndex, Int64)] = []
        let excluded: Set<String>
        init(tree: ScanTree, excluded: Set<String>) { self.tree = tree; self.excluded = excluded }

        func merge(_ r: DirResult) {
            let t = tree
            let d = Int(r.node)
            if r.mountPoint { t.flags[d].insert(.mountPoint); t.skippedMounts.append(r.path); return }
            if r.unreadable { t.flags[d].insert(.unreadable); t.unreadableFolders += 1 }
            if r.hasStfolder { t.flags[d].insert(.syncthingRoot) }
            t.totalFiles += r.fileTotal
            var fileNodes: [NodeIndex] = []
            fileNodes.reserveCapacity(r.files.count)
            for f in r.files {
                let i = t.append(name: f.name, parent: r.node, flags: f.flags)
                let k = Int(i)
                t.disk[k] = f.alloc; t.reclaim[k] = f.priv; t.visible[k] = f.logical
                t.fileCount[k] = 1; t.newest[k] = f.mtime
                fileNodes.append(i)
            }
            var small = (disk: r.smallDisk, reclaim: r.smallReclaim, visible: r.smallVisible, count: r.smallCount, newest: r.smallNewest, flags: r.smallFlags)
            for l in r.links {
                let owner = l.big >= 0 ? fileNodes[l.big] : r.node
                let first = inodeFirst.updateValue(true, forKey: l.inode) == nil
                if first {
                    if l.big >= 0 { let k = Int(owner); t.disk[k] = l.alloc; t.visible[k] = l.logical }
                    else { small.disk += l.alloc; small.visible += l.logical }
                }
                var g = linkGroups[l.inode] ?? (l.links, l.priv, [])
                g.owners.append(owner)
                linkGroups[l.inode] = g
            }
            for c in r.clones {
                let owner = c.big >= 0 ? fileNodes[c.big] : r.node
                if c.cloneID != 0 {
                    var g = cloneGroups[c.cloneID] ?? (c.refs, 0, [])
                    g.shared = max(g.shared, c.shared)
                    g.owners.append(owner)
                    cloneGroups[c.cloneID] = g
                } else {
                    partialOwners.append((owner, c.shared))
                }
            }
            if small.count > 0 { smallDisk[r.node] = small }
            for s in r.subdirs {
                let i = t.append(name: s.name, parent: r.node, flags: s.package ? [.directory, .package] : [.directory])
                t.newest[Int(i)] = s.mtime
                let childPath = r.path == "/" ? "/" + s.name : r.path + "/" + s.name
                if excluded.contains(childPath) { t.flags[Int(i)].insert(.mountPoint); t.skippedMounts.append(childPath); continue }
                queue.append((i, childPath))
            }
        }
    }

    public static func scan(_ options: ScanOptions, progress: ScanProgress = ScanProgress()) throws -> ScanTree {
        let start = Date()
        var st = stat()
        guard lstat(options.root, &st) == 0 else { throw ScanError.cannotOpenRoot(errno: errno) }
        let rootDev = Int32(st.st_dev)
        let tree = ScanTree(rootPath: options.root, scannedAt: start)
        let rootName = options.root == "/System/Volumes/Data" ? "Macintosh HD" : (options.root as NSString).lastPathComponent
        tree.append(name: rootName, parent: -1, flags: .directory)
        let b = Builder(tree: tree, excluded: options.excluded)
        b.queue.append((0, options.root))
        let threshold = options.fileNodeThreshold

        let group = DispatchGroup()
        for _ in 0..<options.workers {
            group.enter()
            let th = Thread {
                let reader = BulkReader()
                while true {
                    b.cond.lock()
                    while b.queue.isEmpty && b.active > 0 && !progress.isCancelled { b.waiting += 1; b.cond.wait(); b.waiting -= 1 }
                    if b.queue.isEmpty || progress.isCancelled { b.cond.broadcast(); b.cond.unlock(); break }
                    let (node, path) = b.queue.removeLast()
                    b.active += 1
                    b.cond.unlock()

                    let r = scanDirectory(reader, node: node, path: path, rootDev: rootDev, threshold: threshold)

                    b.cond.lock()
                    b.merge(r)
                    b.active -= 1
                    // wake only as many idle workers as there is new work (no thundering herd)
                    if b.queue.isEmpty && b.active == 0 { b.cond.broadcast() }
                    else { for _ in 0..<min(b.queue.count, b.waiting) { b.cond.signal() } }
                    b.cond.unlock()
                    let bytes = r.smallDisk + r.files.reduce(0) { $0 + $1.alloc }
                    progress.add(files: r.fileTotal, dirs: 1, bytes: bytes, current: r.subdirs.isEmpty ? nil : path)
                }
                group.leave()
            }
            th.stackSize = 1 << 20
            th.qualityOfService = .userInitiated
            th.start()
        }
        group.wait()
        if progress.isCancelled { throw ScanError.cancelled }
        finalize(tree, builder: b)
        tree.duration = Date().timeIntervalSince(start)
        return tree
    }

    /// Adds "smaller files" nodes, attributes shared blocks, aggregates totals
    /// bottom-up and classifies every node.
    static func finalize(_ t: ScanTree, builder b: Builder) {
        // 1. one aggregate node per folder for files under the threshold
        for (dir, s) in b.smallDisk.sorted(by: { $0.key < $1.key }) {
            let label = s.count == 1 ? "1 smaller file" : "\(s.count.formatted()) smaller files"
            let i = t.append(name: label, parent: dir, flags: s.flags.union(.aggregate))
            let k = Int(i)
            t.disk[k] = s.disk; t.reclaim[k] = s.reclaim; t.visible[k] = s.visible
            t.fileCount[k] = s.count; t.newest[k] = s.newest
            // owners recorded as the folder itself stay valid: the folder contains the aggregate
        }
        // depth for LCA
        var depth = [Int32](repeating: 0, count: t.count)
        for i in 1..<t.count { depth[i] = depth[Int(t.parent[i])] + 1 }
        func lca(_ nodes: [NodeIndex]) -> NodeIndex {
            var a = nodes[0]
            for var x in nodes.dropFirst() {
                var y = a
                while depth[Int(x)] > depth[Int(y)] { x = t.parent[Int(x)] }
                while depth[Int(y)] > depth[Int(x)] { y = t.parent[Int(y)] }
                while x != y { x = t.parent[Int(x)]; y = t.parent[Int(y)] }
                a = x
            }
            return a
        }
        // reclaim contributions that only exist when all owners are inside a folder
        var extra = [Int64](repeating: 0, count: t.count)
        // Links or clones with partners outside the scan are exact: deleting
        // them here never frees the shared blocks.
        for (_, g) in b.linkGroups where g.owners.count >= Int(g.links) { extra[Int(lca(g.owners))] += g.priv }
        for (_, g) in b.cloneGroups {
            if g.owners.count >= Int(g.refs) { extra[Int(lca(g.owners))] += g.shared }
            else { t.unattributedShared += g.shared }
        }
        // Partial clones: APFS reports what each file holds alone, not who shares the rest.
        for (o, shared) in b.partialOwners {
            t.unattributedShared += shared
            t.sharedUnknown[Int(o)] += shared
        }
        // 2. aggregate bottom-up
        for i in stride(from: t.count - 1, through: 1, by: -1) {
            t.reclaim[i] += extra[i]
            let p = Int(t.parent[i])
            t.disk[p] += t.disk[i]; t.reclaim[p] += t.reclaim[i]; t.visible[p] += t.visible[i]
            t.fileCount[p] += t.fileCount[i]; t.newest[p] = max(t.newest[p], t.newest[i])
            t.sharedUnknown[p] += t.sharedUnknown[i]
            t.flags[p].formUnion(t.flags[i].intersection(NodeFlags.propagating))
        }
        t.reclaim[0] += extra[0]
        // Flag a lower bound only where the unknown part matters (>= 1 MB and >= 5%).
        for i in 0..<t.count {
            let u = min(t.sharedUnknown[i], max(0, t.disk[i] - t.reclaim[i]))
            if u >= 1 << 20 && Double(u) >= Double(t.reclaim[i]) * 0.05 { t.flags[i].insert(.lowerBound) }
        }
        // 3. classify top-down, then dominant kind bottom-up
        Classifier.classify(t)
    }
}
