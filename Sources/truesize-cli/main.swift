import Foundation
import TruesizeCore

// truesize-cli: the same scanner as the app, for verification and benchmarks.
//   truesize-cli probe <dir>                      raw getattrlistbulk values per entry
//   truesize-cli scan <root|data> [--path P ...]  scan, print JSON summary (+ sizes for paths)

func usage() -> Never {
    print("usage: truesize-cli probe <dir> | scan <root|data> [--path <abs path>]... [--top N]")
    exit(2)
}

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else { usage() }

switch args[0] {
case "probe":
    let r = BulkReader()
    do {
        try r.read(directory: args[1]) { e in
            print("\(e.name)\ttype=\(e.objType) dev=\(e.devID) id=\(e.fileID) links=\(e.linkCount) logical=\(e.logicalSize) alloc=\(e.allocSize) private=\(e.privateSize.map(String.init) ?? "nil") clone=\(e.cloneID) refcnt=\(e.cloneRefCount) ext=0x\(String(e.extFlags, radix: 16)) flags=0x\(String(e.bsdFlags, radix: 16)) err=\(e.error)")
        }
    } catch { print("error: \(error)"); exit(1) }

case "scan":
    var opts = args[1] == "data" ? ScanOptions.dataVolume() : ScanOptions(root: args[1])
    var paths: [String] = []
    var top = 15
    var i = 2
    while i < args.count {
        switch args[i] {
        case "--path": paths.append(args[i + 1]); i += 2
        case "--top": top = Int(args[i + 1]) ?? 15; i += 2
        case "--workers": opts.workers = Int(args[i + 1]) ?? opts.workers; i += 2
        default: usage()
        }
    }
    let progress = ScanProgress()
    let t: ScanTree
    do { t = try Scanner.scan(opts, progress: progress) } catch { print("scan failed: \(error)"); exit(1) }
    let snap = progress.snapshot()
    var out: [String: Any] = [
        "root": t.rootPath,
        "seconds": (t.duration * 100).rounded() / 100,
        "files": t.totalFiles,
        "folders": snap.dirs,
        "nodes": t.count,
        "disk": t.disk[0], "reclaim": t.reclaim[0], "visible": t.visible[0],
        "unattributedShared": t.unattributedShared,
        "unreadableFolders": t.unreadableFolders,
        "skippedMounts": t.skippedMounts.count,
    ]
    if args[1] == "data", let v = VolumeInfo.read() {
        let r = Reconciliation(tree: t, volume: v)
        out["volume"] = ["capacity": v.capacity, "free": v.free, "volumeUsed": v.volumeUsed, "otherVolumes": v.otherVolumes, "purgeable": v.purgeable]
        out["reconciliation"] = ["attributed": r.attributed, "unattributedShared": r.unattributedShared, "unaccounted": r.unaccounted, "unaccountedFraction": r.unaccountedFraction]
    }
    func row(_ n: NodeIndex) -> [String: Any] {
        let k = Int(n)
        return ["path": t.displayPath(of: n), "disk": t.disk[k], "reclaim": t.reclaim[k], "visible": t.visible[k],
                "files": t.fileCount[k], "kind": t.dominant[k].label, "sync": t.sync[k].label,
                "safety": Classifier.safety(t, n).label, "flags": t.flags[k].rawValue]
    }
    out["top"] = t.children[0].sorted { t.disk[Int($0)] > t.disk[Int($1)] }.prefix(top).map(row)
    if !paths.isEmpty {
        // resolve each requested path by walking names from the root
        var found: [[String: Any]] = []
        for p in paths {
            var rel = p
            if rel.hasPrefix(t.rootPath) { rel.removeFirst(t.rootPath.count) }
            var n: NodeIndex = 0
            var ok = true
            for comp in rel.split(separator: "/") {
                guard let c = t.children[Int(n)].first(where: { t.name[Int($0)] == comp }) else { ok = false; break }
                n = c
            }
            var r = ok ? row(n) : ["path": p, "missing": true]
            r["query"] = p
            if ok { r["children"] = t.children[Int(n)].sorted { t.disk[Int($0)] > t.disk[Int($1)] }.prefix(top).map(row) }
            found.append(r)
        }
        out["paths"] = found
    }
    let data = try! JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))

case "archive":
    // Benchmarks the saved-scan format: scan, write, read back.
    let opts = args[1] == "data" ? ScanOptions.dataVolume() : ScanOptions(root: args[1])
    let t = try! Scanner.scan(opts)
    var c = Date()
    let data = try! t.archive(volume: VolumeInfo.read(), scanID: nil, fullDiskAccess: false)
    let enc = Date().timeIntervalSince(c)
    c = Date()
    let (u, _) = try! ScanTree.unarchive(data)
    let dec = Date().timeIntervalSince(c)
    print("nodes \(t.count) bytes \(data.count) encode \(String(format: "%.2f", enc)) s decode \(String(format: "%.2f", dec)) s same=\(u.disk == t.disk && u.name == t.name)")

case "measure":
    // Predicts what deleting <path> frees, deletes it, and measures the free-space change.
    // Restricted to the scratch directory so it can never touch real data.
    let target = URL(fileURLWithPath: args[1]).standardizedFileURL.path
    let scratch = NSHomeDirectory() + "/.hermes/cache/scratch/"
    guard target.hasPrefix(scratch) else { print("measure only works under \(scratch)"); exit(2) }
    let t: ScanTree
    do { t = try Scanner.scan(ScanOptions(root: target)) } catch { print("scan failed: \(error)"); exit(1) }
    let predicted = t.reclaim[0]
    sync()
    // let background writers settle, then take the median of a few samples
    func freeNow() -> Int64 {
        var xs: [Int64] = []
        for _ in 0..<5 { xs.append(VolumeInfo.freeBytes() ?? 0); usleep(200_000) }
        return xs.sorted()[2]
    }
    let before = freeNow()
    try? FileManager.default.removeItem(atPath: target)
    sync()
    var after = freeNow()
    // APFS frees blocks asynchronously; wait until the figure stops rising (max 20 s)
    for _ in 0..<20 {
        sleep(1)
        let x = freeNow()
        if x <= after + 1_000_000 { after = max(after, x); break }
        after = x
    }
    let measured = after - before
    let out: [String: Any] = ["path": target, "disk": t.disk[0], "predicted": predicted, "measured": measured,
                              "errorBytes": measured - predicted,
                              "errorPercentOfPrediction": predicted > 0 ? Double(measured - predicted) / Double(predicted) * 100 : 0]
    let data = try! JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))

default: usage()
}
