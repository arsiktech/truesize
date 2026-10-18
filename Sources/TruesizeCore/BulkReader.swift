import Darwin

/// One directory entry as reported by `getattrlistbulk(2)`.
///
/// Sizes are bytes. `allocSize` is what the file occupies on disk (sparse
/// regions excluded). `privateSize` is what APFS would free immediately if the
/// file were deleted: blocks shared with clones or held by snapshots are
/// excluded. `logicalSize` is what Finder shows.
public struct RawEntry: Sendable {
    public var nameBytes: [UInt8]
    public var objType: UInt32
    public var devID: Int32
    public var fileID: UInt64
    public var bsdFlags: UInt32
    public var mtime: Int64
    public var isMountPoint: Bool
    public var linkCount: UInt32
    public var logicalSize: Int64
    public var allocSize: Int64
    public var privateSize: Int64?
    public var cloneID: UInt64
    public var extFlags: UInt64
    public var cloneRefCount: UInt32
    public var error: UInt32

    public var name: String { String(decoding: nameBytes, as: UTF8.self) }
    public var isDirectory: Bool { objType == UInt32(VDIR.rawValue) }
    public var isRegular: Bool { objType == UInt32(VREG.rawValue) }
    public var isSymlink: Bool { objType == UInt32(VLNK.rawValue) }
    public var isDataless: Bool { bsdFlags & UInt32(SF_DATALESS) != 0 }
    public var isFirmlink: Bool { bsdFlags & UInt32(SF_FIRMLINK) != 0 }
    public var maySharesBlocks: Bool { extFlags & UInt64(EF_MAY_SHARE_BLOCKS) != 0 }
    public var sharesAllBlocks: Bool { extFlags & UInt64(EF_SHARES_ALL_BLOCKS) != 0 }
    public var isPurgeable: Bool { extFlags & UInt64(EF_IS_PURGEABLE) != 0 }
    public var isSparse: Bool { extFlags & UInt64(EF_IS_SPARSE) != 0 }
    public var isSyncRoot: Bool { extFlags & UInt64(EF_IS_SYNC_ROOT) != 0 }
}

public enum BulkReadError: Error, Sendable {
    case open(errno: Int32)
    case read(errno: Int32)
}

/// Reads every entry of one directory with `getattrlistbulk`. One instance per
/// thread: it owns a reusable buffer.
public final class BulkReader {
    private let bufferSize = 256 * 1024
    private let buffer: UnsafeMutableRawPointer
    private var attrs = attrlist()

    public init() {
        buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = attrgroup_t(
            UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_ERROR) | UInt32(ATTR_CMN_NAME)
                | UInt32(ATTR_CMN_DEVID) | UInt32(ATTR_CMN_OBJTYPE) | UInt32(ATTR_CMN_MODTIME)
                | UInt32(ATTR_CMN_FLAGS) | UInt32(ATTR_CMN_FILEID))
        attrs.dirattr = 0  // dir group is not packed for files; mount points are detected by devID
        attrs.fileattr = attrgroup_t(
            UInt32(ATTR_FILE_LINKCOUNT) | UInt32(ATTR_FILE_TOTALSIZE) | UInt32(ATTR_FILE_ALLOCSIZE))
        // With FSOPT_ATTR_CMN_EXTENDED the fork group carries ATTR_CMNEXT_* bits.
        attrs.forkattr = attrgroup_t(
            UInt32(ATTR_CMNEXT_PRIVATESIZE) | UInt32(ATTR_CMNEXT_CLONEID)
                | UInt32(ATTR_CMNEXT_EXT_FLAGS) | UInt32(ATTR_CMNEXT_CLONE_REFCNT))
    }

    deinit { buffer.deallocate() }

    /// Calls `body` for every entry. Throws if the directory cannot be opened or read.
    public func read(directory path: String, _ body: (inout RawEntry) -> Void) throws(BulkReadError) {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 { throw .open(errno: errno) }
        defer { close(fd) }
        let options = UInt64(FSOPT_PACK_INVAL_ATTRS) | UInt64(FSOPT_ATTR_CMN_EXTENDED) | UInt64(FSOPT_NOFOLLOW)
        var entry = RawEntry(nameBytes: [], objType: 0, devID: 0, fileID: 0, bsdFlags: 0, mtime: 0,
                             isMountPoint: false, linkCount: 0, logicalSize: 0, allocSize: 0,
                             privateSize: nil, cloneID: 0, extFlags: 0, cloneRefCount: 0, error: 0)
        while true {
            let count = getattrlistbulk(fd, &attrs, buffer, bufferSize, options)
            if count < 0 {
                if errno == EINTR { continue }
                throw .read(errno: errno)
            }
            if count == 0 { return }
            var p = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                let length = Int(p.loadUnaligned(as: UInt32.self))
                Self.parse(entryStart: p, into: &entry)
                body(&entry)
                p = p.advanced(by: length)
            }
        }
    }

    /// Layout: length, returned attribute_set_t, then attributes in bit order,
    /// group by group (common, dir, file, extended). Variable data (the name)
    /// lives after the fixed part and is located through attrreference_t.
    static func parse(entryStart: UnsafeRawPointer, into e: inout RawEntry) {
        var p = entryStart.advanced(by: 4)
        let returned = p.loadUnaligned(as: attribute_set_t.self)
        p = p.advanced(by: MemoryLayout<attribute_set_t>.size)
        e.error = p.loadUnaligned(as: UInt32.self); p = p.advanced(by: 4)
        // name
        let refStart = p
        let off = p.loadUnaligned(as: Int32.self)
        let len = p.advanced(by: 4).loadUnaligned(as: UInt32.self)
        p = p.advanced(by: 8)
        let namePtr = refStart.advanced(by: Int(off)).assumingMemoryBound(to: UInt8.self)
        let n = max(0, Int(len) - 1)  // drop trailing NUL
        e.nameBytes = Array(UnsafeBufferPointer(start: namePtr, count: n))
        e.devID = p.loadUnaligned(as: Int32.self); p = p.advanced(by: 4)
        e.objType = p.loadUnaligned(as: UInt32.self); p = p.advanced(by: 4)
        let ts = p.loadUnaligned(as: timespec.self); p = p.advanced(by: MemoryLayout<timespec>.size)
        e.mtime = Int64(ts.tv_sec)
        e.bsdFlags = p.loadUnaligned(as: UInt32.self); p = p.advanced(by: 4)
        e.fileID = p.loadUnaligned(as: UInt64.self); p = p.advanced(by: 8)
        e.isMountPoint = false
        // Directories carry no file group and no extended sizes in the packed
        // buffer (verified on APFS), so stop here for them.
        if e.objType == UInt32(VDIR.rawValue) {
            e.linkCount = 0; e.logicalSize = 0; e.allocSize = 0; e.privateSize = nil
            e.cloneID = 0; e.extFlags = 0; e.cloneRefCount = 0
            return
        }
        // file group
        e.linkCount = p.loadUnaligned(as: UInt32.self); p = p.advanced(by: 4)
        e.logicalSize = p.loadUnaligned(as: Int64.self); p = p.advanced(by: 8)
        e.allocSize = p.loadUnaligned(as: Int64.self); p = p.advanced(by: 8)
        // extended common group
        let priv = p.loadUnaligned(as: Int64.self); p = p.advanced(by: 8)
        e.privateSize = (returned.forkattr & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)) != 0 ? priv : nil
        e.cloneID = p.loadUnaligned(as: UInt64.self); p = p.advanced(by: 8)
        e.extFlags = p.loadUnaligned(as: UInt64.self); p = p.advanced(by: 8)
        e.cloneRefCount = p.loadUnaligned(as: UInt32.self)
        if (returned.forkattr & attrgroup_t(ATTR_CMNEXT_CLONEID)) == 0 { e.cloneID = 0 }
        if (returned.forkattr & attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)) == 0 { e.extFlags = 0 }
        if (returned.forkattr & attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT)) == 0 { e.cloneRefCount = 0 }
        if (returned.fileattr & attrgroup_t(ATTR_FILE_TOTALSIZE)) == 0 { e.logicalSize = 0 }
        if (returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE)) == 0 { e.allocSize = 0 }
    }
}
