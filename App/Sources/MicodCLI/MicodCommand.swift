import ArgumentParser
import Darwin
import Darwin.crt_externs
import Foundation
import MachO
import MicodCore

@main
struct MicodCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "micod",
        abstract: "在 Agent 之间委派任务。",
        subcommands: [MCPCommand.self, DelegateCommand.self, WaitCommand.self, RunTaskCommand.self, IndexCommand.self]
    )
}

struct IndexCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "index", abstract: "同步 Agent 的历史会话。")

    @Flag(name: .long, help: "重新读取所有会话。") var full = false

    func run() throws {
        let library = try SessionLibrary()
        for summary in try SessionIndexer(library: library).sync(full: full) {
            let status = summary.status
            print("\(status.agent)  会话 \(status.sessionCount)  更新 \(summary.updatedCount)  解析失败 \(status.failureCount)")
            if let error = status.storageError { print("  存储错误 \(error)") }
        }
    }
}

struct DelegateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "delegate", abstract: "委派任务并返回任务 ID。")

    @Option(name: .long) var to: String
    @Option(name: .long) var model: String?
    @Option(name: .long) var cwd: String?
    @Option(name: .long) var resume: String?
    @Argument var prompt: String

    func run() async throws {
        let text = prompt == "-"
            ? String(decoding: try FileHandle.standardInput.readToEnd() ?? Data(), as: UTF8.self)
            : prompt
        let delegation = try Delegation()
        let taskID = try await delegation.delegate(agent: to, prompt: text, cwd: cwd, model: model, resumeTaskID: resume)
        try await launchTask(taskID, delegation: delegation)
        print(taskID)
    }
}

struct WaitCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "wait", abstract: "等待任务并返回当前状态。")

    @Option(name: .long) var seconds = Delegation.waitLimit
    @Argument var ids: [String]

    func run() async throws {
        let delegation = try Delegation()
        let result = try await delegation.wait(taskIDs: ids, seconds: seconds)
        print(try jsonText(result))
    }
}

struct RunTaskCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "run-task", shouldDisplay: false)

    @Argument var taskID: String

    func run() async throws {
        try Runner.run(taskID: taskID)
    }
}

func jsonText(_ value: some Encodable) throws -> String {
    String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
}

func launchTask(_ id: String, delegation: Delegation) async throws {
    do {
        try spawnTask(id)
    } catch {
        let message = (error as? ValidationError)?.message ?? error.localizedDescription
        try await delegation.recordLaunchFailure(taskID: id, error: message)
        throw error
    }
}

private func spawnTask(_ id: String) throws {
    func check(_ code: Int32) throws {
        guard code == 0 else {
            throw ValidationError("启动任务 \(id) 失败：\(String(cString: strerror(code)))")
        }
    }

    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    var pathBuffer = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&pathBuffer, &size) == 0 else {
        throw ValidationError("无法取得当前 micod 的可执行文件路径")
    }
    let path = pathBuffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    let executable = URL(fileURLWithPath: path).standardizedFileURL.path

    var attributes: posix_spawnattr_t?
    try check(posix_spawnattr_init(&attributes))
    defer { posix_spawnattr_destroy(&attributes) }
    try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)))

    var files: posix_spawn_file_actions_t?
    try check(posix_spawn_file_actions_init(&files))
    defer { posix_spawn_file_actions_destroy(&files) }
    for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
        try check(posix_spawn_file_actions_addopen(&files, fd, "/dev/null", O_RDWR, 0))
    }

    var arguments = [executable, "run-task", id].map { strdup($0) }
    defer { for argument in arguments { free(argument) } }
    guard arguments.allSatisfy({ $0 != nil }) else { try check(ENOMEM); return }
    arguments.append(nil)
    var pid: pid_t = 0
    try check(posix_spawn(&pid, executable, &files, &attributes, &arguments, _NSGetEnviron().pointee))

    let childPID = pid
    DispatchQueue.global().async {
        while waitpid(childPID, nil, 0) == -1 && errno == EINTR {}
    }
}
