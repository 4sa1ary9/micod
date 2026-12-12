import Foundation
import GRDB

public enum PlanStatus: String, Codable, Sendable {
    case pending, confirmed, rejected, superseded
}

public struct PlanNode: Codable, Sendable {
    public var key: String
    public var title: String
    public var agent: String
    public var model: String?
    public var dependsOn: [String]
    public var brief: String

    public init(key: String, title: String, agent: String, model: String? = nil, dependsOn: [String] = [], brief: String) {
        self.key = key
        self.title = title
        self.agent = agent
        self.model = model
        self.dependsOn = dependsOn
        self.brief = brief
    }

    private enum CodingKeys: String, CodingKey {
        case key, title, agent, model, dependsOn = "depends_on", brief
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        key = try values.decode(String.self, forKey: .key)
        title = try values.decode(String.self, forKey: .title)
        agent = try values.decode(String.self, forKey: .agent)
        model = try values.decodeIfPresent(String.self, forKey: .model)
        dependsOn = try values.decodeIfPresent([String].self, forKey: .dependsOn) ?? []
        brief = try values.decode(String.self, forKey: .brief)
    }

    static func decode(_ json: String) throws -> [Self] {
        try JSONDecoder().decode([Self].self, from: Data(json.utf8))
    }

    static func encode(_ nodes: [Self]) throws -> String {
        String(decoding: try JSONEncoder().encode(nodes), as: UTF8.self)
    }
}

public struct Plan: Identifiable, Sendable {
    public let id: String
    public let chainID: String
    public let version: Int
    public let title: String
    public let mode: PlanMode
    public let status: PlanStatus
    public let goal: String
    public let nodes: [PlanNode]
    public let userNote: String?
    public let createdAt: String
    public let decidedAt: String?

    static func require(_ db: Database, id: String) throws -> Self {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM plan WHERE id = ?", arguments: [id]) else {
            throw MicodError("方案不存在：\(id)")
        }
        guard let mode = PlanMode(rawValue: row["mode"]), let status = PlanStatus(rawValue: row["status"]) else {
            throw MicodError("方案 \(id) 的模式或状态无效")
        }
        return Self(id: id, chainID: row["chain_id"], version: row["version"], title: row["title"],
                    mode: mode, status: status, goal: row["goal"], nodes: try PlanNode.decode(row["nodes_json"]),
                    userNote: row["user_note"], createdAt: row["created_at"], decidedAt: row["decided_at"])
    }
}

public struct PlanResult: Encodable, Sendable {
    public let planID: String
    public let chainID: String
    public let status: PlanStatus
    public let nodes: [PlanNode]
    public let userNote: String?

    init(_ plan: Plan) {
        planID = plan.id
        chainID = plan.chainID
        status = plan.status
        nodes = plan.nodes
        userNote = plan.userNote
    }

    private enum CodingKeys: String, CodingKey {
        case planID = "plan_id", chainID = "chain_id", status, nodes, userNote = "user_note"
    }
}

public struct PendingPlan: Identifiable, Sendable {
    public let id: String
    public let chainID: String
    public let title: String
    public let chainTitle: String
    public let nodeCount: Int
    public let createdAt: Date
}
