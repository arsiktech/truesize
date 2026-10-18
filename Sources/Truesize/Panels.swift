import SwiftUI
import TruesizeCore

// MARK: sidebar

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List {
            Section("Disk") {
                Button { model.scanWholeDisk() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "internaldrive").foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Macintosh HD")
                            if let v = model.volume {
                                Text("\(Fmt.bytes(v.free)) free").font(.system(size: 11)).foregroundStyle(.secondary)
                                ProgressView(value: Double(v.capacity - v.free), total: Double(max(v.capacity, 1)))
                                    .progressViewStyle(.linear).tint(Double(v.free) / Double(max(v.capacity, 1)) < 0.1 ? .orange : .accentColor)
                                    .controlSize(.mini)
                            }
                        }
                    }
                }.buttonStyle(.plain)
                if !model.isWholeVolume {
                    Label((model.tree?.rootPath as NSString?)?.lastPathComponent ?? "Folder", systemImage: "folder")
                }
                Button { model.chooseFolderAndScan() } label: { Label("Scan a Folder…", systemImage: "folder.badge.plus") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            }
            Section("Color by") {
                Picker("Color by", selection: $model.colorMode) {
                    Label("Type", systemImage: "square.grid.2x2").tag(ColorMode.type)
                    Label("Change", systemImage: "chart.line.uptrend.xyaxis").tag(ColorMode.change)
                }
                .pickerStyle(.inline).labelsHidden()
                Text(model.changes.map { "Change compares with \(Fmt.scanDate($0.baseline.date))." } ?? "Change needs an earlier scan with the same Full Disk Access setting. It works from your next scan on.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            if !model.history.isEmpty {
                Section("Scans") {
                    ForEach(model.history.filter { $0.root == model.scanRoot }.prefix(6)) { s in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Fmt.scanDate(s.date))
                            Text("\(Int(s.seconds)) s · \(compact(s.files)) files").font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        .foregroundStyle(s.id == model.history.first?.id ? .primary : .secondary)
                    }
                }
            }
            Section("Access") {
                if model.hasFullDiskAccess {
                    Label("Full Disk Access on", systemImage: "checkmark.shield").foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Full Disk Access off", systemImage: "exclamationmark.shield").foregroundStyle(.orange)
                        Text("Mail, Messages and some app folders are skipped. Turn it on for a complete map, then rescan.")
                            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                        Button("Open Privacy Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                        }.controlSize(.small)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func compact(_ n: Int64) -> String {
        n >= 1_000_000 ? String(format: "%.1f M", Double(n) / 1e6) : n.formatted()
    }
}

// MARK: capacity strip

struct CapacityStrip: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let _ = model.version
        if let v = model.volume, model.isWholeVolume, let r = model.recon {
            let used = v.capacity - v.free
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(Fmt.bytes(v.free)) free").font(.system(size: 15, weight: .semibold))
                    Text("of \(Fmt.bytes(v.capacity)) · \(Int((Double(used) / Double(v.capacity) * 100).rounded()))% used").foregroundStyle(.secondary)
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(Fmt.bytes(model.regenerableTotal)) regenerable").foregroundStyle(.green)
                    Spacer(minLength: 12)
                    reconciliation(r)
                }
                .font(.system(size: 12.5))
                bar(v, r)
                legend(v, r)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.6)))
        } else if let t = model.tree {
            HStack {
                Text(t.displayPath(of: 0)).font(.system(size: 13, weight: .semibold))
                Text("\(Fmt.bytes(t.reclaim[0])) you’d get back · \(Fmt.bytes(t.disk[0])) on disk · \(Fmt.count(t.totalFiles)) files").foregroundStyle(.secondary)
                Spacer()
            }
            .font(.system(size: 12.5))
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func reconciliation(_ r: Reconciliation) -> some View {
        let ok = abs(r.unaccountedFraction) < 0.08
        return HStack(spacing: 5) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(ok ? .green : .orange)
            Text("Map adds up to the disk total · \(Fmt.bytes(max(0, r.unaccounted))) not in any folder (\(String(format: "%.1f", max(0, r.unaccountedFraction) * 100))%)")
                .foregroundStyle(.secondary).lineLimit(1)
        }
        .font(.system(size: 12))
        .help("The scan found \(Fmt.bytes(r.attributed)) in files plus up to \(Fmt.bytes(r.unattributedShared)) shared by partial clones. The Data volume reports \(Fmt.bytes(r.volumeUsed)) used. The rest is file system metadata, snapshots and folders macOS would not let the scan read.")
    }

    private struct Segment: Identifiable { let id: String; let label: String; let bytes: Int64; let color: Color; let hatched: Bool }

    private func segments(_ v: VolumeInfo, _ r: Reconciliation) -> [Segment] {
        let dark = scheme == .dark
        var s = model.kindTotals.map { Segment(id: $0.0.label, label: $0.0.label, bytes: $0.1, color: Palette.kind($0.0, dark: dark), hatched: false) }
        if model.sharedTotal > 0 { s.append(Segment(id: "shared", label: "Partial clones", bytes: model.sharedTotal, color: Palette.neutral(dark: dark), hatched: false)) }
        if r.unaccounted > 0 { s.append(Segment(id: "un", label: "Not in any folder", bytes: r.unaccounted, color: Palette.kind(.system, dark: dark), hatched: true)) }
        if v.otherVolumes > 0 { s.append(Segment(id: "os", label: "macOS & other volumes", bytes: v.otherVolumes, color: Color.gray.opacity(0.55), hatched: true)) }
        return s
    }

    private func bar(_ v: VolumeInfo, _ r: Reconciliation) -> some View {
        let segs = segments(v, r)
        return GeometryReader { g in
            HStack(spacing: 1) {
                ForEach(segs) { s in
                    Rectangle().fill(s.color)
                        .overlay { if s.hatched { Hatch().stroke(.black.opacity(0.12), lineWidth: 2.5) } }
                        .frame(width: max(1, g.size.width * Double(s.bytes) / Double(v.capacity) - 1))
                        .help("\(s.label): \(Fmt.bytes(s.bytes))")
                }
                Spacer(minLength: 0)
            }
            .background(Color.green.opacity(scheme == .dark ? 0.16 : 0.12))
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .frame(height: 14)
        .animation(.spring(duration: 0.5, bounce: 0), value: v.free)
    }

    private func legend(_ v: VolumeInfo, _ r: Reconciliation) -> some View {
        FlowLayout(spacing: 12) {
            ForEach(segments(v, r)) { s in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2.5).fill(s.color).frame(width: 9, height: 9)
                    Text(s.label).foregroundStyle(.secondary)
                    Text(Fmt.bytes(s.bytes)).monospacedDigit().fontWeight(.semibold)
                }
            }
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2.5).fill(Color.green.opacity(0.3)).frame(width: 9, height: 9)
                Text("Free").foregroundStyle(.secondary)
                Text(Fmt.bytes(v.free)).monospacedDigit().fontWeight(.semibold)
            }
        }
        .font(.system(size: 11.5))
    }
}

struct Hatch: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        var x = r.minX - r.height
        while x < r.maxX { p.move(to: CGPoint(x: x, y: r.maxY)); p.addLine(to: CGPoint(x: x + r.height, y: r.minY)); x += 6 }
        return p
    }
}

// MARK: breadcrumbs + legend

struct Breadcrumbs: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let t = model.tree {
            HStack(spacing: 2) {
                Button { model.up() } label: { Image(systemName: "chevron.left").frame(width: 22, height: 22) }
                    .buttonStyle(.borderless).disabled(model.stack.count < 2).help("Enclosing folder (Esc)")
                ForEach(Array(model.stack.enumerated()), id: \.offset) { i, n in
                    if i > 0 { Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary).font(.system(size: 11)) }
                    Button(t.name[Int(n)]) { model.go(toDepth: i) }
                        .buttonStyle(.borderless)
                        .fontWeight(i == model.stack.count - 1 ? .semibold : .regular)
                        .foregroundStyle(i == model.stack.count - 1 ? .primary : .secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 12)
                if case .scanning = model.scanState {
                    RescanPill()
                } else {
                    Text("\(Fmt.bytes(model.value(model.current))) \(model.sizeMode == .reclaim ? "you’d get back" : "on disk")")
                        .font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .font(.system(size: 13))
        }
    }
}

struct MapLegend: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 14) {
            if model.colorMode == .change {
                if let c = model.changes {
                    Text("Since \(Fmt.scanDate(c.baseline.date))")
                    HStack(spacing: 6) {
                        Text("Shrank")
                        LinearGradient(colors: [Palette.change(-9_000_000_000, maxDelta: 9_000_000_000, dark: scheme == .dark), Palette.neutral(dark: scheme == .dark), Palette.change(9_000_000_000, maxDelta: 9_000_000_000, dark: scheme == .dark)], startPoint: .leading, endPoint: .trailing)
                            .frame(width: 110, height: 9).clipShape(RoundedRectangle(cornerRadius: 3))
                        Text("Grew")
                    }
                    Text("Grey: unchanged or not tracked").foregroundStyle(.tertiary)
                } else {
                    Text("Changes appear after your next scan.").foregroundStyle(.secondary)
                }
            } else {
                ForEach(Kind.allCases.filter { $0 != .system }, id: \.self) { k in
                    HStack(spacing: 5) { RoundedRectangle(cornerRadius: 2.5).fill(Palette.kind(k, dark: scheme == .dark)).frame(width: 9, height: 9); Text(k.label) }
                }
                Text("☁︎ ⇄ synced  ≥ at least").foregroundStyle(.tertiary).layoutPriority(-1)
            }
            Spacer(minLength: 8)
        }
        .font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
    }
}

// MARK: scanning

struct ScanningView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text(model.isWholeVolume ? "Scanning Macintosh HD" : "Scanning \((model.scanRoot as NSString).lastPathComponent)")
                .font(.system(size: 17, weight: .semibold))
            if let p = model.progress {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let secs = Int(ctx.date.timeIntervalSince(model.scanStarted))
                    Text("\(Fmt.count(p.files)) files · \(Fmt.count(p.dirs)) folders · \(Fmt.bytes(p.bytes)) · \(secs) s")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                Text(displayPath(p.current)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 520)
            }
            if !model.hasFullDiskAccess {
                Text("Full Disk Access is off, so some protected folders will be counted as “not in any folder”.")
                    .font(.system(size: 12)).foregroundStyle(.orange).multilineTextAlignment(.center).frame(maxWidth: 420)
            }
            Button("Cancel") { model.cancelScan() }.keyboardShortcut(.cancelAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func displayPath(_ p: String) -> String {
        var s = p
        if s.hasPrefix("/System/Volumes/Data/") { s.removeFirst("/System/Volumes/Data".count) }
        return s.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }
}
