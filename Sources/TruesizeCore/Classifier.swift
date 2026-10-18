import Foundation

public enum Safety: UInt8, Sendable {
    /// An app or tool recreates it when needed.
    case regenerable
    /// The user's own data or expensive downloads: their decision.
    case yourCall
    /// Managed by an app; delete inside that app instead.
    case useTheApp
    /// Not a file (unaccounted space, skipped mount).
    case notAFile

    public var label: String {
        switch self {
        case .regenerable: "Regenerable"
        case .yourCall: "Your call"
        case .useTheApp: "Delete inside the app"
        case .notAFile: "Not a file"
        }
    }
}

/// Path rules that give each node a kind and sync status, plus one sentence
/// of guidance for the inspector.
public enum Classifier {
    static let installerExt: Set<String> = ["dmg", "pkg", "mpkg", "xip", "iso"]
    static let vmExt: Set<String> = ["qcow2", "vmdk", "vdi", "hds", "hdd", "sparseimage", "sparsebundle", "utm", "pvm", "vmwarevm", "vhdx", "asif"]
    static let modelExt: Set<String> = ["gguf", "safetensors", "ckpt", "onnx", "mlmodel", "mlpackage", "pt", "pth"]
    static let buildDirs: Set<String> = ["DerivedData", "node_modules", ".build", "Pods", ".gradle", ".next", "__pycache__",
                                         ".venv", "XCTestDevices", ".turbo", ".parcel-cache", ".pnpm-store", ".dart_tool"]

    static func ext(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return name[name.index(after: dot)...].lowercased()
    }

    static func rule(name: String, parentName: String, grandName: String, depth: Int, parentKind: Kind, isDir: Bool) -> Kind? {
        if depth == 1 {
            switch name {
            case "Applications", "Library", "opt", "usr", "System", "pkg", "sw", "MobileSoftwareUpdate", ".PreviousSystemInformation", ".DocumentRevisions-V100", ".fseventsd", ".Spotlight-V100": return .app
            case "private": return .app
            default: break
            }
        }
        if isDir {
            if buildDirs.contains(name) { return .build }
            switch (name, parentName) {
            case ("Caches", "Library"), ("Logs", "Library"), (".cache", _), ("folders", "var"), (".Trash", _), ("tmp", "private"): return .cache
            case ("CoreSimulator", "Developer"), ("iOS DeviceSupport", _), ("macOS DeviceSupport", _), ("watchOS DeviceSupport", _),
                 ("tvOS DeviceSupport", _), ("visionOS DeviceSupport", _): return .build
            case ("Application Support", "Library"), ("Containers", "Library"), ("Group Containers", "Library"):
                return parentKind == .cache ? .cache : .app
            case ("Applications", _): return .app
            case ("Developer", "Library"): return .app
            case ("Xcode", "Developer"): return .app
            case ("Archives", "Xcode"): return .user
            case ("XcodeBuildMCP", "Developer"), ("DVTDownloads", "Developer"), ("XCPGDevices", "Developer"): return .build
            case ("Library", _) where grandName == "Users": return .app
            case ("Mail", "Library"), ("Messages", "Library"), ("Mobile Documents", "Library"), ("CloudStorage", "Library"): return .user
            case ("Users", _) where depth == 1: return .user
            case ("huggingface", _), (".ollama", _), ("models", ".lmstudio"), ("models", "LM Studio"), ("hub", "huggingface"): return .model
            default: break
            }
            if name.hasSuffix(".photoslibrary") || name.hasSuffix(".musiclibrary") { return .user }
            if name.hasSuffix(".app") { return .app }
            let e = ext(name)
            if vmExt.contains(e) { return .vm }
            if name == "vm" && parentName == "var" { return .system }
            return nil
        }
        let e = ext(name)
        if installerExt.contains(e) { return .installer }
        if vmExt.contains(e) || name == "Docker.raw" || (e == "img" || e == "raw") { return .vm }
        if modelExt.contains(e) { return .model }
        return nil
    }

    /// Top-level folders macOS owns: everything inside keeps the parent's kind.
    static let systemRoots: Set<String> = ["System", "usr", ".PreviousSystemInformation", "MobileSoftwareUpdate", ".fseventsd",
                                           ".Spotlight-V100", ".DocumentRevisions-V100", "pkg", "sw", ".exclave"]

    public static func classify(_ t: ScanTree) {
        guard t.count > 0 else { return }
        var depth = [Int](repeating: 0, count: t.count)
        var locked = [Bool](repeating: false, count: t.count)
        let wholeVolume = t.rootPath == "/System/Volumes/Data"
        t.kind[0] = .user
        if !wholeVolume {
            // a folder scan: classify the root from its own name and its parent's
            let comps = t.rootPath.split(separator: "/").map(String.init)
            let name = comps.last ?? "", parent = comps.dropLast().last ?? "", grand = comps.dropLast(2).last ?? ""
            t.kind[0] = rule(name: name, parentName: parent, grandName: grand, depth: 9, parentKind: .user, isDir: true) ?? .user
            if parent == "Library" && grand == (NSHomeDirectory() as NSString).lastPathComponent, t.kind[0] == .user { t.kind[0] = .app }
        }
        for i in 1..<t.count {
            let p = Int(t.parent[i])
            depth[i] = depth[p] + 1
            let f = t.flags[i]
            let pn = t.name[p]
            let gn = p > 0 ? t.name[Int(t.parent[p])] : ""
            let pk = t.kind[p]
            if f.contains(.aggregate) || locked[p] {
                t.kind[i] = pk
                locked[i] = locked[p]
            } else if wholeVolume && depth[i] == 1 && systemRoots.contains(t.name[i]) {
                t.kind[i] = .app
                locked[i] = true
            } else {
                var k = rule(name: t.name[i], parentName: pn, grandName: gn, depth: wholeVolume ? depth[i] : depth[i] + 9, parentKind: pk, isDir: f.contains(.directory))
                // inside caches and build output only AI models stand out; an .app in a cache is still cache
                if (pk == .cache || pk == .build), let kk = k, kk != .model, kk != .cache, kk != .build { k = nil }
                t.kind[i] = k ?? pk
            }
            // sync status
            var s = t.sync[p]
            if s == .none {
                let n = t.name[i]
                if n == "Mobile Documents" && pn == "Library" { s = .iCloudDrive }
                else if n == "CloudStorage" && pn == "Library" { s = .cloudStorage }
                else if n.hasSuffix(".photoslibrary") { s = .photos }
                else if f.contains(.syncthingRoot) { s = .syncthing }
            }
            t.sync[i] = s
            if s == .iCloudDrive || s == .photos || s == .cloudStorage { if t.kind[i] == .app { t.kind[i] = .user } }
        }
        // dominant kind bottom-up
        var sums = [Int64](repeating: 0, count: t.count * Kind.allCases.count)
        let kc = Kind.allCases.count
        for i in stride(from: t.count - 1, through: 0, by: -1) {
            if t.children[i].isEmpty {
                sums[i * kc + Int(t.kind[i].rawValue)] += max(t.disk[i], 0)
            }
            var best = t.kind[i], bestV: Int64 = -1
            for k in 0..<kc where sums[i * kc + k] > bestV { bestV = sums[i * kc + k]; best = Kind(rawValue: UInt8(k))! }
            t.dominant[i] = bestV > 0 ? best : t.kind[i]
            if i > 0 {
                let p = Int(t.parent[i])
                for k in 0..<kc { sums[p * kc + k] += sums[i * kc + k] }
            }
        }
    }

    /// Safety for a node, from kind, sync and app-owned locations.
    public static func safety(_ t: ScanTree, _ i: NodeIndex) -> Safety {
        let k = Int(i)
        if t.flags[k].contains(.unaccounted) || t.flags[k].contains(.mountPoint) { return .notAFile }
        if i == 0 && t.rootPath == "/System/Volumes/Data" { return .notAFile }
        if t.sync[k] == .photos { return .useTheApp }
        if inAppOwnedStore(t, i) { return .useTheApp }
        // A folder's safety follows its own kind, not its contents: a project
        // that is mostly node_modules is still the user's project.
        switch t.kind[k] {
        case .build, .cache, .installer: return .regenerable
        case .user, .model, .vm: return .yourCall
        case .app: return .useTheApp
        case .system: return .notAFile
        }
    }

    public static func inAppOwnedStore(_ t: ScanTree, _ i: NodeIndex) -> Bool {
        var n = i
        while n > 0 {
            let p = t.parent[Int(n)]
            let name = t.name[Int(n)], pn = p >= 0 ? t.name[Int(p)] : ""
            if pn == "Library" && (name == "Mail" || name == "Messages" || name == "Safari" || name == "Photos") { return true }
            n = p
        }
        return false
    }

    /// One sentence about what this is and how to remove it safely.
    public static func guidance(_ t: ScanTree, _ i: NodeIndex) -> String? {
        let k = Int(i)
        let name = t.name[k]
        let f = t.flags[k]
        if f.contains(.unaccounted) { return "Used space that no folder accounts for: file system metadata, snapshots, purgeable space and folders macOS would not let the scan read." }
        if f.contains(.mountPoint) { return "Another volume is mounted here. It was not scanned." }
        if f.contains(.aggregate) { return "Files under 1 MB in this folder, shown together." }
        switch name {
        case "DerivedData": return "Xcode rebuilds this on the next build. Quit Xcode first."
        case "CoreSimulator": return "Simulator devices and their data. Delete unused ones with `xcrun simctl delete unavailable`."
        case "XCTestDevices": return "Test devices Xcode clones from your simulators."
        case "node_modules": return "Reinstalled by the project's package manager."
        case ".Trash": return "Already deleted. Empty the Trash in Finder to get this space back."
        case "Caches": return "Apps recreate their caches. Quit the app before deleting its cache."
        case ".build": return "Swift build products. `swift build` recreates them."
        case "Docker.raw": return "Docker's disk image. Remove images inside Docker instead of deleting this file."
        default: break
        }
        if name.hasSuffix(".photoslibrary") { return "Use Photos › Settings › iCloud › Optimize Mac Storage. Deleting photos removes them from every device." }
        if inAppOwnedStore(t, i) { return "This app manages its own storage. Delete large items inside the app." }
        let e = ext(name)
        if installerExt.contains(e) { return "An installer. Installed apps do not need it." }
        if t.name[k].hasSuffix(" DeviceSupport") { return "Debug symbols Xcode downloads again when you connect the device." }
        switch t.kind[k] {
        case .model: return "Downloaded AI models. You can download them again, but it can be slow."
        case .vm: return "A virtual machine or disk image. Check the app that uses it before deleting."
        default: return nil
        }
    }
}
