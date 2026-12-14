import Foundation
import GRDB
import notify

public struct SessionSources: Sendable {
    public let claudeProjects: URL
    public let claudeDesktop: URL
    public let codexState: URL
    public let codexSessions: URL
    public let openCode: URL
    public let antigravityDesktop: URL
    public let antigravityCLI: URL

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.init(
            claudeProjects: home.appending(path: ".claude/projects"),
            claudeDesktop: home.appending(path: "Library/Application Support/Claude/claude-code-sessions"),
            codexState: home.appending(path: ".codex/state_5.sqlite"),
            codexSessions: home.appending(path: ".codex/sessions"),
            openCode: home.appending(path: ".local/share/opencode/opencode.db"),
            antigravityDesktop: home.appending(path: ".gemini/antigravity/conversation_summaries.db"),
            antigravityCLI: home.appending(path: ".gemini/antigravity-cli/conversation_summaries.db")
        )
    }

    public init(
        claudeProjects: URL, claudeDesktop: URL, codexState: URL, codexSessions: URL, openCode: URL,
        antigravityDesktop: URL, antigravityCLI: URL
    ) {
        self.claudeProjects = claudeProjects
        self.claudeDesktop = claudeDesktop
        self.codexState = codexState
        self.codexSessions = codexSessions
        self.openCode = openCode
        self.antigravityDesktop = antigravityDesktop
        self.antigravityCLI = antigravityCLI
    }

    /// 参与索引的 Agent、原生存储位置和读取器，顺序即同步和设置页的顺序。
    var readers: [(agent: String, paths: [URL], read: (inout AgentSessionSync) throws -> Void)] {
        [("claude", [claudeProjects, claudeDesktop], readClaude), ("codex", [codexState, codexSessions], readCodex),
         ("opencode", [openCode], readOpenCode), ("agy", [antigravityDesktop, antigravityCLI], readAntigravity)]
    }

    public var agentIDs: [String] { readers.map(\.agent) }

    /// 本机存在原生存储的 Agent。
    public func installedAgents() -> Set<String> {
        Set(readers.filter { $0.paths.contains { FileManager.default.fileExists(atPath: $0.path) } }.map(\.agent))
    }
}

public struct SessionIndexer: Sendable {
    public let library: SessionLibrary
    public let sources: SessionSources

    public init(library: SessionLibrary, sources: SessionSources = SessionSources()) {
        self.library = library
        self.sources = sources
    }

    @discardableResult
    public func sync(full: Bool = false, only agentID: String? = nil) throws -> [SessionIndexSummary] {
        try library.withIndexLock {
            var changed = false
            defer { if changed { notify_post("app.micod.changed") } }
            let store = library.store
            var matcher = try WorkspaceMatcher(library.workspaces())
            // micod 派出的子会话 → 链路节点标题。
            let launched = try store.pool.read(SessionLibrary.launchedSessionTitles)
            let previous = try Dictionary(uniqueKeysWithValues: library.indexStatus().map { ($0.agent, $0) })
            var summaries: [SessionIndexSummary] = []
            for (agent, _, read) in sources.readers where agentID == nil || agent == agentID {
                var run = try AgentSessionSync(agent: agent, store: store, matcher: matcher, launched: launched, full: full)
                defer { changed = changed || run.updated > 0 || run.removed > 0 }
                try read(&run)
                let summary = try run.finish()
                if let old = previous[agent] {
                    changed = changed || old.sessionCount != summary.status.sessionCount
                        || old.failureCount != summary.status.failureCount || old.storageError != summary.status.storageError
                } else {
                    changed = true
                }
                summaries.append(summary)
                matcher = run.matcher
            }
            return summaries
        }
    }
}

struct SessionFilePosition: Equatable {
    let path: String
    let modifiedAt: TimeInterval
    let size: Int64
    var metaModifiedAt: TimeInterval?
    var metaSize: Int64?

    static func read(_ url: URL) throws -> Self? {
        do {
            let values = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let date = values[.modificationDate] as? Date, let size = values[.size] as? NSNumber else {
                throw MicodError("无法读取会话文件的修改时间或大小")
            }
            return Self(path: url.path, modifiedAt: date.timeIntervalSince1970, size: size.int64Value)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }
}

struct IndexedSession {
    let archived: Bool
    let session: Session
    let position: SessionFilePosition?
}

struct SessionUpdate {
    let session: Session
    var position: SessionFilePosition?
    var messages: [SessionMessage]?
}

struct AgentSessionSync {
    let agent: String
    let store: TaskStore
    var matcher: WorkspaceMatcher
    let launched: [String: String]
    let full: Bool
    private let existing: [String: IndexedSession]
    var seen: Set<String> = []
    var failedSources: Set<String> = []
    var storageError: String?
    var failures = 0
    private(set) var updated = 0
    private(set) var removed = 0

    init(agent: String, store: TaskStore, matcher: WorkspaceMatcher, launched: [String: String], full: Bool) throws {
        self.agent = agent
        self.store = store
        self.matcher = matcher
        self.launched = launched
        self.full = full
        existing = try store.pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT s.*, p.path, p.modified_at, p.size, p.meta_modified_at, p.meta_size
                FROM session AS s LEFT JOIN session_file_position AS p ON p.session_id = s.id WHERE s.agent = ?
                """, arguments: [agent])
            return Dictionary(uniqueKeysWithValues: rows.map { row in
                let session = Session(row)
                let position = (row["path"] as String?).map {
                    SessionFilePosition(path: $0, modifiedAt: row["modified_at"], size: row["size"],
                                        metaModifiedAt: row["meta_modified_at"], metaSize: row["meta_size"])
                }
                return (session.nativeID, IndexedSession(archived: row["archived"], session: session, position: position))
            })
        }
    }

    mutating func visit(_ nativeID: String, archived: Bool = false, load: (IndexedSession?) throws -> SessionUpdate) throws {
        guard seen.insert(nativeID).inserted else { return }
        let old = existing[nativeID]
        let update: SessionUpdate
        do {
            update = try load(full || old?.session.titleSource == "unknown" ? nil : old)
        } catch {
            failures += 1
            return
        }
        var session = update.session
        if !session.cwd.isEmpty, WorkspaceMatcher.contains(WorkspaceMatcher.standardPath(session.cwd),
                                                           in: store.namingDirectory.standardizedFileURL.path) {
            seen.remove(nativeID)
            return
        }
        session.workspaceID = !full && old?.session.cwd == session.cwd
            ? old?.session.workspaceID : matcher.workspaceID(for: session.cwd)
        if let title = launched[session.id] {
            session.origin = .launched
            session.titleSource = "node"
            // 子会话的第一条消息以前置说明开头，标题改用链路里的节点标题，与调用树一致。
            session.title = title
        } else {
            session.origin = .indexed
        }
        session.messageCount = update.messages?.count ?? old?.session.messageCount ?? 0
        guard full || old?.archived != archived || old?.session != session || old?.position != update.position || update.messages != nil else { return }
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO session (id, agent, native_id, workspace_id, cwd, title, started_at, updated_at,
                                     origin, parent_session_id, source_path, message_count, title_source, archived)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET workspace_id = excluded.workspace_id, cwd = excluded.cwd,
                    title = excluded.title, started_at = excluded.started_at, updated_at = excluded.updated_at,
                    origin = excluded.origin, parent_session_id = excluded.parent_session_id,
                    source_path = excluded.source_path, message_count = excluded.message_count, title_source = excluded.title_source,
                    archived = excluded.archived
                """, arguments: [session.id, agent, nativeID, session.workspaceID, session.cwd, session.title,
                                  session.startedAt, session.updatedAt, session.origin, session.parentSessionID,
                                  session.sourcePath, session.messageCount, session.titleSource, archived])
            if let messages = update.messages {
                try db.execute(sql: "DELETE FROM message WHERE session_id = ?", arguments: [session.id])
                let insert = try db.makeStatement(sql: """
                    INSERT INTO message (session_id, seq, role, kind, text, ts, fork_after_id, checkpoint_id)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """)
                for message in messages {
                    try insert.execute(arguments: [session.id, message.seq, message.role, message.kind, message.text,
                                                   message.ts, message.forkAfterID, message.checkpointID])
                }
            }
            if old?.position != update.position {
                try db.execute(sql: "DELETE FROM session_file_position WHERE session_id = ?", arguments: [session.id])
                if let position = update.position {
                    try db.execute(sql: """
                        INSERT INTO session_file_position (session_id, path, modified_at, size, meta_modified_at, meta_size)
                        VALUES (?, ?, ?, ?, ?, ?)
                        """, arguments: [session.id, position.path, position.modifiedAt, position.size,
                                          position.metaModifiedAt, position.metaSize])
                }
            }
        }
        updated += 1
    }

    mutating func sourceFailed(_ error: Error, path: String? = nil) {
        if let path { failedSources.insert(path) }
        let message: String
        if let dbError = error as? DatabaseError,
           dbError.message?.contains("no such table") == true || dbError.message?.contains("no such column") == true {
            message = "该 Agent 的存储格式已变化"
        } else {
            message = (error as? DatabaseError)?.message ?? error.localizedDescription
        }
        if storageError == nil { storageError = message }
    }

    mutating func finish() throws -> SessionIndexSummary {
        if storageError == nil || !failedSources.isEmpty {
            for (nativeID, old) in existing where !seen.contains(nativeID) && !failedSources.contains(old.session.sourcePath) {
                try store.pool.write { db in
                    try db.execute(sql: "DELETE FROM session WHERE id = ?", arguments: [old.session.id])
                }
                removed += 1
            }
        }
        let status = try store.pool.write { db in
            let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM session WHERE agent = ?", arguments: [agent]) ?? 0
            let time = Date().timeIntervalSince1970
            try db.execute(sql: """
                INSERT INTO session_index_status (agent, session_count, failure_count, synced_at, storage_error)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(agent) DO UPDATE SET session_count = excluded.session_count, failure_count = excluded.failure_count,
                    synced_at = excluded.synced_at, storage_error = excluded.storage_error
                """, arguments: [agent, count, failures, time, storageError])
            return SessionIndexStatus(agent: agent, sessionCount: count, failureCount: failures,
                                      syncedAt: time, storageError: storageError)
        }
        return SessionIndexSummary(status: status, updatedCount: updated)
    }
}
