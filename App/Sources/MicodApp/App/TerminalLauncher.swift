import AppKit
import MicodCore

@MainActor
enum TerminalLauncher {
    static func command(for session: Session, using agent: AgentDefinition) throws -> String {
        let cwd = session.cwd
        var directory: ObjCBool = false
        guard !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd, isDirectory: &directory), directory.boolValue else {
            throw LaunchError(message: "原工作目录已不存在：\(cwd.isEmpty ? "（空路径）" : cwd)")
        }
        let args = [agent.executable] + agent.terminalResume.map {
            $0.replacingOccurrences(of: "{session_id}", with: session.nativeID)
        }
        return args.map(shellQuote).joined(separator: " ")
    }

    static func resume(_ session: Session, using agent: AgentDefinition) async throws {
        let command = try command(for: session, using: agent)
        let cwd = session.cwd
        let ghostty = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.mitchellh.ghostty") != nil
        let source: String
        if ghostty {
            // 让 Ghostty 正常初始化登录 shell 和 shell integration，再像手动输入一样续接。
            guard command.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw LaunchError(message: "终端命令包含控制字符")
            }
            source = """
                tell application id "com.mitchellh.ghostty"
                    set config to new surface configuration
                    set initial working directory of config to \(scriptString(cwd))
                    set initial input of config to \(scriptString(command)) & return
                    if (count of windows) > 0 then
                        new tab in front window with configuration config
                    else
                        new window with configuration config
                    end if
                    activate
                end tell
                """
        } else {
            source = """
                tell application id "com.apple.Terminal"
                    do script \(scriptString("cd " + shellQuote(cwd) + " && " + command))
                    activate
                end tell
                """
        }
        // 用 osascript 子进程执行：首次触发自动化授权时，系统会一直等待用户回应，不能卡住主线程。
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "with timeout of 15 seconds\n" + source + "\nend timeout"]
        let errorPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        guard process.terminationStatus != 0 else { return }
        let output = String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if output.contains("-1743") {
            let name = ghostty ? "Ghostty" : "终端"
            throw LaunchError(message: "请在 系统设置 › 隐私与安全性 › 自动化 中允许 micod 控制\(name)。")
        }
        throw LaunchError(message: output.isEmpty ? "终端脚本执行失败（\(process.terminationStatus)）。" : output)
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func scriptString(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r") + "\""
    }

    struct LaunchError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
