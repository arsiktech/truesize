import AppKit
import SwiftUI
import TruesizeCore

/// `--tour <dir>`: after the first scan, steps through the main UI states and
/// renders each app window to a PNG without needing the window on screen.
/// Used to verify the interface without taking over the user's desktop.
@MainActor
enum UITour {
    static var outDir: URL? {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "--tour"), i + 1 < a.count else { return nil }
        return URL(fileURLWithPath: a[i + 1], isDirectory: true)
    }

    static func run(_ m: AppModel) async {
        guard let dir = outDir, let t = m.tree else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var log: [String] = []
        func shotNow(_ name: String) async {
            for w in NSApp.windows where w.isVisible && !w.isSheet && w.contentView != nil {
                let v = w.contentView!.superview ?? w.contentView!
                guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
                break
            }
        }
        func shot(_ name: String) async {
            try? await Task.sleep(for: .milliseconds(900))
            for (i, w) in NSApp.windows.enumerated() where w.isVisible && w.contentView != nil {
                let v = w.contentView!.superview ?? w.contentView!
                guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                v.cacheDisplay(in: v.bounds, to: rep)
                let suffix = w.isSheet ? "-sheet" : (i == 0 ? "" : "-w\(i)")
                try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name)\(suffix).png"))
            }
            log.append("\(name): root=\(t.name[Int(m.current)]) selected=\(m.selected.map { t.name[Int($0)] } ?? "-") mode=\(m.sizeMode.rawValue) color=\(m.colorMode) query=\(m.query) tiles=\(m.layout(size: m.mapSize).count)")
        }
        await shot("01-root")
        m.sizeMode = .disk
        await shot("02-on-disk")
        m.sizeMode = .reclaim
        // open the biggest folder, then the biggest folder inside it
        let first = t.children[0].filter { !t.children[Int($0)].isEmpty && !t.flags[Int($0)].contains(.aggregate) }.max { t.reclaim[Int($0)] < t.reclaim[Int($1)] }
        if let f = first {
            // a mid-animation frame proves the zoom transition runs
            let from = m.layout(size: m.mapSize).first { $0.key == .node(f) }?.rect
            m.open(f, from: from)
            try? await Task.sleep(for: .milliseconds(120))
            await shotNow("03a-zoom-midframe")
            await shot("03-opened")
            if let inner = t.children[Int(f)].filter({ !t.children[Int($0)].isEmpty }).max(by: { t.reclaim[Int($0)] < t.reclaim[Int($1)] }) {
                m.open(inner, from: nil)
                await shot("04-opened-deeper")
            }
        }
        // select the biggest regenerable item and show its details
        let regen = biggest(t, under: 0, limit: 30).first { Classifier.safety(t, $0) == .regenerable }
        if let r = regen {
            m.reveal(r)
            await shot("05-selected")
            m.trashTarget = r
            try? await Task.sleep(for: .seconds(2))  // let the open-files check finish
            await shot("06-trash-sheet")
            m.trashTarget = nil
        }
        if m.changes != nil {
            m.go(toDepth: 0)
            m.colorMode = .change
            await shot("07-changes")
            m.colorMode = .type
        }
        // a fresh scan must keep the open folder and the selection
        if let r = regen {
            m.reveal(r)
            let stackBefore = m.stack.map { t.names(of: $0).joined(separator: "/") }
            let selBefore = t.names(of: r).joined(separator: "/")
            m.scan()
            while true { try? await Task.sleep(for: .milliseconds(300)); if case .idle = m.scanState { break } }
            if let t2 = m.tree {
                let stackAfter = m.stack.map { t2.names(of: $0).joined(separator: "/") }
                let selAfter = m.selected.map { t2.names(of: $0).joined(separator: "/") } ?? "-"
                log.append("keep-place: newTree=\(t2 !== t) stackKept=\(stackBefore == stackAfter) selectionKept=\(selBefore == selAfter) [\(selAfter)]")
            }
            await shot("09-after-rescan")
        }
        guard let t = m.tree else { return }
        _ = t
        m.go(toDepth: 0)
        m.selected = nil
        m.query = "node_modules"
        try? await Task.sleep(for: .milliseconds(600))
        await shot("08-search")
        m.query = ""
        try? log.joined(separator: "\n").write(to: dir.appendingPathComponent("tour.log"), atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }
}
