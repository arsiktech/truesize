import SwiftUI
import TruesizeCore

struct InspectorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            let _ = model.version
            if let t = model.tree {
                let n = model.selected ?? model.current
                VStack(alignment: .leading, spacing: 0) {
                    if !model.query.trimmingCharacters(in: .whitespaces).isEmpty {
                        SearchResults()
                    } else if n == 0 && model.isWholeVolume {
                        DiskSummary(tree: t)
                    } else {
                        NodeDetails(tree: t, node: n)
                    }
                }
                .padding(16)
            } else {
                ContentUnavailableView("No scan yet", systemImage: "internaldrive", description: Text("The map appears when the scan finishes."))
                    .padding(.top, 60)
            }
        }
    }
}

// MARK: shared pieces

struct SectionLabel: View {
    var text: String
    var body: some View {
        Text(text.uppercased()).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.tertiary)
            .tracking(0.4).padding(.top, 20).padding(.bottom, 6)
    }
}

struct NodeList: View {
    @Environment(AppModel.self) private var model
    var nodes: [NodeIndex]
    var showDelta = false

    var body: some View {
        if let t = model.tree, !nodes.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(nodes.enumerated()), id: \.element) { i, n in
                    if i > 0 { Divider().padding(.leading, 26) }
                    Button { model.reveal(n) } label: {
                        HStack(spacing: 8) {
                            Circle().fill(dotColor(t, n)).frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(t.name[Int(n)]).lineLimit(1).truncationMode(.middle)
                                Text(context(t, n)).font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer(minLength: 6)
                            if showDelta {
                                let d = model.delta(n) ?? 0
                                Text(Fmt.delta(d)).monospacedDigit().fontWeight(.semibold).foregroundStyle(d > 0 ? Color.red : Color.green)
                            } else {
                                Text(Fmt.bytes(t.reclaim[Int(n)])).monospacedDigit().fontWeight(.semibold)
                            }
                        }
                        .font(.system(size: 12.5))
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.6)))
        }
    }

    private func dotColor(_ t: ScanTree, _ n: NodeIndex) -> Color {
        if showDelta { return (model.delta(n) ?? 0) > 0 ? .red : .green }
        return Palette.safety(Classifier.safety(t, n))
    }

    private func context(_ t: ScanTree, _ n: NodeIndex) -> String {
        let parent = t.parent[Int(n)]
        let where_ = parent >= 0 ? t.displayPath(of: parent) : ""
        return where_ + " · " + Classifier.safety(t, n).label
    }
}

/// Largest nodes under `root` by reclaim, skipping those inside a listed one,
/// descending until a node is a meaningful unit (file, regenerable folder, or small).
func biggest(_ t: ScanTree, under root: NodeIndex, limit: Int, kindFilter: ((NodeIndex) -> Bool)? = nil) -> [NodeIndex] {
    var out: [NodeIndex] = []
    var frontier: [NodeIndex] = t.children[Int(root)]
    // expand the biggest folders until we have a good spread of concrete items
    for _ in 0..<40 {
        frontier.sort { t.reclaim[Int($0)] > t.reclaim[Int($1)] }
        guard let i = frontier.firstIndex(where: { n in
            let k = Int(n)
            let s = Classifier.safety(t, n)
            return !t.children[k].isEmpty && !t.flags[k].contains(.aggregate) && s != .regenerable && t.sync[k] == .none
                && !t.flags[k].contains(.package)
        }), i < limit else { break }
        let n = frontier.remove(at: i)
        frontier.append(contentsOf: t.children[Int(n)])
    }
    frontier.sort { t.reclaim[Int($0)] > t.reclaim[Int($1)] }
    for n in frontier where out.count < limit {
        let k = Int(n)
        if t.flags[k].contains(.unaccounted) || t.flags[k].contains(.aggregate) || t.reclaim[k] <= 0 { continue }
        if let f = kindFilter, !f(n) { continue }
        out.append(n)
    }
    return out
}

// MARK: disk summary (root)

struct DiskSummary: View {
    @Environment(AppModel.self) private var model
    var tree: ScanTree

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "internaldrive.fill").font(.system(size: 20)).foregroundStyle(.white)
                .frame(width: 38, height: 38).background(Color.gray.gradient, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("Macintosh HD").font(.system(size: 15, weight: .semibold))
                Text("Data volume · scanned \(Fmt.scanDate(tree.scannedAt)) in \(Int(tree.duration)) s").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        VStack(alignment: .leading, spacing: 2) {
            Text("Regenerable space you could get back").font(.system(size: 11.5)).foregroundStyle(.secondary)
            Text(Fmt.bytes(model.regenerableTotal)).font(.system(size: 28, weight: .bold)).monospacedDigit().foregroundStyle(.green)
            Text("Caches, build output and installers. Apps and tools recreate them when needed.").font(.system(size: 11.5)).foregroundStyle(.tertiary)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.6)))
        .padding(.top, 16)

        SectionLabel(text: "Biggest regenerable")
        NodeList(nodes: biggestRegenerable)
        SectionLabel(text: "Biggest of everything")
        NodeList(nodes: biggest(tree, under: 0, limit: 8))
        if let c = model.changes {
            SectionLabel(text: "Changed most since \(Fmt.scanDate(c.baseline.date))")
            NodeList(nodes: model.changedMost(), showDelta: true)
        }
        if let m = model.measurements.first {
            SectionLabel(text: "Last deletion")
            MeasurementRow(m: m)
        }
    }

    private var biggestRegenerable: [NodeIndex] {
        var out: [NodeIndex] = []
        var stack: [NodeIndex] = [0]
        while let n = stack.popLast() {
            for c in tree.children[Int(n)] where tree.reclaim[Int(c)] > 200_000_000 {
                if Classifier.safety(tree, c) == .regenerable && tree.sync[Int(c)] == .none { out.append(c) } else { stack.append(c) }
            }
        }
        return Array(out.sorted { tree.reclaim[Int($0)] > tree.reclaim[Int($1)] }.prefix(8))
    }

}

struct MeasurementRow: View {
    var m: Measurement
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(m.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
            HStack {
                Text("Predicted").foregroundStyle(.secondary); Spacer(); Text(Fmt.bytes(m.predicted)).monospacedDigit()
            }
            HStack {
                Text("Measured").foregroundStyle(.secondary); Spacer()
                if let x = m.measured {
                    Text(x < 0 && x == -1 ? "Put back" : Fmt.bytes(x)).monospacedDigit().fontWeight(.semibold)
                } else {
                    Text("Waiting for the Trash to be emptied").foregroundStyle(.tertiary)
                }
            }
        }
        .font(.system(size: 12))
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: node details

struct NodeDetails: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    var tree: ScanTree
    var node: NodeIndex

    var body: some View {
        let k = Int(node)
        let f = tree.flags[k]
        let isFolder = !tree.children[k].isEmpty
        let kind = isFolder ? tree.dominant[k] : tree.kind[k]
        let safety = Classifier.safety(tree, node)
        let notFile = f.contains(.unaccounted) || f.contains(.mountPoint)

        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon(isFolder: isFolder, f: f)).font(.system(size: 18)).foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(Palette.kind(kind, dark: scheme == .dark).gradient, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(tree.name[k]).font(.system(size: 15, weight: .semibold)).textSelection(.enabled)
                Text(tree.displayPath(of: node)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary).textSelection(.enabled)
            }
        }

        VStack(alignment: .leading, spacing: 2) {
            Text(notFile ? "Space used" : "You’d get back after emptying the Trash").font(.system(size: 11.5)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if f.contains(.lowerBound) && !notFile { Text("at least").font(.system(size: 13)).foregroundStyle(.secondary) }
                Text(Fmt.bytes(notFile ? tree.disk[k] : tree.reclaim[k])).font(.system(size: 28, weight: .bold)).monospacedDigit()
            }
            if f.contains(.lowerBound) && !notFile {
                Text("Up to \(Fmt.bytes(tree.reclaimUpperBound(node))), depending on which partial clones share blocks with each other.")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !notFile { ThreeSizes(visible: tree.visible[k], disk: tree.disk[k], reclaim: tree.reclaim[k]).padding(.top, 8) }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.6)))
        .padding(.top, 16)

        FlowChips(chips: chips(kind: kind, safety: safety, isFolder: isFolder, f: f)).padding(.top, 12)

        if let g = Classifier.guidance(tree, node) {
            Text(.init(g)).font(.system(size: 12.5)).foregroundStyle(.secondary).padding(.top, 12).fixedSize(horizontal: false, vertical: true)
        }

        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            if tree.newest[k] > 0 { GridRow { Text("Last changed").foregroundStyle(.tertiary); Text(Fmt.date(tree.newest[k])) } }
            if tree.fileCount[k] > 0 { GridRow { Text("Files").foregroundStyle(.tertiary); Text(Fmt.count(tree.fileCount[k])) } }
            if let c = model.changes {
                let d = model.delta(node)
                GridRow {
                    Text("Since \(Fmt.scanDate(c.baseline.date))").foregroundStyle(.tertiary)
                    Text(Fmt.delta(d)).foregroundStyle((d ?? 0) > 5_000_000 ? Color.red : (d ?? 0) < -5_000_000 ? Color.green : Color.primary)
                }
            }
        }
        .font(.system(size: 12)).monospacedDigit().padding(.top, 12)

        let blocker = model.trashBlocker(node)
        HStack(spacing: 8) {
            Button { model.revealInFinder(node) } label: { Label("Reveal in Finder", systemImage: "folder").frame(maxWidth: .infinity) }
                .disabled(notFile)
            Button { model.trashTarget = node } label: { Label("Move to Trash…", systemImage: "trash").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).disabled(blocker != nil)
        }
        .controlSize(.large)
        .padding(.top, 14)
        if let blocker { Text(blocker).font(.system(size: 11.5)).foregroundStyle(.tertiary).padding(.top, 6) }

        if !notFile, let why = explanation(f: f, k: k) {
            DisclosureGroup("Why these numbers differ") {
                Text(why).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
            }
            .font(.system(size: 12, weight: .semibold))
            .padding(.top, 14)
        }

        if isFolder && !f.contains(.aggregate) {
            SectionLabel(text: "Inside, by space you’d get back")
            NodeList(nodes: biggest(tree, under: node, limit: 7))
        }
    }

    private func icon(isFolder: Bool, f: NodeFlags) -> String {
        if f.contains(.unaccounted) { return "questionmark.square.dashed" }
        if f.contains(.mountPoint) { return "externaldrive" }
        if f.contains(.aggregate) { return "doc.on.doc.fill" }
        if f.contains(.package) { return "shippingbox.fill" }
        return isFolder ? "folder.fill" : "doc.fill"
    }

    private func chips(kind: Kind, safety: Safety, isFolder: Bool, f: NodeFlags) -> [Chip] {
        var c: [Chip] = [Chip(text: isFolder ? "Mostly \(kind.label.lowercased())" : kind.label, tone: .plain)]
        switch safety {
        case .regenerable: c.append(Chip(text: safety.label, tone: .good))
        case .yourCall: c.append(Chip(text: safety.label, tone: .warn))
        case .useTheApp, .notAFile: c.append(Chip(text: safety.label, tone: .plain))
        }
        let s = tree.sync[Int(node)]
        if s != .none { c.append(Chip(text: (s == .syncthing ? "⇄ " : "☁︎ ") + "Synced · " + s.label, tone: .bad)) }
        if f.contains(.sparse) { c.append(Chip(text: "Sparse files", tone: .plain)) }
        if f.contains(.dataless) { c.append(Chip(text: "Some files only in the cloud", tone: .plain)) }
        if f.contains(.sharesBlocks) { c.append(Chip(text: "Shares blocks", tone: .plain)) }
        if f.contains(.hardLinked) { c.append(Chip(text: "Hard links", tone: .plain)) }
        if f.contains(.purgeable) { c.append(Chip(text: "macOS can purge some", tone: .plain)) }
        if f.contains(.unreadable) { c.append(Chip(text: "Some folders unreadable", tone: .warn)) }
        return c
    }

    private func explanation(f: NodeFlags, k: Int) -> String? {
        var parts: [String] = []
        let vis = tree.visible[k], disk = tree.disk[k], rec = tree.reclaim[k]
        if vis > disk + max(disk / 10, 50_000_000) {
            if f.contains(.dataless) { parts.append("Finder counts files that are stored only in the cloud. They take no space on this Mac.") }
            if f.contains(.sparse) { parts.append("Some files are sparse: Finder shows their full length, but only the written parts are stored.") }
            if parts.isEmpty { parts.append("Finder shows the length of each file. Compressed and sparse files store less than that.") }
        }
        if rec < disk - max(disk / 50, 10_000_000) {
            if f.contains(.sharesBlocks) || f.contains(.hardLinked) {
                parts.append("Some blocks are shared with files outside this item (APFS clones or hard links). Deleting it frees only the blocks nobody else uses: \(Fmt.bytes(rec)) of \(Fmt.bytes(disk)).")
            }
        }
        if f.contains(.lowerBound) {
            parts.append("Some files are partial clones. APFS does not say which files share their blocks, so the real figure can be higher.")
        }
        if parts.isEmpty && vis == disk && disk == rec { return nil }
        if parts.isEmpty { parts.append("Finder shows file lengths. On disk counts allocated blocks. You’d get back counts only blocks no other file uses.") }
        return parts.joined(separator: "\n\n")
    }
}

struct ThreeSizes: View {
    var visible: Int64, disk: Int64, reclaim: Int64
    var body: some View {
        let mx = Double(max(visible, disk, reclaim, 1))
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
            row("Finder shows", visible, .gray, mx)
            row("On disk", disk, .accentColor, mx)
            row("You’d get back", reclaim, .green, mx)
        }
        .font(.system(size: 11.5))
    }
    private func row(_ l: String, _ v: Int64, _ c: Color, _ mx: Double) -> some View {
        GridRow {
            Text(l).foregroundStyle(.secondary)
            GeometryReader { g in
                Capsule().fill(.quaternary).overlay(alignment: .leading) {
                    Capsule().fill(c).frame(width: max(2, g.size.width * Double(max(v, 0)) / mx))
                }
            }.frame(height: 7)
            Text(Fmt.bytes(v)).monospacedDigit().fontWeight(.semibold).gridColumnAlignment(.trailing)
        }
    }
}

struct Chip: Hashable { enum Tone { case plain, good, warn, bad }; var text: String; var tone: Tone }

struct FlowChips: View {
    var chips: [Chip]
    var body: some View {
        FlowLayout(spacing: 5) {
            ForEach(chips, id: \.self) { c in
                Text(c.text).font(.system(size: 11)).lineLimit(1)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .foregroundStyle(color(c.tone))
                    .background(color(c.tone).opacity(c.tone == .plain ? 0.08 : 0.10), in: Capsule())
                    .overlay(Capsule().strokeBorder(color(c.tone).opacity(0.3)))
            }
        }
    }
    private func color(_ t: Chip.Tone) -> Color {
        switch t { case .plain: .secondary; case .good: .green; case .warn: .orange; case .bad: .red }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 300
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > w && x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
        return CGSize(width: w, height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > bounds.maxX && x > bounds.minX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
    }
}

struct SearchResults: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Text("Matches for “\(model.query)”").font(.system(size: 15, weight: .semibold))
        Text(model.matchList.isEmpty ? "No matches." : "Largest first. Click one to show it in the map.").font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.top, 2)
        NodeList(nodes: model.matchList).padding(.top, 12)
    }
}
