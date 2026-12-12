import Foundation
import GRDB

public actor Delegation {
    public static let waitLimit = 280

    private let store: TaskStore
    private let registry: AgentRegistry
    private let environment: [String: String]
    private let callerCWD: String
    private var processChainID: String?

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        callerCWD: String = FileManager.default.currentDirectoryPath
    ) throws {
        self.environment = environment
        self.callerCWD = callerCWD
        let home = TaskStore.defaultHome(environment: environment)
        store = try TaskStore(home: home)
        registry = try AgentRegistry(home: home)
    }

    public func availableAgentIDs() -> [String] {
        registry.agents.filter { $0.enabled && ($0.unavailableReason ?? "").isEmpty }.map(\.id)
    }

    public func delegate(
        agent: String,
        prompt: String,
        cwd: String? = nil,
        model: String? = nil,
        resumeTaskID: String? = nil,
        callerAgent: String? = nil,
        callerSessionID: String? = nil
    ) throws -> String {
        let taskID = Self.id("t")
        let sessionID = callerSessionID.flatMap { $0.isEmpty ? nil : $0 }
        let (chainID, isRoot) = try store.write { db in
            let resumed = try resumeTaskID.map { try TaskRecord.require(db, $0) }
            if let resumed, !resumed.status.isFinished || (resumed.childSessionId ?? "").isEmpty {
                throw MicodError("任务 \(resumed.id) 必须已结束且有子会话 ID 才能续接")
            }
            let agentID = resumed?.agent ?? agent
            _ = try registry.availableAgent(agentID)

            let taskCWD = resumed?.cwd ?? cwd.map {
                URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: callerCWD, isDirectory: true))
                    .standardizedFileURL.path
            } ?? callerCWD
            let chainID: String
            let parentTaskID: String?
            let parentSessionID: String?
            let depth: Int
            if let resumed {
                // 续接沿用原任务的链路和父节点，界面把同一子会话的多轮显示为一个节点。
                (chainID, parentTaskID, parentSessionID, depth) =
                    (resumed.chainId, resumed.parentTaskId, resumed.parentSessionId, resumed.depth)
            } else {
                let parent: TaskRecord?
                if let parentID = environment["MICOD_TASK_ID"] {
                    parent = try TaskRecord.require(db, parentID)
                } else if let sessionID {
                    parent = try TaskRecord.fetchOne(db, sql: """
                        SELECT * FROM task WHERE child_session_id = ? ORDER BY rowid DESC LIMIT 1
                        """, arguments: [sessionID])
                } else {
                    parent = nil
                }
                depth = (parent?.depth ?? 0) + 1
                guard depth <= 2 else { throw MicodError("委派深度最多为 2 层") }
                guard parent?.agent != agentID else { throw MicodError("子 Agent 不能委派给同类 Agent \(agentID)") }
                parentTaskID = parent?.id
                parentSessionID = parent?.childSessionId ?? sessionID

                if let parent {
                    chainID = parent.chainId
                } else if let sessionID, let existingID = try String.fetchOne(db, sql: """
                    SELECT id FROM chain WHERE root_session_id = ? ORDER BY rowid DESC LIMIT 1
                    """, arguments: [sessionID]) {
                    chainID = existingID
                } else if let processChainID {
                    chainID = processChainID
                    if let sessionID {
                        try db.execute(sql: """
                            UPDATE chain SET root_session_id = ?, root_agent = COALESCE(?, root_agent)
                            WHERE id = ? AND root_session_id IS NULL
                            """, arguments: [sessionID, callerAgent, chainID])
                    }
                } else {
                    chainID = Self.id("c")
                    try db.execute(sql: """
                        INSERT INTO chain (id, title, root_session_id, root_agent, cwd) VALUES (?, ?, ?, ?, ?)
                        """, arguments: [chainID, String(prompt.prefix(40)), sessionID, callerAgent, callerCWD])
                }
            }

            try db.execute(sql: """
                INSERT INTO task (id, chain_id, parent_task_id, parent_session_id, agent, model,
                                  permission, cwd, prompt, status, resumed_from, depth)
                VALUES (?, ?, ?, ?, ?, ?, 'full', ?, ?, 'queued', ?, ?)
                """, arguments: [taskID, chainID, parentTaskID, parentSessionID,
                                 agentID, model, taskCWD, prompt, resumed?.id, depth])
            try TaskStore.addEvent(db, chainID: chainID, taskID: taskID, type: "delegated", summary: agentID)
            return (chainID, parentTaskID == nil)
        }
        if isRoot { processChainID = chainID }
        return taskID
    }

    public func recordLaunchFailure(taskID: String, error: String) throws {
        try store.finish(task: store.task(taskID), from: .queued, error: error)
    }

    public func wait(taskIDs: [String], seconds: Int = waitLimit) async throws -> [TaskResult] {
        guard !taskIDs.isEmpty else { throw MicodError("至少需要一个 task_id") }
        guard seconds >= 0 else { throw MicodError("wait_seconds 不能小于 0") }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(min(seconds, Self.waitLimit))
        while true {
            let tasks = try await store.pool.read { db in
                try taskIDs.map { TaskResult(task: try TaskRecord.require(db, $0)) }
            }
            let remaining = clock.now.duration(to: deadline)
            if tasks.allSatisfy({ $0.status.isFinished }) || remaining <= .zero {
                return tasks
            }
            try await Task.sleep(for: min(.seconds(1), remaining))
        }
    }

    private static func id(_ prefix: String) -> String {
        "\(prefix)-\(UUID().uuidString.prefix(8).lowercased())"
    }
}
