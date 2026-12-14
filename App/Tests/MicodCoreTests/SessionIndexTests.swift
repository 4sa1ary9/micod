import Foundation
import GRDB
import Testing
@testable import MicodCore

private struct FixtureIndex {
    static let claudeID = "claude:56d43690-efe6-46b0-8be4-81fc3cfd9a9b"
    static let codexID = "codex:01a265fc-8155-7363-b7f0-a548dd199c0f"
    static let openCodeID = "opencode:ses_d9a031e7bffez5t30jJbQANq9L"
    static let agyID = "agy:0b4e6c1a-7f2d-4c55-9a1e-3d2f8b6a9c01"
    static let cwd = "/tmp/micod-fixture/proj"

    let library: SessionLibrary
    let indexer: SessionIndexer

    init(_ home: TestHome) throws {
        let fixtures = try #require(Bundle.module.url(forResource: "Fixtures/stores", withExtension: nil))
        let copy = home.url.appending(path: "stores")
        let library = try SessionLibrary(environment: home.environment)
        try FileManager.default.copyItem(at: fixtures, to: copy)
        let sources = SessionSources(
            claudeProjects: copy.appending(path: "claude/projects"),
            claudeDesktop: copy.appending(path: "claude/desktop"),
            codexState: copy.appending(path: "codex/state_5.sqlite"),
            codexSessions: copy.appending(path: "codex/sessions"),
            openCode: copy.appending(path: "opencode/opencode.db"),
            antigravityDesktop: copy.appending(path: "antigravity/desktop.db"),
            antigravityCLI: copy.appending(path: "antigravity/cli.db")
        )
        for (script, database) in [
            ("codex/state.sql", sources.codexState), ("opencode/opencode.sql", sources.openCode),
            ("antigravity/antigravity.sql", sources.antigravityDesktop),
            ("antigravity/antigravity-cli.sql", sources.antigravityCLI),
        ] {
            let sql = try String(contentsOf: copy.appending(path: script), encoding: .utf8)
                .replacingOccurrences(of: "{CODEX_HOME}", with: copy.appending(path: "codex").path)
            try DatabaseQueue(path: database.path).write { try $0.execute(sql: sql) }
        }
        self.library = library
        indexer = SessionIndexer(library: library, sources: sources)
    }

    func sync() throws -> [SessionIndexSummary] {
        let summaries = try indexer.sync()
        #expect(summaries.map(\.status.storageError) == [nil, nil, nil, nil])
        #expect(summaries.map(\.status.failureCount) == [0, 0, 0, 0])
        return summaries
    }

    func messageTypes(_ sessionID: String) throws -> [String] {
        try library.messages(sessionID: sessionID).map { "\($0.role.rawValue)/\($0.kind.rawValue)" }
    }
}

@Test func skipsCompactSummariesAndKeepsPastedText() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    _ = try fixture.sync()
    let session = try #require(try fixture.library.session(id: FixtureIndex.claudeID))
    let file = try FileHandle(forWritingTo: URL(fileURLWithPath: session.sourcePath))
    try file.seekToEnd()
    let rows = #"""

    {"type":"user","message":{"content":"<command-message>check</command-message>\n<command-name>/check</command-name>\n<command-args>检查 @a.swift</command-args>"}}
    {"type":"user","isMeta":true,"message":{"content":"Base directory for this skill: /fixture"}}
    {"type":"user","isCompactSummary":true,"message":{"content":"This session is being continued from a previous conversation..."}}
    {"type":"user","message":{"content":"检查\n\n<pasted_content id=\"bde6\">\n第一行\n第二行\n</pasted_content id=\"bde6\">\n\n保留文中的 </pasted_content id=\"bde6\">"}}
    """#
    try file.write(contentsOf: Data((rows + "\n").utf8))
    try file.close()
    _ = try fixture.sync()
    let messages = try fixture.library.messages(sessionID: session.id)
    #expect(messages.count == session.messageCount + 2)
    #expect(messages.dropLast().last?.text == "/check 检查 @a.swift")
    #expect(messages.last?.text == "检查\n\n第一行\n第二行\n\n保留文中的 </pasted_content id=\"bde6\">")
}

@Test func indexesClaudeMainAndSidechain() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    let summary = try fixture.sync()
    #expect(summary[0].status.sessionCount == 2)
    let library = fixture.library
    let main = try #require(try library.session(id: FixtureIndex.claudeID))
    #expect(main.nativeID == "56d43690-efe6-46b0-8be4-81fc3cfd9a9b")
    #expect(main.cwd == FixtureIndex.cwd)
    #expect(main.title == "Codex 列目录验收")
    #expect(main.startedAt == 1_797_044_044.025)
    #expect(main.updatedAt == 1_797_044_105.0)
    #expect(main.parentSessionID == nil)
    let children = try library.childSessions(of: main.id)
    #expect(try library.sessionGroups()[main.workspaceID]?.first { $0.id == main.id }?.root.children.count == 1)
    #expect(children.map(\.nativeID) == ["56d43690-efe6-46b0-8be4-81fc3cfd9a9b/a5c1e0f7b2d94e8a1"])
    let child = try #require(children.first)
    #expect(child.title == "统计 Python 文件")
    #expect(child.parentSessionID == main.id)
    #expect(try fixture.messageTypes(main.id) == [
        "user/text", "assistant/tool_call", "assistant/tool_call", "tool/tool_result",
        "assistant/tool_call", "tool/tool_result", "assistant/text", "user/text",
        "assistant/thinking", "assistant/tool_call", "tool/tool_result", "tool/tool_result", "assistant/text",
    ])
    #expect(try fixture.messageTypes(child.id) == ["user/text", "assistant/text"])
    let messages = try library.messages(sessionID: main.id)
    #expect(main.messageCount == messages.count)
    #expect(messages.first?.text == "让 Codex 列出当前目录的文件\n")
    #expect(messages.filter { $0.role == .user }.map(\.text) == ["让 Codex 列出当前目录的文件\n", "再看看 src 目录里有什么"])
    #expect(messages.contains { $0.text == "Bash ls src" })
    #expect(messages[7].forkAfterID == "066e7e6e-6b2c-4787-a855-0b3c7bf880aa")
    #expect(messages[7].checkpointID == nil)
    let file = try FileHandle(forWritingTo: URL(fileURLWithPath: main.sourcePath))
    try file.seekToEnd()
    try file.write(contentsOf: Data(#"{"type":"file-history-snapshot","messageId":"f0000000-0000-4000-8000-000000000004"}"#.utf8))
    try file.close()
    _ = try fixture.sync()
    let indexed = try library.messages(sessionID: main.id)
    #expect(indexed[7].checkpointID == "f0000000-0000-4000-8000-000000000004")
    #expect(indexed[0].checkpointID == nil)
}

@Test func indexesCodexMetadataAndFiltersRollout() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    let summary = try fixture.sync()
    #expect(summary[1].status.sessionCount == 2)
    let main = try #require(try fixture.library.session(id: FixtureIndex.codexID))
    #expect(main.nativeID == "01a265fc-8155-7363-b7f0-a548dd199c0f")
    #expect(main.title == "Run ls in the current directory and tell me the file names.")
    #expect(main.cwd == FixtureIndex.cwd)
    #expect(main.startedAt == 1_797_007_376.726)
    #expect(main.updatedAt == 1_797_007_390.1)
    let children = try fixture.library.childSessions(of: main.id)
    let child = try #require(children.first)
    #expect(children.count == 1)
    #expect(child.nativeID == "01a265fd-0000-7000-8000-00000000f1c0")
    #expect(child.title == "计数子任务")
    #expect(child.parentSessionID == main.id)
    #expect(child.messageCount == 0)
    #expect(try fixture.library.messages(sessionID: child.id).isEmpty)
    #expect(try fixture.messageTypes(main.id) == [
        "user/text", "assistant/text", "assistant/tool_call", "tool/tool_result", "assistant/text",
        "user/text", "assistant/thinking", "assistant/tool_call", "tool/tool_result", "assistant/text",
    ])
    let messages = try fixture.library.messages(sessionID: main.id)
    #expect(messages.filter { $0.role == .user }.map(\.text) == [
        "Run ls in the current directory and tell me the file names.\n", "统计一下 a.txt 的行数",
    ])
    #expect(messages.first?.ts == 1_797_007_380.286)
    #expect(messages.first?.forkAfterID == nil)
    #expect(messages[5].forkAfterID == "01a265fc-8164-7962-a21e-d82e69948076")
    #expect(messages.contains { $0.text == "exec_command wc -l a.txt" })
}

@Test func indexesOpenCodeInMessageAndPartOrder() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    let summary = try fixture.sync()
    #expect(summary[2].status.sessionCount == 2)
    let main = try #require(try fixture.library.session(id: FixtureIndex.openCodeID))
    #expect(main.nativeID == "ses_d9a031e7bffez5t30jJbQANq9L")
    #expect(main.cwd == FixtureIndex.cwd)
    #expect(main.title == "Listing current directory files")
    let children = try fixture.library.childSessions(of: main.id)
    #expect(children.map(\.nativeID) == ["ses_fixturechild0000000000001"])
    #expect(children.first?.parentSessionID == main.id)
    #expect(try fixture.messageTypes(main.id) == [
        "user/text", "assistant/tool_call", "tool/tool_result", "assistant/text", "assistant/thinking",
    ])
    let messages = try fixture.library.messages(sessionID: main.id)
    #expect(messages[1].text == "shell ls")
    #expect(messages[2].text == "a.txt\n")
    #expect(messages[0].ts == 1_797_007_401.497)
    #expect(messages[2].ts == 1_797_007_402.598)
    try DatabaseQueue(path: fixture.indexer.sources.openCode.path).write { db in
        try db.execute(sql: "UPDATE session_v2 SET title = NULL WHERE id = ?", arguments: [main.nativeID])
    }
    #expect(try fixture.sync()[2].updatedCount == 1)
    #expect(try fixture.library.session(id: main.id)?.title == "（无标题）")
    #expect(try fixture.library.messages(sessionID: main.id).count == messages.count)
}

@Test func indexesAntigravityMetadataFromBothDatabases() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    let desktop = fixture.indexer.sources.antigravityDesktop
    try DatabaseQueue(path: desktop.path).writeWithoutTransaction { db in
        try db.execute(sql: "PRAGMA journal_mode = WAL")
    }
    let summary = try fixture.sync()
    #expect(summary[3].status.sessionCount == 3)
    let library = fixture.library
    let main = try #require(try library.session(id: FixtureIndex.agyID))
    #expect(main.nativeID == "0b4e6c1a-7f2d-4c55-9a1e-3d2f8b6a9c01")
    #expect(main.title == "整理项目目录")
    #expect(main.cwd == FixtureIndex.cwd)
    #expect(main.startedAt == 1_796_890_350.123456)
    #expect(main.startedAt == main.updatedAt)
    #expect(main.messageCount == 0)
    #expect(try library.messages(sessionID: main.id).isEmpty)
    let children = try library.childSessions(of: main.id)
    #expect(children.map(\.nativeID) == ["5d1f2e3a-0000-4000-8000-00000000c0de"])
    #expect(children.first?.title == "检查子目录")
    #expect(children.first?.cwd == FixtureIndex.cwd + "/src")
    let cli = try #require(try library.session(id: "agy:09f49594-fff6-443a-8db2-c5d053aa0411"))
    #expect(cli.title == "hi")
    #expect(cli.cwd.isEmpty)
    #expect(cli.messageCount == 0)
    #expect(!FileManager.default.fileExists(atPath: desktop.path + "-wal"))
    #expect(!FileManager.default.fileExists(atPath: desktop.path + "-shm"))
    try DatabaseQueue(path: fixture.indexer.sources.antigravityCLI.path).write { db in
        try db.execute(sql: "UPDATE conversation_summaries SET workspace_uris = ''")
    }
    #expect(try fixture.sync()[3].status.sessionCount == 3)
    #expect(try library.session(id: cli.id)?.cwd.isEmpty == true)
}

@Test func sessionIndexUpdatesOneFileAndPrunesRemovedSources() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    #expect(try fixture.sync().map(\.updatedCount) == [2, 2, 2, 3])
    #expect(try fixture.sync().map(\.updatedCount) == [0, 0, 0, 0])
    let main = try #require(try fixture.library.session(id: FixtureIndex.claudeID))
    let url = URL(fileURLWithPath: main.sourcePath)
    do {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: Data("""
            {"type":"user","timestamp":"2026-12-12T03:00:00.000Z","message":{"content":"新增会话内容"}}

            """.utf8))
    }
    #expect(try fixture.sync().map(\.updatedCount) == [1, 0, 0, 0])
    #expect(try fixture.library.messages(sessionID: main.id).last?.text == "新增会话内容")
    #expect(try fixture.library.search("新增会话").map(\.sessionID) == [main.id])
    #expect(try fixture.indexer.sync(full: true).map(\.updatedCount) == [2, 2, 2, 3])

    let codex = try #require(try fixture.library.session(id: FixtureIndex.codexID))
    try FileManager.default.removeItem(atPath: codex.sourcePath)
    try FileManager.default.removeItem(at: url)
    try DatabaseQueue(path: fixture.indexer.sources.openCode.path).write { db in
        try db.execute(sql: "DELETE FROM session_v2 WHERE id = ?", arguments: ["ses_fixturechild0000000000001"])
    }
    let after = try fixture.sync()
    #expect(after.map(\.status.sessionCount) == [1, 2, 1, 3])
    #expect(after.map(\.updatedCount) == [0, 1, 0, 0])
    #expect(try fixture.library.session(id: main.id) == nil)
    #expect(try fixture.library.search("新增会话").isEmpty)
    #expect(try fixture.library.session(id: codex.id)?.messageCount == 0)
    #expect(try fixture.library.messages(sessionID: codex.id).isEmpty)
}

@Test func workspaceMatchingUsesPathComponentsAndNormalizesRemotes() {
    let workspaces = [
        Workspace(id: "broad", name: "broad", roots: ["/a"], gitRemotes: [], createdAt: 0),
        Workspace(id: "deep", name: "deep", roots: ["/a/b/"], gitRemotes: [], createdAt: 0),
    ]
    var matcher = WorkspaceMatcher(workspaces)
    #expect(matcher.workspaceID(for: "/a/b") == "deep")
    #expect(matcher.workspaceID(for: "/a/b/c") == "deep")
    #expect(matcher.workspaceID(for: "/a/bc") == "broad")
    #expect(matcher.workspaceID(for: "/ab/c") == nil)
    for remote in ["HTTPS://User@GitHub.COM/Owner/Repo.git/", "git@GitHub.COM:Owner/Repo.git",
                   "ssh://git@GitHub.COM/Owner/Repo", "GitHub.COM/Owner/Repo"] {
        #expect(WorkspaceMatcher.normalizedRemote(remote) == "github.com/Owner/Repo")
    }
}

@Test func searchesChineseWithHighlightsAndWorkspaceFilters() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    _ = try fixture.sync()
    let library = fixture.library
    let space = try library.createWorkspace(name: "fixture", roots: [FixtureIndex.cwd])
    let other = try library.createWorkspace(name: "other", roots: ["/unrelated"])
    let groups = try library.sessionGroups()
    #expect(groups[space.id]?.count == 4)
    #expect(groups[nil]?.map(\.root.session.cwd) == [""])
    let main = FixtureIndex.claudeID
    let long = try library.search("当前目录", workspaceID: space.id, agent: "claude")
    #expect(!long.isEmpty)
    #expect(long.allSatisfy { $0.sessionID == main && $0.snippet.contains("\u{1}当前目录\u{2}") })
    let short = try library.search("目录", workspaceID: space.id, agent: "claude")
    #expect(short.filter { $0.sessionID == main }.count == 3)
    #expect(short.allSatisfy { $0.snippet.contains("\u{1}目录\u{2}") })
    #expect(short.map(\.ts) == short.map(\.ts).sorted(by: >))
    #expect(try library.search("当前目录", workspaceID: other.id).isEmpty)
    #expect(try library.search("目录", workspaceID: other.id).isEmpty)
    let moved = try library.updateWorkspace(id: space.id, name: "moved", roots: [FixtureIndex.cwd + "/src"])
    #expect(moved.name == "moved")
    #expect(try library.session(id: main)?.workspaceID == nil)
    try library.deleteWorkspace(id: moved.id)
    #expect(try library.workspaces().map(\.id) == [other.id])
    #expect(try library.suggestedRoots().isEmpty)
}

@Test func isolatesSourceSchemaAndSessionParseErrors() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    _ = try fixture.sync()
    let session = try #require(try fixture.library.session(id: FixtureIndex.claudeID))
    try Data("{\"type\":\"user\",\"message\":".utf8).write(to: URL(fileURLWithPath: session.sourcePath))
    try DatabaseQueue(path: fixture.indexer.sources.antigravityDesktop.path).write { db in
        try db.execute(sql: "ALTER TABLE conversation_summaries RENAME COLUMN workspace_uris TO renamed")
    }
    try FileManager.default.removeItem(at: fixture.indexer.sources.antigravityCLI)
    let summaries = try fixture.indexer.sync()
    #expect(summaries.map(\.status.failureCount) == [1, 0, 0, 0])
    #expect(summaries.map(\.status.sessionCount) == [2, 2, 2, 2])
    #expect(summaries.map(\.status.storageError) == [nil, nil, nil, "该 Agent 的存储格式已变化"])
    #expect(try fixture.library.messages(sessionID: session.id).count == session.messageCount)
    #expect(try fixture.library.indexStatus().first { $0.agent == "agy" }?.storageError == "该 Agent 的存储格式已变化")
}

@Test func hiddenSessionSurvivesReindexAndCanBeRestored() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    _ = try fixture.sync()
    let library = fixture.library
    let id = FixtureIndex.claudeID
    try library.setHidden(true, id: id)
    try fixture.indexer.sync(full: true)
    #expect(try library.hiddenSessions().map(\.id) == [id])
    #expect(try !library.search("列出当前").contains { $0.sessionID == id })
    #expect(try !library.search("列出").contains { $0.sessionID == id })
    try library.setHidden(false, id: id)
    #expect(try library.search("列出当前").contains { $0.sessionID == id })
}

@Test func indexesTitleSourcesAndSkipsNamingDirectory() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    let library = fixture.library
    _ = try fixture.sync()
    #expect(try library.session(id: FixtureIndex.claudeID)?.titleSource == "native")
    #expect(try library.session(id: FixtureIndex.codexID)?.titleSource == "fallback")
    #expect(try library.childSessions(of: FixtureIndex.codexID).first?.titleSource == "native")
    #expect(try library.session(id: FixtureIndex.openCodeID)?.titleSource == "native")
    let directory = library.store.namingDirectory.path
    try DatabaseQueue(path: fixture.indexer.sources.openCode.path).write { db in
        try db.execute(sql: "UPDATE session_v2 SET directory = ?", arguments: [directory])
    }
    try DatabaseQueue(path: fixture.indexer.sources.codexState.path).write { db in
        try db.execute(sql: "UPDATE threads SET cwd = ?", arguments: [directory + "/nested"])
    }
    _ = try fixture.sync()
    #expect(try library.session(id: FixtureIndex.openCodeID) == nil)
    #expect(try library.session(id: FixtureIndex.codexID) == nil)
    #expect(try library.session(id: FixtureIndex.claudeID) != nil)
}

@Test func nativeArchivesHideAndRestoreWholeFamiliesWithoutChangingMicodRemoval() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    let sources = fixture.indexer.sources
    let library = fixture.library
    _ = try fixture.sync()
    let roots = [FixtureIndex.claudeID, FixtureIndex.codexID, FixtureIndex.openCodeID]
    let children = try roots.map { id in try #require(try library.childSessions(of: id).first).id }
    let directory = sources.claudeDesktop.appending(path: "account/org")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let metadata = directory.appending(path: "local_1.json")
    func archive(_ enabled: Bool) throws {
        let json = #"{"isArchived":\#(enabled),"cliSessionId":"new","priorCliSessionIds":["56d43690-efe6-46b0-8be4-81fc3cfd9a9b"]}"#
        try Data(json.utf8).write(to: metadata)
        try DatabaseQueue(path: sources.codexState.path).write { db in
            try db.execute(sql: "UPDATE threads SET archived = ? WHERE source = 'exec'", arguments: [enabled])
        }
        try DatabaseQueue(path: sources.openCode.path).write { db in
            try db.execute(sql: "UPDATE session_v2 SET time_archived = ? WHERE parent_id IS NULL",
                           arguments: [enabled ? 123 : nil])
        }
        _ = try fixture.sync()
    }
    try archive(true)
    for id in roots + children { #expect(try library.session(id: id) == nil) }
    #expect(try library.search("Python").isEmpty)
    #expect(try library.hiddenSessions().isEmpty)
    try library.setHidden(true, id: roots[0])
    try archive(false)
    #expect(try library.session(id: children[0]) == nil)
    try library.setHidden(false, id: roots[0])
    for id in roots + children { #expect(try library.session(id: id) != nil) }
    #expect(try library.search("Python").contains { $0.sessionID == children[0] })
}

@Test func attachedThreadsNestUnderVisibleParentsOnly() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    let db = try DatabaseQueue(path: fixture.indexer.sources.codexState.path)
    try db.write { db in
        try db.execute(sql: """
            INSERT INTO threads(id, rollout_path, created_at, updated_at, source, cwd, title, attached_thread_parent_id)
            VALUES ('side', '', 10, 15, '{"custom":"chatgpt"}', '', 'side', '01a265fd-0000-7000-8000-00000000f1c0')
            """)
    }
    _ = try fixture.sync()
    let library = fixture.library
    let root = FixtureIndex.codexID
    let group = try #require(try library.sessionGroups()[nil]?.first { $0.id == root })
    let child = try #require(group.root.children.first)
    #expect(group.subagentRows(expanded: [])[root]?.count == 1)
    #expect(group.subagentRows(expanded: [root])[root]?.map(\.id) == [root, child.id])
    #expect(group.subagentRows(expanded: [root, child.id])[root]?.map(\.depth) == [0, 1, 2])
    try library.setHidden(true, id: root)
    #expect(try library.session(id: "codex:side") == nil)
    try library.setHidden(false, id: root)
    try db.write { try $0.execute(sql: "DELETE FROM threads WHERE source = 'exec'") }
    _ = try fixture.sync()
    #expect(try library.sessionGroups().values.joined().allSatisfy { $0.root.session.agent != "codex" })
    #expect(try library.session(id: "codex:side") == nil)
}

@Test func codexKeepsImagesAndForkPointInOneUserMessage() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    _ = try fixture.sync()
    let session = try #require(try fixture.library.session(id: FixtureIndex.codexID))
    let file = try FileHandle(forWritingTo: URL(fileURLWithPath: session.sourcePath))
    try file.seekToEnd()
    let row = #"""
    {"timestamp":"2026-12-11T16:43:15.000Z","type":"response_item","payload":{"type":"message","role":"user","internal_chat_message_metadata_passthrough":{"content_item_kinds":["user.text","user.image","user.text","user.text","user.text"]},"content":[{"type":"input_text","text":"<image name=[Image #1] path=\"/tmp/image.png\">"},{"type":"input_image"},{"type":"input_text","text":"</image>"},{"type":"input_text","text":"\n# Files mentioned by the user:\n\n## image.png: /tmp/image.png\n\n## My request:\n第一段\n"},{"type":"input_text","text":"第二段"}]}}
    """#
    try file.write(contentsOf: Data(("\n" + row + "\n").utf8))
    try file.close()
    _ = try fixture.sync()
    let messages = try fixture.library.messages(sessionID: session.id)
    #expect(messages.count == session.messageCount + 1)
    #expect(messages.last?.text == "[图片]\n第一段\n第二段")
    #expect(messages.last?.forkAfterID == "turn-fixture-2")
}

@Test func malformedDesktopFileDoesNotBlockClaudeIndex() throws {
    let home = TestHome()
    defer { home.remove() }
    let fixture = try FixtureIndex(home)
    let directory = fixture.indexer.sources.claudeDesktop.appending(path: "account/org")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data("{".utf8).write(to: directory.appending(path: "local_partial.json"))
    _ = try fixture.sync()
    #expect(try fixture.library.session(id: FixtureIndex.claudeID)?.title == "Codex 列目录验收")
}
