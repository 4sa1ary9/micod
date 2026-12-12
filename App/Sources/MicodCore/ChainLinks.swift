import Foundation
import GRDB

public struct SessionChain: Sendable {
    public let chainID: String
    public let title: String
    public let taskID: String?
}

extension SessionLibrary {
    public func sessionChains(sessionIDs: [String]) throws -> [String: SessionChain] {
        guard !sessionIDs.isEmpty else { return [:] }
        let ids = String(decoding: try JSONEncoder().encode(sessionIDs), as: UTF8.self)
        return try store.pool.read { db in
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
    }
}
