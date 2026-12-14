import Foundation
import GRDB
import Testing
@testable import MicodCore

private let implementation = PlanNode(key: "implementation", title: "实现", agent: "codex", brief: "完成修改")

@Test func plansUseConfiguredModeAndPreserveReviewedNodes() async throws {
    let home = TestHome()
    defer { home.remove() }
    var settings = MicodSettings.defaults
    settings.planMode = .auto
    try settings.save(environment: home.environment)
    let proposer = try Delegation(environment: home.environment)
    let reviewer = try Delegation(environment: home.environment)
    let auto = try await proposer.planPropose(title: "自动方案", goal: "完成工作", nodes: [implementation])
    #expect(auto.status == .confirmed)
    let automaticPlan = try await reviewer.plan(id: auto.planID)
    #expect(automaticPlan.decidedAt != nil)

    let review = try await proposer.planPropose(
        title: "人工审核", goal: "完成工作", nodes: [implementation], mode: .review, seconds: 1
    )
    #expect(review.status == .pending)
    #expect(review.chainID == auto.chainID)
    let pending = try await reviewer.pendingPlans()
    #expect(pending.map(\.id) == [review.planID])
    #expect(pending.first?.chainTitle == "人工审核")
    #expect(pending.first?.nodeCount == 1)
    #expect(pending.first?.createdAt != nil)
    var updated = implementation
    updated.agent = "opencode"
    updated.model = "provider/model"
    try await reviewer.decidePlan(id: review.planID, nodes: [updated], confirm: true)
    let reviewed = try await proposer.planWait(planID: review.planID, seconds: 0)
    #expect(reviewed.status == .confirmed)
    #expect(reviewed.nodes.first?.agent == "opencode")
    #expect(reviewed.nodes.first?.model == "provider/model")
    let plan = try await reviewer.plan(id: review.planID)
    #expect(plan.version == 2)
    #expect(plan.mode == .review)
    #expect(plan.title == "人工审核")

    let store = try TaskStore(home: home.url)
    let events = try await store.pool.read { db in
        try String.fetchAll(db, sql: "SELECT type FROM event WHERE chain_id = ? ORDER BY id", arguments: [auto.chainID])
    }
    #expect(events == ["plan_proposed", "plan_decided", "plan_proposed", "plan_decided"])
}

@Test func activeChainsKeepParentsAndResolvePlanNodeTitles() async throws {
    let home = TestHome()
    defer { home.remove() }
    let root = try Delegation(environment: home.environment)
    let plan = try await root.planPropose(title: "活跃链路", goal: "完成实现", nodes: [implementation], mode: .auto)
    let parentID = try await root.delegate(agent: "codex", prompt: "主任务", planNode: implementation.key)
    let child = try Delegation(environment: home.environment.merging(["MICOD_TASK_ID": parentID]) { _, value in value })
    let childID = try await child.delegate(agent: "opencode", prompt: "核对结果\n补充说明")
    let store = try TaskStore(home: home.url)
    try await store.pool.write { db in
        try db.execute(sql: "UPDATE task SET status = 'done' WHERE id = ?", arguments: [parentID])
    }
    let library = try SessionLibrary(environment: home.environment)
    let chains = try library.activeChains()
    #expect(chains.map(\.id) == [plan.chainID])
    let chain = try #require(chains.first)
    #expect(chain.nodes.map(\.node.id) == [parentID, childID])
    #expect(chain.nodes.map(\.node.status) == [.done, .queued])
    #expect(chain.nodes.map(\.node.title) == ["实现", "核对结果"])
    #expect(chain.nodes.map(\.depth) == [0, 1])
    try await store.pool.write { db in
        try db.execute(sql: "UPDATE task SET status = 'done' WHERE id = ?", arguments: [childID])
    }
    #expect(try library.activeChains().isEmpty)
}

@Test func newProposalSupersedesPendingAndRejectionReturnsNote() async throws {
    let home = TestHome()
    defer { home.remove() }
    let delegation = try Delegation(environment: home.environment)
    let first = try await delegation.planPropose(title: "第一版", goal: "初稿", nodes: [implementation], seconds: 0)
    let second = try await delegation.planPropose(title: "第二版", goal: "修订", nodes: [implementation], seconds: 0)
    let superseded = try await delegation.planWait(planID: first.planID, seconds: 0)
    #expect(first.status == .pending)
    #expect(superseded.status == .superseded)
    await #expect {
        try await delegation.decidePlan(id: first.planID, confirm: true)
    } throws: { $0.localizedDescription.contains("只能审核待确认") }
    try await delegation.decidePlan(id: second.planID, confirm: false, note: "请补验收标准")
    let rejected = try await delegation.planWait(planID: second.planID, seconds: 0)
    #expect(rejected.status == .rejected)
    #expect(rejected.userNote == "请补验收标准")
    #expect(rejected.nodes.first?.key == implementation.key)
}

@Test(arguments: ["empty", "duplicate", "agent", "dependency"])
func planRejectsInvalidNodes(_ kind: String) async throws {
    let home = TestHome()
    defer { home.remove() }
    let delegation = try Delegation(environment: home.environment)
    var invalid = implementation
    let nodes: [PlanNode]
    let expected: String
    switch kind {
    case "agent":
        invalid.agent = "unknown"
        nodes = [invalid]
        expected = "Agent 未登记"
    case "dependency":
        invalid.dependsOn = ["unknown"]
        nodes = [invalid]
        expected = "依赖未知节点"
    case "duplicate":
        nodes = [invalid, implementation]
        expected = "key 必须非空且唯一"
    default:
        invalid.key = ""
        nodes = [invalid]
        expected = "key 必须非空且唯一"
    }
    await #expect {
        try await delegation.planPropose(title: "无效方案", goal: "校验", nodes: nodes, mode: .auto)
    } throws: { $0.localizedDescription.contains(expected) }
}

@Test func confirmedPlanMarksDeviationAndResumePreservesIt() async throws {
    let home = TestHome()
    defer { home.remove() }
    let caller = try Delegation(environment: home.environment)
    let store = try TaskStore(home: home.url)
    let unplanned = try await caller.delegate(agent: "codex", prompt: "独立任务", planNode: "unknown")
    #expect(try store.task(unplanned).deviation == nil)

    let plan = try await caller.planPropose(title: "方案", goal: "实施", nodes: [implementation], mode: .auto)
    #expect(try store.task(unplanned).chainId == plan.chainID)
    let matching = try await caller.delegate(agent: "codex", prompt: "按方案", planNode: implementation.key)
    let reassigned = try await caller.delegate(agent: "opencode", prompt: "改派", planNode: implementation.key)
    let missing = try await caller.delegate(agent: "codex", prompt: "未知节点", planNode: "unknown")
    let offPlan = try await caller.delegate(agent: "codex", prompt: "方案外")
    #expect(try store.task(matching).deviation == nil)
    #expect(try store.task(reassigned).deviation == "reassigned")
    #expect(try store.task(missing).deviation == "off_plan")
    #expect(try store.task(offPlan).deviation == "off_plan")

    try store.write { db in
        try db.execute(sql: "UPDATE task SET status = 'done', child_session_id = 'session' WHERE id = ?",
                       arguments: [reassigned])
    }
    var newNode = implementation
    newNode.agent = "opencode"
    _ = try await caller.planPropose(title: "新方案", goal: "实施", nodes: [newNode], mode: .auto)
    let continued = try await caller.delegate(agent: "codex", prompt: "复查", planNode: "other", resumeTaskID: reassigned)
    let task = try store.task(continued)
    #expect(task.planNode == implementation.key)
    #expect(task.deviation == "reassigned")
    #expect(task.resumedFrom == reassigned)
    let afterReview = try await caller.delegate(agent: "opencode", prompt: "按新方案", planNode: implementation.key)
    #expect(try store.task(afterReview).deviation == nil)
}

@Test func chainsFollowWorkspaceChangesAndProposalsReuseNestedChain() async throws {
    let home = TestHome()
    defer { home.remove() }
    let library = try SessionLibrary(environment: home.environment)
    let workspace = try library.createWorkspace(name: "项目", roots: [home.url.path])
    let root = try Delegation(environment: home.environment, callerCWD: home.url.path)
    let id = try await root.delegate(agent: "codex", prompt: "任务")
    let store = try TaskStore(home: home.url)
    let chainID = try store.task(id).chainId
    func workspaceID() async throws -> String? {
        try await store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT workspace_id FROM chain WHERE id = ?", arguments: [chainID])
        }
    }
    #expect(try await workspaceID() == workspace.id)

    var environment = home.environment
    environment["MICOD_TASK_ID"] = id
    let child = try Delegation(environment: environment)
    let proposal = try await child.planPropose(title: "嵌套方案", goal: "实施", nodes: [implementation], mode: .auto)
    #expect(proposal.chainID == chainID)
    try library.updateWorkspace(id: workspace.id, roots: [])
    #expect(try await workspaceID() == nil)
    let replacement = try library.createWorkspace(name: "重新归类", roots: [home.url.path])
    #expect(try await workspaceID() == replacement.id)
    try library.deleteWorkspace(id: replacement.id)
    #expect(try await workspaceID() == nil)
}

@Test func delegationLoadsPermissionOverridesAndDepthFromSettings() async throws {
    let home = TestHome()
    defer { home.remove() }
    let delegation = try Delegation(environment: home.environment)
    var settings = MicodSettings.defaults
    settings.permissionMode = .auto
    settings.permissionOverrides = ["codex": .full]
    settings.maxDepth = 1
    try settings.save(environment: home.environment)
    let codex = try await delegation.delegate(agent: "codex", prompt: "权限覆盖", effort: "high")
    let claude = try await delegation.delegate(agent: "claude", prompt: "默认权限")
    let store = try TaskStore(home: home.url)
    #expect(try store.task(codex).permission == "full")
    #expect(try store.task(codex).effort == "high")
    #expect(try store.task(claude).permission == "auto")

    var environment = home.environment
    environment["MICOD_TASK_ID"] = codex
    let child = try Delegation(environment: environment)
    await #expect {
        try await child.delegate(agent: "opencode", prompt: "超出深度")
    } throws: { $0.localizedDescription == "委派深度最多为 1 层" }
}
