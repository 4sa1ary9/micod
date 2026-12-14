import Foundation

public struct AgentDefinition: Decodable, Sendable {
    public let id: String
    public let name: String
    public let executable: String
    public let enabled: Bool
    public let unavailableReason: String?
    public let output: String
    public internal(set) var start: [String]
    public internal(set) var resume: [String]
    public let permission: [String: [String]]
    public let terminalResume: [String]
    public fileprivate(set) var delete: [String]?
    public fileprivate(set) var deleteChildren: Bool?
    public fileprivate(set) var cliOnly: Bool?
    public fileprivate(set) var mcp: [String]?
    public fileprivate(set) var mcpEnv: [String: String]?
    public fileprivate(set) var icon: String?
    public fileprivate(set) var color: String?
    public fileprivate(set) var effort: [String]?
    fileprivate var configuredModels: [String]?
    public var models: [String] { configuredModels ?? [] }

    public var available: Bool { enabled && (unavailableReason ?? "").isEmpty }

    private enum CodingKeys: String, CodingKey {
        case id, name, executable, enabled, unavailableReason, output, start, resume, permission
        case terminalResume, delete, deleteChildren, cliOnly, mcp, mcpEnv, icon, color, effort
        case configuredModels = "models"
    }

    func arguments(cwd: String, sessionID: String?, permission mode: String, model: String?, effort value: String? = nil,
                   mcp attachment: MCPAttachment? = nil) throws -> [String] {
        guard let permissionArguments = permission[mode] else {
            throw MicodError("Agent \(id) 未配置 \(mode) 权限参数")
        }
        let template = sessionID == nil ? start : resume
        var arguments = template.flatMap { argument -> [String] in
            switch argument {
            case "{cwd}": return [cwd]
            case "{session_id}": return sessionID.map { [$0] } ?? []
            case "{permission}": return permissionArguments
            case let argument where argument.hasPrefix("{model?:") && argument.hasSuffix("}"):
                return model.map { [String(argument.dropFirst(8).dropLast()), $0] } ?? []
            default: return [argument]
            }
        }
        var options: [String] = []
        if let effort, let value { options += effort.map { $0.replacingOccurrences(of: "{effort}", with: value) } }
        if let attachment, let mcp { options += mcp.map(attachment.fill) }
        arguments.insert(contentsOf: options, at: arguments.last == "-" ? arguments.count - 1 : arguments.count)
        return arguments
    }

    func environment(_ base: [String: String], mcp attachment: MCPAttachment?) -> [String: String] {
        guard let attachment, let mcpEnv else { return base }
        return base.merging(mcpEnv.mapValues(attachment.fill)) { _, new in new }
    }

    public func executableURL() throws -> URL {
        var path = executable
        if !path.hasPrefix("/") {
            let lookup = Process()
            let output = Pipe()
            lookup.executableURL = URL(fileURLWithPath: "/bin/zsh")
            lookup.arguments = ["-lc", #"command -v -- "$1""#, "micod", executable]
            lookup.standardOutput = output
            lookup.standardError = FileHandle.nullDevice
            try lookup.run()
            let data = try output.fileHandleForReading.readToEnd() ?? Data()
            lookup.waitUntilExit()
            path = lookup.terminationStatus == 0
                ? String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
                : ""
        }
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else {
            throw MicodError("找不到可执行文件 \(executable)（Agent \(id)）")
        }
        return URL(fileURLWithPath: path)
    }

    /// 运行一次 Agent 自己的短命令，合并 stdout 与 stderr；退出码非 0 时以 failure 开头抛出。
    func run(_ arguments: [String], cwd: String? = nil, environment: [String: String], failure: String) throws -> String {
        let process = Process()
        process.executableURL = try executableURL()
        process.arguments = arguments
        process.environment = environment
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw MicodError("\(failure)（退出码 \(process.terminationStatus)）\n\(text.suffix(2000))")
        }
        return text
    }
}

public struct AgentSummary: Encodable, Sendable {
    public let id: String
    public let name: String
    public let models: [String]
    public let enabled: Bool
    public let available: Bool
    public let unavailableReason: String?

    init(_ agent: AgentDefinition) {
        id = agent.id
        name = agent.name
        models = agent.models
        enabled = agent.enabled
        available = agent.available
        unavailableReason = agent.unavailableReason
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, models, enabled, available, unavailableReason = "unavailable_reason"
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(models, forKey: .models)
        try values.encode(enabled, forKey: .enabled)
        try values.encode(available, forKey: .available)
        try values.encode(unavailableReason, forKey: .unavailableReason)
    }
}

public struct AgentRegistry: Sendable {
    public let agents: [AgentDefinition]

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        let home = TaskStore.defaultHome(environment: environment)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try self.init(home: home)
    }

    init(home: URL) throws {
        let url = home.appending(path: "agents.json")
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            data = Data(Self.defaultJSON.utf8)
            try data.write(to: url, options: .atomic)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        // 早期登记表没有模型、思考强度等可选项，只在读取时补齐内置模板。
        let defaults = try decoder.decode([AgentDefinition].self, from: Data(Self.defaultJSON.utf8))
        var entries = try decoder.decode([AgentDefinition].self, from: data)
        for i in entries.indices {
            guard let match = defaults.first(where: { $0.id == entries[i].id }) else { continue }
            entries[i].configuredModels = entries[i].configuredModels ?? match.configuredModels
            entries[i].effort = entries[i].effort ?? match.effort
            entries[i].delete = entries[i].delete ?? match.delete
            entries[i].deleteChildren = entries[i].deleteChildren ?? match.deleteChildren
            entries[i].cliOnly = entries[i].cliOnly ?? match.cliOnly
            entries[i].mcp = entries[i].mcp ?? match.mcp
            entries[i].mcpEnv = entries[i].mcpEnv ?? match.mcpEnv
            entries[i].icon = entries[i].icon ?? match.icon
            entries[i].color = entries[i].color ?? match.color
        }
        agents = entries
    }

    public static func updateAvailability(
        id: String, enabled: Bool, unavailableReason: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> AgentRegistry {
        let home = TaskStore.defaultHome(environment: environment)
        let url = home.appending(path: "agents.json")
        let data = try Data(contentsOf: url)
        guard var rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let index = rows.firstIndex(where: { $0["id"] as? String == id }) else {
            throw MicodError("未找到 Agent：\(id)")
        }
        rows[index]["enabled"] = enabled
        rows[index]["unavailable_reason"] = unavailableReason.map { $0 as Any } ?? NSNull()
        let updated = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        try updated.write(to: url, options: .atomic)
        return try AgentRegistry(home: home)
    }

    func availableAgent(_ id: String) throws -> AgentDefinition {
        guard let agent = agents.first(where: { $0.id == id }) else {
            throw MicodError("未知 Agent：\(id)")
        }
        guard agent.enabled else { throw MicodError("Agent \(id) 未启用") }
        if let reason = agent.unavailableReason, !reason.isEmpty {
            throw MicodError("Agent \(id) 不可用：\(reason)")
        }
        return agent
    }

    private static let defaultJSON = #"""
    [
      {
        "id": "claude", "name": "Claude Code", "executable": "claude", "enabled": true,
        "icon": "asterisk", "color": "#D97757",
        "models": ["opus", "sonnet", "haiku"], "effort": ["--effort", "{effort}"],
        "unavailable_reason": null, "output": "claude-stream-json",
        "start": ["-p", "--output-format", "stream-json", "--verbose", "{permission}", "{model?:--model}"],
        "resume": ["-p", "--output-format", "stream-json", "--verbose", "{permission}", "{model?:--model}", "--resume", "{session_id}"],
        "permission": {"full": ["--permission-mode", "bypassPermissions"], "auto": ["--permission-mode", "auto"]},
        "terminal_resume": ["--resume", "{session_id}"],
        "delete": ["{trash}"], "delete_children": true,
        "mcp": ["--mcp-config", "{\"mcpServers\":{\"micod\":{\"command\":\"{micod}\",\"args\":[\"mcp\"]}}}",
                "--append-system-prompt-file", "{instructions_file}"]
      },
      {
        "id": "codex", "name": "Codex", "executable": "codex", "enabled": true,
        "icon": "chevron.left.forwardslash.chevron.right", "color": "#5B5BD6",
        "models": [], "effort": ["-c", "model_reasoning_effort={effort}"],
        "unavailable_reason": null, "output": "codex-jsonl",
        "start": ["exec", "--json", "--skip-git-repo-check", "-C", "{cwd}", "{permission}", "{model?:-m}", "-"],
        "resume": ["exec", "resume", "{session_id}", "--json", "--skip-git-repo-check", "{permission}", "{model?:-m}", "-"],
        "permission": {"full": ["--dangerously-bypass-approvals-and-sandbox"], "auto": ["--approve-for-me"]},
        "terminal_resume": ["resume", "{session_id}"],
        "delete": ["delete", "--force", "{session_id}"],
        "mcp": ["-c", "mcp_servers.micod.command=\"{micod}\"", "-c", "mcp_servers.micod.args=[\"mcp\"]",
                "-c", "developer_instructions=\"{instructions}\""]
      },
      {
        "id": "opencode", "name": "OpenCode", "executable": "opencode", "enabled": true,
        "icon": "curlybraces", "color": "#0E9F9A",
        "models": [],
        "unavailable_reason": null, "output": "opencode-json",
        "start": ["run", "--standalone", "--format", "json", "{permission}", "{model?:-m}"],
        "resume": ["run", "--standalone", "--format", "json", "{permission}", "{model?:-m}", "--session", "{session_id}"],
        "permission": {"full": ["--auto"], "auto": ["--auto"]},
        "terminal_resume": ["--session", "{session_id}"],
        "delete": ["session", "delete", "{session_id}"], "delete_children": true,
        "mcp_env": {"OPENCODE_CONFIG_CONTENT": "{\"mcp\":{\"servers\":{\"micod\":{\"type\":\"local\",\"command\":[\"{micod}\",\"mcp\"]}}},\"instructions\":[\"{instructions_file}\"]}"}
      },
      {
        "id": "agy", "name": "Antigravity", "executable": "agy", "enabled": true,
        "icon": "paperplane", "color": "#4285F4",
        "models": [],
        "unavailable_reason": "当前无额度", "output": "agy-stream-json",
        "start": ["-p", "--output-format", "stream-json", "{permission}", "{model?:--model}"],
        "resume": ["-p", "--output-format", "stream-json", "{permission}", "{model?:--model}", "--conversation", "{session_id}"],
        "permission": {"full": ["--dangerously-skip-permissions"], "auto": ["--mode", "auto"]},
        "terminal_resume": ["--conversation", "{session_id}"],
        "delete": ["conversations", "clean", "{session_id}", "--yes"], "cli_only": true
      }
    ]
    """#
}

/// micod 启动的 Agent 进程通过命令行参数或环境变量临时连接 micod MCP，不改各 Agent 的全局配置。
struct MCPAttachment: Sendable {
    static let instructions = "本会话由 micod 启动，已连接 micod 的 MCP 工具。需要其他 Agent 参与时，使用 micod 的 list_agents、plan_propose、delegate、wait 等工具，不要使用 ~/.agents/delegation 指南中的 *-worker 脚本，也不要直接运行其他 Agent 的命令行。"

    let executable: String
    let instructionsFile: String

    /// App 内使用 Contents/Helpers/micod，命令行进程使用自身；两者都不是时（例如测试）不挂载。
    static func current(home: URL) throws -> MCPAttachment? {
        let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/micod")
        let executable: URL
        if FileManager.default.isExecutableFile(atPath: helper.path) {
            executable = helper
        } else if let url = Bundle.main.executableURL, url.lastPathComponent == "micod" {
            executable = url
        } else {
            return nil
        }
        let file = home.appending(path: "session-instructions.md")
        if (try? String(contentsOf: file, encoding: .utf8)) != instructions {
            try Data(instructions.utf8).write(to: file, options: .atomic)
        }
        return MCPAttachment(executable: executable.resolvingSymlinksInPath().path, instructionsFile: file.path)
    }

    /// 模板值可能位于 JSON 或 TOML 字符串内，替换时转义反斜杠、引号和换行。
    func fill(_ template: String) -> String {
        func escaped(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
        }
        return template.replacingOccurrences(of: "{micod}", with: escaped(executable))
            .replacingOccurrences(of: "{instructions_file}", with: escaped(instructionsFile))
            .replacingOccurrences(of: "{instructions}", with: escaped(Self.instructions))
    }
}
