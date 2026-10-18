import Darwin
import Foundation

/// Disk-wide figures from the file system itself, independent of the scan.
public struct VolumeInfo: Sendable, Codable {
    /// APFS container capacity (all volumes share it).
    public var capacity: Int64
    /// Free space in the container.
    public var free: Int64
    /// Space used by the scanned volume itself (statfs blocks minus free blocks).
    public var volumeUsed: Int64
    /// Free space including what macOS can purge for important work.
    public var availableForImportant: Int64?

    /// Container space used by other volumes (system, VM, Preboot, Recovery).
    public var otherVolumes: Int64 { max(0, capacity - free - volumeUsed) }
    /// Purgeable space macOS reports on top of free space.
    public var purgeable: Int64 { max(0, (availableForImportant ?? free) - free) }

    public static func read(path: String = "/System/Volumes/Data") -> VolumeInfo? {
        var s = statfs()
        guard statfs(path, &s) == 0 else { return nil }
        let bs = Int64(s.f_bsize)
        let capacity = Int64(s.f_blocks) * bs
        let free = Int64(s.f_bavail) * bs
        // APFS volumes share their container; statfs used space is container-wide.
        // ATTR_VOL_SPACEUSED gives this volume's own bytes (what diskutil calls Capacity In Use).
        let used = volumeSpaceUsed(path) ?? (Int64(s.f_blocks) - Int64(s.f_bfree)) * bs
        let important = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        return VolumeInfo(capacity: capacity, free: free, volumeUsed: used, availableForImportant: important.map { Int64($0) })
    }

    /// Fast free-space read for measuring a deletion.
    public static func freeBytes(path: String = "/System/Volumes/Data") -> Int64? {
        var s = statfs()
        guard statfs(path, &s) == 0 else { return nil }
        return Int64(s.f_bavail) * Int64(s.f_bsize)
    }
}

/// Bytes used by this APFS volume alone, via getattrlist(ATTR_VOL_SPACEUSED).
func volumeSpaceUsed(_ path: String) -> Int64? {
    var al = attrlist()
    al.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    al.volattr = attrgroup_t(UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_SPACEUSED))
    var buf = [UInt8](repeating: 0, count: 64)
    let rc = buf.withUnsafeMutableBytes { getattrlist(path, &al, $0.baseAddress, $0.count, 0) }
    guard rc == 0 else { return nil }
    return buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
}

/// Reconciles the scan with the volume: the map must add up to the disk.
public struct Reconciliation: Sendable {
    public var volumeUsed: Int64
    /// Unique bytes the scan attributed to files (root reclaim).
    public var attributed: Int64
    /// Shared bytes that could not be attributed to one file; at most this much more is in files.
    public var unattributedShared: Int64
    /// Space no file accounts for.
    public var unaccounted: Int64 { volumeUsed - attributed - unattributedShared }
    public var unaccountedFraction: Double { Double(unaccounted) / Double(max(volumeUsed, 1)) }

    public init(tree: ScanTree, volume: VolumeInfo) {
        volumeUsed = volume.volumeUsed
        attributed = tree.reclaim[0]
        unattributedShared = tree.unattributedShared
    }
}

extension ScanTree {
    /// Adds a synthetic root child for space no folder explains, so the map
    /// adds up to the volume's used space. Only for whole-volume scans.
    public func addUnaccounted(_ r: Reconciliation) {
        guard r.unaccounted > 0 else { return }
        let i = append(name: "Not in any folder", parent: 0, flags: .unaccounted)
        let k = Int(i)
        disk[k] = r.unaccounted; visible[k] = 0; reclaim[k] = 0
        kind[k] = .system; dominant[k] = .system
        disk[0] += r.unaccounted
    }
}
