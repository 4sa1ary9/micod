import Darwin
import Foundation
import GRDB
import os

public enum Runner {
    static let preamble = "你是被另一个 Agent 通过 micod 派来执行任务的子 Agent。你看不到调用方的对话，以下任务说明就是全部背景。遇到问题或需要调用方决定的事项，不要停下来等待，把问题写在最后一条回复里；调用方会续接本会话回答。最后一条回复依次写：结果、改动的文件、验证方式与结果、遗留问题。"

    public static func run(
        taskID: String, environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        let store = try TaskStore(home: TaskStore.defaultHome(environment: environment))
        let task = try store.task(taskID)
        guard task.status == .queued else { return }

        let process = Process()
        var previousStatus = TaskStatus.queued
        let outcome: (result: String?, error: String?)
        do {
            let agent = try AgentRegistry(home: store.home).availableAgent(task.agent)
            var parser = try OutputParser(output: agent.output)
            let sessionID = try task.resumedFrom.flatMap { try store.task($0).childSessionId }
            process.executableURL = try agent.executableURL()
            process.arguments = try agent.arguments(
                cwd: task.cwd, sessionID: sessionID, permission: task.permission, model: task.model
            )
            process.currentDirectoryURL = URL(fileURLWithPath: task.cwd, isDirectory: true)
            var childEnvironment = environment
            childEnvironment["MICOD_HOME"] = store.home.path
            childEnvironment["MICOD_CHAIN_ID"] = task.chainId
            childEnvironment["MICOD_TASK_ID"] = task.id
            childEnvironment["MICOD_DEPTH"] = String(task.depth)
            childEnvironment["MICOD_AGENT"] = task.agent
            process.environment = childEnvironment

            let logURL = store.home.appending(path: "logs/\(task.id).log")
            let descriptor = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw posixError("打开任务日志") }
            let log = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            let input = Pipe()
            let output = Pipe()
            let inputWriter = input.fileHandleForWriting
            guard fcntl(inputWriter.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw posixError("配置 Agent 标准输入")
            }
            process.standardInput = input
            process.standardOutput = output
            process.standardError = log

            let started = try store.write { db in
                guard try TaskRecord.require(db, task.id).status == .queued else { return false }
                try process.run()
                try db.execute(sql: """
                    UPDATE task SET status = 'running', pid = ?, started_at = CURRENT_TIMESTAMP WHERE id = ?
                    """, arguments: [process.processIdentifier, task.id])
                try TaskStore.addEvent(db, chainID: task.chainId, taskID: task.id, type: "started", summary: task.agent)
                return true
            }
            guard started else { return }
            previousStatus = .running

            let prompt = sessionID == nil ? "\(preamble)\n\n\(task.prompt)" : task.prompt
            let inputGroup = DispatchGroup()
            let inputError = OSAllocatedUnfairLock(initialState: String?.none)
            DispatchQueue.global().async(group: inputGroup) {
                defer { try? inputWriter.close() }
                do {
                    try inputWriter.write(contentsOf: Data(prompt.utf8))
                } catch {
                    inputError.withLock { $0 = error.localizedDescription }
                }
            }

            var final: String?
            var reportedError: String?
            var lastActivity: ContinuousClock.Instant?
            func accept(_ events: [OutputEvent]) throws {
                for event in events {
                    switch event {
                    case .session(let id):
                        try store.write { db in
                            try db.execute(sql: "UPDATE task SET child_session_id = ? WHERE id = ?",
                                           arguments: [id, task.id])
                            try TaskStore.addEvent(db, chainID: task.chainId, taskID: task.id,
                                                   type: "session_bound", summary: id)
                        }
                    case .activity(let summary):
                        let now = ContinuousClock.now
                        if lastActivity.map({ $0.duration(to: now) >= .seconds(5) }) ?? true {
                            try store.write { db in
                                try TaskStore.addEvent(db, chainID: task.chainId, taskID: task.id,
                                                       type: "activity", summary: summary)
                            }
                            lastActivity = now
                        }
                    case .final(let text): final = text
                    case .error(let message): reportedError = message
                    }
                }
            }

            // stderr appends directly to the log so it cannot block on a full pipe.
            try readLines(output.fileHandleForReading) { line in
                try log.write(contentsOf: line)
                try accept(parser.parse(line))
            }
            try accept(parser.finish())
            process.waitUntilExit()
            inputGroup.wait()
            if process.terminationStatus == 0, let final {
                outcome = (final, nil)
            } else if let reportedError {
                outcome = (nil, reportedError)
            } else {
                let tail = try logTail(logURL)
                let reason = inputError.withLock { $0 }.map { "写入 Agent 标准输入失败：\($0)" }
                    ?? "Agent 未返回最终回复（退出状态 \(process.terminationStatus)）"
                outcome = (nil, tail.isEmpty ? reason : tail)
            }
        } catch {
            if process.isRunning { process.terminate() }
            outcome = (nil, error.localizedDescription)
        }
        try store.finish(task: task, from: previousStatus, result: outcome.result, error: outcome.error)
    }

    private static func readLines(_ handle: FileHandle, consume: (Data) throws -> Void) throws {
        var bytes = [UInt8](repeating: 0, count: 32_768)
        var line = Data()
        while true {
            let count = bytes.withUnsafeMutableBytes { read(handle.fileDescriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count == -1 {
                if errno == EINTR { continue }
                throw posixError("读取 Agent 标准输出")
            }
            var start = 0
            while let end = bytes[start..<count].firstIndex(of: 10) {
                line.append(contentsOf: bytes[start...end])
                try consume(line)
                line.removeAll(keepingCapacity: true)
                start = end + 1
            }
            line.append(contentsOf: bytes[start..<count])
        }
        if !line.isEmpty { try consume(line) }
    }

    private static func logTail(_ url: URL) throws -> String {
        let log = try FileHandle(forReadingFrom: url)
        defer { try? log.close() }
        let size = try log.seekToEnd()
        var count = min(size, 16_384)
        while true {
            try log.seek(toOffset: size - count)
            let text = String(decoding: try log.readToEnd() ?? Data(), as: UTF8.self)
            if count == size || text.count > 2_001 {
                return String(text.suffix(2_000))
            }
            count = min(size, count * 2)
        }
    }

    private static func posixError(_ operation: String) -> MicodError {
        MicodError("\(operation)失败：\(String(cString: strerror(errno)))")
    }
}
