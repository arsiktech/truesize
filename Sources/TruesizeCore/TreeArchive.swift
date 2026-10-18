import Foundation

/// What is stored next to a saved tree so it can be shown exactly as it was.
public struct ArchiveHeader: Codable, Sendable {
    public var version = 1
    public var rootPath: String
    public var scannedAt: Date
    public var duration: Double
    public var count: Int
    public var unattributedShared: Int64
    public var unreadableFolders: Int
    public var skippedMounts: [String]
    public var totalFiles: Int64
    public var volume: VolumeInfo?
    public var scanID: Int64?
    public var fullDiskAccess: Bool
}

public enum ArchiveError: Error { case badMagic, badVersion, truncated }

/// Binary snapshot of a `ScanTree` (parallel arrays + names), LZFSE-compressed,
/// so the app can show the last scan the moment it opens.
extension ScanTree {
    private static let magic: [UInt8] = Array("TSZ1".utf8)

    public func archive(volume: VolumeInfo?, scanID: Int64?, fullDiskAccess: Bool) throws -> Data {
        let header = ArchiveHeader(rootPath: rootPath, scannedAt: scannedAt, duration: duration, count: count,
                                   unattributedShared: unattributedShared, unreadableFolders: unreadableFolders,
                                   skippedMounts: skippedMounts, totalFiles: totalFiles, volume: volume,
                                   scanID: scanID, fullDiskAccess: fullDiskAccess)
        var body = Data()
        body.reserveCapacity(count * 64)
        func pad() { while body.count % 8 != 0 { body.append(0) } }
        func put<T>(_ a: [T]) { a.withUnsafeBytes { body.append(contentsOf: $0) }; pad() }
        put(parent); put(disk); put(reclaim); put(visible); put(fileCount); put(newest); put(sharedUnknown)
        put(flags.map(\.rawValue)); put(kind.map(\.rawValue)); put(sync.map(\.rawValue)); put(dominant.map(\.rawValue))
        var lengths = [UInt32](); lengths.reserveCapacity(count)
        var blob = Data(); blob.reserveCapacity(count * 16)
        for n in name { let u = Array(n.utf8); lengths.append(UInt32(u.count)); blob.append(contentsOf: u) }
        put(lengths)
        body.append(blob)

        let compressed = try (body as NSData).compressed(using: .lzfse) as Data
        let h = try JSONEncoder().encode(header)
        var out = Data(Self.magic)
        withUnsafeBytes(of: UInt32(h.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(h)
        out.append(compressed)
        return out
    }

    public static func unarchive(_ data: Data) throws -> (ScanTree, ArchiveHeader) {
        guard data.count > 8, Array(data.prefix(4)) == magic else { throw ArchiveError.badMagic }
        let hlen = Int(data.subdata(in: 4..<8).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
        guard data.count >= 8 + hlen else { throw ArchiveError.truncated }
        let header = try JSONDecoder().decode(ArchiveHeader.self, from: data.subdata(in: 8..<(8 + hlen)))
        guard header.version == 1 else { throw ArchiveError.badVersion }
        let body = try (data.subdata(in: (8 + hlen)..<data.count) as NSData).decompressed(using: .lzfse) as Data
        let n = header.count
        let t = ScanTree(rootPath: header.rootPath, scannedAt: header.scannedAt)
        try body.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var off = 0
            func take<T>(_: T.Type) throws -> [T] {
                let bytes = n * MemoryLayout<T>.stride
                guard off + bytes <= raw.count else { throw ArchiveError.truncated }
                let a = [T](unsafeUninitializedCapacity: n) { buf, done in
                    memcpy(buf.baseAddress!, raw.baseAddress!.advanced(by: off), bytes)
                    done = n
                }
                off += bytes
                while off % 8 != 0 { off += 1 }
                return a
            }
            t.parent = try take(Int32.self)
            t.disk = try take(Int64.self); t.reclaim = try take(Int64.self); t.visible = try take(Int64.self)
            t.fileCount = try take(Int64.self); t.newest = try take(Int64.self); t.sharedUnknown = try take(Int64.self)
            t.flags = try take(UInt16.self).map(NodeFlags.init(rawValue:))
            t.kind = try take(UInt8.self).map { Kind(rawValue: $0) ?? .user }
            t.sync = try take(UInt8.self).map { SyncKind(rawValue: $0) ?? .none }
            t.dominant = try take(UInt8.self).map { Kind(rawValue: $0) ?? .user }
            let lengths = try take(UInt32.self)
            var names = [String](); names.reserveCapacity(n)
            for l in lengths {
                let len = Int(l)
                guard off + len <= raw.count else { throw ArchiveError.truncated }
                names.append(String(decoding: UnsafeRawBufferPointer(rebasing: raw[off..<(off + len)]), as: UTF8.self))
                off += len
            }
            t.name = names
        }
        var children = [[NodeIndex]](repeating: [], count: n)
        for i in 1..<n { children[Int(t.parent[i])].append(NodeIndex(i)) }
        t.children = children
        t.duration = header.duration
        t.unattributedShared = header.unattributedShared
        t.unreadableFolders = header.unreadableFolders
        t.skippedMounts = header.skippedMounts
        t.totalFiles = header.totalFiles
        return (t, header)
    }

    /// Finds a node by its names from the root (used to keep your place when a newer scan arrives).
    public func node(atNames names: [String]) -> NodeIndex? {
        var n: NodeIndex = 0
        for c in names {
            guard let x = children[Int(n)].first(where: { name[Int($0)] == c }) else { return nil }
            n = x
        }
        return n
    }

    public func names(of i: NodeIndex) -> [String] {
        var out: [String] = []
        var n = i
        while n > 0 { out.append(name[Int(n)]); n = parent[Int(n)] }
        return out.reversed()
    }
}

/// Where the last scan of a root is kept.
public enum TreeCache {
    public static func url(for root: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var h: UInt64 = 0xcbf29ce484222325
        for b in root.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return base.appendingPathComponent("Truesize/last-scan-\(String(h, radix: 16)).tsz")
    }
}
