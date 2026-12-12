import AppKit
import SwiftTerm
import SwiftUI

struct SessionTerminalPane: View {
    let terminal: SessionTerminal
    let agentName: String
    let canRestart: Bool
    let onRestart: () -> Void
    let onClose: () -> Void
    let onError: (Error) -> Void
    @State private var confirmsEnd = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button("返回会话", systemImage: "chevron.left") { terminal.isShowing = false }
                Text(agentName).fontWeight(.semibold)
                Text(terminal.cwd)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .help(terminal.cwd)
                Spacer(minLength: 0)
                switch terminal.status {
                case .running, .ending:
                    if case .ending = terminal.status {
                        Text("正在结束…").foregroundStyle(.secondary)
                    }
                    Button("结束") { confirmsEnd = true }
                case let .exited(code):
                    Text(code.map { "已退出（退出码 \($0)）" } ?? "已退出").foregroundStyle(.secondary)
                    Button("重新打开", action: onRestart).disabled(!canRestart)
                    Button("关闭", action: onClose)
                }
            }
            .font(.caption)
            .lineLimit(1)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()
            TerminalSurface(terminal: terminal)
                .id(ObjectIdentifier(terminal))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(10)
                .background(Color(nsColor: .textBackgroundColor))
        }
        .alert("结束内置终端？", isPresented: $confirmsEnd) {
            Button("取消", role: .cancel) {}
            Button("结束", role: .destructive) {
                do { try terminal.terminate() }
                catch { onError(error) }
            }
        } message: {
            Text("将结束 \(agentName) 的此次终端进程。")
        }
    }
}

private struct TerminalSurface: NSViewRepresentable {
    let terminal: SessionTerminal

    func makeNSView(context: Context) -> Host {
        let view = terminal.view
        let host = Host(frame: view.frame)
        view.removeFromSuperview()
        view.frame = host.bounds
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
        host.updateColors()
        return host
    }

    func updateNSView(_ host: Host, context: Context) {}

    static func dismantleNSView(_ host: Host, coordinator: ()) {
        host.subviews.first?.removeFromSuperview()
    }

    final class Host: NSView {
        // SwiftTerm 1.10.1 默认只滚动本地历史，鼠标模式下由 TUI 处理滚轮。
        override func hitTest(_ point: NSPoint) -> NSView? {
            let hit = super.hitTest(point)
            if let view = hit as? LocalProcessTerminalView, let event = NSApp.currentEvent,
               event.type == .scrollWheel, !event.modifierFlags.contains(.shift),
               view.allowMouseReporting, view.getTerminal().mouseMode != .off { return self }
            return hit
        }

        override func scrollWheel(with event: NSEvent) {
            guard let view = subviews.first as? LocalProcessTerminalView else { return }
            let terminal = view.getTerminal()
            guard event.scrollingDeltaY != 0 else { return }
            let point = convert(event.locationInWindow, from: nil)
            let y = isFlipped ? point.y : bounds.height - point.y
            let col = Int(point.x * CGFloat(terminal.cols) / max(1, bounds.width))
            let row = Int(y * CGFloat(terminal.rows) / max(1, bounds.height))
            terminal.sendEvent(buttonFlags: event.scrollingDeltaY > 0 ? 64 : 65,
                               x: min(222, max(0, col)), y: min(222, max(0, row)),
                               pixelX: Int(point.x), pixelY: Int(y))
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, let view = subviews.first else { return }
            updateColors()
            view.needsDisplay = true
            Task {
                guard view.superview === self, view.window === window else { return }
                window.makeFirstResponder(view)
            }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateColors()
        }

        func updateColors() {
            guard let view = subviews.first as? LocalProcessTerminalView else { return }
            effectiveAppearance.performAsCurrentDrawingAppearance {
                view.configureNativeColors()
                view.layer?.backgroundColor = view.nativeBackgroundColor.cgColor
            }
        }
    }
}
