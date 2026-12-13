import Foundation

extension AgentDefinition {
    /// 只修改本轮的续接参数，保留登记表的模型、权限和输出格式。
    public func forking(after anchor: String?) throws -> Self {
        var copy = self
        switch id {
        case "claude":
            guard let anchor, UUID(uuidString: anchor) != nil else { throw MicodError("缺少上一条 Claude 回复的 UUID") }
            copy.resume += ["--resume-session-at", anchor, "--fork-session"]
        case "opencode" where anchor == nil:
            copy.resume.append("--fork")
        default:
            throw MicodError("\(name) 不支持此分叉方式")
        }
        return copy
    }

    public func rewindFiles(in session: Session, before message: SessionMessage,
                            environment: [String: String] = ProcessInfo.processInfo.environment) throws -> String {
        guard id == "claude", session.agent == id, session.parentSessionID == nil,
              message.sessionID == session.id, message.role == .user,
              let checkpoint = message.checkpointID, UUID(uuidString: checkpoint) != nil else {
            throw MicodError("此消息没有可用的 Claude 文件检查点")
        }
        let process = Process()
        process.executableURL = try executableURL()
        process.currentDirectoryURL = URL(fileURLWithPath: session.cwd)
        process.environment = environment.merging(["CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING": "1"]) { _, value in value }
        process.arguments = ["-p", "--resume", session.nativeID, "--rewind-files", checkpoint]
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw MicodError("恢复文件失败（退出码 \(process.terminationStatus)）\n\(text.suffix(2000))")
        }
        return text.isEmpty ? "Claude 已执行文件恢复，请检查工作区。" : text
    }

    /// Codex 的 exec fork 只能复制完整历史。用一次 stdio 会话按已完成的轮次分叉。
    public func forkCodex(_ session: Session, after turnID: String, process: Process,
                          environment: [String: String] = ProcessInfo.processInfo.environment) async throws -> String {
        guard id == "codex", session.agent == id, !turnID.isEmpty else { throw MicodError("缺少 Codex 轮次 ID") }
        let input = Pipe(), output = Pipe()
        process.executableURL = try executableURL()
        process.currentDirectoryURL = URL(fileURLWithPath: session.cwd)
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        defer {
            input.fileHandleForWriting.closeFile()
            if process.isRunning { process.terminate() }
        }
        func send(_ object: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: object)
            data.append(10)
            try input.fileHandleForWriting.write(contentsOf: data)
        }
        try send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "micod", "version": "0.1"]]])
        for try await line in output.fileHandleForReading.bytes.lines {
            let reply = try historyObject(line)
            guard let request = reply["id"] as? Int else { continue }
            if let error = reply["error"] as? HistoryJSON {
                throw MicodError(error["message"] as? String ?? "Codex 分叉失败")
            }
            if request == 1 {
                try send(["method": "initialized", "params": [String: String]()])
                try send(["id": 2, "method": "thread/fork",
                          "params": ["threadId": session.nativeID, "lastTurnId": turnID, "excludeTurns": true]])
            } else if request == 2 {
                let result = reply["result"] as? HistoryJSON
                let thread = result?["thread"] as? HistoryJSON
                guard let fork = nonempty(thread?["id"] as? String), fork != session.nativeID else { break }
                return fork
            }
        }
        throw MicodError("Codex 没有返回分叉会话 ID，请检查 app-server 版本。")
    }
}
