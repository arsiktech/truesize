import CoreGraphics

/// Squarified treemap (Bruls, Huizing & van Wijk, 2000).
public enum Treemap {
    public struct Item<ID: Hashable>: Sendable where ID: Sendable {
        public var id: ID
        public var value: Double
        public init(id: ID, value: Double) { self.id = id; self.value = value }
    }

    /// Lays out `items` (any order; sorted largest first internally) inside `rect`.
    /// Items with value <= 0 are dropped.
    public static func layout<ID>(_ items: [Item<ID>], in rect: CGRect) -> [(id: ID, rect: CGRect)] {
        let sorted = items.filter { $0.value > 0 }.sorted { $0.value > $1.value }
        let total = sorted.reduce(0) { $0 + $1.value }
        guard total > 0, rect.width > 0, rect.height > 0 else { return [] }
        let scale = Double(rect.width * rect.height) / total
        let areas = sorted.map { $0.value * scale }
        var out: [(ID, CGRect)] = []
        out.reserveCapacity(sorted.count)
        var x = Double(rect.minX), y = Double(rect.minY), w = Double(rect.width), h = Double(rect.height)
        var row: [Double] = []
        var rowStart = 0
        var i = 0

        func worst(_ sum: Double, _ mx: Double, _ mn: Double, _ side: Double) -> Double {
            let s2 = sum * sum, side2 = side * side
            return max(side2 * mx / s2, s2 / (side2 * mn))
        }
        func layRow() {
            let s = row.reduce(0, +)
            if w >= h {
                let cw = h > 0 ? s / h : 0
                var cy = y
                for (j, a) in row.enumerated() {
                    let rh = cw > 0 ? a / cw : 0
                    out.append((sorted[rowStart + j].id, CGRect(x: x, y: cy, width: cw, height: rh)))
                    cy += rh
                }
                x += cw; w -= cw
            } else {
                let rh = w > 0 ? s / w : 0
                var cx = x
                for (j, a) in row.enumerated() {
                    let rw = rh > 0 ? a / rh : 0
                    out.append((sorted[rowStart + j].id, CGRect(x: cx, y: y, width: rw, height: rh)))
                    cx += rw
                }
                y += rh; h -= rh
            }
            rowStart += row.count
            row.removeAll(keepingCapacity: true)
        }

        var sum = 0.0, mx = 0.0, mn = Double.infinity
        while i < areas.count {
            let a = areas[i]
            let side = min(w, h)
            if row.isEmpty {
                row.append(a); sum = a; mx = a; mn = a; i += 1; continue
            }
            let nsum = sum + a, nmx = max(mx, a), nmn = min(mn, a)
            if worst(nsum, nmx, nmn, side) <= worst(sum, mx, mn, side) {
                row.append(a); sum = nsum; mx = nmx; mn = nmn; i += 1
            } else {
                layRow(); sum = 0; mx = 0; mn = .infinity
            }
        }
        if !row.isEmpty { layRow() }
        return out.map { (id: $0.0, rect: $0.1) }
    }
}
