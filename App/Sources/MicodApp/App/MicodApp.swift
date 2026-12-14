import AppKit
import SwiftUI
import UserNotifications

@main
struct MicodApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()
    @AppStorage("showRunningTaskCount") private var showRunningTaskCount = true

    var body: some Scene {
        Window("micod", id: "main") {
            MainWindow(model: model)
                .frame(minWidth: 900, minHeight: 560)
                .background(AppWindow(delegate: delegate, model: model))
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
            let running = model.activeChains.flatMap(\.nodes).filter { $0.node.status == .running }.count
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
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var mainWindow: NSWindow?
    weak var model: AppModel?
    var reopenWindow: (() -> Void)?
    private var notificationHandler: ((NotificationRoute) -> Void)?
    private var pendingRoute: NotificationRoute?
    private let windows = NSHashTable<NSWindow>.weakObjects()

    func applicationWillFinishLaunching(_ notification: Notification) {
        AppNotifications.center?.delegate = self
    }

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

    func installNotificationHandler(_ handler: @escaping (NotificationRoute) -> Void) {
        notificationHandler = handler
        if let route = pendingRoute {
            pendingRoute = nil
            Task { handler(route) }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        .banner
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let route = NotificationRoute(userInfo: response.notification.request.content.userInfo) else { return }
        await MainActor.run {
            if let notificationHandler { notificationHandler(route) }
            else { pendingRoute = route }
        }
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

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        let terminals = model.terminals.values.filter(\.isRunning)
        let sends = model.drafts.values.filter { $0.running != nil }
        guard !terminals.isEmpty || !sends.isEmpty else {
            model.namingProcess?.stop()
            return .terminateNow
        }
        let alert = NSAlert()
        alert.messageText = "退出 micod？"
        alert.informativeText = "还有 \(terminals.count) 个内置终端和 \(sends.count) 轮消息在运行，退出会结束它们。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "退出")
        alert.addButton(withTitle: "取消")
        sender.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        do {
            for terminal in terminals { try terminal.terminate() }
            for send in sends { send.stop() }
            model.namingProcess?.stop()
            return .terminateNow
        } catch {
            NSAlert(error: error).runModal()
            return .terminateCancel
        }
    }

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
    var model: AppModel? = nil
    @Environment(\.openWindow) private var openWindow

    func makeNSView(context: Context) -> WindowView {
        if let model {
            delegate.model = model
            let open = openWindow
            delegate.reopenWindow = { open(id: "main") }
            delegate.installNotificationHandler { [weak model] route in
                AppDelegate.activate()
                switch route {
                case let .plan(id):
                    open(id: "plan", value: id)
                case let .chain(id, taskID):
                    model?.openChain(id: id, taskID: taskID)
                    open(id: "main")
                }
            }
        }
        let view = WindowView()
        view.delegate = delegate
        view.isMain = model != nil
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
