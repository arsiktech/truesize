import SwiftUI
import TruesizeCore

enum Fmt {
    /// Decimal units, like Finder.
    static func bytes(_ b: Int64) -> String {
        let g = Double(b) / 1e9
        if abs(g) >= 1000 { return String(format: "%.2f TB", g / 1000) }
        if abs(g) >= 100 { return String(format: "%.0f GB", g) }
        if abs(g) >= 1 { return String(format: "%.1f GB", g) }
        let m = Double(b) / 1e6
        if abs(m) >= 100 { return String(format: "%.0f MB", m) }
        if abs(m) >= 1 { return String(format: "%.1f MB", m) }
        let k = Double(b) / 1e3
        if abs(k) >= 1 { return String(format: "%.0f KB", k) }
        return b == 0 ? "Zero KB" : "\(b) bytes"
    }

    static func delta(_ d: Int64?) -> String {
        guard let d else { return "Not tracked" }
        if abs(d) < 5_000_000 { return "No change" }
        return (d > 0 ? "+" : "−") + bytes(abs(d))
    }

    static func count(_ n: Int64) -> String { n.formatted(.number) }

    static func date(_ secs: Int64) -> String {
        guard secs > 0 else { return "—" }
        let d = Date(timeIntervalSince1970: TimeInterval(secs))
        return d.formatted(.relative(presentation: .named))
    }

    static func scanDate(_ d: Date) -> String {
        if Calendar.current.isDateInToday(d) { return "Today, " + d.formatted(date: .omitted, time: .shortened) }
        if Calendar.current.isDateInYesterday(d) { return "Yesterday, " + d.formatted(date: .omitted, time: .shortened) }
        return d.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
    }
}

enum Palette {
    static func hue(_ k: Kind) -> Double {
        switch k {
        case .user: 30; case .build: 214; case .cache: 172; case .app: 266
        case .model: 320; case .vm: 352; case .installer: 96; case .system: 0
        }
    }

    /// HSL to SwiftUI colour.
    static func hsl(_ h: Double, _ s: Double, _ l: Double, _ a: Double = 1) -> Color {
        let v = l + s * min(l, 1 - l)
        let sv = v == 0 ? 0 : 2 * (1 - l / v)
        return Color(hue: h / 360, saturation: sv, brightness: v, opacity: a)
    }

    static func kind(_ k: Kind, dark: Bool) -> Color {
        if k == .system { return dark ? Color(white: 0.32) : Color(white: 0.80) }
        return dark ? hsl(hue(k), 0.46, 0.41) : hsl(hue(k), 0.56, 0.47)
    }

    static func light(_ k: Kind) -> Color { k == .system ? Color(white: 0.85) : hsl(hue(k), 0.70, 0.74) }

    static func neutral(dark: Bool) -> Color { dark ? Color(white: 0.30) : Color(white: 0.74) }

    static func change(_ d: Int64?, maxDelta: Int64, dark: Bool) -> Color {
        guard let d, abs(d) >= 5_000_000 else { return neutral(dark: dark) }
        let t = min(1, Double(abs(d)) / Double(max(6_000_000_000, Int64(Double(maxDelta) * 0.6))))
        let mix = 0.28 + 0.72 * t
        let target = d > 0 ? (h: 8.0, s: 0.78, l: 0.52) : (h: 205.0, s: 0.70, l: 0.50)
        let base = dark ? (h: 0.0, s: 0.0, l: 0.30) : (h: 0.0, s: 0.0, l: 0.74)
        // blend in HSL with grey base: interpolate saturation and lightness
        return hsl(target.h, target.s * mix + base.s * (1 - mix), target.l * mix + base.l * (1 - mix))
    }

    static func safety(_ s: Safety) -> Color {
        switch s {
        case .regenerable: .green
        case .yourCall: .orange
        case .useTheApp, .notAFile: .secondary
        }
    }
}
