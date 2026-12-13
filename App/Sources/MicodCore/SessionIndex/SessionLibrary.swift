import Darwin
import Foundation
import GRDB

public struct SessionLibrary: Sendable {
    let store: TaskStore

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        store = try TaskStore(home: TaskStore.defaultHome(environment: environment))
    }

    public func workspaces() throws -> [Workspace] {
        try store.pool.read(Self.fetchWorkspaces)
    }

    @discardableResult
    public func createWorkspace(name: String, roots: [String], gitRemotes: [String] = []) throws -> Workspace {
        let workspace = Workspace(id: UUID().uuidString, name: name, roots: roots,
                                  gitRemotes: gitRemotes, createdAt: Date().timeIntervalSince1970)
        try insert([workspace])
        return workspace
    }

    /// 从常用目录一次建多个工作区，只重新归类一次。
    @discardableResult
    public func createWorkspaces(from suggestions: [SuggestedRoot]) throws -> [Workspace] {
        let now = Date().timeIntervalSince1970
        let workspaces = suggestions.enumerated().map { index, suggestion in
            let remote = WorkspaceMatcher.git(suggestion.path, ["config", "--get", "remote.origin.url"])
            // 归类时按创建时间决定先后，这里保留勾选列表的顺序。
            return Workspace(id: UUID().uuidString, name: URL(fileURLWithPath: suggestion.path).lastPathComponent,
                             roots: [suggestion.path], gitRemotes: remote.map { [$0] } ?? [],
                             createdAt: now + Double(index) / 1000)
        }
        try insert(workspaces)
        return workspaces
    }

    private func insert(_ new: [Workspace]) throws {
        try withIndexLock {
            let assignments = try reassignedSessions(try self.workspaces() + new)
            try store.write { db in
                for workspace in new {
                    try db.execute(sql: """
                        INSERT INTO workspace (id, name, roots_json, git_remotes_json, created_at) VALUES (?, ?, ?, ?, ?)
                        """, arguments: [workspace.id, workspace.name, Self.encodePaths(workspace.roots),
                                          Self.encodePaths(workspace.gitRemotes), workspace.createdAt])
                }
                try Self.assignWorkspaces(assignments, in: db)
            }
        }
    }

    @discardableResult
    public func updateWorkspace(
        id: String, name: String? = nil, roots: [String]? = nil, gitRemotes: [String]? = nil
    ) throws -> Workspace {
        try withIndexLock {
            var workspaces = try self.workspaces()
            guard let index = workspaces.firstIndex(where: { $0.id == id }) else {
                throw MicodError("工作区不存在：\(id)")
            }
            let previous = workspaces[index]
            let workspace = Workspace(id: id, name: name ?? previous.name, roots: roots ?? previous.roots,
                                      gitRemotes: gitRemotes ?? previous.gitRemotes, createdAt: previous.createdAt)
            workspaces[index] = workspace
            let assignments = try reassignedSessions(workspaces)
            try store.write { db in
                try db.execute(sql: """
                    UPDATE workspace SET name = ?, roots_json = ?, git_remotes_json = ? WHERE id = ?
                    """, arguments: [workspace.name, Self.encodePaths(workspace.roots),
                                      Self.encodePaths(workspace.gitRemotes), id])
                try Self.assignWorkspaces(assignments, in: db)
            }
            return workspace
        }
    }

    public func deleteWorkspace(id: String) throws {
        try withIndexLock {
            let assignments = try reassignedSessions(workspaces().filter { $0.id != id })
            try store.write { db in
                try db.execute(sql: "DELETE FROM workspace WHERE id = ?", arguments: [id])
                try Self.assignWorkspaces(assignments, in: db)
            }
        }
    }

    public func reclassifySessions() throws {
        try withIndexLock {
            let assignments = try reassignedSessions(workspaces())
            try store.write { try Self.assignWorkspaces(assignments, in: $0) }
        }
    }

    /// Pass nil for all workspaces or set unassignedOnly to list sessions with no workspace.
    public func sessions(
        workspaceID: String? = nil, agent: String? = nil, unassignedOnly: Bool = false
    ) throws -> [Session] {
        var sql = "SELECT * FROM visible_session WHERE parent_session_id IS NULL"
        var arguments = StatementArguments()
        if unassignedOnly {
            sql += " AND workspace_id IS NULL"
        } else if let workspaceID {
            sql += " AND workspace_id = ?"
            arguments += [workspaceID]
        }
        if let agent {
            sql += " AND agent = ?"
            arguments += [agent]
        }
        return try fetchSessions(sql + " ORDER BY updated_at DESC, id", arguments: arguments)
    }

    public func childSessions(of sessionID: String) throws -> [Session] {
        try fetchSessions("SELECT * FROM visible_session WHERE parent_session_id = ? ORDER BY updated_at DESC, id",
                          arguments: [sessionID])
    }

    public func session(id: String) throws -> Session? {
        try fetchSessions("SELECT * FROM visible_session WHERE id = ?", arguments: [id]).first
    }

    public func hiddenSessions() throws -> [Session] {
        try fetchSessions("SELECT * FROM display_session WHERE id IN (SELECT session_id FROM hidden_session) ORDER BY updated_at DESC",
                          arguments: [])
    }

    public func setHidden(_ hidden: Bool, id: String) throws {
        try store.write { db in
            try db.execute(sql: hidden ? "INSERT OR IGNORE INTO hidden_session VALUES (?)"
                                       : "DELETE FROM hidden_session WHERE session_id = ?", arguments: [id])
        }
    }

    public func messages(sessionID: String) throws -> [SessionMessage] {
        try store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM message WHERE session_id = ? ORDER BY seq",
                             arguments: [sessionID]).map {
                SessionMessage(sessionID: sessionID, seq: $0["seq"], role: $0["role"],
                               kind: $0["kind"], text: $0["text"], ts: $0["ts"],
                               forkAfterID: $0["fork_after_id"], checkpointID: $0["checkpoint_id"])
            }
        }
    }

    public func search(
        _ query: String, workspaceID: String? = nil, agent: String? = nil, limit: Int = 50
    ) throws -> [SessionSearchHit] {
        guard !query.isEmpty, limit > 0, !query.utf8.contains(0) else { return [] }
        let useFTS = query.count >= 3
        let source = useFTS ? "message_fts JOIN message AS m ON m.rowid = message_fts.rowid" : "message AS m"
        let snippet = useFTS ? "snippet(message_fts, 0, char(1), char(2), '…', 32)" : "m.text"
        let predicate = useFTS ? "message_fts MATCH ?" : "instr(m.text, ?) > 0"
        let phrase = "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        var arguments: StatementArguments = [useFTS ? phrase : query]
        var filters = ""
        if let workspaceID {
            filters += " AND s.workspace_id = ?"
            arguments += [workspaceID]
        }
        if let agent {
            filters += " AND s.agent = ?"
            arguments += [agent]
        }
        arguments += [limit]
        let rows = try store.pool.read { db in
            try Row.fetchAll(db, sql: """
                WITH matches AS MATERIALIZED (
                    SELECT m.session_id, s.title, s.agent, m.seq, \(snippet) AS snippet, m.ts
                    FROM \(source) JOIN visible_session AS s ON s.id = m.session_id
                    WHERE \(predicate) \(filters)
                ), ranked AS (
                    SELECT *, row_number() OVER (PARTITION BY session_id ORDER BY ts DESC, seq DESC) AS rank
                    FROM matches
                )
                SELECT session_id, title, agent, seq, snippet, ts FROM ranked
                WHERE rank <= 3 ORDER BY ts DESC, session_id, seq DESC LIMIT ?
                """, arguments: arguments)
        }
        return rows.map { row in
            let text: String = row["snippet"]
            return SessionSearchHit(sessionID: row["session_id"], title: row["title"], agent: row["agent"],
                                    seq: row["seq"], snippet: useFTS ? text : Self.shortSnippet(text, query: query),
                                    ts: row["ts"])
        }
    }

    public func suggestedRoots() throws -> [SuggestedRoot] {
        let rows = try store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT cwd, agent, count(*) AS count FROM session WHERE parent_session_id IS NULL GROUP BY cwd, agent")
        }
        let home = WorkspaceMatcher.standardPath(FileManager.default.homeDirectoryForCurrentUser.path)
        let excluded = ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders", home + "/Library"]
        func allowed(_ path: String) -> Bool {
            path != home && !excluded.contains { WorkspaceMatcher.contains(path, in: $0) }
        }
        var gitRoots: [String: String] = [:]
        var suggestions: [String: (count: Int, agents: Set<String>)] = [:]
        for row in rows {
            let cwd: String = row["cwd"]
            guard !cwd.isEmpty else { continue }
            let path = WorkspaceMatcher.standardPath(cwd)
            guard allowed(path) else { continue }
            let root = gitRoots[path] ?? WorkspaceMatcher.git(path, ["rev-parse", "--show-toplevel"])
                .map(WorkspaceMatcher.standardPath) ?? path
            gitRoots[path] = root
            guard allowed(root) else { continue }
            suggestions[root, default: (0, [])].count += row["count"] as Int
            suggestions[root, default: (0, [])].agents.insert(row["agent"])
        }
        return suggestions.map { path, values in
            SuggestedRoot(path: path, sessionCount: values.count, agents: values.agents.sorted())
        }.sorted {
            $0.sessionCount == $1.sessionCount ? $0.path < $1.path : $0.sessionCount > $1.sessionCount
        }
    }

    public func indexStatus() throws -> [SessionIndexStatus] {
        try store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM session_index_status ORDER BY agent").map {
                SessionIndexStatus(agent: $0["agent"], sessionCount: $0["session_count"], failureCount: $0["failure_count"],
                                   syncedAt: $0["synced_at"], storageError: $0["storage_error"])
            }
        }
    }

    // Serialize library writers without holding a SQLite write transaction while parsing or calling git.
    func withIndexLock<T>(_ body: () throws -> T) throws -> T {
        let fd = open(store.home.appending(path: "index.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return try body()
    }

    private func fetchSessions(_ sql: String, arguments: StatementArguments) throws -> [Session] {
        try store.pool.read { try Row.fetchAll($0, sql: sql, arguments: arguments).map(Session.init) }
    }

    static func fetchWorkspaces(_ db: Database) throws -> [Workspace] {
        try Row.fetchAll(db, sql: "SELECT * FROM workspace ORDER BY created_at, id").map { row in
            let decoder = JSONDecoder()
            let roots = try decoder.decode([String].self, from: Data((row["roots_json"] as String).utf8))
            let remotes = try decoder.decode([String].self, from: Data((row["git_remotes_json"] as String).utf8))
            return Workspace(id: row["id"], name: row["name"], roots: roots, gitRemotes: remotes, createdAt: row["created_at"])
        }
    }

    private static func encodePaths(_ paths: [String]) throws -> String {
        String(decoding: try JSONEncoder().encode(paths), as: UTF8.self)
    }

    private func reassignedSessions(_ workspaces: [Workspace]) throws -> [(String, String?)] {
        var matcher = WorkspaceMatcher(workspaces.sorted {
            $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt
        })
        let rows = try store.pool.read { try Row.fetchAll($0, sql: "SELECT id, cwd, workspace_id FROM session") }
        return rows.compactMap { row in
            let id = matcher.workspaceID(for: row["cwd"])
            return id == row["workspace_id"] ? nil : (row["id"], id)
        }
    }

    private static func assignWorkspaces(_ assignments: [(String, String?)], in db: Database) throws {
        for (sessionID, workspaceID) in assignments {
            try db.execute(sql: "UPDATE session SET workspace_id = ? WHERE id = ?", arguments: [workspaceID, sessionID])
        }
        var matcher = try WorkspaceMatcher(fetchWorkspaces(db))
        for row in try Row.fetchAll(db, sql: "SELECT id, cwd, workspace_id FROM chain") {
            let workspaceID = matcher.workspaceID(for: row["cwd"])
            let previousID: String? = row["workspace_id"]
            if workspaceID != previousID {
                try db.execute(sql: "UPDATE chain SET workspace_id = ? WHERE id = ?",
                               arguments: [workspaceID, row["id"] as String])
            }
        }
    }

    private static func shortSnippet(_ text: String, query: String) -> String {
        guard let match = text.range(of: query, options: .literal) else { return text }
        let start = text.index(match.lowerBound, offsetBy: -24, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(match.upperBound, offsetBy: 24, limitedBy: text.endIndex) ?? text.endIndex
        return (start == text.startIndex ? "" : "…") + text[start..<match.lowerBound]
            + SessionSearchHit.highlightStart + text[match] + SessionSearchHit.highlightEnd
            + text[match.upperBound..<end] + (end == text.endIndex ? "" : "…")
    }
}
