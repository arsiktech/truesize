import SwiftUI
import TruesizeCore

@main
struct TruesizeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("Truesize", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 980, minHeight: 620)
        }
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Scan Whole Disk") { model.scanWholeDisk() }.keyboardShortcut("r")
                Button("Scan Folder…") { model.chooseFolderAndScan() }.keyboardShortcut("o")
            }
            CommandMenu("Go") {
                Button("Enclosing Folder") { model.up() }.keyboardShortcut(.upArrow, modifiers: .command).disabled(model.stack.count < 2)
                Button("Top of Disk") { model.go(toDepth: 0) }.keyboardShortcut(.upArrow, modifiers: [.command, .shift]).disabled(model.stack.count < 2)
                Divider()
                Button("Reveal in Finder") { if let n = model.selected { model.revealInFinder(n) } }
                    .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(model.selected == nil)
                Button("Move to Trash…") { if let n = model.selected { model.trashTarget = n } }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(model.selected.map { model.trashBlocker($0) != nil } ?? true)
            }
            CommandMenu("Size") {
                Picker("Size by", selection: $model.sizeMode) {
                    ForEach(SizeMode.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.inline)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // `--appearance dark|light` forces an appearance (used by the UI tour)
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "--appearance"), i + 1 < a.count {
            NSApp.appearance = NSAppearance(named: a[i + 1] == "dark" ? .darkAqua : .aqua)
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var showInspector = true

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView().navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
        } detail: {
            detail
                .inspector(isPresented: $showInspector) {
                    InspectorView().inspectorColumnWidth(min: 300, ideal: 340, max: 440)
                }
        }
        .navigationTitle(title)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Size by", selection: $model.sizeMode) {
                    ForEach(SizeMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .help("Block area: space you’d get back by deleting, or space it occupies on disk")
                .disabled(model.tree == nil)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { model.scan() } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                    .help("Scan again (⌘R)")
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showInspector.toggle() } label: { Label("Details", systemImage: "sidebar.trailing") }
            }
        }
        .searchable(text: $model.query, placement: .toolbar, prompt: "Find in map")
        .sheet(item: Binding(get: { model.trashTarget.map(TrashTarget.init) }, set: { model.trashTarget = $0?.node })) { t in
            TrashSheet(node: t.node)
        }
        .task {
            model.launch()
        }
    }

    private var title: String {
        guard let t = model.tree else { return "Truesize" }
        return t.name[Int(model.current)]
    }

    @ViewBuilder private var detail: some View {
        switch model.scanState {
        case .scanning where model.tree == nil:
            ScanningView()
        case .loading:
            VStack(spacing: 10) { ProgressView(); Text("Opening the last scan…").foregroundStyle(.secondary) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let why) where model.tree == nil:
            ContentUnavailableView("The scan failed", systemImage: "exclamationmark.triangle", description: Text(why))
        default:
            if model.tree != nil {
                VStack(spacing: 10) {
                    CapacityStrip()
                    Breadcrumbs()
                    TreemapView()
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.6)))
                    MapLegend()
                }
                .padding(12)
                .overlay(alignment: .bottom) { ToastView().padding(.bottom, 44) }
                .onExitCommand { if model.selected != nil { model.selected = nil } else { model.up() } }
                .focusable()
                .focusEffectDisabled()
            } else {
                ScanningView()
            }
        }
    }
}

struct TrashTarget: Identifiable { var node: NodeIndex; var id: NodeIndex { node } }

struct ToastView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let t = model.toast {
            HStack(spacing: 12) {
                Text(t.text).fixedSize(horizontal: false, vertical: true)
                if let title = t.actionTitle, let action = t.action {
                    Button(title) { action(); model.toast = nil }.buttonStyle(.bordered).controlSize(.small)
                }
                Button { model.toast = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
            .font(.system(size: 12.5))
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(maxWidth: 620)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator))
            .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .id(t.id)
        }
    }
}

struct RescanPill: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            if model.showingSavedScan, let t = model.tree {
                Text("Showing the scan from \(Fmt.scanDate(t.scannedAt)) · updating · \(Fmt.count(model.progress?.files ?? 0)) files").monospacedDigit()
            } else {
                Text("Rescanning · \(Fmt.count(model.progress?.files ?? 0)) files").monospacedDigit()
            }
            Button("Cancel") { model.cancelScan() }.buttonStyle(.borderless)
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}
