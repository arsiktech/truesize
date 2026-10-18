import AppKit
import Observation
import SwiftUI
import TruesizeCore

enum SizeMode: String, CaseIterable, Identifiable {
    case reclaim, disk
    var id: String { rawValue }
    var label: String { self == .reclaim ? "You’d get back" : "On disk" }
}

enum ColorMode: Hashable { case type, change }

enum TileKey: Hashable {
    case node(NodeIndex)
    case rest(NodeIndex)  // "N smaller items" inside this parent
}

struct Tile: Identifiable {
    var key: TileKey
    var rect: CGRect
    var node: NodeIndex?        // nil for .rest
    var owner: NodeIndex        // node for .node, parent for .rest
    var isGroup: Bool
    var level: Int
    var restCount: Int = 0
    var id: TileKey { key }
}

struct NavEvent: Equatable {
    let id = UUID()
    var inward: Bool
    var from: CGRect?           // zoom in: source rect in the old layout
    var focus: NodeIndex?       // zoom out: node whose new rect we zoom back to
    static func == (a: NavEvent, b: NavEvent) -> Bool { a.id == b.id }
}

struct Toast: Identifiable {
    let id = UUID()
    var text: String
    var actionTitle: String?
    var action: (@MainActor () -> Void)?
}

struct Measurement: Identifiable {
    let id = UUID()
    var name: String
    var originalPath: String
    var trashedURL: URL
    var predicted: Int64
    var freeBefore: Int64
    var date = Date()
    var measured: Int64?
}

enum ScanState { case idle, loading, scanning, failed(String) }

@Observable @MainActor
final class AppModel {
    // scan
    private(set) var tree: ScanTree?
    private(set) var version = 0
    private(set) var volume: VolumeInfo?
    private(set) var recon: Reconciliation?
    private(set) var scanState: ScanState = .idle
    private(set) var progress: ScanProgress.Snapshot?
    private(set) var scanStarted = Date()
    private(set) var scanRoot = "/System/Volumes/Data"
    var isWholeVolume: Bool { scanRoot == "/System/Volumes/Data" }
    @ObservationIgnored private var activeProgress: ScanProgress?

    // navigation
    private(set) var stack: [NodeIndex] = [0]
    var selected: NodeIndex?
    private(set) var nav: NavEvent?
    var current: NodeIndex { stack.last ?? 0 }

    // display
    var sizeMode: SizeMode = .reclaim { didSet { if oldValue != sizeMode { compositionCache.removeAll(); morphToken += 1 } } }
    var colorMode: ColorMode = .type
    private(set) var morphToken = 0
    var query = "" { didSet { scheduleSearch() } }
    private(set) var matchMask: [Bool]?
    private(set) var matchList: [NodeIndex] = []
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    // history
    @ObservationIgnored private var store: ScanStore?
    private(set) var history: [ScanStore.ScanRecord] = []
    private(set) var changes: ChangeSet?

    // trash
    var trashTarget: NodeIndex?
    private(set) var measurements: [Measurement] = []
    @ObservationIgnored private var measureTimer: Timer?
    var toast: Toast?

    private(set) var hasFullDiskAccess = false
    /// True while the map shows the saved previous scan and a fresh one runs.
    private(set) var showingSavedScan = false
    @ObservationIgnored private var tourStarted = false
    /// Current size of the map view (set by the view; used by the UI tour).
    @ObservationIgnored var mapSize: CGSize = CGSize(width: 900, height: 600)
    @ObservationIgnored private var compositionCache: [NodeIndex: [(Kind, Double)]] = [:]

    init() {
        // `--scan <path>` scans a folder instead of the whole disk (used for testing).
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--scan"), i + 1 < args.count { scanRoot = URL(fileURLWithPath: args[i + 1]).standardizedFileURL.path }
        store = try? ScanStore.defaultStore()
        history = store?.scans() ?? []
        refreshAccess()
    }

    func refreshAccess() {
        hasFullDiskAccess = FileManager.default.isReadableFile(atPath: "/Library/Application Support/com.apple.TCC/TCC.db")
    }

    // MARK: values

    func value(_ n: NodeIndex) -> Int64 {
        guard let t = tree else { return 0 }
        let k = Int(n)
        if sizeMode == .reclaim { return t.flags[k].contains(.unaccounted) ? 0 : t.reclaim[k] }
        return t.disk[k]
    }

    func delta(_ n: NodeIndex) -> Int64? { changes?.delta[safe: Int(n)] ?? nil }

    func safety(_ n: NodeIndex) -> Safety { tree.map { Classifier.safety($0, n) } ?? .notAFile }

    func composition(_ n: NodeIndex) -> [(Kind, Double)] {
        if let c = compositionCache[n] { return c }
        guard let t = tree else { return [] }
        var m: [Kind: Double] = [:]
        for c in t.children[Int(n)] { let v = Double(value(c)); if v > 0 { m[t.dominant[Int(c)], default: 0] += v } }
        let total = m.values.reduce(0, +)
        let out = total > 0 ? m.sorted { $0.value > $1.value }.map { ($0.key, $0.value / total) } : []
        compositionCache[n] = out
        return out
    }

    var regenerableTotal: Int64 {
        guard let t = tree else { return 0 }
        // top-most regenerable folders, so nested ones are not counted twice
        var sum: Int64 = 0
        var stack: [NodeIndex] = [0]
        while let n = stack.popLast() {
            if n != 0 && Classifier.safety(t, n) == .regenerable && t.sync[Int(n)] == .none { sum += t.reclaim[Int(n)]; continue }
            for c in t.children[Int(n)] where t.disk[Int(c)] > 50_000_000 { stack.append(c) }
        }
        return sum
    }

    /// Capacity bar segments: unique bytes per kind, then shared, unaccounted, other volumes.
    private(set) var kindTotals: [(Kind, Int64)] = []
    /// Shared blocks APFS could not attribute to a single folder (partial clones).
    private(set) var sharedTotal: Int64 = 0

    private func computeKindTotals() {
        guard let t = tree else { kindTotals = []; sharedTotal = 0; return }
        var m = [Int64](repeating: 0, count: Kind.allCases.count)
        for i in 0..<t.count {
            if t.flags[i].contains(.unaccounted) { continue }
            let kids = t.children[i]
            // own share: a leaf's private bytes, or blocks attributed at this folder (clone families, hard links)
            let own = kids.isEmpty ? t.reclaim[i] : t.reclaim[i] - kids.reduce(Int64(0)) { $0 + t.reclaim[Int($1)] }
            if own > 0 { m[Int((kids.isEmpty ? t.kind[i] : t.dominant[i]).rawValue)] += own }
        }
        kindTotals = Kind.allCases.compactMap { k in m[Int(k.rawValue)] > 0 && k != .system ? (k, m[Int(k.rawValue)]) : nil }
            .sorted { $0.1 > $1.1 }
        sharedTotal = t.unattributedShared
    }

    @ObservationIgnored private var changedCache: (version: Int, list: [NodeIndex])?

    /// Nodes that changed most since the baseline, preferring the deepest node that carries the change.
    func changedMost() -> [NodeIndex] {
        if let c = changedCache, c.version == version { return c.list }
        guard let t = tree, let c = changes else { return [] }
        var cands: [(NodeIndex, Int64)] = []
        for i in 1..<t.count { if let d = c.delta[i], abs(d) > 500_000_000, !t.flags[i].contains(.aggregate) { cands.append((NodeIndex(i), d)) } }
        cands.sort { abs($0.1) > abs($1.1) }
        var out: [NodeIndex] = []
        for (n, d) in cands where out.count < 6 {
            if let ci = out.firstIndex(where: { t.isAncestor($0, of: n) }), let pd = c.delta[Int(out[ci])], abs(d) > abs(pd) * 7 / 10 { out[ci] = n; continue }
            if out.contains(where: { t.isAncestor($0, of: n) || t.isAncestor(n, of: $0) }) { continue }
            out.append(n)
        }
        changedCache = (version, out)
        return out
    }

    // MARK: navigation

    func open(_ n: NodeIndex, from rect: CGRect?) {
        guard let t = tree, t.isDirectory(n) || !t.children[Int(n)].isEmpty else { selected = n; return }
        stack = t.ancestors(of: n)
        selected = nil
        nav = NavEvent(inward: true, from: rect, focus: nil)
    }

    func up() { go(toDepth: stack.count - 2) }

    func go(toDepth d: Int) {
        guard d >= 0, d < stack.count - 1 else { return }
        let prev = stack[d + 1]
        stack = Array(stack.prefix(d + 1))
        selected = prev
        nav = NavEvent(inward: false, from: nil, focus: prev)
    }

    /// Shows `n` selected inside its parent folder.
    func reveal(_ n: NodeIndex) {
        guard let t = tree else { return }
        let p = n == 0 ? NodeIndex(0) : t.parent[Int(n)]
        stack = t.ancestors(of: p)
        selected = n == 0 ? nil : n
        nav = NavEvent(inward: true, from: nil, focus: nil)
    }

    // MARK: scanning

    func scan(root: String? = nil) {
        if case .scanning = scanState { return }
        if let root { scanRoot = root }
        refreshAccess()
        let p = ScanProgress()
        activeProgress = p
        scanState = .scanning
        scanStarted = Date()
        progress = p.snapshot()
        let rootPath = scanRoot
        let whole = isWholeVolume
        let fda = hasFullDiskAccess
        Task { [weak self] in
            while let self, case .scanning = self.scanState {
                self.progress = p.snapshot()
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        let storeRef = store
        Task.detached(priority: .userInitiated) {
            do {
                let opts = whole ? ScanOptions.dataVolume() : ScanOptions(root: rootPath)
                let t = try Scanner.scan(opts, progress: p)
                let vol = VolumeInfo.read(path: rootPath)
                var rec: Reconciliation?
                if whole, let vol {
                    let r = Reconciliation(tree: t, volume: vol)
                    t.addUnaccounted(r)
                    rec = r
                }
                // compare with the latest earlier scan of the same root, then save this one
                // compare only with a scan that could read the same folders
                var change: ChangeSet?
                if let storeRef, let base = storeRef.scans(root: rootPath).first(where: { $0.fullDiskAccess == fda }) {
                    change = ChangeSet(tree: t, baseline: base, sizes: storeRef.sizes(scanID: base.id))
                }
                let scanID = try? storeRef?.save(t, volume: vol, fullDiskAccess: fda)
                let hist = storeRef?.scans() ?? []
                await MainActor.run { [change, rec] in
                    self.finish(tree: t, volume: vol, recon: rec, changes: change, history: hist, fromSaved: false)
                }
                // keep this scan so the next launch can show it at once
                if let data = try? t.archive(volume: vol, scanID: scanID, fullDiskAccess: fda) {
                    try? data.write(to: TreeCache.url(for: rootPath), options: .atomic)
                }
            } catch ScanError.cancelled {
                await MainActor.run { self.scanState = .idle; self.showingSavedScan = false }
            } catch {
                await MainActor.run { self.scanState = .failed("\(error)") }
            }
        }
    }

    func cancelScan() { activeProgress?.cancel() }

    /// Opens the saved last scan immediately, then rescans in the background.
    func launch() {
        guard tree == nil, case .idle = scanState else { return }
        let args = ProcessInfo.processInfo.arguments
        let url = TreeCache.url(for: scanRoot)
        guard !args.contains("--fresh"), FileManager.default.fileExists(atPath: url.path) else { scan(); return }
        scanState = .loading
        let storeRef = store
        let whole = isWholeVolume
        Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url), let (t, h) = try? ScanTree.unarchive(data) else {
                await MainActor.run { self.scanState = .idle; self.scan() }
                return
            }
            var rec: Reconciliation?
            if whole, let v = h.volume {
                // the "Not in any folder" node has no reclaim, so the root figure is unchanged by it
                rec = Reconciliation(tree: t, volume: v)
            }
            var change: ChangeSet?
            if let storeRef, let base = storeRef.scans(root: h.rootPath)
                .first(where: { $0.fullDiskAccess == h.fullDiskAccess && $0.id != h.scanID && $0.date < h.scannedAt }) {
                change = ChangeSet(tree: t, baseline: base, sizes: storeRef.sizes(scanID: base.id))
            }
            let hist = storeRef?.scans() ?? []
            await MainActor.run { [change, rec] in
                self.finish(tree: t, volume: h.volume, recon: rec, changes: change, history: hist, fromSaved: true)
                self.scan()
            }
        }
    }

    private func finish(tree t: ScanTree, volume v: VolumeInfo?, recon r: Reconciliation?, changes c: ChangeSet?, history h: [ScanStore.ScanRecord], fromSaved: Bool) {
        // keep the user's place when a newer scan replaces the one on screen
        let oldStack = tree.map { old in stack.map { old.names(of: $0) } } ?? []
        let oldSelected = tree.flatMap { old in selected.map { old.names(of: $0) } }
        let replacing = tree != nil
        tree = t; volume = v; recon = r; changes = c; history = h
        showingSavedScan = fromSaved
        var newStack: [NodeIndex] = [0]
        for names in oldStack.dropFirst() { if let n = t.node(atNames: names) { newStack.append(n) } else { break } }
        stack = newStack
        selected = oldSelected.flatMap { t.node(atNames: $0) }
        compositionCache.removeAll()
        computeKindTotals()
        version += 1
        scanState = .idle
        if !query.isEmpty { scheduleSearch() }
        if replacing && !fromSaved { show(Toast(text: "Updated to the scan that just finished.")) }
        if UITour.outDir != nil && !fromSaved && !tourStarted { tourStarted = true; Task { await UITour.run(self) } }
    }

    func chooseFolderAndScan() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Scan"
        if panel.runModal() == .OK, let url = panel.url { scan(root: url.path) }
    }

    func scanWholeDisk() { scan(root: "/System/Volumes/Data") }

    // MARK: search

    private func scheduleSearch() {
        searchTask?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty, let t = tree else { matchMask = nil; matchList = []; return }
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            if Task.isCancelled { return }
            let result = await Task.detached(priority: .userInitiated) { () -> ([Bool], [NodeIndex]) in
                var mask = [Bool](repeating: false, count: t.count)
                var hits: [NodeIndex] = []
                for i in 1..<t.count where !t.flags[i].contains(.aggregate) {
                    if t.name[i].range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                        hits.append(NodeIndex(i))
                        var n = NodeIndex(i)
                        while n > 0 && !mask[Int(n)] { mask[Int(n)] = true; n = t.parent[Int(n)] }
                    }
                }
                mask[0] = true
                hits.sort { t.disk[Int($0)] > t.disk[Int($1)] }
                // keep the largest, skipping hits inside an already listed hit
                var list: [NodeIndex] = []
                for h in hits where list.count < 30 { if !list.contains(where: { t.isAncestor($0, of: h) }) { list.append(h) } }
                return (mask, list)
            }.value
            if Task.isCancelled { return }
            self?.matchMask = result.0
            self?.matchList = result.1
        }
    }

    func isDimmed(_ n: NodeIndex) -> Bool {
        guard let m = matchMask else { return false }
        return !(m[safe: Int(n)] ?? false)
    }

    // MARK: Finder and Trash

    func revealInFinder(_ n: NodeIndex) {
        guard let t = tree else { return }
        let url = URL(fileURLWithPath: t.finderPath(of: n))
        if t.flags[Int(n)].contains(.aggregate) {
            NSWorkspace.shared.open(URL(fileURLWithPath: t.finderPath(of: t.parent[Int(n)])))
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func copyPath(_ n: NodeIndex) {
        guard let t = tree else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(t.finderPath(of: n), forType: .string)
        show(Toast(text: "Copied the path."))
    }

    /// Why a node cannot be moved to the Trash, or nil if it can.
    func trashBlocker(_ n: NodeIndex) -> String? {
        guard let t = tree else { return "No scan." }
        let f = t.flags[Int(n)]
        if n == 0 { return isWholeVolume ? "This is the whole disk." : "This is the folder you scanned. Scan its parent folder to remove it." }
        if f.contains(.unaccounted) || f.contains(.mountPoint) { return "This is not a file you can move to the Trash." }
        if f.contains(.aggregate) { return "These are many small files. Reveal the folder in Finder to pick which to remove." }
        let p = t.finderPath(of: n)
        if Self.isProtected(p) { return "macOS needs this folder. Open it and remove what is inside instead." }
        if Classifier.inAppOwnedStore(t, n) || t.sync[Int(n)] == .photos {
            return "Mail, Messages and Photos manage this storage. Delete large items inside the app."
        }
        return nil
    }

    /// Folders the system or the home layout depends on. Their contents can be trashed; they cannot.
    static func isProtected(_ p: String) -> Bool {
        let home = NSHomeDirectory()
        let exact: Set<String> = ["/", "/Applications", "/Library", "/System", "/Users", "/private", "/opt", "/usr", "/bin", "/sbin",
                                  "/cores", "/Volumes", "/private/var", "/private/tmp", "/private/etc", "/opt/homebrew",
                                  home, home + "/Library", home + "/Library/Application Support", home + "/Library/Containers",
                                  home + "/Library/Group Containers", home + "/Library/Caches", home + "/Library/Preferences",
                                  home + "/Library/Mobile Documents", home + "/Library/CloudStorage", home + "/Library/Developer",
                                  home + "/Desktop", home + "/Documents", home + "/Downloads", home + "/Pictures", home + "/Movies",
                                  home + "/Music", home + "/Applications", home + "/Public", home + "/.Trash"]
        if exact.contains(p) { return true }
        let prefixes = ["/System/", "/usr/", "/bin/", "/sbin/", "/private/var/db/", "/private/var/vm", "/Library/Apple/", "/private/etc/"]
        return prefixes.contains { p.hasPrefix($0) }
    }

    func performTrash(_ n: NodeIndex) {
        guard let t = tree else { return }
        let path = t.finderPath(of: n)
        let name = t.name[Int(n)]
        let predicted = t.reclaim[Int(n)]
        let before = VolumeInfo.freeBytes() ?? 0
        var result: NSURL?
        NSLog("Truesize trash: %@", path)
        do {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &result)
        } catch {
            show(Toast(text: "Couldn’t move “\(name)” to the Trash: \(error.localizedDescription)"))
            return
        }
        let wasSelectedParent = t.parent[Int(n)]
        t.detach(n)
        if let i = stack.firstIndex(of: n) { stack = Array(stack.prefix(i)) }
        selected = nil
        _ = wasSelectedParent
        compositionCache.removeAll()
        computeKindTotals()
        version += 1
        morphToken += 1
        if let url = result as URL? {
            measurements.insert(Measurement(name: name, originalPath: path, trashedURL: url, predicted: predicted, freeBefore: before), at: 0)
            startMeasuring()
        }
        show(Toast(text: "Moved “\(name)” to the Trash. Empty the Trash to get back about \(Fmt.bytes(predicted)).",
                   actionTitle: "Open Trash", action: {
                       NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/.Trash"))
                   }))
    }

    private func startMeasuring() {
        guard measureTimer == nil else { return }
        measureTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkMeasurements() }
        }
    }

    private func checkMeasurements() {
        var pending = false
        for i in measurements.indices where measurements[i].measured == nil {
            let m = measurements[i]
            let fm = FileManager.default
            if fm.fileExists(atPath: m.trashedURL.path) { pending = true; continue }
            if fm.fileExists(atPath: m.originalPath) {
                // put back from the Trash
                measurements[i].measured = -1
                continue
            }
            let now = VolumeInfo.freeBytes() ?? m.freeBefore
            measurements[i].measured = now - m.freeBefore
            let gained = now - m.freeBefore
            let pct = m.predicted > 0 ? Double(gained - m.predicted) / Double(m.predicted) * 100 : 0
            show(Toast(text: "Trash emptied. Free space grew by \(Fmt.bytes(gained)); predicted \(Fmt.bytes(m.predicted)) (\(pct >= 0 ? "+" : "")\(String(format: "%.1f", pct))%). Other apps writing at the same time can shift this."))
        }
        if !pending { measureTimer?.invalidate(); measureTimer = nil }
    }

    func show(_ t: Toast) {
        toast = t
        let id = t.id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(t.actionTitle == nil ? 6 : 10))
            if self?.toast?.id == id { self?.toast = nil }
        }
    }

    // MARK: layout

    private struct LayoutKey: Equatable { var root: NodeIndex; var mode: SizeMode; var size: CGSize; var version: Int }
    @ObservationIgnored private var layoutKey: LayoutKey?
    @ObservationIgnored private var layoutCache: [Tile] = []
    /// The layout before the latest change, for morph animations.
    @ObservationIgnored private(set) var previousLayout: [Tile] = []

    func layout(size: CGSize) -> [Tile] {
        let key = LayoutKey(root: current, mode: sizeMode, size: size, version: version)
        if key == layoutKey { return layoutCache }
        guard let t = tree else { return [] }
        var tiles: [Tile] = []
        let bounds = CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2)
        for (k, r) in Treemap.layout(items(t, of: current, area: bounds.width * bounds.height), in: bounds) {
            switch k {
            case .rest(let p):
                tiles.append(Tile(key: k, rect: r.insetBy(dx: 1, dy: 1), node: nil, owner: p, isGroup: false, level: 0, restCount: restCount(t, p, area: bounds.width * bounds.height)))
            case .node(let n):
                let hasKids = !t.children[Int(n)].isEmpty
                if hasKids && r.width > 76 && r.height > 56 {
                    let g = r.insetBy(dx: 2, dy: 2)
                    tiles.append(Tile(key: k, rect: g, node: n, owner: n, isGroup: true, level: 0))
                    let inner = CGRect(x: g.minX + 3, y: g.minY + 22, width: g.width - 6, height: g.height - 25)
                    for (ck, cr) in Treemap.layout(items(t, of: n, area: inner.width * inner.height), in: inner) {
                        switch ck {
                        case .rest(let p): tiles.append(Tile(key: ck, rect: cr.insetBy(dx: 1, dy: 1), node: nil, owner: p, isGroup: false, level: 1, restCount: restCount(t, p, area: inner.width * inner.height)))
                        case .node(let c): tiles.append(Tile(key: ck, rect: cr.insetBy(dx: 1, dy: 1), node: c, owner: c, isGroup: false, level: 1))
                        }
                    }
                } else {
                    tiles.append(Tile(key: k, rect: r.insetBy(dx: 1, dy: 1), node: n, owner: n, isGroup: false, level: 0))
                }
            }
        }
        layoutKey = key
        previousLayout = layoutCache
        layoutCache = tiles
        return tiles
    }

    private static let minTileArea: CGFloat = 40
    private static let maxTiles = 300

    private func visibleChildren(_ t: ScanTree, of n: NodeIndex, area: CGFloat) -> (shown: [NodeIndex], rest: Int64, restCount: Int) {
        let kids = t.children[Int(n)].filter { value($0) > 0 }.sorted { value($0) > value($1) }
        let total = kids.reduce(Int64(0)) { $0 + value($1) }
        guard total > 0 else { return ([], 0, 0) }
        let scale = area / CGFloat(total)
        var shown: [NodeIndex] = []
        var rest: Int64 = 0, restCount = 0
        for c in kids {
            if shown.count < Self.maxTiles && CGFloat(value(c)) * scale >= Self.minTileArea { shown.append(c) }
            else { rest += value(c); restCount += 1 }
        }
        if restCount == 1, let only = kids.first(where: { !shown.contains($0) }) { shown.append(only); rest = 0; restCount = 0 }
        return (shown, rest, restCount)
    }

    private func items(_ t: ScanTree, of n: NodeIndex, area: CGFloat) -> [Treemap.Item<TileKey>] {
        let v = visibleChildren(t, of: n, area: area)
        var items = v.shown.map { Treemap.Item(id: TileKey.node($0), value: Double(value($0))) }
        if v.rest > 0 { items.append(Treemap.Item(id: .rest(n), value: Double(v.rest))) }
        return items
    }

    private func restCount(_ t: ScanTree, _ n: NodeIndex, area: CGFloat) -> Int { visibleChildren(t, of: n, area: area).restCount }
}

extension Array {
    subscript(safe i: Int) -> Element? { i >= 0 && i < count ? self[i] : nil }
}
