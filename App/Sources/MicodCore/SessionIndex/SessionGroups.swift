import Foundation
import GRDB

public struct SessionGroup: Sendable, Equatable, Identifiable {
    public struct Node: Sendable, Equatable, Identifiable {
        public var id: String { session.id }
        public let session: Session
        public let depth: Int
        public let status: TaskStatus?
        public let children: [Node]

        fileprivate var updatedAt: TimeInterval {
            max(session.updatedAt, children.map(\.updatedAt).max() ?? 0)
        }
    }

    public var id: String { root.id }
    public let root: Node
    public let updatedAt: TimeInterval
    public let chainStatus: ChainStatus?
    public let lastTaskFailed: Bool
    public let hasPendingPlan: Bool
}

extension SessionLibrary {
    /// All indexed session trees, keyed by the workspace of the root. A nil key is unassigned.
    public func sessionGroups() throws -> [String?: [SessionGroup]] {
        try store.pool.read { db -> [String?: [SessionGroup]] in
            let sessions = try Row.fetchAll(db, sql: "SELECT * FROM session ORDER BY updated_at DESC, id").map(Session.init)
            let sessionIDs = Set(sessions.map(\.id))
            let taskRows = try Row.fetchAll(db, sql: """
                SELECT t.id, t.agent, t.child_session_id, t.resumed_from, t.status, t.parent_session_id,
                       CASE WHEN t.parent_task_id IS NULL THEN c.root_agent ELSE parent.agent END AS parent_agent
                FROM task t JOIN chain c ON c.id = t.chain_id
                LEFT JOIN task parent ON parent.id = t.parent_task_id
                WHERE t.child_session_id IS NOT NULL OR t.resumed_from IS NOT NULL
                ORDER BY t.rowid
                """)
            var sessionForTask: [String: String] = [:]
            var delegatedParents: [String: String] = [:]
            var statuses: [String: TaskStatus] = [:]
            for row in taskRows {
                let nativeID: String? = row["child_session_id"]
                let resumedFrom: String? = row["resumed_from"]
                let agent: String = row["agent"]
                let explicitID = nativeID.flatMap { $0.isEmpty ? nil : "\(agent):\($0)" }
                // A resumed task can be active before the Agent emits its child session ID.
                guard let id = explicitID ?? resumedFrom.flatMap({ sessionForTask[$0] }) else { continue }
                sessionForTask[row["id"]] = id
                statuses[id] = row["status"]
                if let parentAgent: String = row["parent_agent"], let parentID: String = row["parent_session_id"] {
                    let parent = "\(parentAgent):\(parentID)"
                    if sessionIDs.contains(parent) { delegatedParents[id] = parent }
                }
            }

            var parents: [String: String] = [:]
            var children: [String: [Session]] = [:]
            for session in sessions {
                // Prefer the recorded call when both sources place the same child at different levels.
                for parent in [delegatedParents[session.id], session.parentSessionID].compactMap({ $0 })
                    where sessionIDs.contains(parent) {
                    var ancestor: String? = parent
                    while let id = ancestor, id != session.id { ancestor = parents[id] }
                    guard ancestor == nil else { continue }
                    parents[session.id] = parent
                    children[parent, default: []].append(session)
                    break
                }
            }

            let chainRows = try Row.fetchAll(db, sql: Self.chainSummariesSQL + """
                 WHERE c.root_agent IS NOT NULL AND c.root_session_id IS NOT NULL
                 ORDER BY c.rowid DESC
                """)
            var chains: [String: (status: ChainStatus, lastTaskFailed: Bool, hasPendingPlan: Bool)] = [:]
            for row in chainRows {
                let agent: String = row["root_agent"]
                let sessionID: String = row["root_session_id"]
                let id = "\(agent):\(sessionID)"
                if chains[id] == nil {
                    let lastStatus: TaskStatus? = row["last_finished_status"]
                    chains[id] = (row["chain_status"], lastStatus == .failed, row["has_pending_plan"])
                }
            }

            func node(_ session: Session, depth: Int) -> SessionGroup.Node {
                let status = statuses[session.id]
                return .init(session: session, depth: depth,
                             status: status == .running || status == .failed ? status : nil,
                             children: children[session.id, default: []].map { node($0, depth: depth + 1) })
            }
            var groups: [SessionGroup] = []
            for session in sessions where parents[session.id] == nil {
                let root = node(session, depth: 0)
                let chain = chains[session.id]
                let status: ChainStatus? = chain?.status
                let lastTaskFailed: Bool = chain?.lastTaskFailed ?? false
                let hasPendingPlan: Bool = chain?.hasPendingPlan ?? false
                groups.append(SessionGroup(root: root, updatedAt: root.updatedAt, chainStatus: status,
                                           lastTaskFailed: lastTaskFailed, hasPendingPlan: hasPendingPlan))
            }
            groups.sort {
                $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt
            }
            return Dictionary(grouping: groups) { $0.root.session.workspaceID }
        }
    }
}
