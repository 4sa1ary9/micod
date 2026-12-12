import Darwin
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
        registry.agents.filter(\.available).map(\.id)
    }

    public func listAgents() -> [AgentSummary] {
        registry.agents.filter(\.enabled).map(AgentSummary.init)
    }

    public func delegate(
        agent: String,
        prompt: String,
        cwd: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        planNode: String? = nil,
        resumeTaskID: String? = nil,
        callerAgent: String? = nil,
        callerSessionID: String? = nil
    ) throws -> String {
        let taskID = Self.id("t")
        let settings = try MicodSettings.load(home: store.home)
        let sessionID = callerSessionID.flatMap { $0.isEmpty ? nil : $0 }
        let (chainID, rememberChain) = try store.write { db in
            let resumed = try resumeTaskID.map { try TaskRecord.require(db, $0) }
            if let resumed, !resumed.status.isFinished || (resumed.childSessionId ?? "").isEmpty {
                throw MicodError("任务 \(resumed.id) 必须已结束且有子会话 ID 才能续接")
            }
            let agentID = resumed?.agent ?? agent
            _ = try registry.availableAgent(agentID)
            let parent = try callingTask(in: db, sessionID: sessionID)
            let callerDepth = (parent?.depth ?? 0) + 1
            let depth = resumed?.depth ?? callerDepth
            guard max(depth, callerDepth) <= settings.maxDepth else {
                throw MicodError("委派深度最多为 \(settings.maxDepth) 层")
            }
            guard parent?.agent != agentID else { throw MicodError("子 Agent 不能委派给同类 Agent \(agentID)") }

            let taskCWD = resumed?.cwd ?? cwd.map {
                URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: callerCWD, isDirectory: true))
                    .standardizedFileURL.path
            } ?? callerCWD
            let chainID = try resumed?.chainId ?? callerChain(
                in: db, parent: parent, agent: callerAgent, sessionID: sessionID, title: String(prompt.prefix(40))
            )
            let parentTaskID: String?
            let parentSessionID: String?
            let node: String?
            let deviation: String?
            if let resumed {
                (parentTaskID, parentSessionID, node, deviation) =
                    (resumed.parentTaskId, resumed.parentSessionId, resumed.planNode, resumed.deviation)
            } else {
                parentTaskID = parent?.id
                parentSessionID = parent?.childSessionId ?? sessionID
                node = planNode
                deviation = try Self.deviation(in: db, chainID: chainID, node: node, agent: agentID)
            }
            let permission = settings.permissionOverrides[agentID] ?? settings.permissionMode
            try db.execute(sql: """
                INSERT INTO task (id, chain_id, parent_task_id, parent_session_id, agent, model, effort,
                                  permission, cwd, prompt, plan_node, deviation, status, resumed_from, depth)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'queued', ?, ?)
                """, arguments: [taskID, chainID, parentTaskID, parentSessionID, agentID, model, effort,
                                 permission.rawValue, taskCWD, prompt, node, deviation, resumed?.id, depth])
            try TaskStore.addEvent(db, chainID: chainID, taskID: taskID, type: "delegated", summary: agentID)
            return (chainID, parent == nil && resumed == nil)
        }
        if rememberChain { processChainID = chainID }
        return taskID
    }

    public func recordLaunchFailure(taskID: String, error: String) throws {
        try store.finish(task: store.task(taskID), from: .queued, error: error)
    }

    public func wait(taskIDs: [String], seconds: Int = waitLimit) async throws -> [TaskResult] {
        guard !taskIDs.isEmpty else { throw MicodError("至少需要一个 task_id") }
        return try await poll(seconds: seconds, finished: { $0.allSatisfy { $0.status.isFinished } }) {
            try await store.pool.read { db in
                try taskIDs.map { TaskResult(task: try TaskRecord.require(db, $0)) }
            }
        }
    }

    public func cancel(taskID: String) async throws -> TaskResult {
        let (task, changed) = try store.write { db in
            let task = try TaskRecord.require(db, taskID)
            if task.status.isFinished { return (task, false) }
            try db.execute(sql: """
                UPDATE task SET status = 'canceled', ended_at = CURRENT_TIMESTAMP WHERE id = ?
                """, arguments: [taskID])
            try TaskStore.addEvent(db, chainID: task.chainId, taskID: taskID, type: "canceled", summary: "任务已取消")
            return (try TaskRecord.require(db, taskID), true)
        }
        if changed, let groupID = task.processGroupId, let startedAt = task.processGroupStartedAt {
            try await Task.detached { try await Self.stopGroup(groupID, startedAt: startedAt) }.value
        }
        return TaskResult(task: task)
    }

    private static func stopGroup(_ groupID: Int32, startedAt: Int64) async throws {
        guard Runner.groupStartTime(groupID) == startedAt else { return }
        func signal(_ signal: Int32) throws -> Bool {
            if let currentStart = Runner.groupStartTime(groupID), currentStart != startedAt { return false }
            if kill(-groupID, signal) == 0 { return true }
            if errno == ESRCH { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard try signal(SIGTERM) else { return }
        let deadline = ContinuousClock.now + .seconds(5)
        while try signal(0) {
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining <= .zero {
                _ = try signal(SIGKILL)
                return
            }
            try await Task.sleep(for: min(.milliseconds(100), remaining))
        }
    }

    private func callingTask(in db: Database, sessionID: String?) throws -> TaskRecord? {
        if let parentID = environment["MICOD_TASK_ID"] {
            return try TaskRecord.require(db, parentID)
        }
        guard let sessionID else { return nil }
        return try TaskRecord.fetchOne(db, sql: """
            SELECT * FROM task WHERE child_session_id = ? ORDER BY rowid DESC LIMIT 1
            """, arguments: [sessionID])
    }

    private func callerChain(
        in db: Database, parent: TaskRecord?, agent: String?, sessionID: String?, title: String
    ) throws -> String {
        if let parent { return parent.chainId }
        if let sessionID, let id = try String.fetchOne(db, sql: """
            SELECT id FROM chain WHERE root_session_id = ? ORDER BY rowid DESC LIMIT 1
            """, arguments: [sessionID]) {
            return id
        }
        if let processChainID {
            guard let sessionID else { return processChainID }
            try db.execute(sql: """
                UPDATE chain SET root_session_id = ?, root_agent = COALESCE(?, root_agent)
                WHERE id = ? AND root_session_id IS NULL
                """, arguments: [sessionID, agent, processChainID])
            if db.changesCount > 0 { return processChainID }
        }
        let id = Self.id("c")
        var matcher = try WorkspaceMatcher(SessionLibrary.fetchWorkspaces(db))
        let workspaceID = matcher.workspaceID(for: callerCWD)
        try db.execute(sql: """
            INSERT INTO chain (id, workspace_id, title, root_session_id, root_agent, cwd) VALUES (?, ?, ?, ?, ?, ?)
            """, arguments: [id, workspaceID, title, sessionID, agent, callerCWD])
        return id
    }

    private static func deviation(in db: Database, chainID: String, node: String?, agent: String) throws -> String? {
        guard let json = try String.fetchOne(db, sql: """
            SELECT nodes_json FROM plan WHERE chain_id = ? AND status = 'confirmed' ORDER BY version DESC LIMIT 1
            """, arguments: [chainID]) else { return nil }
        guard let node, let match = try PlanNode.decode(json).first(where: { $0.key == node }) else {
            return "off_plan"
        }
        return match.agent == agent ? nil : "reassigned"
    }

    private func poll<T>(
        seconds: Int, finished: (T) -> Bool, read: () async throws -> T
    ) async throws -> T {
        try Self.validateWait(seconds)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(min(seconds, Self.waitLimit))
        while true {
            let result = try await read()
            let remaining = clock.now.duration(to: deadline)
            if finished(result) || remaining <= .zero { return result }
            try await Task.sleep(for: min(.seconds(1), remaining))
        }
    }

    private static func validateWait(_ seconds: Int) throws {
        guard seconds >= 0 else { throw MicodError("wait_seconds 不能小于 0") }
    }

    private static func id(_ prefix: String) -> String {
        "\(prefix)-\(UUID().uuidString.prefix(8).lowercased())"
    }
}

extension Delegation {
    public func planPropose(
        title: String, goal: String, nodes: [PlanNode], mode: PlanMode? = nil, seconds: Int = waitLimit,
        callerAgent: String? = nil, callerSessionID: String? = nil
    ) async throws -> PlanResult {
        try Self.validateWait(seconds)
        try validateNodes(nodes)
        let mode = try mode ?? MicodSettings.load(home: store.home).planMode
        let nodesJSON = try PlanNode.encode(nodes)
        let id = Self.id("p")
        let sessionID = callerSessionID.flatMap { $0.isEmpty ? nil : $0 }
        let (plan, isRoot) = try store.write { db in
            let parent = try callingTask(in: db, sessionID: sessionID)
            let chainID = try callerChain(in: db, parent: parent, agent: callerAgent, sessionID: sessionID, title: title)
            let pending = try String.fetchAll(db, sql: """
                SELECT id FROM plan WHERE chain_id = ? AND status = 'pending'
                """, arguments: [chainID])
            try db.execute(sql: """
                UPDATE plan SET status = 'superseded', decided_at = CURRENT_TIMESTAMP
                WHERE chain_id = ? AND status = 'pending'
                """, arguments: [chainID])
            for oldID in pending {
                try Self.addPlanDecision(db, chainID: chainID, planID: oldID, status: .superseded)
            }
            let version = try Int.fetchOne(db, sql: """
                SELECT COALESCE(MAX(version), 0) + 1 FROM plan WHERE chain_id = ?
                """, arguments: [chainID]) ?? 1
            let status: PlanStatus = mode == .auto ? .confirmed : .pending
            try db.execute(sql: """
                INSERT INTO plan (id, chain_id, version, title, mode, status, goal, nodes_json, decided_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, CASE WHEN ? THEN CURRENT_TIMESTAMP END)
                """, arguments: [id, chainID, version, title, mode.rawValue, status.rawValue, goal, nodesJSON,
                                 status == .confirmed])
            try db.execute(sql: "UPDATE chain SET title = ? WHERE id = ?", arguments: [title, chainID])
            try TaskStore.addEvent(db, chainID: chainID, type: "plan_proposed", summary: "\(id) \(title)")
            if status == .confirmed {
                try Self.addPlanDecision(db, chainID: chainID, planID: id, status: status)
            }
            return (try Plan.require(db, id: id), parent == nil)
        }
        if isRoot { processChainID = plan.chainID }
        if plan.status == .confirmed { return PlanResult(plan) }
        return try await planWait(planID: id, seconds: seconds)
    }

    public func planWait(planID: String, seconds: Int = waitLimit) async throws -> PlanResult {
        try await poll(seconds: seconds, finished: { $0.status != .pending }) {
            try await store.pool.read { PlanResult(try Plan.require($0, id: planID)) }
        }
    }

    public func pendingPlans() throws -> [PendingPlan] {
        try store.pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.id, p.chain_id, p.title, c.title AS chain_title,
                       json_array_length(p.nodes_json) AS node_count, p.created_at
                FROM plan p JOIN display_chain c ON c.id = p.chain_id
                WHERE p.status = 'pending' ORDER BY p.rowid DESC
                """).map {
                    PendingPlan(id: $0["id"], chainID: $0["chain_id"], title: $0["title"],
                                chainTitle: $0["chain_title"], nodeCount: $0["node_count"], createdAt: $0["created_at"])
                }
        }
    }

    public func plan(id: String) throws -> Plan {
        try store.pool.read { try Plan.require($0, id: id) }
    }

    @discardableResult
    public func decidePlan(id: String, nodes: [PlanNode]? = nil, confirm: Bool, note: String? = nil) throws -> Plan {
        try store.write { db in
            let plan = try Plan.require(db, id: id)
            guard plan.status == .pending else { throw MicodError("只能审核待确认的方案：\(id)") }
            if let nodes { try validateNodes(nodes) }
            let status: PlanStatus = confirm ? .confirmed : .rejected
            try db.execute(sql: """
                UPDATE plan SET status = ?, nodes_json = ?, user_note = ?, decided_at = CURRENT_TIMESTAMP WHERE id = ?
                """, arguments: [status.rawValue, try PlanNode.encode(nodes ?? plan.nodes), note, id])
            try Self.addPlanDecision(db, chainID: plan.chainID, planID: id, status: status)
            return try Plan.require(db, id: id)
        }
    }

    private func validateNodes(_ nodes: [PlanNode]) throws {
        var keys: Set<String> = []
        let agents = Set(registry.agents.map(\.id))
        for node in nodes {
            guard !node.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, keys.insert(node.key).inserted else {
                throw MicodError("方案节点 key 必须非空且唯一：\(node.key)")
            }
            guard agents.contains(node.agent) else { throw MicodError("方案节点 \(node.key) 的 Agent 未登记：\(node.agent)") }
        }
        for node in nodes {
            if let missing = node.dependsOn.first(where: { !keys.contains($0) }) {
                throw MicodError("方案节点 \(node.key) 依赖未知节点：\(missing)")
            }
        }
    }

    private static func addPlanDecision(_ db: Database, chainID: String, planID: String, status: PlanStatus) throws {
        try TaskStore.addEvent(db, chainID: chainID, type: "plan_decided", summary: "\(planID) \(status.rawValue)")
    }
}
