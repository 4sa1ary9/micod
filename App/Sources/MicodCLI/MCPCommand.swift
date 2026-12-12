import ArgumentParser
import Foundation
import Logging
import MCP
import MicodCore

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp", abstract: "通过 stdio 提供 MCP 工具。")

    func run() async throws {
        let environment = ProcessInfo.processInfo.environment
        let delegation = try Delegation(environment: environment)
        let settings = try MicodSettings.load(environment: environment)
        let client = MCPClient()
        let server = Server(name: "micod", version: "0.1.0", instructions: settings.resolvedMCPInstructions,
                            capabilities: .init(tools: .init()))
        let tools = Self.tools(agentIDs: await delegation.availableAgentIDs())
        await server.withMethodHandler(ListTools.self) { _ in .init(tools: tools) }
        await server.withMethodHandler(CallTool.self) { request in
            let arguments = request.arguments ?? [:]
            do {
                func string(_ name: String) throws -> String? {
                    guard let value = arguments[name] else { return nil }
                    guard let text = value.stringValue else { throw ValidationError("参数 \(name) 必须是字符串") }
                    return text
                }
                func required(_ name: String) throws -> String {
                    guard let value = try string(name) else { throw ValidationError("需要参数 \(name)") }
                    return value
                }
                func waitSeconds() throws -> Int {
                    guard let value = arguments["wait_seconds"] else { return Delegation.waitLimit }
                    guard let duration = value.intValue else { throw ValidationError("wait_seconds 必须是整数") }
                    return duration
                }
                let caller = await client.caller(meta: request._meta, claudeSessionID: environment["CLAUDE_CODE_SESSION_ID"])
                let response: String
                switch request.name {
                case "list_agents":
                    response = try await jsonText(delegation.listAgents())
                case "plan_propose":
                    let proposal = try JSONDecoder().decode(PlanProposalInput.self, from: JSONEncoder().encode(arguments))
                    response = try await jsonText(delegation.planPropose(
                        title: proposal.title, goal: proposal.goal, nodes: proposal.nodes, mode: proposal.mode,
                        seconds: waitSeconds(), callerAgent: caller.agent, callerSessionID: caller.sessionID
                    ))
                case "plan_wait":
                    response = try await jsonText(delegation.planWait(planID: required("plan_id"), seconds: waitSeconds()))
                case "delegate":
                    let id = try await delegation.delegate(
                        agent: required("agent"), prompt: required("prompt"), cwd: string("cwd"), model: string("model"),
                        effort: string("effort"), planNode: string("plan_node"),
                        resumeTaskID: string("resume_task_id"), callerAgent: caller.agent, callerSessionID: caller.sessionID
                    )
                    try await launchTask(id, delegation: delegation)
                    response = try jsonText(["task_id": id])
                case "wait":
                    guard let ids = arguments["task_ids"]?.arrayValue, ids.allSatisfy({ $0.stringValue != nil }) else {
                        throw ValidationError("task_ids 必须是字符串数组")
                    }
                    response = try await jsonText(
                        delegation.wait(taskIDs: ids.compactMap(\.stringValue), seconds: waitSeconds())
                    )
                case "cancel":
                    response = try await jsonText(delegation.cancel(taskID: required("task_id")))
                default:
                    throw ValidationError("未知工具：\(request.name)")
                }
                return .init(content: [.text(text: response, annotations: nil, _meta: nil)])
            } catch {
                let message: String
                switch error {
                case let error as ValidationError: message = error.message
                case let error as DecodingError: message = String(describing: error)
                default: message = error.localizedDescription
                }
                let content = Tool.Content.text(text: try jsonText(["error": message]), annotations: nil, _meta: nil)
                return .init(content: [content], isError: true)
            }
        }
        try await server.start(transport: CompatibleStdioTransport()) { info, _ in
            await client.identify(info.name)
        }
        await server.waitUntilCompleted()
    }

    private static func tools(agentIDs: [String]) -> [Tool] {
        let waitSeconds: Value = [
            "type": "integer", "minimum": 0,
            "maximum": .int(Delegation.waitLimit), "default": .int(Delegation.waitLimit),
        ]
        let node: Value = [
            "type": "object",
            "properties": [
                "key": ["type": "string"], "title": ["type": "string"], "agent": ["type": "string"],
                "model": ["type": ["string", "null"]],
                "depends_on": ["type": "array", "items": ["type": "string"]],
                "brief": ["type": "string"],
            ],
            "required": ["key", "title", "agent", "brief"],
        ]
        return [
            Tool(name: "list_agents", description: "查看当前 Agent 的可用状态和可选模型。",
                 inputSchema: ["type": "object", "properties": [:]]),
            Tool(
                name: "plan_propose",
                description: "提交方案。审核超时后用 plan_wait 查询。方案确认后按方案委派。",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "title": ["type": "string"], "goal": ["type": "string"],
                        "nodes": ["type": "array", "items": node],
                        "mode": ["type": "string", "enum": ["auto", "review"]], "wait_seconds": waitSeconds,
                    ],
                    "required": ["title", "goal", "nodes"],
                ]
            ),
            Tool(
                name: "plan_wait", description: "等待审核并返回当前版本的节点和用户意见。",
                inputSchema: [
                    "type": "object", "properties": ["plan_id": ["type": "string"], "wait_seconds": waitSeconds],
                    "required": ["plan_id"],
                ]
            ),
            Tool(
                name: "delegate",
                description: """
                    派出任务后立即返回 task_id，用 wait 获取结果，不要用 sleep 轮询。
                    子 Agent 看不到当前对话，prompt 必须包含完成任务所需的全部信息。
                    子 Agent 的问题会写在最终回复里。回答或要求修改时，用 resume_task_id 续接同一个子会话。
                    方案确认后用 plan_node 指明节点。需要变更时重新提交方案，或在回复中说明原因。
                    """,
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "agent": ["type": "string", "enum": .array(agentIDs.map(Value.string))],
                        "prompt": ["type": "string"],
                        "cwd": ["type": "string", "description": "默认为调用方工作目录"],
                        "model": ["type": "string"],
                        "effort": ["type": "string"],
                        "plan_node": ["type": "string"],
                        "resume_task_id": ["type": "string", "description": "已结束任务的 ID，续接时复用原 Agent 和工作目录"],
                    ],
                    "required": ["agent", "prompt"],
                ]
            ),
            Tool(
                name: "wait",
                description: "等待任务完成并返回结果。超时会返回当时的状态，对未完成的任务再次调用 wait。",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "task_ids": ["type": "array", "items": ["type": "string"], "minItems": 1],
                        "wait_seconds": waitSeconds,
                    ],
                    "required": ["task_ids"],
                ]
            ),
            Tool(
                name: "cancel", description: "取消任务并返回最新状态。",
                inputSchema: [
                    "type": "object", "properties": ["task_id": ["type": "string"]], "required": ["task_id"],
                ]
            ),
        ]
    }
}

private actor MCPClient {
    private var agent: String?

    func identify(_ name: String) {
        switch name {
        case "claude-code": agent = "claude"
        case "codex-mcp-client": agent = "codex"
        case "opencode": agent = "opencode"
        default: agent = nil
        }
    }

    func caller(meta: Metadata?, claudeSessionID: String?) -> (agent: String?, sessionID: String?) {
        let sessionID: String?
        switch agent {
        case "claude":
            sessionID = claudeSessionID
        case "codex":
            sessionID = meta?["threadId"]?.stringValue
                ?? meta?["x-codex-turn-metadata"]?.objectValue?["thread_id"]?.stringValue
        case "opencode":
            sessionID = meta?["ai.opencode/sessionID"]?.stringValue
        default:
            sessionID = nil
        }
        return (agent, sessionID)
    }
}

private actor CompatibleStdioTransport: Transport {
    private let stdio = StdioTransport()
    var logger: Logger { stdio.logger }

    func connect() async throws { try await stdio.connect() }
    func disconnect() async { await stdio.disconnect() }
    func send(_ data: Data) async throws { try await stdio.send(data) }

    func receive() -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let receive = Task {
                do {
                    for try await data in await stdio.receive() {
                        continuation.yield(Self.normalizeInitialize(data))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in receive.cancel() }
        }
    }

    private static func normalizeInitialize(_ data: Data) -> Data {
        // swift-sdk 0.12.1 expects string-valued experimental capabilities.
        guard var message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              message["method"] as? String == "initialize",
              var parameters = message["params"] as? [String: Any],
              var capabilities = parameters["capabilities"] as? [String: Any],
              capabilities.removeValue(forKey: "experimental") != nil else { return data }
        parameters["capabilities"] = capabilities
        message["params"] = parameters
        return (try? JSONSerialization.data(withJSONObject: message)) ?? data
    }
}
