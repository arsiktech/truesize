import SwiftUI
import TruesizeCore

/// Everything the canvas needs to draw one tile, computed on the main actor.
struct StyledTile {
    var key: TileKey
    var rect: CGRect
    var isGroup: Bool
    var fill: Color
    var title: String
    var subtitle: String
    var badges: String
    var composition: [(Color, Double)]
    var hatched: Bool
    var dim: Bool
    var selected: Bool
    var hovered: Bool
}

struct TreemapView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverPoint: CGPoint?
    @State private var zoom: CGFloat = 1
    @State private var zoomFrom: CGRect = .zero
    @State private var zoomInward = true
    @State private var morph: CGFloat = 1
    @State private var morphFrom: [TileKey: CGRect] = [:]
    @State private var mapSize: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            let tiles = model.layout(size: geo.size)
            let hovered = hoverPoint.flatMap { hit($0, in: tiles) }
            let styled = tiles.map { style($0, hovered: hovered?.key == $0.key) }
            TreemapCanvas(tiles: styled, morph: morph, from: morphFrom, dark: scheme == .dark)
                .modifier(ZoomEffect(progress: zoom, from: zoomFrom, size: geo.size, inward: zoomInward, reduceMotion: reduceMotion))
                .contentShape(Rectangle())
                .onContinuousHover(coordinateSpace: .local) { phase in
                    switch phase {
                    case .active(let p): hoverPoint = p
                    case .ended: hoverPoint = nil
                    }
                }
                .gesture(SpatialTapGesture().onEnded { v in tap(at: v.location, tiles: tiles) })
                .contextMenu { menu(for: hovered) }
                .overlay(alignment: .topLeading) {
                    if let h = hovered, let p = hoverPoint, zoom >= 1, morph >= 1 {
                        Tooltip(tile: h).fixedSize().modifier(PlaceNear(point: p, bounds: geo.size))
                            .allowsHitTesting(false)
                    }
                }
                .onChange(of: model.nav) { _, nav in if let nav { animateNav(nav, size: geo.size) } }
                .onChange(of: model.morphToken) { _, _ in animateMorph() }
                .onChange(of: geo.size, initial: true) { _, s in model.mapSize = s }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Disk map of \(model.tree.map { $0.name[Int(model.current)] } ?? "")")
                .accessibilityChildren { accessibilityTiles(tiles) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: styling

    private func style(_ t: Tile, hovered: Bool) -> StyledTile {
        guard let tree = model.tree else {
            return StyledTile(key: t.key, rect: t.rect, isGroup: false, fill: .gray, title: "", subtitle: "", badges: "", composition: [], hatched: false, dim: false, selected: false, hovered: false)
        }
        let dark = scheme == .dark
        guard let n = t.node else {
            let v = Int64(t.rect.width * t.rect.height)
            _ = v
            let count = t.restCount
            return StyledTile(key: t.key, rect: t.rect, isGroup: false, fill: Palette.neutral(dark: dark),
                              title: "\(count.formatted()) smaller items", subtitle: "", badges: "", composition: [],
                              hatched: false, dim: model.matchMask != nil, selected: false, hovered: hovered)
        }
        let k = Int(n)
        let f = tree.flags[k]
        let kind = tree.children[k].isEmpty ? tree.kind[k] : tree.dominant[k]
        let fill: Color = model.colorMode == .change ? Palette.change(model.delta(n), maxDelta: maxDelta, dark: dark) : Palette.kind(kind, dark: dark)
        let sub = model.colorMode == .change ? Fmt.delta(model.delta(n)) : Fmt.bytes(model.value(n))
        var badges = ""
        switch tree.sync[k] {
        case .iCloudDrive, .photos, .cloudStorage: badges += "☁︎"
        case .syncthing: badges += "⇄"
        case .none: break
        }
        // "≥" only where the unknown part could change the picture (15%+)
        if model.sizeMode == .reclaim && f.contains(.lowerBound) && Double(tree.reclaimUpperBound(n) - tree.reclaim[k]) >= Double(tree.reclaim[k]) * 0.15 {
            badges += badges.isEmpty ? "≥" : " ≥"
        }
        var comp: [(Color, Double)] = []
        if !t.isGroup && !tree.children[k].isEmpty && model.colorMode == .type && t.rect.width > 70 && t.rect.height > 60 {
            let parts = model.composition(n)
            // a one-colour strip says nothing; show it only for mixed folders
            if parts.count >= 2 && parts[1].1 >= 0.05 { comp = parts.map { (Palette.light($0.0), $0.1) } }
        }
        return StyledTile(key: t.key, rect: t.rect, isGroup: t.isGroup, fill: fill, title: tree.name[k], subtitle: sub,
                          badges: badges, composition: comp, hatched: f.contains(.unaccounted) || f.contains(.mountPoint),
                          dim: model.isDimmed(n), selected: model.selected == n, hovered: hovered)
    }

    private var maxDelta: Int64 {
        guard let t = model.tree else { return 1 }
        return t.children[Int(model.current)].compactMap { model.delta($0).map(abs) }.max() ?? 1
    }

    // MARK: interaction

    private func hit(_ p: CGPoint, in tiles: [Tile]) -> Tile? {
        tiles.last { $0.rect.contains(p) }
    }

    private func tap(at p: CGPoint, tiles: [Tile]) {
        guard let t = hit(p, in: tiles) else { return }
        hoverPoint = nil
        switch t.key {
        case .rest(let parent):
            if parent == model.current { return }
            let groupRect = tiles.first { $0.key == .node(parent) }?.rect ?? t.rect
            model.open(parent, from: groupRect)
        case .node(let n):
            guard let tree = model.tree else { return }
            if !tree.children[Int(n)].isEmpty && !tree.flags[Int(n)].contains(.aggregate) { model.open(n, from: t.rect) }
            else { model.selected = n }
        }
    }

    @ViewBuilder private func menu(for tile: Tile?) -> some View {
        if let tile, let n = tile.node, let tree = model.tree {
            if !tree.children[Int(n)].isEmpty { Button("Open") { model.open(n, from: tile.rect) } }
            Button("Show Details") { model.selected = n }
            Divider()
            Button("Reveal in Finder") { model.revealInFinder(n) }
            Button("Copy Path") { model.copyPath(n) }
            Divider()
            Button("Move to Trash…") { model.trashTarget = n }.disabled(model.trashBlocker(n) != nil)
        }
    }

    private func animateNav(_ nav: NavEvent, size: CGSize) {
        morphFrom = [:]; morph = 1
        if reduceMotion { zoomFrom = CGRect(origin: .zero, size: size); fade(); return }
        if nav.inward, let r = nav.from, r.width > 1 {
            zoomFrom = r; zoomInward = true
        } else if !nav.inward, let f = nav.focus, let r = model.layout(size: size).first(where: { $0.key == .node(f) })?.rect, r.width > 1 {
            zoomFrom = r; zoomInward = false
        } else {
            zoomFrom = CGRect(origin: .zero, size: size); zoomInward = true
        }
        fade()
    }

    private func fade() {
        var tr = Transaction(); tr.disablesAnimations = true
        withTransaction(tr) { zoom = 0 }
        Task { @MainActor in
            withAnimation(.spring(duration: 0.42, bounce: 0)) { zoom = 1 }
        }
    }

    private func animateMorph() {
        guard !reduceMotion else { return }
        morphFrom = Dictionary(model.previousLayout.map { ($0.key, $0.rect) }, uniquingKeysWith: { a, _ in a })
        var tr = Transaction(); tr.disablesAnimations = true
        withTransaction(tr) { morph = 0 }
        Task { @MainActor in
            withAnimation(.spring(duration: 0.5, bounce: 0)) { morph = 1 }
        }
    }

    private func accessibilityTiles(_ tiles: [Tile]) -> some View {
        ForEach(tiles.filter { $0.level == 0 }, id: \.key) { t in
            let name = t.node.flatMap { n in model.tree?.name[Int(n)] } ?? "Smaller items"
            Rectangle().accessibilityLabel("\(name), \(t.node.map { Fmt.bytes(model.value($0)) } ?? "")")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    if let n = t.node, let tree = model.tree {
                        if tree.children[Int(n)].isEmpty || tree.flags[Int(n)].contains(.aggregate) { model.selected = n } else { model.open(n, from: t.rect) }
                    } else { model.open(t.owner, from: t.rect) }
                }
        }
    }
}

// MARK: drawing

struct TreemapCanvas: View, @preconcurrency Animatable {
    var tiles: [StyledTile]
    var morph: CGFloat
    var from: [TileKey: CGRect]
    var dark: Bool

    var animatableData: CGFloat {
        get { morph }
        set { morph = newValue }
    }

    var body: some View {
        Canvas(opaque: false, rendersAsynchronously: false) { ctx, _ in
            for t in tiles { draw(t, in: &ctx) }
        }
    }

    private func lerp(_ a: CGRect, _ b: CGRect, _ p: CGFloat) -> CGRect {
        CGRect(x: a.minX + (b.minX - a.minX) * p, y: a.minY + (b.minY - a.minY) * p,
               width: a.width + (b.width - a.width) * p, height: a.height + (b.height - a.height) * p)
    }

    private func draw(_ t: StyledTile, in ctx: inout GraphicsContext) {
        var r = t.rect
        var alpha: CGFloat = 1
        if morph < 1 {
            if let f = from[t.key] { r = lerp(f, t.rect, morph) } else { alpha = morph }
        }
        guard r.width > 0.5, r.height > 0.5 else { return }
        var c = ctx
        c.opacity = (t.dim ? 0.18 : 1) * alpha
        if t.isGroup { drawGroup(t, r, &c) } else { drawTile(t, r, &c) }
    }

    private func drawGroup(_ t: StyledTile, _ r: CGRect, _ c: inout GraphicsContext) {
        let shape = Path(roundedRect: r, cornerRadius: 7, style: .continuous)
        c.fill(shape, with: .color(dark ? Color.white.opacity(0.07) : Color.black.opacity(0.055)))
        if t.hovered { c.stroke(shape, with: .color(.accentColor.opacity(0.35)), lineWidth: 1.5) }
        if t.selected { c.stroke(shape, with: .color(.accentColor), lineWidth: 2.5) }
        guard r.width > 40 else { return }
        let size = c.resolve(Text(t.subtitle).font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(.secondary))
        let sw = size.measure(in: CGSize(width: 200, height: 20)).width
        let showSize = r.width > sw + 60
        let titleWidth = r.width - 16 - (showSize ? sw + 8 : 0)
        let title = c.resolve(Text(TextFit.fit(t.title, width: titleWidth, size: 11.5, in: c)).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.primary.opacity(0.78)))
        c.draw(title, at: CGPoint(x: r.minX + 8, y: r.minY + 11), anchor: .leading)
        if showSize { c.draw(size, at: CGPoint(x: r.maxX - 8, y: r.minY + 11), anchor: .trailing) }
    }

    private func drawTile(_ t: StyledTile, _ r: CGRect, _ c: inout GraphicsContext) {
        let radius = min(5, r.width / 4, r.height / 4)
        let shape = Path(roundedRect: r, cornerRadius: radius, style: .continuous)
        c.fill(shape, with: .color(t.fill))
        if t.hatched {
            var stripes = Path()
            var x = r.minX - r.height
            while x < r.maxX { stripes.move(to: CGPoint(x: x, y: r.maxY)); stripes.addLine(to: CGPoint(x: x + r.height, y: r.minY)); x += 8 }
            var cc = c
            cc.clip(to: shape)
            cc.stroke(stripes, with: .color(dark ? .white.opacity(0.08) : .black.opacity(0.08)), lineWidth: 3)
        } else if r.width > 3 && r.height > 3 {
            // cushion shading: light from the top left, shade towards the bottom right
            let big = max(r.width, r.height)
            c.fill(shape, with: .radialGradient(Gradient(colors: [.white.opacity(dark ? 0.20 : 0.30), .white.opacity(0)]),
                                                center: CGPoint(x: r.minX + r.width * 0.3, y: r.minY + r.height * 0.22), startRadius: 0, endRadius: big * 0.72))
            c.fill(shape, with: .radialGradient(Gradient(colors: [.black.opacity(dark ? 0.26 : 0.18), .black.opacity(0)]),
                                                center: CGPoint(x: r.minX + r.width * 0.78, y: r.minY + r.height * 0.95), startRadius: 0, endRadius: big * 0.7))
        }
        if t.hovered { c.fill(shape, with: .color(.white.opacity(0.10))) }
        c.stroke(shape, with: .color(.black.opacity(dark ? 0.35 : 0.16)), lineWidth: 0.5)

        let textColor: Color = t.hatched ? .secondary : .white
        let bigTile = r.width > 220 && r.height > 110
        let pad: CGFloat = bigTile ? 10 : 7
        if r.width > 54 && r.height > 20 {
            let title = c.resolve(Text(TextFit.fit(t.title, width: r.width - pad * 2, size: bigTile ? 14 : 12, in: c))
                .font(.system(size: bigTile ? 14 : 12, weight: .semibold)).foregroundStyle(textColor))
            c.draw(title, at: CGPoint(x: r.minX + pad, y: r.minY + (bigTile ? 8 : 5)), anchor: .topLeading)
        }
        if r.width > 54 && r.height > 38 && !t.subtitle.isEmpty {
            let sub = c.resolve(Text(t.subtitle).font(.system(size: bigTile ? 12 : 11)).monospacedDigit().foregroundStyle(textColor.opacity(0.88)))
            c.draw(sub, at: CGPoint(x: r.minX + pad, y: r.minY + (bigTile ? 27 : 21)), anchor: .topLeading)
        }
        if !t.composition.isEmpty {
            let strip = CGRect(x: r.minX + 7, y: r.maxY - 10, width: r.width - 14, height: 4)
            var cc = c
            cc.clip(to: Path(roundedRect: strip, cornerRadius: 2))
            var x = strip.minX
            for (color, frac) in t.composition {
                let w = strip.width * frac
                cc.fill(Path(CGRect(x: x, y: strip.minY, width: w, height: strip.height)), with: .color(color))
                x += w
            }
        } else if !t.badges.isEmpty && r.width > 80 && r.height > 50 {
            let b = c.resolve(Text(t.badges).font(.system(size: 11, weight: .semibold)).foregroundStyle(textColor.opacity(0.9)))
            c.draw(b, at: CGPoint(x: r.maxX - 7, y: r.maxY - 6), anchor: .bottomTrailing)
        }
        if t.selected {
            c.stroke(Path(roundedRect: r.insetBy(dx: -2, dy: -2), cornerRadius: radius + 2), with: .color(.accentColor.opacity(0.3)), lineWidth: 4)
            c.stroke(Path(roundedRect: r.insetBy(dx: 1, dy: 1), cornerRadius: max(0, radius - 1)), with: .color(.accentColor), lineWidth: 2.5)
        }
    }

}

/// Fits a label into a width by measuring it, with an ellipsis. Results are
/// cached per string, size and width bucket so animation frames stay cheap.
enum TextFit {
    nonisolated(unsafe) private static var cache: [String: String] = [:]

    static func fit(_ s: String, width: CGFloat, size: CGFloat, in c: GraphicsContext) -> String {
        guard width > 12 else { return "" }
        let bucket = Int(width / 4)
        let key = "\(size)|\(bucket)|\(s)"
        if let hit = cache[key] { return hit }
        func w(_ x: String) -> CGFloat {
            c.resolve(Text(x).font(.system(size: size, weight: .semibold))).measure(in: CGSize(width: 10_000, height: 100)).width
        }
        let limit = CGFloat(bucket) * 4
        var out = s
        if w(s) > limit {
            var lo = 0, hi = s.count
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if w(String(s.prefix(mid)) + "…") <= limit { lo = mid } else { hi = mid - 1 }
            }
            out = lo == 0 ? "" : String(s.prefix(lo)) + "…"
        }
        if cache.count > 20_000 { cache.removeAll() }
        cache[key] = out
        return out
    }
}

/// Zooms the whole map from (or back to) a tile's rectangle.
struct ZoomEffect: ViewModifier, @preconcurrency Animatable {
    var progress: CGFloat
    var from: CGRect
    var size: CGSize
    var inward: Bool
    var reduceMotion: Bool

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content
            .transformEffect(reduceMotion ? .identity : transform)
            .opacity(0.25 + 0.75 * progress)
    }

    private var transform: CGAffineTransform {
        guard size.width > 0, size.height > 0, from.width > 0, from.height > 0, progress < 1 else { return .identity }
        let sx0, sy0, tx0, ty0: CGFloat
        if inward {
            sx0 = from.width / size.width; sy0 = from.height / size.height; tx0 = from.minX; ty0 = from.minY
        } else {
            sx0 = size.width / from.width; sy0 = size.height / from.height; tx0 = -from.minX * sx0; ty0 = -from.minY * sy0
        }
        let p = progress
        return CGAffineTransform(a: sx0 + (1 - sx0) * p, b: 0, c: 0, d: sy0 + (1 - sy0) * p, tx: tx0 * (1 - p), ty: ty0 * (1 - p))
    }
}

/// Positions a tooltip near the pointer, kept inside the map.
struct PlaceNear: ViewModifier {
    var point: CGPoint
    var bounds: CGSize
    @State private var size: CGSize = .zero

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .offset(x: clampX, y: clampY)
    }
    private var clampX: CGFloat {
        let x = point.x + 16
        return x + size.width > bounds.width - 6 ? max(6, point.x - size.width - 12) : x
    }
    private var clampY: CGFloat {
        let y = point.y + 16
        return y + size.height > bounds.height - 6 ? max(6, point.y - size.height - 12) : y
    }
}

struct Tooltip: View {
    @Environment(AppModel.self) private var model
    var tile: Tile

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let t = model.tree, let n = tile.node {
                let k = Int(n)
                Text(t.name[k]).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                Text(t.displayPath(of: n)).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                    .padding(.bottom, 3)
                row("You’d get back", Fmt.bytes(t.flags[k].contains(.unaccounted) ? 0 : t.reclaim[k]), bold: true)
                row("On disk", Fmt.bytes(t.disk[k]))
                if abs(t.visible[k] - t.disk[k]) > max(t.disk[k] / 20, 10_000_000) && !t.flags[k].contains(.unaccounted) { row("Finder shows", Fmt.bytes(t.visible[k])) }
                if let c = model.changes { row("Since \(Fmt.scanDate(c.baseline.date))", Fmt.delta(model.delta(n))) }
                if !t.children[k].isEmpty && !t.flags[k].contains(.aggregate) {
                    Text("Click to open").font(.system(size: 11)).foregroundStyle(Color.accentColor).padding(.top, 2)
                }
            } else {
                Text("\(tile.restCount.formatted()) smaller items").font(.system(size: 12.5, weight: .semibold))
                Text("Too small to draw at this size. Open the folder to see them.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 190, maxWidth: 320, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
    }

    private func row(_ l: String, _ v: String, bold: Bool = false) -> some View {
        HStack {
            Text(l).foregroundStyle(.secondary)
            Spacer(minLength: 14)
            Text(v).monospacedDigit().fontWeight(bold ? .semibold : .regular)
        }.font(.system(size: 11.5))
    }
}
