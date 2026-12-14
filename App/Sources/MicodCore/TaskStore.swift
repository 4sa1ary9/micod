import Foundation
import GRDB
import notify

public struct MicodError: LocalizedError {
    public let message: String

    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum TaskStatus: String, Codable, Sendable, DatabaseValueConvertible {
    case queued, running, done, failed, canceled

    var isFinished: Bool { self != .queued && self != .running }
}

public struct TaskRecord: Decodable, FetchableRecord, Identifiable, Sendable {
    public static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase

    public let id: String
    public let chainId: String
    public let parentTaskId: String?
    public let parentSessionId: String?
    public let agent: String
    public let model: String?
    public let effort: String?
    public let permission: String
    public let cwd: String
    public let prompt: String
    public let planNode: String?
    public let deviation: String?
    public let status: TaskStatus
    public let pid: Int32?
    public let processGroupId: Int32?
    public let processGroupStartedAt: Int64?
    public let childSessionId: String?
    public let resumedFrom: String?
    public let depth: Int
    public let result: String?
    public let error: String?
    public let createdAt: Date
    public let startedAt: Date?
    public let endedAt: Date?

    static func require(_ db: Database, _ id: String) throws -> Self {
        guard let task = try fetchOne(db, sql: "SELECT * FROM task WHERE id = ?", arguments: [id]) else {
            throw MicodError("任务不存在：\(id)")
        }
        return task
    }
}

public struct TaskResult: Encodable, Sendable {
    public let taskID: String
    public let agent: String
    public let status: TaskStatus
    public let childSessionID: String?
    public let result: String?
    public let error: String?

    init(task: TaskRecord) {
        taskID = task.id
        agent = task.agent
        status = task.status
        childSessionID = task.childSessionId
        result = task.result
        error = task.error
    }

    private enum CodingKeys: String, CodingKey {
        case taskID = "task_id", agent, status, childSessionID = "child_session_id", result, error
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(taskID, forKey: .taskID)
        try values.encode(agent, forKey: .agent)
        try values.encode(status, forKey: .status)
        try values.encode(childSessionID, forKey: .childSessionID)
        if status.isFinished {
            try values.encodeIfPresent(result, forKey: .result)
            try values.encodeIfPresent(error, forKey: .error)
        }
    }
}

struct TaskStore: Sendable {
    let home: URL
    let pool: DatabasePool

    static func defaultHome(environment: [String: String]) -> URL {
        if let home = environment["MICOD_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/micod")
    }

    init(home: URL) throws {
        self.home = home
        try FileManager.default.createDirectory(at: home.appending(path: "logs"), withIntermediateDirectories: true)
        var config = Configuration()
        config.busyMode = .timeout(5)
        pool = try DatabasePool(path: home.appending(path: "micod.db").path, configuration: config)
        try Self.migrator.migrate(pool)
    }

    func write<T>(_ changes: (Database) throws -> T) throws -> T {
        let value = try pool.write(changes)
        notify_post("app.micod.changed")
        return value
    }

    func task(_ id: String) throws -> TaskRecord {
        try pool.read { try TaskRecord.require($0, id) }
    }

    static func addEvent(
        _ db: Database, chainID: String, taskID: String? = nil, type: String, summary: String
    ) throws {
        try db.execute(sql: """
            INSERT INTO event (chain_id, task_id, type, summary) VALUES (?, ?, ?, ?)
            """, arguments: [chainID, taskID, type, summary])
        try db.execute(sql: "UPDATE chain SET updated_at = CURRENT_TIMESTAMP WHERE id = ?", arguments: [chainID])
    }

    func finish(task: TaskRecord, from previous: TaskStatus, result: String? = nil, error: String? = nil) throws {
        let status: TaskStatus = error == nil ? .done : .failed
        try write { db in
            try db.execute(sql: """
                UPDATE task SET status = ?, result = ?, error = ?, ended_at = CURRENT_TIMESTAMP
                WHERE id = ? AND status = ?
                """, arguments: [status, result, error, task.id, previous])
            if db.changesCount > 0 {
                try Self.addEvent(db, chainID: task.chainId, taskID: task.id,
                                  type: status == .done ? "finished" : "failed",
                                  summary: error ?? "任务已完成")
            }
        }
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("m0") { db in
            try db.execute(sql: """
                CREATE TABLE chain (
                    id TEXT PRIMARY KEY NOT NULL,
                    workspace_id TEXT,
                    title TEXT NOT NULL,
                    root_session_id TEXT,
                    root_agent TEXT,
                    cwd TEXT NOT NULL,
                    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
                );
                CREATE INDEX chain_root_session ON chain(root_session_id);
                CREATE TABLE task (
                    id TEXT PRIMARY KEY NOT NULL,
                    chain_id TEXT NOT NULL REFERENCES chain(id),
                    parent_task_id TEXT REFERENCES task(id),
                    parent_session_id TEXT,
                    agent TEXT NOT NULL,
                    model TEXT,
                    effort TEXT,
                    permission TEXT NOT NULL,
                    cwd TEXT NOT NULL,
                    prompt TEXT NOT NULL,
                    plan_node TEXT,
                    deviation TEXT,
                    status TEXT NOT NULL,
                    pid INTEGER,
                    child_session_id TEXT,
                    resumed_from TEXT REFERENCES task(id),
                    depth INTEGER NOT NULL,
                    result TEXT,
                    error TEXT,
                    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    started_at TEXT,
                    ended_at TEXT
                );
                CREATE INDEX task_child_session ON task(child_session_id);
                CREATE TABLE event (
                    id INTEGER PRIMARY KEY,
                    ts TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    chain_id TEXT NOT NULL REFERENCES chain(id),
                    task_id TEXT REFERENCES task(id),
                    type TEXT NOT NULL,
                    summary TEXT
                );
                """)
        }
        migrator.registerMigration("m1") { db in
            try db.execute(sql: """
                CREATE TABLE workspace (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL,
                    roots_json TEXT NOT NULL,
                    git_remotes_json TEXT NOT NULL,
                    created_at REAL NOT NULL
                );
                CREATE TABLE session (
                    id TEXT PRIMARY KEY NOT NULL,
                    agent TEXT NOT NULL,
                    native_id TEXT NOT NULL,
                    workspace_id TEXT REFERENCES workspace(id) ON DELETE SET NULL,
                    cwd TEXT NOT NULL,
                    title TEXT NOT NULL,
                    started_at REAL NOT NULL,
                    updated_at REAL NOT NULL,
                    origin TEXT NOT NULL,
                    parent_session_id TEXT,
                    source_path TEXT NOT NULL,
                    message_count INTEGER NOT NULL
                );
                CREATE INDEX session_agent ON session(agent);
                CREATE INDEX session_workspace ON session(workspace_id);
                CREATE INDEX session_parent_updated ON session(parent_session_id, updated_at DESC);
                CREATE TABLE message (
                    session_id TEXT NOT NULL REFERENCES session(id) ON DELETE CASCADE,
                    seq INTEGER NOT NULL,
                    role TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    text TEXT NOT NULL,
                    ts REAL NOT NULL,
                    PRIMARY KEY (session_id, seq)
                );
                CREATE VIRTUAL TABLE message_fts USING fts5(
                    text, content='message', content_rowid='rowid', tokenize='trigram'
                );
                CREATE TRIGGER message_insert AFTER INSERT ON message BEGIN
                    INSERT INTO message_fts(rowid, text) VALUES (new.rowid, new.text);
                END;
                CREATE TRIGGER message_delete AFTER DELETE ON message BEGIN
                    INSERT INTO message_fts(message_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
                END;
                CREATE TRIGGER message_update AFTER UPDATE ON message BEGIN
                    INSERT INTO message_fts(message_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
                    INSERT INTO message_fts(rowid, text) VALUES (new.rowid, new.text);
                END;
                CREATE TABLE session_file_position (
                    session_id TEXT NOT NULL REFERENCES session(id) ON DELETE CASCADE,
                    path TEXT NOT NULL,
                    modified_at REAL NOT NULL,
                    size INTEGER NOT NULL,
                    meta_modified_at REAL,
                    meta_size INTEGER,
                    PRIMARY KEY (session_id, path)
                );
                CREATE TABLE session_index_status (
                    agent TEXT PRIMARY KEY NOT NULL,
                    session_count INTEGER NOT NULL,
                    failure_count INTEGER NOT NULL,
                    synced_at REAL NOT NULL,
                    storage_error TEXT
                );
                """)
        }
        migrator.registerMigration("m2") { db in
            try db.execute(sql: """
                CREATE TABLE plan (
                    id TEXT PRIMARY KEY NOT NULL,
                    chain_id TEXT NOT NULL REFERENCES chain(id),
                    version INTEGER NOT NULL,
                    title TEXT NOT NULL,
                    mode TEXT NOT NULL,
                    status TEXT NOT NULL,
                    goal TEXT NOT NULL,
                    nodes_json TEXT NOT NULL,
                    user_note TEXT,
                    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    decided_at TEXT,
                    UNIQUE (chain_id, version)
                );
                ALTER TABLE task ADD COLUMN process_group_id INTEGER;
                ALTER TABLE task ADD COLUMN process_group_started_at INTEGER;
                """)
        }
        migrator.registerMigration("m4-hidden") { db in
            try db.execute(sql: """
                CREATE TABLE hidden_session (session_id TEXT PRIMARY KEY NOT NULL);
                CREATE VIEW visible_session AS
                    SELECT * FROM session WHERE id NOT IN (SELECT session_id FROM hidden_session);
                """)
        }
        migrator.registerMigration("m4-titles") { db in
            try db.execute(sql: """
                ALTER TABLE session ADD COLUMN title_source TEXT NOT NULL DEFAULT 'unknown';
                CREATE TABLE title_override (
                    type TEXT NOT NULL CHECK(type IN ('session', 'chain')),
                    id TEXT NOT NULL,
                    title TEXT NOT NULL,
                    source TEXT NOT NULL CHECK(source IN ('manual', 'generated')),
                    PRIMARY KEY(type, id)
                );
                DROP VIEW visible_session;
                CREATE VIEW display_session AS
                    SELECT s.id, s.agent, s.native_id, s.workspace_id, s.cwd, coalesce(t.title, s.title) AS title,
                           s.started_at, s.updated_at, s.origin, s.parent_session_id, s.source_path,
                           s.message_count, s.title_source
                    FROM session s LEFT JOIN title_override t ON t.type = 'session' AND t.id = s.id;
                CREATE VIEW visible_session AS
                    SELECT * FROM display_session WHERE id NOT IN (SELECT session_id FROM hidden_session);
                CREATE VIEW display_chain AS
                    SELECT c.rowid AS rowid, c.id, c.workspace_id, coalesce(t.title, c.title) AS title,
                           c.root_session_id, c.root_agent, c.cwd, c.created_at, c.updated_at
                    FROM chain c LEFT JOIN title_override t ON t.type = 'chain' AND t.id = c.id;
                """)
        }
        migrator.registerMigration("m4-transcript-markers") { db in
            try db.execute(sql: """
                DELETE FROM session_file_position WHERE session_id IN (
                    SELECT session_id FROM message WHERE role = 'user' AND
                        (text LIKE 'This session is being continued from a previous conversation%'
                         OR instr(text, 'pasted_content id=') > 0)
                )
                """)
        }
        migrator.registerMigration("message-history-actions") { db in
            try db.execute(sql: """
                ALTER TABLE message ADD COLUMN fork_after_id TEXT;
                ALTER TABLE message ADD COLUMN checkpoint_id TEXT;
                DELETE FROM session_file_position WHERE session_id IN (
                    SELECT id FROM session WHERE agent IN ('claude', 'codex')
                )
                """)
        }
        migrator.registerMigration("manual-chain-links") { db in
            try db.execute(sql: """
                ALTER TABLE chain ADD COLUMN manual INTEGER NOT NULL DEFAULT 0;
                CREATE TABLE manual_link (
                    session_id TEXT PRIMARY KEY NOT NULL,
                    chain_id TEXT NOT NULL REFERENCES chain(id)
                );
                CREATE INDEX manual_link_chain ON manual_link(chain_id);
                """)
        }
        migrator.registerMigration("session-visibility") { db in
            try db.execute(sql: """
                ALTER TABLE session ADD COLUMN archived INTEGER NOT NULL DEFAULT 0;
                DROP VIEW visible_session;
                CREATE VIEW visible_session AS
                    WITH RECURSIVE visible(id) AS (
                        SELECT id FROM session
                        WHERE (parent_session_id IS NULL OR (origin = 'launched' AND parent_session_id NOT LIKE agent || ':%'))
                          AND archived = 0 AND id NOT IN (SELECT session_id FROM hidden_session)
                        UNION
                        SELECT s.id FROM session s JOIN visible v ON s.parent_session_id = v.id
                        WHERE s.archived = 0 AND s.id NOT IN (SELECT session_id FROM hidden_session)
                    )
                    SELECT s.* FROM display_session s JOIN visible v ON v.id = s.id;
                """)
        }
        migrator.registerMigration("codex-user-message-text") { db in
            try db.execute(sql: "DELETE FROM session_file_position WHERE session_id IN (SELECT id FROM session WHERE agent = 'codex')")
        }
        return migrator
    }
}
