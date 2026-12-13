import Darwin
import Foundation
import MicodCore

extension Session {
    /// 只在打开会话或准备写入时查询。空闲的交互进程也可能持有旧上下文。
    func externalWriter() async -> String? {
        guard !nativeID.isEmpty else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> String? in
            let home = FileManager.default.homeDirectoryForCurrentUser
            switch agent {
            case "claude":
                struct LiveSession: Decodable {
                    let sessionId: String
                    let pid: Int32
                    let entrypoint: String?
                }
                let folder = home.appending(path: ".claude/sessions")
                let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                for file in files ?? [] where file.pathExtension == "json" {
                    guard let data = try? Data(contentsOf: file),
                          let live = try? JSONDecoder().decode(LiveSession.self, from: data),
                          live.sessionId == nativeID, kill(live.pid, 0) == 0 else { continue }
                    let owner = live.entrypoint == "claude-desktop" ? "Claude 桌面端" : "Claude Code"
                    return "此会话已在 \(owner) 中打开。请先关闭那里的会话，避免历史分叉。"
                }
            case "codex":
                // app-server 的参数没有线程 ID。检查实际打开的写锁，忽略遗留的空锁文件。
                let lock = home.appending(path: ".codex/thread-writer-locks/\(nativeID).lock")
                guard FileManager.default.fileExists(atPath: lock.path) else { return nil }
                let check = SetupCommand(executable: URL(fileURLWithPath: "/usr/sbin/lsof"),
                                         arguments: ["-nP", "-Fc", lock.path])
                if let result = try? check.run(timeout: 2, includeErrors: false),
                   result.output.split(separator: "\n").contains("ccodex") {
                    return "Codex 正占用此会话。请先关闭其他窗口中的会话，等待写锁释放。"
                }
            default: break
            }
            return nil
        }.value
    }
}
