import Foundation

extension AgentDefinition {
    public func deletionUnavailable(_ session: Session, sources: SessionSources = SessionSources()) -> String? {
        guard session.agent == id, let delete, !delete.isEmpty else { return "未配置删除方式" }
        if cliOnly == true && session.sourcePath != sources.antigravityCLI.path {
            return "请在 Antigravity 桌面应用中删除"
        }
        return nil
    }

    public func deletionDescription(_ session: Session) -> String {
        let children = deleteChildren == true && (delete != ["{trash}"] || session.parentSessionID == nil)
        let target = children ? "此会话及其子会话" : "此会话"
        return delete == ["{trash}"] ? "\(target)的文件将移到废纸篓，可以恢复。"
            : "将通过 \(name) 永久删除\(target)，无法恢复。"
    }

    public func deleteSession(_ session: Session, sources: SessionSources = SessionSources(),
                              environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        if let reason = deletionUnavailable(session, sources: sources) { throw MicodError(reason) }
        guard let delete else { throw MicodError("未配置删除方式") }
        if delete == ["{trash}"] {
            let file = URL(fileURLWithPath: session.sourcePath)
            let stem = file.deletingPathExtension()
            let child = session.parentSessionID != nil
            let native = child ? stem.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                + "/" + stem.lastPathComponent.dropFirst("agent-".count) : stem.lastPathComponent
            let root = sources.claudeProjects.resolvingSymlinksInPath().path + "/"
            guard file.pathExtension == "jsonl", file.resolvingSymlinksInPath().path.hasPrefix(root),
                  native == session.nativeID, !child || stem.lastPathComponent.hasPrefix("agent-") else {
                throw MicodError("会话路径与 ID 不匹配")
            }
            let related = child ? stem.appendingPathExtension("meta.json") : stem
            let fm = FileManager.default
            try fm.trashItem(at: file, resultingItemURL: nil)
            if fm.fileExists(atPath: related.path) {
                try fm.trashItem(at: related, resultingItemURL: nil)
            }
            return
        }
        guard delete.contains("{session_id}"), !session.nativeID.isEmpty, !session.nativeID.hasPrefix("-") else {
            throw MicodError("删除命令或会话 ID 无效")
        }
        let process = Process()
        process.executableURL = try executableURL()
        process.arguments = delete.map { $0 == "{session_id}" ? session.nativeID : $0 }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw MicodError("删除失败（退出码 \(process.terminationStatus)）\n\(String(decoding: data, as: UTF8.self))")
        }
    }
}
