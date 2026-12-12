import Foundation
import GRDB

public struct ActiveTask: Identifiable, Sendable {
    public let id: String
    public let parentID: String?
    public let childSessionID: String?
    public let agent: String
    public let title: String
    public let status: TaskStatus
}

public struct ActiveChain: Identifiable, Sendable {
    public let id: String
    public let workspaceID: String?
    public let title: String
    public internal(set) var tasks: [ActiveTask]
}

extension SessionLibrary {
    public func activeChains() throws -> [ActiveChain] {
        try store.pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id AS chain_id, c.workspace_id, c.title AS chain_title,
                       t.id, t.parent_task_id, t.child_session_id, t.agent, t.status, t.prompt,
                       NULLIF(json_extract(node.value, '$.title'), '') AS node_title
                FROM display_chain AS c JOIN task AS t ON t.chain_id = c.id
                LEFT JOIN plan AS p ON p.id = (
                    SELECT id FROM plan WHERE chain_id = c.id AND status = 'confirmed'
                    ORDER BY version DESC LIMIT 1
                )
                LEFT JOIN json_each(p.nodes_json) AS node ON json_extract(node.value, '$.key') = t.plan_node
                WHERE EXISTS (
                    SELECT 1 FROM task WHERE chain_id = c.id AND status IN ('queued', 'running')
                )
                ORDER BY c.updated_at DESC, c.id, t.rowid
                """)
            var chains: [ActiveChain] = []
            for row in rows {
                let chainID: String = row["chain_id"]
                if chains.last?.id != chainID {
                    chains.append(ActiveChain(id: chainID, workspaceID: row["workspace_id"], title: row["chain_title"], tasks: []))
                }
                let prompt: String = row["prompt"]
                let firstLine = prompt.prefix(while: { !$0.isNewline }).prefix(30)
                let title = (row["node_title"] as String?) ?? (firstLine.isEmpty ? "未命名任务" : String(firstLine))
                let task = ActiveTask(id: row["id"], parentID: row["parent_task_id"],
                                      childSessionID: row["child_session_id"], agent: row["agent"],
                                      title: title, status: row["status"])
                chains[chains.count - 1].tasks.append(task)
            }
            return chains
        }
    }
}

public struct ChainTaskActivity: Sendable {
    public let chainID: String
    public let title: String
    public let activeCount: Int
    public let completedCount: Int
    public let canceledCount: Int
    public let failedTaskIDs: [String]
}

extension SessionLibrary {
    public func chainTaskActivity() throws -> [ChainTaskActivity] {
        try store.pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id, c.title,
                       count(*) FILTER (WHERE t.status IN ('queued', 'running')) AS active_count,
                       count(*) FILTER (WHERE t.status = 'done') AS completed_count,
                       count(*) FILTER (WHERE t.status = 'canceled') AS canceled_count,
                       json_group_array(t.id) FILTER (WHERE t.status = 'failed') AS failed_ids
                FROM display_chain c JOIN task t ON t.chain_id = c.id
                GROUP BY c.id
                """)
            return try rows.map { row in
                let ids: String = row["failed_ids"]
                return ChainTaskActivity(chainID: row["id"], title: row["title"], activeCount: row["active_count"],
                                         completedCount: row["completed_count"], canceledCount: row["canceled_count"],
                                         failedTaskIDs: try JSONDecoder().decode([String].self, from: Data(ids.utf8)))
            }
        }
    }
}
