import AppKit
import SwiftUI

@main
struct MicodApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()
    @AppStorage("showRunningTaskCount") private var showRunningTaskCount = true

    var body: some Scene {
        Window("micod", id: "main") {
            MainWindow(model: model)
                .frame(minWidth: 900, minHeight: 560)
                .background(AppWindow(delegate: delegate, isMain: true))
                .task { model.start() }
        }
        .defaultSize(width: 1180, height: 750)
        .commands {
            CommandGroup(after: .textEditing) {
                Button("搜索会话") { model.searchFocusRequest += 1 }
                    .keyboardShortcut("f")
            }
        }

        WindowGroup("方案审核", id: "plan", for: String.self) { $id in
            if let id {
                PlanReview(model: model, planID: id)
                    .id(id)
                    .background(AppWindow(delegate: delegate))
                    .task { model.start() }
            }
        }
        .defaultSize(width: 940, height: 530)
        .commandsRemoved()

        Settings {
            SettingsView(model: model)
                .background(AppWindow(delegate: delegate))
                .task { model.start() }
        }

        MenuBarExtra {
            ActivityPanel(model: model)
                .task { model.start() }
        } label: {
            let running = model.activeChains.flatMap(\.tasks).filter { $0.status == .running }.count
            let count = showRunningTaskCount ? running : 0
            Image(nsImage: StatusItemIcon.make(running: count, pending: !model.pendingPlans.isEmpty))
                .renderingMode(model.pendingPlans.isEmpty ? .template : .original)
                .accessibilityLabel(statusLabel(running: count))
        }
        .menuBarExtraStyle(.window)
    }

    private func statusLabel(running: Int) -> String {
        var label = "micod"
        if running > 0 { label += "，\(running) 个任务运行中" }
        if !model.pendingPlans.isEmpty { label += "，\(model.pendingPlans.count) 个方案待确认" }
        return label
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var mainWindow: NSWindow?
    var reopenWindow: (() -> Void)?
    private let windows = NSHashTable<NSWindow>.weakObjects()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)),
                                               name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)),
                                               name: NSWindow.willCloseNotification, object: nil)
    }

    static func activate() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func track(_ window: NSWindow, isMain: Bool) {
        windows.add(window)
        if isMain, window !== mainWindow {
            mainWindow = window
            window.setFrameUsingName("micod-main")
            window.setFrameAutosaveName("micod-main")
        }
        NSApp.setActivationPolicy(.regular)
    }

    @objc private func windowChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, windows.contains(window) else { return }
        if notification.name == NSWindow.didBecomeKeyNotification {
            NSApp.setActivationPolicy(.regular)
        } else if !windows.allObjects.contains(where: { $0 !== window && ($0.isVisible || $0.isMiniaturized) }) {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let reopenWindow, mainWindow?.isVisible != true {
            Self.activate()
            reopenWindow()
            return false
        }
        return true
    }
}

private struct AppWindow: NSViewRepresentable {
    let delegate: AppDelegate
    var isMain = false
    @Environment(\.openWindow) private var openWindow

    func makeNSView(context: Context) -> WindowView {
        if isMain {
            let open = openWindow
            delegate.reopenWindow = { open(id: "main") }
        }
        let view = WindowView()
        view.delegate = delegate
        view.isMain = isMain
        return view
    }

    func updateNSView(_ nsView: WindowView, context: Context) {}

    final class WindowView: NSView {
        weak var delegate: AppDelegate?
        var isMain = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { delegate?.track(window, isMain: isMain) }
        }
    }
}
