import Darwin
import Foundation
import Testing
@testable import TruesizeCore

/// A folder whose correct sizes are known by construction (APFS required).
final class Fixture {
    let root: URL
    static let MiB: Int64 = 1 << 20

    init() throws {
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".hermes/cache/scratch", isDirectory: true)
        root = base.appendingPathComponent("truesize-fixture-\(UUID().uuidString)")
        let fm = FileManager.default
        for d in ["clones", "sparse", "links/a", "links/b", "plain", "partial"] {
            try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        try Self.random(root.appendingPathComponent("clones/original.bin"), mib: 20)
        try Self.clone(root.appendingPathComponent("clones/original.bin"), root.appendingPathComponent("clones/clone.bin"))
        // sparse: 1 GiB long, first 1 MiB written
        let sparse = root.appendingPathComponent("sparse/sparse.img")
        fm.createFile(atPath: sparse.path, contents: nil)
        let h = try FileHandle(forWritingTo: sparse)
        try h.write(contentsOf: Self.randomData(Int(Self.MiB)))
        try h.truncate(atOffset: 1 << 30)
        try h.close()
        try Self.random(root.appendingPathComponent("links/a/data.bin"), mib: 8)
        guard link(root.appendingPathComponent("links/a/data.bin").path, root.appendingPathComponent("links/b/data-link.bin").path) == 0 else { throw POSIXError(.EIO) }
        try Self.random(root.appendingPathComponent("plain/plain.bin"), mib: 4)
        for i in 1...100 { try Self.randomData(4096).write(to: root.appendingPathComponent("plain/small-\(i).txt")) }
        try Self.random(root.appendingPathComponent("partial/base.bin"), mib: 16)
        try Self.clone(root.appendingPathComponent("partial/base.bin"), root.appendingPathComponent("partial/edited.bin"))
        let e = try FileHandle(forWritingTo: root.appendingPathComponent("partial/edited.bin"))
        try e.write(contentsOf: Self.randomData(4 * Int(Self.MiB)))
        try e.close()
        sync()
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    static func randomData(_ n: Int) -> Data {
        var d = Data(count: n)
        d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, n) }
        return d
    }
    static func random(_ url: URL, mib: Int) throws { try randomData(mib * Int(MiB)).write(to: url) }
    static func clone(_ a: URL, _ b: URL) throws { guard clonefile(a.path, b.path, 0) == 0 else { throw POSIXError(.EIO) } }

    func scan() throws -> ScanTree { try Scanner.scan(ScanOptions(root: root.path)) }
}

extension ScanTree {
    func node(_ rel: String) -> NodeIndex? {
        var n: NodeIndex = 0
        for c in rel.split(separator: "/") {
            guard let x = children[Int(n)].first(where: { name[Int($0)] == c }) else { return nil }
            n = x
        }
        return n
    }
    func d(_ rel: String) -> Int64 { disk[Int(node(rel)!)] }
    func r(_ rel: String) -> Int64 { reclaim[Int(node(rel)!)] }
    func v(_ rel: String) -> Int64 { visible[Int(node(rel)!)] }
}

let MiB = Fixture.MiB

@Suite("Scanner on a fixture with known sizes", .serialized)
struct ScannerTests {
    let fx: Fixture
    let t: ScanTree
    init() throws { fx = try Fixture(); t = try fx.scan() }

    @Test("A full clone pair: both on disk, but only one copy is freed")
    func fullClones() {
        #expect(t.d("clones/original.bin") == 20 * MiB)
        #expect(t.r("clones/original.bin") == 0)
        #expect(t.r("clones/clone.bin") == 0)
        #expect(t.d("clones") == 40 * MiB)
        #expect(t.r("clones") == 20 * MiB)
        #expect(t.flags[Int(t.node("clones")!)].contains(.sharesBlocks))
        #expect(!t.flags[Int(t.node("clones")!)].contains(.lowerBound))
    }

    @Test("A sparse file: Finder size 1 GiB, stored about 1 MiB")
    func sparse() {
        #expect(t.v("sparse/sparse.img") == 1 << 30)
        #expect(t.d("sparse/sparse.img") >= MiB && t.d("sparse/sparse.img") < 2 * MiB)
        #expect(t.flags[Int(t.node("sparse/sparse.img")!)].contains(.sparse))
        #expect(t.kind[Int(t.node("sparse/sparse.img")!)] == .vm)
    }

    @Test("Hard links: stored once; freed only when every link is deleted")
    func hardLinks() {
        #expect(t.d("links") == 8 * MiB)
        #expect(t.v("links") == 8 * MiB)
        #expect(t.r("links/a") == 0)
        #expect(t.r("links/b") == 0)
        #expect(t.r("links") == 8 * MiB)
        // 0 is exact for one link alone; the flag tells the UI why
        #expect(t.flags[Int(t.node("links/a")!)].contains(.hardLinked))
        #expect(!t.flags[Int(t.node("links")!)].contains(.lowerBound))
    }

    @Test("Small files are summed into one node per folder")
    func smallFiles() throws {
        let plain = try #require(t.node("plain"))
        let agg = try #require(t.children[Int(plain)].first { t.flags[Int($0)].contains(.aggregate) })
        #expect(t.fileCount[Int(agg)] == 100)
        #expect(t.disk[Int(agg)] == 100 * 4096)
        #expect(t.d("plain") == 4 * MiB + 100 * 4096)
        #expect(t.r("plain") == t.d("plain"))
    }

    @Test("A partly rewritten clone: reclaim is reported as a lower bound")
    func partialClone() {
        #expect(t.r("partial/base.bin") == 4 * MiB)
        #expect(t.r("partial/edited.bin") == 4 * MiB)
        #expect(t.r("partial") == 8 * MiB)  // true value is 20 MiB; APFS does not say who shares the other 12
        #expect(t.flags[Int(t.node("partial")!)].contains(.lowerBound))
        #expect(t.unattributedShared == 24 * MiB)
        // the upper bound is capped by what is on disk
        #expect(t.reclaimUpperBound(t.node("partial")!) == 32 * MiB)
        // full clones and hard links are exact, never flagged
        #expect(!t.flags[Int(t.node("clones")!)].contains(.lowerBound))
    }

    @Test("Every file's allocated size equals stat(2) st_blocks × 512")
    func statParity() throws {
        let fm = FileManager.default
        let e = try #require(fm.enumerator(atPath: fx.root.path))
        var seenInodes = Set<UInt64>()
        var total: Int64 = 0
        while let rel = e.nextObject() as? String {
            var st = stat()
            lstat(fx.root.appendingPathComponent(rel).path, &st)
            if (st.st_mode & S_IFMT) == S_IFREG, seenInodes.insert(UInt64(st.st_ino)).inserted { total += Int64(st.st_blocks) * 512 }
        }
        #expect(t.disk[0] == total)
    }

    @Test("A saved tree reopens identical")
    func archiveRoundTrip() throws {
        let data = try t.archive(volume: nil, scanID: 7, fullDiskAccess: true)
        let (u, h) = try ScanTree.unarchive(data)
        #expect(h.scanID == 7 && h.fullDiskAccess)
        #expect(u.count == t.count)
        #expect(u.name == t.name && u.parent == t.parent)
        #expect(u.disk == t.disk && u.reclaim == t.reclaim && u.visible == t.visible && u.sharedUnknown == t.sharedUnknown)
        #expect(u.flags == t.flags && u.kind == t.kind && u.sync == t.sync && u.dominant == t.dominant)
        #expect(u.unattributedShared == t.unattributedShared && u.totalFiles == t.totalFiles)
        for i in 0..<t.count { #expect(Set(u.children[i]) == Set(t.children[i])) }
        #expect(u.node(atNames: ["clones", "clone.bin"]) == t.node("clones/clone.bin"))
    }

    @Test("Totals add up from the children")
    func totals() {
        for i in 0..<t.count where !t.children[i].isEmpty {
            let sum = t.children[i].reduce(Int64(0)) { $0 + t.disk[Int($1)] }
            #expect(sum == t.disk[i], "disk of \(t.name[i])")
        }
    }
}

@Suite("Treemap")
struct TreemapTests {
    @Test("Areas are proportional, inside bounds and non-overlapping")
    func squarified() {
        let values: [Double] = [500, 240, 120, 60, 33, 21, 13, 8, 5, 3, 2, 1]
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
        let out = Treemap.layout(values.enumerated().map { Treemap.Item(id: $0.offset, value: $0.element) }, in: bounds)
        #expect(out.count == values.count)
        let total = values.reduce(0, +)
        for (id, r) in out {
            let expected = values[id] / total * 800 * 500
            #expect(abs(Double(r.width * r.height) - expected) < 0.5)
            #expect(bounds.insetBy(dx: -0.01, dy: -0.01).contains(r))
        }
        for i in 0..<out.count { for j in (i + 1)..<out.count {
            let x = out[i].rect.intersection(out[j].rect)
            #expect(x.isNull || x.width * x.height < 0.01)
        } }
        // squarified: the largest tile should be reasonably square
        let big = out.first { $0.id == 0 }!.rect
        #expect(max(big.width / big.height, big.height / big.width) < 3)
    }
}

@Suite("Scan history")
struct StoreTests {
    @Test("A second scan reports what grew")
    func changes() throws {
        let fx = try Fixture()
        let dbURL = fx.root.deletingLastPathComponent().appendingPathComponent("truesize-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: dbURL) }
        let store = try ScanStore(url: dbURL)
        let t1 = try fx.scan()
        try store.save(t1, volume: nil)
        try Fixture.random(fx.root.appendingPathComponent("plain/grown.bin"), mib: 12)
        let t2 = try fx.scan()
        let base = try #require(store.scans().first)
        let c = ChangeSet(tree: t2, baseline: base, sizes: store.sizes(scanID: base.id))
        #expect(c.delta[0] == 12 * MiB)
        // plain was under the 10 MB tracking threshold before, so it shows as new
        #expect(c.delta[Int(t2.node("plain")!)] == t2.d("plain"))
        #expect(c.delta[Int(t2.node("clones")!)] == 0)
    }
}
