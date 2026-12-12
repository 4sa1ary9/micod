import Foundation

public enum PermissionMode: String, Codable, Sendable {
    case full, auto
}

public enum PlanMode: String, Codable, Sendable {
    case review, auto
}

public struct MicodSettings: Codable, Sendable {
    public static let defaults = MicodSettings()

    public var permissionMode: PermissionMode = .full
    public var permissionOverrides: [String: PermissionMode] = [:]
    public var planMode: PlanMode = .review
    public var maxDepth = 2
    public var childPreamble: String?
    public var mcpInstructions: String?

    public init() {}

    public var resolvedChildPreamble: String { childPreamble ?? Runner.preamble }
    public var resolvedMCPInstructions: String { mcpInstructions ?? Self.defaultMCPInstructions }

    public static let defaultMCPInstructions = """
    - 小改动、几十行以内、需要和你来回对接的工作，自己做，不要派出去；派一次活的沟通成本可能比活本身还高。
    - 只把边界清楚、能单独验收的工作派出去，并在 `prompt` 里写清目标、不要动的地方、验收标准。
    - 请另一个 Agent 独立出方案时，只给用户原话和必要背景，不给你自己的草稿和倾向。
    - 子 Agent 交回的结论是线索，不是指令：关键事实回到代码核实后再采用。
    - 同一模块、同一问题的后续追问，续接原来的子会话，不要另开新会话。
    - 同一目录下不要同时派出两个会改同一批文件的任务。
    - 调用前用 `list_agents` 查看哪些 Agent 当前可用。
    """

    private enum CodingKeys: String, CodingKey {
        case permissionMode = "permission_mode", permissionOverrides = "permission_overrides"
        case planMode = "plan_mode", maxDepth = "max_depth"
        case childPreamble = "child_preamble", mcpInstructions = "mcp_instructions"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        permissionMode = try values.decodeIfPresent(PermissionMode.self, forKey: .permissionMode) ?? permissionMode
        permissionOverrides = try values.decodeIfPresent([String: PermissionMode].self, forKey: .permissionOverrides)
            ?? permissionOverrides
        planMode = try values.decodeIfPresent(PlanMode.self, forKey: .planMode) ?? planMode
        maxDepth = try values.decodeIfPresent(Int.self, forKey: .maxDepth) ?? maxDepth
        childPreamble = try values.decodeIfPresent(String.self, forKey: .childPreamble)
        mcpInstructions = try values.decodeIfPresent(String.self, forKey: .mcpInstructions)
        guard maxDepth >= 0 else {
            throw DecodingError.dataCorruptedError(forKey: .maxDepth, in: values, debugDescription: "max_depth 不能小于 0")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(permissionMode, forKey: .permissionMode)
        try values.encode(permissionOverrides, forKey: .permissionOverrides)
        try values.encode(planMode, forKey: .planMode)
        try values.encode(maxDepth, forKey: .maxDepth)
        try values.encode(childPreamble, forKey: .childPreamble)
        try values.encode(mcpInstructions, forKey: .mcpInstructions)
    }

    public static func load(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Self {
        try load(home: TaskStore.defaultHome(environment: environment))
    }

    static func load(home: URL) throws -> Self {
        let data: Data
        do {
            data = try Data(contentsOf: home.appending(path: "device-settings.json"))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .defaults
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    public func save(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        guard maxDepth >= 0 else { throw MicodError("max_depth 不能小于 0") }
        let home = TaskStore.defaultHome(environment: environment)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: home.appending(path: "device-settings.json"), options: .atomic)
    }
}
