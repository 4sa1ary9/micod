import Foundation
import GRDB
import Testing
@testable import MicodCore

struct TestHome {
    let url = FileManager.default.temporaryDirectory.appending(path: "micod-tests-\(UUID())")
    var environment: [String: String] { ["MICOD_HOME": url.path] }
    func remove() { try? FileManager.default.removeItem(at: url) }
}

@Test func delegationEnforcesDepthAndSameAgentRules() async throws {
    let home = TestHome()
    defer { home.remove() }
    let root = try Delegation(environment: home.environment)
    let first = try await root.delegate(agent: "codex", prompt: "第一次委派", callerSessionID: "root-session")
    let child = try Delegation(environment: home.environment.merging([
        "MICOD_TASK_ID": first, "MICOD_AGENT": "opencode", "MICOD_DEPTH": "0",
    ], uniquingKeysWith: { _, value in value }))

    await #expect {
        try await child.delegate(agent: "codex", prompt: "同类")
    } throws: { $0.localizedDescription == "子 Agent 不能委派给同类 Agent codex" }

    let second = try await child.delegate(agent: "claude", prompt: "嵌套", callerSessionID: "child-session")
    let store = try TaskStore(home: home.url)
    let nested = try store.task(second)
    #expect(nested.parentTaskId == first)
    #expect(nested.parentSessionId == "child-session")
    #expect(nested.depth == 2)
    let grandchild = try Delegation(environment: home.environment.merging(
        ["MICOD_TASK_ID": second], uniquingKeysWith: { _, value in value }
    ))
    await #expect {
        try await grandchild.delegate(agent: "opencode", prompt: "超出深度")
    } throws: { $0.localizedDescription == "委派深度最多为 2 层" }
}

@Test func delegationRejectsUnavailableAgent() async throws {
    let home = TestHome()
    defer { home.remove() }
    let root = try Delegation(environment: home.environment)
    let available = await root.availableAgentIDs()
    #expect(available == ["claude", "codex", "opencode"])
    await #expect {
        try await root.delegate(agent: "agy", prompt: "无额度")
    } throws: { $0.localizedDescription == "Agent agy 不可用：当前无额度" }
}

@Test func delegationMatchesLatestChildSessionAndReusesRootChain() async throws {
    let home = TestHome()
    defer { home.remove() }
    let store = try TaskStore(home: home.url)
    let firstCaller = try Delegation(environment: home.environment, callerCWD: home.url.path)
    let first = try await firstCaller.delegate(
        agent: "codex", prompt: String(repeating: "文", count: 41), callerAgent: "claude", callerSessionID: "root"
    )
    let otherCaller = try Delegation(environment: home.environment, callerCWD: home.url.path)
    let latest = try await otherCaller.delegate(agent: "codex", prompt: "根会话后续", callerSessionID: "root")
    let firstTask = try store.task(first)
    let latestTask = try store.task(latest)
    #expect(firstTask.chainId == latestTask.chainId)
    #expect(latestTask.parentTaskId == nil)
    #expect(latestTask.parentSessionId == "root")
    let (title, rootAgent): (String?, String?) = try await store.pool.read { db in
        let chain = try Row.fetchOne(db, sql: "SELECT * FROM chain WHERE id = ?", arguments: [firstTask.chainId])
        return (chain?["title"], chain?["root_agent"])
    }
    #expect(title == String(repeating: "文", count: 40))
    #expect(rootAgent == "claude")

    let noSession = try await otherCaller.delegate(agent: "claude", prompt: "复用进程链路")
    let noSessionTask = try store.task(noSession)
    #expect(noSessionTask.chainId == latestTask.chainId)
    #expect(noSessionTask.parentSessionId == nil)
    try store.write { db in
        try db.execute(sql: "UPDATE task SET child_session_id = 'child' WHERE id IN (?, ?)",
                       arguments: [first, latest])
    }
    let childCaller = try Delegation(environment: home.environment)
    let nested = try await childCaller.delegate(agent: "opencode", prompt: "嵌套", callerSessionID: "child")
    let nestedTask = try store.task(nested)
    #expect(nestedTask.parentTaskId == latest)
    #expect(nestedTask.parentSessionId == "child")
    #expect(nestedTask.chainId == latestTask.chainId)
    #expect(nestedTask.depth == 2)
}
