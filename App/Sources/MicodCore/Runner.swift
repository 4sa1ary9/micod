import Darwin
import Darwin.libproc
import Darwin.sys.proc_info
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

        var agentPID: pid_t = 0
        let runnerGroup = getsid(0) == getpid() ? getpid() : nil
        var previousStatus = TaskStatus.queued
        let outcome: (result: String?, error: String?)
        do {
            let agent = try AgentRegistry(home: store.home).availableAgent(task.agent)
            var parser = try OutputParser(output: agent.output)
            let sessionID = try task.resumedFrom.flatMap { try store.task($0).childSessionId }
            let executable = try agent.executableURL()
            let settings = try MicodSettings.load(home: store.home)
            // 还能往下委派的子任务才挂 micod MCP。
            let mcp = task.depth < settings.maxDepth ? try MCPAttachment.current(home: store.home) : nil
            let arguments = try agent.arguments(
                cwd: task.cwd, sessionID: sessionID, permission: task.permission, model: task.model, effort: task.effort,
                mcp: mcp
            )
            let preamble = settings.resolvedChildPreamble
            var childEnvironment = agent.environment(environment, mcp: mcp)
            childEnvironment["MICOD_HOME"] = store.home.path
            childEnvironment["MICOD_CHAIN_ID"] = task.chainId
            childEnvironment["MICOD_TASK_ID"] = task.id
            childEnvironment["MICOD_DEPTH"] = String(task.depth)
            childEnvironment["MICOD_AGENT"] = task.agent

            let logURL = store.home.appending(path: "logs/\(task.id).log")
            let descriptor = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw posixError("打开任务日志") }
            let log = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            let pipes = try AgentPipes()
            let started = try store.write { db in
                guard try TaskRecord.require(db, task.id).status == .queued else { return false }
                agentPID = try spawnAgent(
                    executable: executable.path, arguments: arguments, environment: childEnvironment, cwd: task.cwd,
                    stdio: pipes.stdio(log),
                    newGroup: runnerGroup == nil
                )
                let concurrent = try String.fetchOne(db, sql: """
                    SELECT id FROM task WHERE cwd = ? AND status = 'running' ORDER BY rowid DESC LIMIT 1
                    """, arguments: [task.cwd])
                let groupID = runnerGroup ?? agentPID
                try db.execute(sql: """
                    UPDATE task SET status = 'running', pid = ?, process_group_id = ?, process_group_started_at = ?,
                                    started_at = CURRENT_TIMESTAMP
                    WHERE id = ?
                    """, arguments: [agentPID, groupID, groupStartTime(groupID), task.id])
                try TaskStore.addEvent(db, chainID: task.chainId, taskID: task.id, type: "started", summary: task.agent)
                if let concurrent {
                    try TaskStore.addEvent(db, chainID: task.chainId, taskID: task.id,
                                           type: "concurrent_cwd", summary: concurrent)
                }
                return true
            }
            guard started else { return }
            previousStatus = .running
            let prompt = sessionID == nil && !preamble.isEmpty ? "\(preamble)\n\n\(task.prompt)" : task.prompt
            var final: String?
            var reportedError: String?
            var lastActivity: ContinuousClock.Instant?
            func accept(_ events: [OutputEvent]) throws {
                for event in events {
                    switch event {
                    case .session(let id):
                        try store.write { db in
                            try db.execute(sql: """
                                UPDATE task SET child_session_id = ? WHERE id = ? AND status = 'running'
                                """, arguments: [id, task.id])
                            if db.changesCount > 0 {
                                try TaskStore.addEvent(db, chainID: task.chainId, taskID: task.id,
                                                       type: "session_bound", summary: id)
                            }
                        }
                    case .activity(let summary):
                        let now = ContinuousClock.now
                        if lastActivity.map({ $0.duration(to: now) >= .seconds(5) }) ?? true {
                            try store.write { db in
                                guard try Int.fetchOne(db, sql: """
                                    SELECT 1 FROM task WHERE id = ? AND status = 'running'
                                    """, arguments: [task.id]) != nil else { return }
                                try TaskStore.addEvent(db, chainID: task.chainId, taskID: task.id,
                                                       type: "activity", summary: summary)
                            }
                            lastActivity = now
                        }
                    case .text: break
                    case .final(let text): final = text
                    case .error(let message): reportedError = message
                    }
                }
            }

            // stderr appends directly to the log so it cannot block on a full pipe.
            let inputError = try pipes.exchange(prompt, parser: &parser, log: log, accept: accept)
            let status = try waitForAgent(agentPID)
            agentPID = 0
            if status == 0, let final {
                outcome = (final, nil)
            } else if let reportedError {
                outcome = (nil, reportedError)
            } else {
                let tail = try logTail(logURL)
                let reason = inputError.map { "写入 Agent 标准输入失败：\($0)" }
                    ?? "Agent 未返回最终回复（退出状态 \(status)）"
                outcome = (nil, tail.isEmpty ? reason : tail)
            }
        } catch {
            if agentPID != 0 {
                kill(agentPID, SIGKILL)
                _ = try? waitForAgent(agentPID)
            }
            outcome = (nil, error.localizedDescription)
        }
        try store.finish(task: task, from: previousStatus, result: outcome.result, error: outcome.error)
    }

    private struct AgentPipes {
        let input = Pipe()
        let output = Pipe()

        init() throws {
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw posixError("配置 Agent 标准输入")
            }
        }

        func stdio(_ stderr: FileHandle) -> [FileHandle] {
            [input.fileHandleForReading, output.fileHandleForWriting, stderr]
        }

        func exchange(_ prompt: String, parser: inout OutputParser, log: FileHandle? = nil,
                      accept: ([OutputEvent]) throws -> Void) throws -> String? {
            try input.fileHandleForReading.close()
            try output.fileHandleForWriting.close()
            let writer = input.fileHandleForWriting
            let group = DispatchGroup()
            let failure = OSAllocatedUnfairLock(initialState: String?.none)
            DispatchQueue.global().async(group: group) {
                defer { try? writer.close() }
                do { try writer.write(contentsOf: Data(prompt.utf8)) }
                catch { failure.withLock { $0 = error.localizedDescription } }
            }
            try readLines(output.fileHandleForReading) { line in
                try log?.write(contentsOf: line)
                try accept(parser.parse(line))
            }
            try accept(parser.finish())
            group.wait()
            return failure.withLock { $0 }
        }
    }

    /// App 直接运行一轮，不创建任务，也不继承调用方的委派上下文。默认挂上 micod MCP，主 Agent 可以直接委派。
    public final class Turn: Sendable {
        private let process = OSAllocatedUnfairLock(initialState: (pid: pid_t(0), stopped: false))

        public init() {}

        public func stop() {
            process.withLock {
                $0.stopped = true
                if $0.pid > 0 { kill(-$0.pid, SIGTERM) }
            }
        }

        public func run(agent: AgentDefinition, cwd: String, sessionID: String?, prompt: String,
                        permission: PermissionMode, model: String? = nil, effort: String? = nil, attachMCP: Bool = true,
                        environment: [String: String] = ProcessInfo.processInfo.environment,
                        onEvent: (OutputEvent) -> Void = { _ in }) throws -> String {
            guard agent.available else { throw MicodError(agent.unavailableReason ?? "Agent 未启用") }
            let executable = try agent.executableURL()
            let mcp = attachMCP ? try MCPAttachment.current(home: TaskStore.defaultHome(environment: environment)) : nil
            let args = try agent.arguments(cwd: cwd, sessionID: sessionID, permission: permission.rawValue,
                                           model: model, effort: effort, mcp: mcp)
            var parser = try OutputParser(output: agent.output)
            let pipes = try AgentPipes()
            let errors = Pipe()
            let env = agent.environment(environment.filter {
                !["MICOD_CHAIN_ID", "MICOD_TASK_ID", "MICOD_DEPTH", "MICOD_AGENT"].contains($0.key)
            }, mcp: mcp)
            let pid = try process.withLock { state in
                guard !state.stopped else { throw MicodError("本轮已停止") }
                state.pid = try spawnAgent(executable: executable.path, arguments: args, environment: env, cwd: cwd,
                                           stdio: pipes.stdio(errors.fileHandleForWriting), newGroup: true)
                return state.pid
            }
            defer { process.withLock { $0.pid = 0 } }
            let tail = OSAllocatedUnfairLock(initialState: Data())
            let group = DispatchGroup()
            var final: String?
            var failure: String?
            let status: Int32
            do {
                try errors.fileHandleForWriting.close()
                DispatchQueue.global().async(group: group) {
                    while true {
                        let data = errors.fileHandleForReading.availableData
                        if data.isEmpty { return }
                        tail.withLock { $0 = ($0 + data).suffix(8192) }
                    }
                }
                let inputError = try pipes.exchange(prompt, parser: &parser) { events in
                    for event in events {
                        if case let .final(text) = event { final = text }
                        if case let .error(text) = event { failure = text }
                        onEvent(event)
                    }
                }
                if let inputError { failure = "写入消息失败：\(inputError)" }
                group.wait()
                status = try waitForAgent(pid)
            } catch {
                kill(-pid, SIGTERM)
                _ = try? waitForAgent(pid)
                throw error
            }
            if status == 0, let final, !process.withLock({ $0.stopped }) { return final }
            let stderr = tail.withLock { String(decoding: $0, as: UTF8.self) }
            let summary = process.withLock { $0.stopped } ? "本轮已停止" : failure ?? "Agent 未返回最终回复"
            let lines = stderr.split(whereSeparator: \.isNewline).suffix(5).joined(separator: "\n")
            throw MicodError("\(summary)（退出码 \(status)）" + (lines.isEmpty ? "" : "\n\(lines.suffix(2000))"))
        }
    }

    // The kernel can reuse a process group ID after the original task exits.
    static func groupStartTime(_ groupID: pid_t) -> Int64? {
        guard groupID > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(groupID, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pgid == UInt32(groupID) else { return nil }
        return Int64(info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
    }

    private static func spawnAgent(
        executable: String, arguments: [String], environment: [String: String], cwd: String,
        stdio: [FileHandle], newGroup: Bool
    ) throws -> pid_t {
        func check(_ status: Int32) throws {
            guard status == 0 else {
                throw MicodError("启动 Agent \(executable) 失败：\(String(cString: strerror(status)))")
            }
        }

        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        // A detached run-task already leads its session. Embedded runners isolate just the Agent.
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
            | (newGroup ? POSIX_SPAWN_SETPGROUP : 0)
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))
        if newGroup { try check(posix_spawnattr_setpgroup(&attributes, 0)) }
        var signals: sigset_t = 0
        sigemptyset(&signals)
        try check(posix_spawnattr_setsigmask(&attributes, &signals))
        sigaddset(&signals, SIGTERM)
        try check(posix_spawnattr_setsigdefault(&attributes, &signals))

        var files: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&files))
        defer { posix_spawn_file_actions_destroy(&files) }
        if #available(macOS 26.0, *) {
            try check(posix_spawn_file_actions_addchdir(&files, cwd))
        } else {
            try check(posix_spawn_file_actions_addchdir_np(&files, cwd))
        }
        for (fd, handle) in stdio.enumerated() {
            try check(posix_spawn_file_actions_adddup2(&files, handle.fileDescriptor, Int32(fd)))
        }

        var argv = ([executable] + arguments).map { strdup($0) }
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            for argument in argv { free(argument) }
            for variable in envp { free(variable) }
        }
        if argv.contains(nil) || envp.contains(nil) { try check(ENOMEM) }
        argv.append(nil)
        envp.append(nil)
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable, &files, &attributes, &argv, &envp))
        return pid
    }

    private static func waitForAgent(_ pid: pid_t) throws -> Int32 {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 {
            if errno != EINTR { throw posixError("等待 Agent 退出") }
        }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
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
