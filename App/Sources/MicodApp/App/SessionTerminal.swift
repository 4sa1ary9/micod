import AppKit
import MicodCore
import Observation
import SwiftTerm

@Observable @MainActor
final class SessionTerminal: NSObject, @preconcurrency LocalProcessTerminalViewDelegate {
    let view: LocalProcessTerminalView
    let cwd: String
    private let onExit: (Int32?) -> Void
    private(set) var isRunning = true
    private(set) var isEnding = false

    init(session: Session, agent: AgentDefinition, onExit: @escaping (Int32?) -> Void) throws {
        self.onExit = onExit
        let command = try TerminalLauncher.command(for: session, using: agent)
        var environment = ProcessInfo.processInfo.environment
        let shell = environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        guard FileManager.default.isExecutableFile(atPath: shell) else {
            throw TerminalLauncher.LaunchError(message: "无法执行登录 Shell：\(shell)")
        }
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
        cwd = session.cwd
        view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 680, height: 420))
        super.init()
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.getTerminal().changeHistorySize(10000)
        view.processDelegate = self
        // Replace the shell so SIGTERM targets the Agent and its exit ends the terminal.
        view.startProcess(executable: shell, args: ["-lic", "exec " + command],
                          environment: environment.map { "\($0.key)=\($0.value)" }, currentDirectory: cwd)
        guard view.process.shellPid > 0 else {
            throw TerminalLauncher.LaunchError(message: "无法启动内置终端。")
        }
    }

    func focus() {
        Task { [weak view] in
            guard let view else { return }
            view.window?.makeFirstResponder(view)
        }
    }

    func terminate() throws {
        guard isRunning, !isEnding else { return }
        if kill(view.process.shellPid, SIGTERM) == -1, errno != ESRCH {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        isEnding = true
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        // SwiftTerm 1.10.1 returns waitpid status on macOS.
        isRunning = false
        onExit(isEnding ? nil : exitCode.map { status in
            let signal = status & 0x7f
            return signal == 0 ? (status >> 8) & 0xff : 128 + signal
        })
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
}
