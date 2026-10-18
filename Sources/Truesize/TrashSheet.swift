import SwiftUI
import TruesizeCore

/// Processes that have files open inside a path, from one `lsof` pass over
/// the user's processes (fast; no recursive +D walk).
enum OpenFiles {
    enum Result: Equatable { case checking, none, found([String]), unknown(String) }

    static func check(path: String) async -> Result {
        await Task.detached(priority: .userInitiated) { () -> Result in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            p.arguments = ["-n", "-P", "-w", "-Fcn"]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return .unknown("Couldn’t run lsof.") }
            let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timer)
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            timer.cancel()
            if p.terminationReason == .uncaughtSignal { return .unknown("The open-files check timed out.") }
            let prefix = path.hasSuffix("/") ? path : path + "/"
            let alt = path.hasPrefix("/System/Volumes/Data") ? String(path.dropFirst("/System/Volumes/Data".count)) : "/System/Volumes/Data" + path
            let altPrefix = alt + "/"
            var cmd = ""
            var names = Set<String>()
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                guard let f = line.first else { continue }
                let v = line.dropFirst()
                if f == "c" { cmd = String(v) }
                else if f == "n" {
                    if v == path || v.hasPrefix(prefix) || v == alt || v.hasPrefix(altPrefix) { names.insert(cmd) }
                }
            }
            names.remove("Truesize")
            return names.isEmpty ? .none : .found(names.sorted())
        }.value
    }
}

struct TrashSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let node: NodeIndex
    @State private var open: OpenFiles.Result = .checking

    var body: some View {
        if let t = model.tree {
            let k = Int(node)
            let name = t.name[k]
            let sync = t.sync[k]
            let safety = Classifier.safety(t, node)
            let risky = sync != .none || safety != .regenerable || isOpen
            VStack(alignment: .leading, spacing: 12) {
                Text("Move “\(name)” to the Trash?").font(.system(size: 15, weight: .semibold))
                Text("You’ll get back about **\(Fmt.bytes(t.reclaim[k]))** after you empty the Trash. Until then you can put it back.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 8) {
                    openRow
                    if sync != .none {
                        check(.bad, "**Synced with \(sync.label).** Moving it to the Trash deletes it on your other devices too.")
                    } else {
                        check(.ok, "Not synced. Only this Mac is affected.")
                    }
                    switch safety {
                    case .regenerable: check(.ok, "Regenerable. " + (Classifier.guidance(t, node) ?? "Its app recreates it when needed."))
                    case .useTheApp where name.hasSuffix(".app"): check(.info, "Moving an app to the Trash uninstalls it. Its settings stay in your Library.")
                    case .useTheApp: check(.info, "App data. The app that made it may lose settings or downloads, or simply recreate it.")
                    default: check(.info, "Your own data. Check you have a copy before you empty the Trash.")
                    }
                    if t.flags[k].contains(.lowerBound) {
                        check(.info, "Contains partial clones, so it frees between \(Fmt.bytes(t.reclaim[k])) and \(Fmt.bytes(t.reclaimUpperBound(node))) of its \(Fmt.bytes(t.disk[k])) on disk.")
                    } else if t.reclaim[k] < t.disk[k] - max(t.disk[k] / 20, 10_000_000) {
                        check(.info, "Shares blocks with other files: frees \(Fmt.bytes(t.reclaim[k])), not \(Fmt.bytes(t.disk[k])).")
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                Text(t.displayPath(of: node)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary).lineLimit(2).truncationMode(.middle)
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(role: risky ? .destructive : nil) {
                        dismiss()
                        model.performTrash(node)
                    } label: { Text("Move to Trash") }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(risky ? .red : .accentColor)
                    .disabled(open == .checking)
                }
            }
            .font(.system(size: 13))
            .padding(20)
            .frame(width: 460)
            .task { open = await OpenFiles.check(path: t.finderPath(of: node)) }
        }
    }

    private var isOpen: Bool { if case .found = open { return true }; return false }

    @ViewBuilder private var openRow: some View {
        switch open {
        case .checking:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ProgressView().controlSize(.mini).frame(width: 16)
                Text("Checking whether any app has files open in it…")
            }
        case .none: check(.ok, "Nothing inside is open right now.")
        case .found(let apps): check(.bad, "**In use by \(apps.prefix(4).joined(separator: ", "))\(apps.count > 4 ? " and others" : "").** Quit \(apps.count == 1 ? "it" : "them") first, or the app may misbehave.")
        case .unknown(let why): check(.info, why + " Make sure the app that uses it is closed.")
        }
    }

    private enum Tone { case ok, bad, info }
    private func check(_ tone: Tone, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: tone == .ok ? "checkmark.circle.fill" : tone == .bad ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(tone == .ok ? Color.green : tone == .bad ? Color.red : Color.orange)
                .frame(width: 16)
            Text(.init(text)).fixedSize(horizontal: false, vertical: true)
        }
    }
}
