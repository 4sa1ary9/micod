import Foundation
import GRDB

public struct SessionChain: Sendable {
    public let chainID: String
    public let title: String
    public let taskID: String?
}

extension SessionLibrary {
    public func sessionChains(sessionIDs: [String]) throws -> [String: SessionChain] {
        try store.pool.read { try Self.sessionChains($0, sessionIDs: sessionIDs) }
    }

    private static func sessionChains(_ db: Database, sessionIDs: [String]) throws -> [String: SessionChain] {
        guard !sessionIDs.isEmpty else { return [:] }
        let ids = String(decoding: try JSONEncoder().encode(sessionIDs), as: UTF8.self)
        let rows = try Row.fetchAll(db, sql: """
            WITH requested AS (
                SELECT DISTINCT value AS session_id FROM json_each(?)
            ), matches AS (
                SELECT r.session_id, c.id AS chain_id, c.title, NULL AS task_id, 0 AS priority, c.rowid AS ordinal
                FROM display_chain c JOIN requested r ON r.session_id = c.root_agent || ':' || c.root_session_id
                UNION ALL
                SELECT r.session_id, c.id, c.title, t.id, 1, t.rowid
                FROM task t JOIN requested r ON r.session_id = t.agent || ':' || t.child_session_id
                JOIN display_chain c ON c.id = t.chain_id
                UNION ALL
                SELECT r.session_id, c.id, c.title, NULL, -1, c.rowid
                FROM manual_link l JOIN requested r ON r.session_id = l.session_id
                JOIN display_chain c ON c.id = l.chain_id
            ), ranked AS (
                SELECT *, row_number() OVER (PARTITION BY session_id ORDER BY priority DESC, ordinal DESC) AS rank
                FROM matches
            )
            SELECT session_id, chain_id, title, task_id FROM ranked WHERE rank = 1
            """, arguments: [ids])
        return Dictionary(uniqueKeysWithValues: rows.map { row in
            (row["session_id"], SessionChain(chainID: row["chain_id"], title: row["title"], taskID: row["task_id"]))
        })
    }

    public func linkSession(_ id: String, to root: Session) throws {
        try store.write { db in
            let existing = try Self.sessionChains(db, sessionIDs: [id, root.id])
            guard id != root.id, existing[id] == nil, existing[root.id]?.taskID == nil else {
                throw MicodError("请将独立会话拖到主会话或编排卡片上。")
            }
            let chainID: String
            if let chain = existing[root.id] {
                chainID = chain.chainID
            } else {
                chainID = "c-" + UUID().uuidString.prefix(8).lowercased()
                try db.execute(sql: """
                    INSERT INTO chain (id, workspace_id, title, root_session_id, root_agent, cwd, created_at, updated_at, manual)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1)
                    """, arguments: [chainID, root.workspaceID, root.title, root.nativeID, root.agent, root.cwd,
                                     Date(timeIntervalSince1970: root.startedAt), Date(timeIntervalSince1970: root.updatedAt)])
            }
            try db.execute(sql: "INSERT INTO manual_link (session_id, chain_id) VALUES (?, ?)", arguments: [id, chainID])
        }
    }

    public func unlinkSession(_ id: String) throws {
        try store.write { db in
            guard let chainID = try String.fetchOne(db, sql: "DELETE FROM manual_link WHERE session_id = ? RETURNING chain_id",
                                                    arguments: [id]) else { return }
            try db.execute(sql: """
                DELETE FROM chain WHERE id = ? AND manual = 1
                    AND NOT EXISTS (SELECT 1 FROM manual_link WHERE chain_id = chain.id)
                    AND NOT EXISTS (SELECT 1 FROM task WHERE chain_id = chain.id)
                    AND NOT EXISTS (SELECT 1 FROM plan WHERE chain_id = chain.id)
                """, arguments: [chainID])
            if db.changesCount > 0 {
                try db.execute(sql: "DELETE FROM title_override WHERE type = 'chain' AND id = ?", arguments: [chainID])
            }
        }
    }
}
