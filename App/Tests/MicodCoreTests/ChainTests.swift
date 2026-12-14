import Foundation
import GRDB
import Testing
@testable import MicodCore

private func populateChains(_ store: TaskStore) throws {
    let confirmed = try PlanNode.encode([
        PlanNode(key: "build", title: "实现组件", agent: "claude", brief: "实现"),
        PlanNode(key: "review", title: "独立审核", agent: "opencode", brief: "核对"),
    ])
    try store.pool.write { db in
        try db.execute(sql: """
            INSERT INTO workspace (id, name, roots_json, git_remotes_json, created_at)
            VALUES ('w', '项目', '["/fixture/project"]', '[]', 0);
            INSERT INTO chain (id, workspace_id, title, root_session_id, root_agent, cwd, created_at, updated_at)
            VALUES ('c', 'w', '主链路', 'root-session', 'claude', '/fixture/project', '1970-01-01 00:00:01', '1970-01-01 00:00:09'),
                   ('peer', NULL, '并发链路', NULL, 'codex', '/fixture/project', '1970-01-01 00:00:01', '1970-01-01 00:00:10'),
                   ('empty', NULL, '尚未开始', NULL, NULL, '/fixture/project', '1970-01-01 00:00:01', '1970-01-01 00:00:01');
            INSERT INTO plan (id, chain_id, version, title, mode, status, goal, nodes_json)
            VALUES ('old', 'c', 1, '旧版', 'review', 'confirmed', '完成', '[]'),
                   ('current', 'c', 2, '当前方案', 'review', 'confirmed', '完成', ?),
                   ('pending', 'c', 3, '待审方案', 'review', 'pending', '完成', '[]');
            INSERT INTO task (id, chain_id, parent_task_id, parent_session_id, agent, permission, cwd, prompt, plan_node,
                              deviation, status, child_session_id, resumed_from, depth, created_at)
            VALUES ('first', 'c', NULL, 'root-session', 'codex', 'full', '/fixture/project', '实现。补充', 'build',
                    'reassigned', 'done', 'codex-session', NULL, 1, '1970-01-01 00:00:02'),
                   ('sibling', 'c', NULL, 'root-session', 'opencode', 'auto', '/fixture/project', '检查结果. More', NULL,
                    'off_plan', 'failed', 'open-session', NULL, 1, '1970-01-01 00:00:03'),
                   ('next', 'c', NULL, 'root-session', 'codex', 'full', '/fixture/project', '复核实现', 'build',
                    NULL, 'done', 'codex-session', 'first', 1, '1970-01-01 00:00:05'),
                   ('last', 'c', NULL, 'root-session', 'codex', 'full', '/fixture/project', '再次复核', 'build',
                    NULL, 'running', 'codex-session', 'next', 1, '1970-01-01 00:00:05'),
                   ('child', 'c', 'next', 'codex-session', 'opencode', 'auto', '/fixture/project', '核对边界
            补充说明', NULL, NULL, 'queued', NULL, NULL, 2, '1970-01-01 00:00:06'),
                   ('peer-first', 'peer', NULL, NULL, 'codex', 'full', '/fixture/project', '原始并发任务。详情', NULL,
                    NULL, 'done', 'peer-session', NULL, 1, '1970-01-01 00:00:01'),
                   ('peer-next', 'peer', NULL, NULL, 'codex', 'full', '/fixture/project', '继续并发任务', NULL,
                    NULL, 'done', 'peer-session', 'peer-first', 1, '1970-01-01 00:00:03');
            UPDATE task SET model = 'gpt', effort = 'high', pid = 123, process_group_id = 456,
                process_group_started_at = 987, result = '完成', started_at = '1970-01-01 00:00:02',
                ended_at = '1970-01-01 00:00:04' WHERE id = 'first';
            INSERT INTO event (chain_id, task_id, type, summary)
            VALUES ('c', 'sibling', 'concurrent_cwd', 'first'),
                   ('peer', 'peer-next', 'concurrent_cwd', 'first');
            """, arguments: [confirmed])
    }
}

@Test func chainDetailGroupsResumeRoundsAndFindsConcurrentPeers() throws {
    let home = TestHome()
    defer { home.remove() }
    let store = try TaskStore(home: home.url)
    try populateChains(store)
    let library = try SessionLibrary(environment: home.environment)
    let detail = try #require(try library.chainDetail(id: "c"))
    #expect(detail.summary.title == "主链路")
    #expect(detail.summary.taskCount == 5)
    #expect(detail.summary.createdAt == Date(timeIntervalSince1970: 1))
    #expect(detail.summary.updatedAt == Date(timeIntervalSince1970: 9))
    #expect(detail.rootSessionID == "root-session")
    #expect(detail.rootAgent == "claude")
    #expect(detail.cwd == "/fixture/project")
    #expect(detail.nodes.map(\.id) == ["first", "sibling", "child"])
    let first = try #require(detail.nodes.first)
    #expect(first.rounds.map(\.id) == ["first", "next", "last"])
    #expect(first.status == .running)
    #expect(first.title == "实现组件")
    #expect(first.deviation == .reassigned(plannedAgent: "claude"))
    #expect(detail.nodes.first { $0.id == "sibling" }?.deviation == .offPlan)
    #expect(detail.nodes.first { $0.id == "sibling" }?.title == "检查结果")
    #expect(detail.nodes.last?.parentID == "first")
    #expect(detail.nodes.last?.title == "核对边界")
    #expect(detail.placeholders.map(\.key) == ["review"])
    #expect(detail.pendingPlanID == "pending")
    #expect(detail.concurrency.map(\.taskID) == ["sibling", "peer-next"])
    #expect(detail.concurrency.map(\.otherTaskID) == ["first", "first"])
    #expect(detail.taskNodeTitles["peer-next"] == "原始并发任务")
    let task = try #require(detail.tasks.first)
    #expect(task.createdAt == Date(timeIntervalSince1970: 2))
    #expect(task.startedAt == Date(timeIntervalSince1970: 2))
    #expect(task.endedAt == Date(timeIntervalSince1970: 4))
    #expect(task.pid == 123)
    #expect(task.processGroupId == 456)
    #expect(task.processGroupStartedAt == 987)
    #expect(task.effort == "high")
    #expect(task.result == "完成")
}

@Test func chainSummaryPrioritizesCurrentActivityAndLatestCompletion() throws {
    let home = TestHome()
    defer { home.remove() }
    let store = try TaskStore(home: home.url)
    try populateChains(store)
    let library = try SessionLibrary(environment: home.environment)
    #expect(try library.chains().map(\.id) == ["peer", "c", "empty"])
    #expect(try library.chains(unassignedOnly: true).map(\.status) == [.done, .idle])

    func status() throws -> ChainStatus? { try library.chains(workspaceID: "w").first?.status }
    #expect(try status() == .running)
    try store.pool.write { db in
        try db.execute(sql: "UPDATE task SET status = 'done', ended_at = '1970-01-01 00:00:07' WHERE id = 'last'")
    }
    #expect(try status() == .queued)
    try store.pool.write { db in
        try db.execute(sql: "UPDATE task SET status = 'canceled', ended_at = '1970-01-01 00:00:08' WHERE id = 'child'")
    }
    #expect(try status() == .pending)
    try store.pool.write { db in
        try db.execute(sql: "UPDATE plan SET status = 'rejected' WHERE id = 'pending'")
    }
    #expect(try status() == .canceled)
    try store.pool.write { db in
        try db.execute(sql: "UPDATE task SET ended_at = '1970-01-01 00:00:09' WHERE id = 'sibling'")
    }
    #expect(try status() == .failed)
    try store.pool.write { db in
        try db.execute(sql: "UPDATE task SET ended_at = '1970-01-01 00:00:10' WHERE id = 'next'")
    }
    #expect(try status() == .done)
}

@Test func sessionChainsFindRootsAndLatestChildRoundsByAgent() throws {
    let home = TestHome()
    defer { home.remove() }
    let store = try TaskStore(home: home.url)
    try populateChains(store)
    let library = try SessionLibrary(environment: home.environment)
    let matches = try library.sessionChains(sessionIDs: [
        "claude:root-session", "codex:codex-session", "opencode:open-session", "codex:peer-session",
        "codex:root-session", "claude:codex-session", "codex:codex-session",
    ])
    #expect(matches.count == 4)
    #expect(matches["claude:root-session"]?.chainID == "c")
    #expect(matches["claude:root-session"]?.title == "主链路")
    #expect(matches["claude:root-session"]?.taskID == nil)
    #expect(matches["codex:codex-session"]?.taskID == "last")
    #expect(matches["opencode:open-session"]?.taskID == "sibling")
    #expect(matches["codex:peer-session"]?.chainID == "peer")
    #expect(matches["codex:peer-session"]?.title == "并发链路")
}

@Test func sessionGroupsSeparateNativeAndDelegatedChildrenUnderTheRootWorkspace() throws {
    let home = TestHome()
    defer { home.remove() }
    let store = try TaskStore(home: home.url)
    try populateChains(store)
    try store.pool.write { db in
        try db.execute(sql: """
            INSERT INTO workspace (id, name, roots_json, git_remotes_json, created_at)
            VALUES ('other', '另一个项目', '[]', '[]', 0);
            UPDATE task SET child_session_id = NULL WHERE id = 'last';
            UPDATE task SET status = 'failed', child_session_id = 'nested',
                            ended_at = '1970-01-01 00:00:08' WHERE id = 'child';
            INSERT INTO session (id, agent, native_id, workspace_id, cwd, title, started_at, updated_at,
                                 origin, parent_session_id, source_path, message_count)
            VALUES ('claude:root-session', 'claude', 'root-session', 'w', '', '根会话', 1, 2, 'indexed', NULL, '', 0),
                   ('claude:native', 'claude', 'native', 'other', '', '原生子会话', 1, 3, 'indexed', 'claude:root-session', '', 0),
                   ('codex:codex-session', 'codex', 'codex-session', 'other', '', '续接会话', 1, 6, 'launched', NULL, '', 0),
                   ('opencode:nested', 'opencode', 'nested', NULL, '', '二层委派', 1, 9, 'launched', 'codex:codex-session', '', 0),
                   ('opencode:open-session', 'opencode', 'open-session', 'w', '', '另一项任务', 1, 5, 'launched', NULL, '', 0),
                   ('codex:standalone', 'codex', 'standalone', 'other', '', '普通会话', 1, 4, 'indexed', NULL, '', 0);
            """)
    }
    let library = try SessionLibrary(environment: home.environment)
    let groups = try library.sessionGroups()
    #expect(groups["w"]?.map(\.id) == ["c"])
    #expect(groups["other"]?.map(\.id) == ["codex:standalone"])
    #expect(groups[nil] == nil)
    let group = try #require(groups["w"]?.first)
    #expect(group.updatedAt == 9)
    #expect(group.chainStatus == .running)
    #expect(group.lastTaskFailed)
    #expect(group.hasPendingPlan)
    #expect(group.root.id == "claude:root-session")
    #expect(group.root.children.map(\.id) == ["claude:native"])
    #expect(group.delegated.map { $0.node?.id } == ["codex:codex-session", "opencode:nested", "opencode:open-session"])
    #expect(group.delegated.map(\.depth) == [1, 2, 1])
    #expect(group.delegated.map(\.status) == [.running, .failed, .failed])
    try library.setHidden(true, id: "codex:codex-session")
    try library.setHidden(true, id: "claude:native")
    let filtered = try #require(try library.sessionGroups()["w"]?.first)
    #expect(filtered.root.children.isEmpty)
    #expect(filtered.delegated.map { $0.node?.id } == ["opencode:nested", "opencode:open-session"])
    try store.pool.write { db in
        try db.execute(sql: "UPDATE task SET child_session_id = NULL, status = 'queued' WHERE id = 'child'")
    }
    let pending = try #require(try library.sessionGroups()["w"]?.first?.delegated.first)
    #expect(pending.node == nil)
    #expect(pending.status == .queued)
}

@Test func manualLinksJoinAndLeaveChainsWithoutCreatingTasks() throws {
    let home = TestHome()
    defer { home.remove() }
    let store = try TaskStore(home: home.url)
    try populateChains(store)
    try store.pool.write { db in
        try db.execute(sql: """
            INSERT INTO session (id, agent, native_id, cwd, title, started_at, updated_at, origin, source_path, message_count)
            VALUES ('claude:root-session', 'claude', 'root-session', '', '主会话', 1, 9, 'indexed', '', 0),
                   ('codex:a', 'codex', 'a', '', '实现', 0, 4, 'indexed', '', 0),
                   ('codex:b', 'codex', 'b', '', '检查', 3, 5, 'indexed', '', 0)
            """)
    }
    let library = try SessionLibrary(environment: home.environment)
    let root = try #require(try library.session(id: "claude:root-session"))
    let a = try #require(try library.session(id: "codex:a"))
    try library.linkSession("codex:b", to: a)
    let id = try #require(try library.sessionChains(sessionIDs: [a.id])[a.id]?.chainID)
    #expect(try library.chainDetail(id: id)?.tasks.isEmpty == true)
    try library.unlinkSession("codex:b")
    #expect(try library.chainDetail(id: id) == nil)

    try library.linkSession(a.id, to: root)
    #expect(try library.sessionChains(sessionIDs: [a.id])[a.id]?.chainID == "c")
    let groups = try library.sessionGroups()[nil] ?? []
    #expect(!groups.contains { $0.root.id == a.id })
    #expect(groups.first { $0.id == "c" }?.delegated.last?.node?.id == a.id)
    let chain = try #require(try library.chainDetail(id: "c"))
    #expect(chain.nodes.last?.linkedSession == a)
    #expect(chain.tasks.count == 5)
    try library.unlinkSession(a.id)
    #expect(try library.chainDetail(id: "c")?.tasks.count == 5)
    #expect(try library.sessionGroups()[nil]?.contains { $0.root.id == a.id } == true)
}

@Test func excludedSessionsDoNotDetermineChainStatus() throws {
    let home = TestHome()
    defer { home.remove() }
    let store = try TaskStore(home: home.url)
    try populateChains(store)
    let library = try SessionLibrary(environment: home.environment)
    try library.setHidden(true, id: "codex:codex-session")
    #expect(try library.chainDetail(id: "c")?.summary.status == .queued)
    try store.pool.write { db in
        try db.execute(sql: """
            UPDATE task SET status = 'canceled' WHERE chain_id = 'peer';
            INSERT INTO session(id, agent, native_id, cwd, title, started_at, updated_at, origin, source_path, message_count, archived)
            VALUES ('codex:peer-session', 'codex', 'peer-session', '', '已归档', 1, 2, 'launched', '', 0, 1)
            """)
    }
    let summary = try #require(try library.chainDetail(id: "peer")?.summary)
    #expect(summary.status == .idle)
    #expect(summary.taskCount == 0)
}
