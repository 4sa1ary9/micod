import Foundation
import GRDB

public enum ChainStatus: String, Sendable, DatabaseValueConvertible {
    case running, queued, pending, failed, canceled, done, idle
}

public struct ChainSummary: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let workspaceID: String?
    public let createdAt: Date
    public let updatedAt: Date
    public let status: ChainStatus
    public let taskCount: Int

    fileprivate init(session: Session) {
        id = session.id
        title = session.title
        workspaceID = session.workspaceID
        createdAt = Date(timeIntervalSince1970: session.startedAt)
        updatedAt = Date(timeIntervalSince1970: session.updatedAt)
        status = .idle
        taskCount = 0
    }

    fileprivate init(_ row: Row) {
        id = row["id"]
        title = row["title"]
        workspaceID = row["workspace_id"]
        createdAt = row["created_at"]
        updatedAt = row["updated_at"]
        status = row["chain_status"]
        taskCount = row["task_count"]
    }
}

public struct ChainConcurrency: Identifiable, Sendable {
    public let id: Int64
    public let taskID: String
    public let otherTaskID: String
    public let cwd: String
}

public struct ChainNode: Identifiable, Sendable {
    public enum Deviation: Equatable, Sendable {
        case reassigned(plannedAgent: String?)
        case offPlan
    }

    public let id: String
    public internal(set) var parentID: String?
    public let agent: String
    public let title: String
    public let rounds: [TaskRecord]
    public let deviation: Deviation?

    public internal(set) var linkedSession: Session?

    public var sessionID: String? {
        linkedSession?.id ?? rounds.reversed().compactMap(\.childSessionId).first.map { "\(agent):\($0)" }
    }

    public var status: TaskStatus? { rounds.last?.status }
}

public struct ChainDetail: Sendable {
    public let summary: ChainSummary
    public let rootSessionID: String?
    public let rootAgent: String?
    public let cwd: String
    public let tasks: [TaskRecord]
    public let confirmedPlan: [PlanNode]
    public let pendingPlanID: String?
    public let concurrency: [ChainConcurrency]
    public let nodes: [ChainNode]
    public let placeholders: [PlanNode]
    public let taskNodeTitles: [String: String]
    public let logDirectory: URL

    public let nativeOnly: Bool
}

extension SessionLibrary {
    public func chains(workspaceID: String? = nil, unassignedOnly: Bool = false) throws -> [ChainSummary] {
        var sql = Self.chainSummariesSQL
        var arguments = StatementArguments()
        if unassignedOnly {
            sql += " WHERE c.workspace_id IS NULL"
        } else if let workspaceID {
            sql += " WHERE c.workspace_id = ?"
            arguments += [workspaceID]
        }
        return try store.pool.read {
            try Row.fetchAll($0, sql: sql + " ORDER BY c.updated_at DESC, c.rowid DESC", arguments: arguments)
                .map(ChainSummary.init)
        }
    }

    public func sessionChart(for group: SessionGroup) throws -> ChainDetail? {
        if let id = group.chainID { return try chainDetail(id: id) }
        guard !group.root.children.isEmpty else { return nil }
        let root = group.root.session
        return ChainDetail(summary: ChainSummary(session: root), rootSessionID: root.nativeID,
                           rootAgent: root.agent, cwd: root.cwd, tasks: [], confirmedPlan: [], pendingPlanID: nil,
                           concurrency: [], nodes: [], placeholders: [], taskNodeTitles: [:],
                           logDirectory: store.home.appending(path: "logs"), nativeOnly: true)
    }

    public func chainDetail(id: String) throws -> ChainDetail? {
        try store.pool.read { db in
            guard let row = try Row.fetchOne(db, sql: Self.chainSummariesSQL + " WHERE c.id = ?", arguments: [id])
            else { return nil }
            let tasks = try Self.chainTasks(db, id: id)
            let plan = try Self.confirmedPlan(db, id: id)
            let nodes = try Self.chainNodes(db, id: id, tasks: tasks, plan: plan)
            let pending = try String.fetchOne(db, sql: """
                SELECT id FROM plan WHERE chain_id = ? AND status = 'pending' ORDER BY version DESC LIMIT 1
                """, arguments: [id])
            let events = try Row.fetchAll(db, sql: """
                SELECT e.id, current.id AS task_id, e.summary AS other_task_id, current.cwd,
                       current.chain_id, other.chain_id AS other_chain_id
                FROM event e JOIN task current ON current.id = e.task_id
                LEFT JOIN task other ON other.id = e.summary
                WHERE e.type = 'concurrent_cwd' AND (current.chain_id = ? OR other.chain_id = ?)
                ORDER BY e.id
                """, arguments: [id, id])
            let concurrency = events.map {
                ChainConcurrency(id: $0["id"], taskID: $0["task_id"], otherTaskID: $0["other_task_id"], cwd: $0["cwd"])
            }
            let related = Set(events.flatMap { row in
                [row["chain_id"] as String?, row["other_chain_id"] as String?].compactMap { $0 }
            }).subtracting([id])
            var titles = Dictionary(uniqueKeysWithValues: nodes.flatMap { node in
                node.rounds.map { ($0.id, node.title) }
            })
            for relatedID in related {
                let peers = Self.groupNodes(tasks: try Self.chainTasks(db, id: relatedID),
                                            plan: try Self.confirmedPlan(db, id: relatedID))
                for node in peers {
                    for round in node.rounds { titles[round.id] = node.title }
                }
            }
            let usedKeys = Set(tasks.compactMap(\.planNode))
            return ChainDetail(summary: ChainSummary(row), rootSessionID: row["root_session_id"],
                               rootAgent: row["root_agent"], cwd: row["cwd"], tasks: tasks,
                               confirmedPlan: plan, pendingPlanID: pending, concurrency: concurrency,
                               nodes: nodes, placeholders: plan.filter { !usedKeys.contains($0.key) },
                               taskNodeTitles: titles, logDirectory: store.home.appending(path: "logs"), nativeOnly: false)
        }
    }

    private static let excludedSessionsSQL = """
        SELECT session_id FROM hidden_session UNION
        SELECT id FROM session WHERE id NOT IN (SELECT id FROM visible_session)
        """

    static let chainSummariesSQL = """
        WITH visible_tasks AS (
            SELECT rowid AS ordinal, chain_id, status, ended_at FROM task
            WHERE child_session_id IS NULL OR agent || ':' || child_session_id NOT IN (\(excludedSessionsSQL))
        ), activity AS (
            SELECT chain_id, count(*) AS task_count, max(status = 'running') AS running, max(status = 'queued') AS queued
            FROM visible_tasks GROUP BY chain_id
        ), pending AS (
            SELECT DISTINCT chain_id FROM plan WHERE status = 'pending'
        )
        SELECT c.*, coalesce(a.task_count, 0) AS task_count,
            p.chain_id IS NOT NULL AS has_pending_plan, finished.status AS last_finished_status,
            CASE
                WHEN a.running THEN 'running'
                WHEN a.queued THEN 'queued'
                WHEN p.chain_id IS NOT NULL THEN 'pending'
                ELSE coalesce(finished.status, 'idle')
            END AS chain_status
        FROM display_chain c LEFT JOIN activity a ON a.chain_id = c.id
        LEFT JOIN pending p ON p.chain_id = c.id
        LEFT JOIN task finished ON finished.rowid = (
            SELECT ordinal FROM visible_tasks WHERE chain_id = c.id AND status IN ('done', 'failed', 'canceled')
            ORDER BY ended_at DESC, ordinal DESC LIMIT 1
        )
        """

    static func chainTasks(_ db: Database, id: String) throws -> [TaskRecord] {
        try TaskRecord.fetchAll(db, sql: "SELECT * FROM task WHERE chain_id = ? ORDER BY rowid", arguments: [id])
    }

    static func confirmedPlan(_ db: Database, id: String) throws -> [PlanNode] {
        let json = try String.fetchOne(db, sql: """
            SELECT nodes_json FROM plan WHERE chain_id = ? AND status = 'confirmed' ORDER BY version DESC LIMIT 1
            """, arguments: [id])
        return try json.map(PlanNode.decode) ?? []
    }

    /// micod 派出的子会话 → 链路节点标题（方案节点标题，没有方案时取任务说明的第一句）。
    static func launchedSessionTitles(_ db: Database) throws -> [String: String] {
        var titles: [String: String] = [:]
        for chainID in try String.fetchAll(db, sql: "SELECT DISTINCT chain_id FROM task WHERE child_session_id IS NOT NULL") {
            let nodes = groupNodes(tasks: try chainTasks(db, id: chainID), plan: try confirmedPlan(db, id: chainID))
            for node in nodes {
                for case let nativeID? in node.rounds.map(\.childSessionId) {
                    let id = "\(node.agent):\(nativeID)"
                    if titles[id] == nil { titles[id] = node.title }
                }
            }
        }
        return titles
    }

    static func chainNodes(_ db: Database, id: String, tasks: [TaskRecord], plan: [PlanNode]) throws -> [ChainNode] {
        let linked = try Row.fetchAll(db, sql: """
            SELECT s.* FROM manual_link l JOIN visible_session s ON s.id = l.session_id
            WHERE l.chain_id = ? ORDER BY s.started_at, s.id
            """, arguments: [id]).map(Session.init)
        let excluded = try Set(String.fetchAll(db, sql: excludedSessionsSQL))
        var visible = groupNodes(tasks: tasks, plan: plan)
        // 保留原有的节点次序，隐藏节点的下级委派接到它原来的位置。
        for node in visible where node.sessionID.map(excluded.contains) == true {
            guard let index = visible.firstIndex(where: { $0.id == node.id }) else { continue }
            let parent = visible.remove(at: index).parentID
            var children = visible.filter { $0.parentID == node.id }
            visible.removeAll { $0.parentID == node.id }
            for i in children.indices { children[i].parentID = parent }
            visible.insert(contentsOf: children, at: index)
        }
        return visible + linked.map {
            ChainNode(id: $0.id, parentID: nil, agent: $0.agent, title: $0.title,
                      rounds: [], deviation: nil, linkedSession: $0)
        }
    }

    static func groupNodes(tasks: [TaskRecord], plan: [PlanNode]) -> [ChainNode] {
        var heads: [String: String] = [:]
        var rounds: [String: [TaskRecord]] = [:]
        for task in tasks {
            // A resumed task references an already inserted task in this chain.
            let head = task.resumedFrom.flatMap { heads[$0] } ?? task.id
            heads[task.id] = head
            rounds[head, default: []].append(task)
        }
        let planned = Dictionary(plan.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        return tasks.compactMap { task in
            guard let group = rounds[task.id] else { return nil }
            let node = task.planNode.flatMap { planned[$0] }
            let sentence = task.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix { !$0.isNewline && $0 != "。" && $0 != "." }.prefix(40)
            let fallback = sentence.isEmpty ? "未命名任务" : String(sentence)
            let title = node.flatMap { $0.title.isEmpty ? nil : $0.title } ?? fallback
            let deviation: ChainNode.Deviation? = switch task.deviation {
            case "reassigned": .reassigned(plannedAgent: node?.agent)
            case "off_plan": .offPlan
            default: nil
            }
            return ChainNode(id: task.id, parentID: task.parentTaskId.flatMap { heads[$0] }, agent: task.agent,
                             title: title, rounds: group.sorted { $0.createdAt < $1.createdAt }, deviation: deviation)
        }
    }
}
