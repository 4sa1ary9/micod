import Foundation
import GRDB

public struct Workspace: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let roots: [String]
    public let gitRemotes: [String]
    public let createdAt: TimeInterval
}

public enum SessionOrigin: String, Sendable, DatabaseValueConvertible {
    case indexed, launched
}

public struct Session: Sendable, Identifiable, Equatable {
    public var id: String { nativeID.isEmpty ? "\(agent):pending:\(cwd)" : "\(agent):\(nativeID)" }
    public let agent: String
    public let nativeID: String
    public internal(set) var workspaceID: String?
    public let cwd: String
    public internal(set) var title: String
    public let startedAt: TimeInterval
    public let updatedAt: TimeInterval
    public internal(set) var origin: SessionOrigin = .indexed
    public let parentSessionID: String?
    public let sourcePath: String
    public internal(set) var messageCount = 0
    var titleSource = "unknown"
}

extension Session {
    /// 首轮索引完成前只在内存中显示，收到 Agent 返回的原生 ID 后即可续接。
    public static func pending(agent: String, cwd: String, nativeID: String = "") -> Session {
        let now = Date.now.timeIntervalSince1970
        return Session(agent: agent, nativeID: nativeID, cwd: cwd, title: "新会话",
                       startedAt: now, updatedAt: now, parentSessionID: nil, sourcePath: "")
    }

    init(_ row: Row) {
        self.init(agent: row["agent"], nativeID: row["native_id"], workspaceID: row["workspace_id"],
                  cwd: row["cwd"], title: row["title"], startedAt: row["started_at"], updatedAt: row["updated_at"],
                  origin: row["origin"], parentSessionID: row["parent_session_id"],
                  sourcePath: row["source_path"], messageCount: row["message_count"], titleSource: row["title_source"])
    }
}

public struct SessionMessage: Sendable, Identifiable {
    public enum Role: String, Sendable, DatabaseValueConvertible {
        case user, assistant, tool
    }

    public enum Kind: String, Sendable, DatabaseValueConvertible {
        case text, toolCall = "tool_call", toolResult = "tool_result", thinking
    }

    public var id: Int { seq }
    public let sessionID: String
    public let seq: Int
    public let role: Role
    public let kind: Kind
    public let text: String
    public let ts: TimeInterval
    public let forkAfterID: String?
    public internal(set) var checkpointID: String?

    public init(sessionID: String, seq: Int, role: Role, kind: Kind, text: String, ts: TimeInterval,
                forkAfterID: String? = nil, checkpointID: String? = nil) {
        self.sessionID = sessionID
        self.seq = seq
        self.role = role
        self.kind = kind
        self.text = text
        self.ts = ts
        self.forkAfterID = forkAfterID
        self.checkpointID = checkpointID
    }
}

public struct SessionSearchHit: Sendable, Identifiable {
    public static let highlightStart = "\u{1}"
    public static let highlightEnd = "\u{2}"

    public var id: String { "\(sessionID):\(seq)" }
    public let sessionID: String
    public let title: String
    public let agent: String
    public let seq: Int
    public let snippet: String
    public let ts: TimeInterval
}

public struct SuggestedRoot: Sendable, Identifiable {
    public var id: String { path }
    public let path: String
    public let sessionCount: Int
    public let agents: [String]
}

public struct SessionIndexStatus: Sendable, Identifiable {
    public var id: String { agent }
    public let agent: String
    public let sessionCount: Int
    public let failureCount: Int
    public let syncedAt: TimeInterval
    public let storageError: String?
}

public struct SessionIndexSummary: Sendable, Identifiable {
    public var id: String { status.id }
    public let status: SessionIndexStatus
    public let updatedCount: Int
}
