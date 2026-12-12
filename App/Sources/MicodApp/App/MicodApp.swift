import AppKit
import SwiftUI

@main
struct MicodApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("micod", id: "main") {
            MainWindow(model: model)
                .frame(minWidth: 900, minHeight: 560)
                .background(ReopenMainWindow(delegate: delegate))
                .task { model.start() }
        }
        .defaultSize(width: 1180, height: 750)
        .commands {
            CommandGroup(after: .textEditing) {
                Button("搜索会话") { model.searchFocusRequest += 1 }
                    .keyboardShortcut("f")
            }
        }

        Settings {
            SettingsView(model: model)
                .task { model.start() }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var mainWindow: NSWindow?
    var reopenWindow: (() -> Void)?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let reopenWindow, mainWindow?.isVisible != true {
            reopenWindow()
            return false
        }
        return true
    }
}

private struct ReopenMainWindow: NSViewRepresentable {
    let delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow

    func makeNSView(context: Context) -> WindowView {
        let open = openWindow
        delegate.reopenWindow = { open(id: "main") }
        let view = WindowView()
        view.delegate = delegate
        return view
    }

    func updateNSView(_ nsView: WindowView, context: Context) {}

    final class WindowView: NSView {
        weak var delegate: AppDelegate?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, delegate?.mainWindow !== window else { return }
            delegate?.mainWindow = window
            window.setFrameUsingName("micod-main")
            window.setFrameAutosaveName("micod-main")
        }
    }
}
