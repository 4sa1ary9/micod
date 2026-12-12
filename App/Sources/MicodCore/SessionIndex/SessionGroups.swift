import Foundation
import GRDB

public struct SessionGroup: Sendable, Equatable, Identifiable {
    public struct Node: Sendable, Equatable, Identifiable {
        public var id: String { session.id }
        public let session: Session
        public let children: [Node]

        fileprivate var updatedAt: TimeInterval {
            max(session.updatedAt, children.map(\.updatedAt).max() ?? 0)
        }

        public var sessions: [Session] { [session] + children.flatMap(\.sessions) }
    }

    public struct Delegated: Sendable, Equatable, Identifiable {
        public let id: String
        public let agent: String
        public let title: String
        public let depth: Int
        public let status: TaskStatus
        public let node: Node?
        public let updatedAt: TimeInterval
    }

    public var id: String { chainID ?? root.id }
    public let root: Node
    public let delegated: [Delegated]
    public let updatedAt: TimeInterval
    public let chainID: String?
    public let title: String
    public let chainStatus: ChainStatus?
    public let lastTaskFailed: Bool
    public let hasPendingPlan: Bool
    public var sessions: [Session] { root.sessions + delegated.compactMap(\.node).flatMap(\.sessions) }
}

extension SessionLibrary {
    public func sessionGroups() throws -> [String?: [SessionGroup]] {
        try store.pool.read { db in
            let sessions = try Row.fetchAll(db, sql: "SELECT * FROM visible_session ORDER BY updated_at DESC, id")
                .map(Session.init)
            let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
            let hidden = try Set(String.fetchAll(db, sql: "SELECT session_id FROM hidden_session"))
            var roots: [String: Row] = [:]
            var chains: [String: [ChainNode]] = [:]
            var members = Set<String>()
            for row in try Row.fetchAll(db, sql: Self.chainSummariesSQL + " ORDER BY c.rowid DESC") {
                guard let agent: String = row["root_agent"], let nativeID: String = row["root_session_id"] else { continue }
                let rootID = "\(agent):\(nativeID)"
                guard byID[rootID] != nil, roots[rootID] == nil else { continue }
                let id: String = row["id"]
                roots[rootID] = row
                let nodes = Self.groupNodes(tasks: try Self.chainTasks(db, id: id), plan: try Self.confirmedPlan(db, id: id))
                chains[rootID] = nodes
                members.formUnion(nodes.compactMap(\.sessionID))
            }

            var parents: [String: String] = [:]
            var children: [String: [Session]] = [:]
            for session in sessions where !members.contains(session.id) && roots[session.id] == nil {
                guard let parent = session.parentSessionID, byID[parent] != nil else { continue }
                var ancestor: String? = parent
                while let id = ancestor, id != session.id { ancestor = parents[id] }
                guard ancestor == nil else { continue }
                parents[session.id] = parent
                children[parent, default: []].append(session)
            }
            func node(_ session: Session) -> SessionGroup.Node {
                .init(session: session, children: children[session.id, default: []].map(node))
            }
            var groups: [SessionGroup] = []
            for session in sessions where parents[session.id] == nil && !members.contains(session.id) {
                let root = node(session)
                let chain = roots[session.id]
                let tasks = Dictionary(grouping: chains[session.id] ?? [], by: \.parentID)
                var delegated: [SessionGroup.Delegated] = []
                func appendTasks(parent: String?, depth: Int) {
                    for task in tasks[parent] ?? [] {
                        if let id = task.sessionID, hidden.contains(id) {
                            appendTasks(parent: task.id, depth: depth)
                            continue
                        }
                        let child = task.sessionID.flatMap { byID[$0] }.map(node)
                        let last = task.rounds[task.rounds.count - 1]
                        let time = (last.endedAt ?? last.startedAt ?? last.createdAt).timeIntervalSince1970
                        delegated.append(.init(id: task.id, agent: task.agent, title: child?.session.title ?? task.title,
                                               depth: depth, status: task.status, node: child,
                                               updatedAt: max(time, child?.updatedAt ?? 0)))
                        appendTasks(parent: task.id, depth: depth + 1)
                    }
                }
                appendTasks(parent: nil, depth: 1)
                let updated = max(root.updatedAt, delegated.map(\.updatedAt).max() ?? 0,
                                  (chain?["updated_at"] as Date?)?.timeIntervalSince1970 ?? 0)
                groups.append(SessionGroup(root: root, delegated: delegated, updatedAt: updated,
                                           chainID: chain?["id"], title: chain?["title"] ?? session.title,
                                           chainStatus: chain?["chain_status"],
                                           lastTaskFailed: (chain?["last_finished_status"] as TaskStatus?) == .failed,
                                           hasPendingPlan: chain?["has_pending_plan"] ?? false))
            }
            groups.sort { $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt }
            return Dictionary(grouping: groups) { $0.root.session.workspaceID }
        }
    }
}
