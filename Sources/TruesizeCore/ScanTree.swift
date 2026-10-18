import Foundation

public typealias NodeIndex = Int32

public struct NodeFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }
    /// A real directory on disk.
    public static let directory = NodeFlags(rawValue: 1 << 0)
    /// Synthetic node holding the files below the per-file size threshold.
    public static let aggregate = NodeFlags(rawValue: 1 << 1)
    /// This directory (or something inside) could not be read.
    public static let unreadable = NodeFlags(rawValue: 1 << 2)
    /// Another volume is mounted here; it was not scanned.
    public static let mountPoint = NodeFlags(rawValue: 1 << 3)
    /// Contains a sparse file (Finder size far above stored size).
    public static let sparse = NodeFlags(rawValue: 1 << 4)
    /// Contains files that live only in the cloud (dataless).
    public static let dataless = NodeFlags(rawValue: 1 << 5)
    /// Contains files that macOS may purge on its own.
    public static let purgeable = NodeFlags(rawValue: 1 << 6)
    /// Contains files that share blocks with other files (clones).
    public static let sharesBlocks = NodeFlags(rawValue: 1 << 7)
    /// The reclaim figure is a lower bound by a meaningful margin: partial clones
    /// inside share blocks with files APFS does not name (see `sharedUnknown`).
    public static let lowerBound = NodeFlags(rawValue: 1 << 8)
    /// Contains hard-linked files.
    public static let hardLinked = NodeFlags(rawValue: 1 << 9)
    /// A bundle Finder shows as a single item (.app, .photoslibrary, ...).
    public static let package = NodeFlags(rawValue: 1 << 10)
    /// Directory that holds a Syncthing `.stfolder` marker.
    public static let syncthingRoot = NodeFlags(rawValue: 1 << 11)
    /// Synthetic node for space no folder accounts for.
    public static let unaccounted = NodeFlags(rawValue: 1 << 12)

    /// Flags that describe contents and therefore propagate to ancestors.
    static let propagating: NodeFlags = [.unreadable, .sparse, .dataless, .purgeable, .sharesBlocks, .hardLinked]
}

public enum Kind: UInt8, CaseIterable, Sendable, Codable {
    case user, build, cache, app, model, vm, installer, system
    public var label: String {
        switch self {
        case .user: "Your files"
        case .build: "Build output"
        case .cache: "Caches"
        case .app: "App data"
        case .model: "AI models"
        case .vm: "Disk images"
        case .installer: "Installers"
        case .system: "Not in folders"
        }
    }
}

public enum SyncKind: UInt8, Sendable, Codable {
    case none, iCloudDrive, photos, syncthing, cloudStorage
    public var label: String {
        switch self {
        case .none: ""
        case .iCloudDrive: "iCloud Drive"
        case .photos: "Photos library"
        case .syncthing: "Syncthing"
        case .cloudStorage: "Cloud storage"
        }
    }
}

/// The scanned hierarchy, stored as parallel arrays. Parent index is always
/// lower than child index, so a reverse walk is a valid bottom-up order.
public final class ScanTree: @unchecked Sendable {
    public let rootPath: String
    public let scannedAt: Date
    public var duration: TimeInterval = 0

    public var name: [String] = []
    public var parent: [NodeIndex] = []
    public var children: [[NodeIndex]] = []
    /// Bytes allocated on disk (hard links counted once, clones counted fully, like `du`).
    public var disk: [Int64] = []
    /// Bytes freed if this node were deleted (APFS private size plus shared
    /// blocks whose every owner is inside this node).
    public var reclaim: [Int64] = []
    /// Logical size, what Finder shows.
    public var visible: [Int64] = []
    public var fileCount: [Int64] = []
    public var newest: [Int64] = []
    public var flags: [NodeFlags] = []
    public var kind: [Kind] = []
    public var sync: [SyncKind] = []
    /// Kind that holds most of this node's bytes (for colouring folders).
    public var dominant: [Kind] = []
    /// Bytes in partial clones inside this node whose sharing partners APFS does
    /// not name. Deleting the node frees between `reclaim` and `reclaim + sharedUnknown`.
    public var sharedUnknown: [Int64] = []

    /// Upper bound of what deleting the node frees.
    public func reclaimUpperBound(_ i: NodeIndex) -> Int64 {
        let k = Int(i)
        return min(disk[k], reclaim[k] + sharedUnknown[k])
    }

    /// Shared bytes that could not be attributed to one folder (partial clones,
    /// clone families with members outside the scan). Counted once per file.
    public var unattributedShared: Int64 = 0
    public var unreadableFolders: Int = 0
    public var skippedMounts: [String] = []
    public var totalFiles: Int64 = 0

    public init(rootPath: String, scannedAt: Date = Date()) {
        self.rootPath = rootPath
        self.scannedAt = scannedAt
    }

    public var count: Int { name.count }
    public var root: NodeIndex { 0 }

    @discardableResult
    func append(name n: String, parent p: NodeIndex, flags f: NodeFlags) -> NodeIndex {
        let i = NodeIndex(name.count)
        name.append(n); parent.append(p); children.append([])
        disk.append(0); reclaim.append(0); visible.append(0); fileCount.append(0); newest.append(0)
        flags.append(f); kind.append(.user); sync.append(.none); dominant.append(.user); sharedUnknown.append(0)
        if p >= 0 { children[Int(p)].append(i) }
        return i
    }

    public func isDirectory(_ i: NodeIndex) -> Bool { flags[Int(i)].contains(.directory) }

    /// Real path on disk.
    public func path(of i: NodeIndex) -> String {
        var parts: [String] = []
        var n = i
        while n > 0 { parts.append(name[Int(n)]); n = parent[Int(n)] }
        let base = rootPath == "/" ? "" : rootPath
        return base + "/" + parts.reversed().joined(separator: "/")
    }

    /// Path as the user knows it: the Data volume prefix removed, home shown as `~`.
    public func displayPath(of i: NodeIndex) -> String {
        var p = i == 0 ? rootPath : path(of: i)
        if p.hasPrefix("/System/Volumes/Data/") { p.removeFirst("/System/Volumes/Data".count) }
        let home = NSHomeDirectory()
        if p == home { return "~" }
        if p.hasPrefix(home + "/") { p = "~" + p.dropFirst(home.count) }
        return p
    }

    /// Path to hand to Finder / FileManager. Firmlinked paths work everywhere.
    public func finderPath(of i: NodeIndex) -> String {
        let p = path(of: i)
        if p.hasPrefix("/System/Volumes/Data/") { return String(p.dropFirst("/System/Volumes/Data".count)) }
        return p
    }

    public func ancestors(of i: NodeIndex) -> [NodeIndex] {
        var out: [NodeIndex] = []
        var n = i
        while n >= 0 { out.append(n); n = n == 0 ? -1 : parent[Int(n)] }
        return out.reversed()
    }

    public func isAncestor(_ a: NodeIndex, of b: NodeIndex) -> Bool {
        var n = b
        while n > 0 { if n == a { return true }; n = parent[Int(n)] }
        return a == 0
    }

    /// Detaches a node (after it was moved to the Trash) and subtracts its
    /// totals from every ancestor. Group-level reclaim of ancestors becomes
    /// approximate until the next scan.
    public func detach(_ i: NodeIndex) {
        let ii = Int(i)
        let p = parent[ii]
        guard p >= 0 else { return }
        children[Int(p)].removeAll { $0 == i }
        var n = p
        while n >= 0 {
            let k = Int(n)
            disk[k] -= disk[ii]; reclaim[k] = max(0, reclaim[k] - reclaim[ii])
            visible[k] -= visible[ii]; fileCount[k] -= fileCount[ii]
            n = n == 0 ? -1 : parent[k]
        }
        totalFiles -= fileCount[ii]
    }

    /// All descendants (pre-order), including `i`.
    public func subtree(_ i: NodeIndex) -> [NodeIndex] {
        var out: [NodeIndex] = []
        var stack = [i]
        while let n = stack.popLast() { out.append(n); stack.append(contentsOf: children[Int(n)]) }
        return out
    }
}
