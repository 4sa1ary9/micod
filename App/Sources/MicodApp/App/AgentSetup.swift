import Darwin
import Foundation
import MicodCore

struct SetupError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct SetupCommand: Sendable {
    let executable: URL
    let arguments: [String]

    struct Result: Sendable {
        let output: String
        let exitCode: Int32
        let timedOut: Bool
    }

    var display: String {
        ([executable.path] + arguments).map { value in
            if !value.isEmpty && value.unicodeScalars.allSatisfy({
                CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-")).contains($0)
            }) { return value }
            return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }

    func run(timeout: TimeInterval, includeErrors: Bool = true) throws -> Result {
        let outputURL = FileManager.default.temporaryDirectory.appending(path: "micod-command-\(UUID())")
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil,
                                              attributes: [.posixPermissions: 0o600]) else {
            throw SetupError(message: "无法创建命令输出文件。")
        }
        defer { try? FileManager.default.removeItem(at: outputURL) }
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = includeErrors ? output : FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        let timedOut = finished.wait(timeout: .now() + timeout) == .timedOut
        if timedOut && process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        let text = String(decoding: try Data(contentsOf: outputURL), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Result(output: text, exitCode: process.terminationStatus, timedOut: timedOut)
    }
}

enum AgentSetup {
    enum Registration: Sendable {
        case unregistered
        case registered(file: URL? = nil, key: String? = nil)
        case unsupported
        case failed(String)

        var isRegistered: Bool {
            if case .registered = self { true } else { false }
        }
    }

    struct Info: Sendable {
        let executable: URL?
        let version: String?
        let registration: Registration
    }

    static let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/micod")

    static func inspect(_ agent: AgentDefinition) -> Info {
        let executable = try? agent.executableURL()
        let version = executable.map { url in
            do {
                let result = try SetupCommand(executable: url, arguments: ["--version"])
                    .run(timeout: 5, includeErrors: false)
                if result.timedOut { return "版本检测超时" }
                guard result.exitCode == 0 else { return "版本检测失败（\(result.exitCode)）" }
                return result.output.split(whereSeparator: \.isNewline).first.map(String.init) ?? "版本未知"
            } catch {
                return "版本检测失败"
            }
        }
        let registration: Registration
        do { registration = try detectMCP(agent.id, executable: executable) }
        catch { registration = .failed(error.localizedDescription) }
        return Info(executable: executable, version: version, registration: registration)
    }

    static func mcpCommand(agent: String, executable: URL, registered: Bool) -> SetupCommand? {
        let path = helper.path
        let arguments: [String] = switch (agent, registered) {
        case ("claude", false): ["mcp", "add", "--scope", "user", "micod", "--", path, "mcp"]
        case ("codex", false): ["mcp", "add", "micod", "--", path, "mcp"]
        case ("opencode", false): ["mcp", "add", "--global", "micod", "--", path, "mcp"]
        case ("agy", false): ["mcp", "add", "micod", path, "mcp"]
        case ("claude", true): ["mcp", "remove", "--scope", "user", "micod"]
        case ("codex", true), ("agy", true): ["mcp", "remove", "micod"]
        default: []
        }
        return arguments.isEmpty ? nil : SetupCommand(executable: executable, arguments: arguments)
    }

    static func detectMCP(_ id: String, executable: URL?) throws -> Registration {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch id {
        case "claude":
            let file = home.appending(path: ".claude.json")
            guard let data = try readConfig(file) else { return .unregistered }
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return (json?["mcpServers"] as? [String: Any])?["micod"] == nil ? .unregistered : .registered()
        case "codex":
            let file = home.appending(path: ".codex/config.toml")
            guard let data = try readConfig(file) else { return .unregistered }
            let text = String(decoding: data, as: UTF8.self)
            let registered = text.range(of: #"(?m)^[ \t]*\[mcp_servers\.micod\][ \t]*(?:#.*)?$"#,
                                        options: .regularExpression) != nil
            return registered ? .registered() : .unregistered
        case "opencode":
            let directory = home.appending(path: ".config/opencode")
            var textMatch: URL?
            for name in ["opencode.json", "opencode.jsonc"] {
                let file = directory.appending(path: name)
                guard let data = try readConfig(file) else { continue }
                if let json = (try? JSONSerialization.jsonObject(with: data, options: .json5Allowed)) as? [String: Any] {
                    let mcp = json["mcp"] as? [String: Any]
                    if (mcp?["servers"] as? [String: Any])?["micod"] != nil {
                        return .registered(file: file, key: "mcp.servers.micod")
                    }
                    if mcp?["micod"] != nil { return .registered(file: file, key: "mcp.micod") }
                } else if String(decoding: data, as: UTF8.self).contains("\"micod\"") {
                    if textMatch == nil { textMatch = file }
                }
            }
            return textMatch.map { .registered(file: $0) } ?? .unregistered
        case "agy":
            guard let executable else { return .failed("待实测") }
            let result = try SetupCommand(executable: executable, arguments: ["mcp", "list"]).run(timeout: 5)
            if result.timedOut { return .failed("注册状态检测超时") }
            guard result.exitCode == 0 else { return .failed("注册状态检测失败（\(result.exitCode)）") }
            let registered = result.output.range(of: #"(?<![\w-])micod(?![\w-])"#, options: .regularExpression) != nil
            return registered ? .registered() : .unregistered
        default:
            return .unsupported
        }
    }

    private static func readConfig(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
}

enum CommandLineInstall {
    enum LinkStatus { case available, occupied, installed }
    static let directory = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin", directoryHint: .isDirectory)
    static let link = directory.appending(path: "micod")

    static func status() -> LinkStatus {
        let files = FileManager.default
        if let destination = try? files.destinationOfSymbolicLink(atPath: link.path) {
            let resolved = URL(fileURLWithPath: destination, relativeTo: directory).resolvingSymlinksInPath()
            return resolved.path == AgentSetup.helper.resolvingSymlinksInPath().path ? .installed : .occupied
        }
        return files.fileExists(atPath: link.path) ? .occupied : .available
    }

    static func install() throws {
        switch status() {
        case .installed: return
        case .occupied: throw SetupError(message: "已有其他文件使用 \(link.path)。")
        case .available: break
        }
        let files = FileManager.default
        guard files.isExecutableFile(atPath: AgentSetup.helper.path) else {
            throw SetupError(message: "应用包中找不到 micod 命令行工具。")
        }
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: link, withDestinationURL: AgentSetup.helper)
    }

    static func directoryIsInPath() throws -> Bool {
        let result = try SetupCommand(executable: URL(fileURLWithPath: "/bin/zsh"),
                                      arguments: ["-lc", #"print -r -- "$PATH""#]).run(timeout: 5, includeErrors: false)
        guard !result.timedOut, result.exitCode == 0 else {
            throw SetupError(message: "无法读取登录 Shell 的 PATH。")
        }
        return result.output.split(whereSeparator: \.isNewline).last?.split(separator: ":").contains {
            URL(fileURLWithPath: String($0)).resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path
        } ?? false
    }
}
