import Foundation
import GRDB

public struct ActiveChain: Identifiable, Sendable {
    public let id: String
    public let workspaceID: String?
    public let title: String
    /// 委派节点按调用树深度优先排列，续接的各轮已合并为一个节点。
    public let nodes: [(node: ChainNode, depth: Int)]
}

extension SessionLibrary {
    public func activeChains() throws -> [ActiveChain] {
        try store.pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, workspace_id, title FROM display_chain AS c
                WHERE EXISTS (SELECT 1 FROM task WHERE chain_id = c.id AND status IN ('queued', 'running'))
                ORDER BY updated_at DESC, id
                """).compactMap { row in
                let nodes = try Self.callTree(Self.chainNodes(db, id: row["id"]).filter { !$0.rounds.isEmpty })
                // 进行中的任务都属于已移除的会话时，不再列出这条链路。
                guard nodes.contains(where: { $0.node.status == .queued || $0.node.status == .running }) else { return nil }
                return ActiveChain(id: row["id"], workspaceID: row["workspace_id"], title: row["title"], nodes: nodes)
            }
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
