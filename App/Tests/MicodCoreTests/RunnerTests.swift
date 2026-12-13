import Darwin
import Foundation
import GRDB
import Testing
@testable import MicodCore

@Test func runnerStoresResultAndResumesOriginalSession() async throws {
    let home = TestHome()
    defer { home.remove() }
    let environment = try fakeAgent(in: home)
    let delegation = try Delegation(environment: environment, callerCWD: home.url.path)
    let id = try await delegation.delegate(agent: "codex", prompt: "列出文件", model: "test-model")
    let queued = try await delegation.wait(taskIDs: [id], seconds: 0)
    #expect(queued.first?.status == .queued)
    #expect(queued.first?.childSessionID == nil)

    await #expect {
        try await delegation.delegate(agent: "codex", prompt: "过早续接", resumeTaskID: id)
    } throws: { $0.localizedDescription.contains("必须已结束且有子会话 ID") }

    try Runner.run(taskID: id, environment: environment)
    let result = try await delegation.wait(taskIDs: [id], seconds: 0)
    #expect(result.first?.status == .done)
    #expect(result.first?.result == "`a.txt`")
    let session = try #require(result.first?.childSessionID)
    #expect(session == "01a265fc-8155-7363-b7f0-a548dd199c0f")
    #expect(try captured(in: home, id, "stdin") == Runner.preamble + "\n\n列出文件")
    #expect(try captured(in: home, id, "args").split(separator: "\n") == [
        "exec", "--json", "--skip-git-repo-check", "-C", Substring(home.url.path),
        "--dangerously-bypass-approvals-and-sandbox", "-m", "test-model", "-",
    ])

    let store = try TaskStore(home: home.url)
    let task = try store.task(id)
    let events = try await store.pool.read { db in
        try String.fetchAll(db, sql: "SELECT type FROM event WHERE task_id = ? ORDER BY id", arguments: [id])
    }
    #expect(events == ["delegated", "started", "session_bound", "activity", "finished"])
    #expect(try captured(in: home, id, "context").split(separator: "\n") == [
        Substring(task.chainId), Substring(id), "1", "codex",
    ])
    let log = try String(contentsOf: home.url.appending(path: "logs/\(id).log"), encoding: .utf8)
    #expect(log.contains("fake agent stderr"))
    #expect(log.contains("turn.completed"))

    let resumed = try await delegation.delegate(
        agent: "claude", prompt: "继续", cwd: "/unrelated", resumeTaskID: id
    )
    try Runner.run(taskID: resumed, environment: environment)
    let resumedTask = try store.task(resumed)
    #expect(resumedTask.status == .done)
    #expect(resumedTask.result == "PONG")
    #expect(resumedTask.resumedFrom == id)
    #expect(resumedTask.agent == task.agent)
    #expect(resumedTask.cwd == task.cwd)
    #expect(resumedTask.chainId == task.chainId)
    #expect(resumedTask.depth == task.depth)
    #expect(try captured(in: home, resumed, "args").split(separator: "\n") == [
        "exec", "resume", Substring(session), "--json", "--skip-git-repo-check",
        "--dangerously-bypass-approvals-and-sandbox", "-",
    ])
    #expect(try captured(in: home, resumed, "stdin") == "继续")
}

@Test(arguments: ["error", "stderr", "missing"])
func runnerStoresFailure(_ scenario: String) async throws {
    let home = TestHome()
    defer { home.remove() }
    var environment = try fakeAgent(in: home, missing: scenario == "missing")
    environment["MICOD_TEST_SCENARIO"] = scenario
    let delegation = try Delegation(environment: environment, callerCWD: home.url.path)
    let id = try await delegation.delegate(agent: "codex", prompt: "运行失败")
    try Runner.run(taskID: id, environment: environment)

    let result = try await delegation.wait(taskIDs: [id], seconds: 0)
    #expect(result.first?.status == .failed)
    #expect(result.first?.result == nil)
    switch scenario {
    case "error":
        #expect(result.first?.error == "The 'no-such-model' model is not supported when using Codex with a ChatGPT account.")
        #expect(result.first?.childSessionID == "01a265fd-1f94-7de2-a0bb-267e9a2acdc2")
    case "stderr":
        #expect(result.first?.error == String(repeating: "x", count: 1_997) + "END")
    default:
        #expect(result.first?.error?.contains("找不到可执行文件") == true)
    }
}

@Test(arguments: ["sleep", "ignore-term"])
func cancelStopsRunningProcessGroupAndPreservesCanceledState(_ scenario: String) async throws {
    let home = TestHome()
    defer { home.remove() }
    let environment = try fakeAgent(in: home)
    var settings = MicodSettings.defaults
    settings.childPreamble = "本机自定义说明"
    settings.permissionOverrides = ["codex": .auto]
    try settings.save(environment: environment)
    let delegation = try Delegation(environment: environment, callerCWD: home.url.path)
    let id = try await delegation.delegate(agent: "codex", prompt: "等待取消", effort: "high")
    let store = try TaskStore(home: home.url)
    let worker = Task.detached {
        var environment = environment
        environment["MICOD_TEST_SCENARIO"] = scenario
        try Runner.run(taskID: id, environment: environment)
    }

    let deadline = ContinuousClock.now + .seconds(5)
    var sleeperPID: Int32?
    while ContinuousClock.now < deadline {
        if let text = try? captured(in: home, id, "sleep"), let pid = Int32(text) {
            sleeperPID = pid
            break
        }
        try await Task.sleep(for: .milliseconds(20))
    }
    let running = try store.task(id)
    let groupID = try #require(running.processGroupId)
    let groupStart = try #require(running.processGroupStartedAt)
    try #require(groupID > 1 && groupID != getpgrp())
    defer {
        if Runner.groupStartTime(groupID) == groupStart { kill(-groupID, SIGKILL) }
    }
    let sleeper = try #require(sleeperPID)
    #expect(getpgid(sleeper) == groupID)

    let overlapping = try await delegation.delegate(agent: "codex", prompt: "并发执行")
    try Runner.run(taskID: overlapping, environment: environment)
    let otherTask = try await store.pool.read { db in
        try String.fetchOne(db, sql: "SELECT summary FROM event WHERE task_id = ? AND type = 'concurrent_cwd'",
                            arguments: [overlapping])
    }
    #expect(otherTask == id)
    #expect(try captured(in: home, id, "stdin") == "本机自定义说明\n\n等待取消")
    #expect(try captured(in: home, id, "args").split(separator: "\n").suffix(4) == [
        "--approve-for-me", "-c", "model_reasoning_effort=high", "-",
    ])

    let cancelStart = ContinuousClock.now
    let canceled = try await delegation.cancel(taskID: id)
    #expect(canceled.status == .canceled)
    if scenario == "ignore-term" {
        #expect(cancelStart.duration(to: .now) >= .seconds(5))
    }
    let exitDeadline = ContinuousClock.now + .seconds(2)
    var signalStatus = kill(-groupID, 0)
    var signalError = errno
    while (signalStatus != -1 || signalError != ESRCH), ContinuousClock.now < exitDeadline {
        try await Task.sleep(for: .milliseconds(20))
        signalStatus = kill(-groupID, 0)
        signalError = errno
    }
    try #require(signalStatus == -1 && signalError == ESRCH, "检查进程组退出时 kill 返回 \(signalStatus)，errno \(signalError)")
    try await worker.value
    #expect(try store.task(id).status == .canceled)
    let events = try await store.pool.read { db in
        try String.fetchAll(db, sql: "SELECT type FROM event WHERE task_id = ? ORDER BY id", arguments: [id])
    }
    #expect(events == ["delegated", "started", "canceled"])
}

@Test func cancelQueuedTaskPreventsRunnerLaunch() async throws {
    let home = TestHome()
    defer { home.remove() }
    let environment = try fakeAgent(in: home)
    let delegation = try Delegation(environment: environment, callerCWD: home.url.path)
    let id = try await delegation.delegate(agent: "codex", prompt: "取消排队任务")
    let canceled = try await delegation.cancel(taskID: id)
    #expect(canceled.status == .canceled)
    try Runner.run(taskID: id, environment: environment)
    #expect(!FileManager.default.fileExists(atPath: home.url.appending(path: "\(id).args").path))
    let result = try await delegation.wait(taskIDs: [id], seconds: 0)
    #expect(result.first?.status == .canceled)
    let repeated = try await delegation.cancel(taskID: id)
    #expect(repeated.status == .canceled)
}

private func fakeAgent(in home: TestHome, missing: Bool = false) throws -> [String: String] {
    _ = try TaskStore(home: home.url)
    _ = try AgentRegistry(home: home.url)
    let registry = home.url.appending(path: "agents.json")
    let script = home.url.appending(path: "fake-agent")
    var agents = try #require(
        JSONSerialization.jsonObject(with: Data(contentsOf: registry)) as? [[String: Any]]
    )
    for index in agents.indices {
        agents[index]["executable"] = script.path
    }
    try JSONSerialization.data(withJSONObject: agents).write(to: registry)

    if !missing {
        let code = #"""
        #!/bin/sh
        set -eu
        capture="$MICOD_HOME/${MICOD_TASK_ID:-direct}"
        printf '%s\n' "$@" > "$capture.args"
        printf '%s\n' "${MICOD_CHAIN_ID:-}" "${MICOD_TASK_ID:-}" "${MICOD_DEPTH:-}" "${MICOD_AGENT:-}" > "$capture.context"
        if [ "$1" = app-server ]; then
          read -r init
          echo '{"id":1,"result":{}}'
          read -r ready
          read -r fork
          printf '%s\n' "$init" "$ready" "$fork" > "$capture.stdin"
          echo '{"method":"thread/started","params":{}}'
          echo '{"id":2,"result":{"thread":{"id":"branch-id"}}}'
          exit
        fi
        /bin/cat > "$capture.stdin"
        case "${MICOD_TEST_SCENARIO:-}" in
          suggestion)
            printf '%s\n' "$1" >> "$capture.calls"
            if [ "$1" = exec ]; then
              /bin/cat "$MICOD_TEST_FIXTURES/codex-error.jsonl"
              exit 2
            fi
            /bin/cat "$MICOD_TEST_FIXTURES/claude-suggestion.jsonl"
            exit ;;
          naming)
            printf '%s\n' "$1" >> "$capture.calls"
            pwd > "$capture.cwd"
            if [ "$1" = -p ]; then
              /bin/cat "$MICOD_TEST_FIXTURES/claude-naming.jsonl"
            else
              /bin/cat "$MICOD_TEST_FIXTURES/codex-naming.jsonl"
            fi
            exit ;;
          error)
            /bin/cat "$MICOD_TEST_FIXTURES/codex-error.jsonl"
            exit 2 ;;
          stderr)
            printf '%02050d' 0 | /usr/bin/tr 0 x >&2
            printf END >&2
            exit 2 ;;
          sleep)
            printf '%s' "$$" > "$capture.sleep"
            exec /bin/sleep 30 ;;
          ignore-term)
            trap '' TERM
            /bin/sleep 30 &
            sleeper=$!
            printf '%s' "$sleeper" > "$capture.sleep"
            wait "$sleeper"
            exit ;;
        esac
        if [ "$1" = -p ]; then
          /bin/cat "$MICOD_TEST_FIXTURES/claude-tool.jsonl"
          exit
        fi
        printf 'fake agent stderr\n' >&2
        if [ "${2:-}" = resume ]; then
          /bin/cat "$MICOD_TEST_FIXTURES/codex-resume.jsonl"
        else
          /bin/cat "$MICOD_TEST_FIXTURES/codex-tool.jsonl"
        fi
        """#
        try code.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    }
    let fixtures = try #require(Bundle.module.resourceURL).appending(path: "Fixtures/headless")
    return ["MICOD_HOME": home.url.path, "MICOD_TEST_FIXTURES": fixtures.path]
}

private func captured(in home: TestHome, _ id: String, _ suffix: String) throws -> String {
    try String(contentsOf: home.url.appending(path: "\(id).\(suffix)"), encoding: .utf8)
}

@Test func nativeHistoryActionsUseDistinctBoundaries() async throws {
    let home = TestHome()
    defer { home.remove() }
    let environment = try fakeAgent(in: home)
    let registry = try AgentRegistry(home: home.url)
    let claude = try registry.availableAgent("claude")
    let original = Session.pending(agent: "claude", cwd: home.url.path, nativeID: "original")
    let replyID = UUID().uuidString
    let branch = try claude.forking(after: replyID)
    var newID: String?
    _ = try Runner.Turn().run(agent: branch, cwd: original.cwd, sessionID: original.nativeID, prompt: "修改后的问题",
                              permission: .auto, attachMCP: false, environment: environment) { event in
        if case .session(let id) = event { newID = id }
    }
    #expect(newID == "f3a8a1fd-d442-467f-ac98-a6d987d0d3b2")
    #expect(try captured(in: home, "direct", "args").hasSuffix("--resume\noriginal\n--resume-session-at\n\(replyID)\n--fork-session\n"))
    #expect(try captured(in: home, "direct", "stdin") == "修改后的问题")
    #expect(!claude.resume.contains("--fork-session"))
    let userID = UUID().uuidString
    var message = SessionMessage(sessionID: original.id, seq: 1, role: .user, kind: .text, text: "原问题", ts: 0)
    #expect(throws: MicodError.self) { try claude.rewindFiles(in: original, before: message, environment: environment) }
    message.checkpointID = userID
    _ = try claude.rewindFiles(in: original, before: message, environment: environment)
    #expect(try captured(in: home, "direct", "args") == "-p\n--resume\noriginal\n--rewind-files\n\(userID)\n")
    #expect(try captured(in: home, "direct", "stdin").isEmpty)

    let codex = try registry.availableAgent("codex")
    let thread = Session.pending(agent: "codex", cwd: home.url.path, nativeID: "source")
    let fork = try await codex.forkCodex(thread, after: "completed-turn", process: Process(), environment: environment)
    #expect(fork == "branch-id")
    let requests = try captured(in: home, "direct", "stdin").split(separator: "\n").map { try historyObject(String($0)) }
    #expect(requests.map { $0["method"] as? String } == ["initialize", "initialized", "thread/fork"])
    let params = try #require(requests.last?["params"] as? HistoryJSON)
    #expect(params["threadId"] as? String == "source")
    #expect(params["lastTurnId"] as? String == "completed-turn")

    let openCode = try registry.availableAgent("opencode")
    #expect(try openCode.forking(after: nil).resume == openCode.resume + ["--fork"])
    #expect(throws: MicodError.self) { try openCode.forking(after: "unsupported") }
}

@Test func directTurnStartsAndBindsNativeSession() throws {
    let home = TestHome()
    defer { home.remove() }
    let environment = try fakeAgent(in: home)
    let agent = try AgentRegistry(home: home.url).availableAgent("codex")
    var sessionID: String?
    _ = try Runner.Turn().run(agent: agent, cwd: home.url.path, sessionID: nil, prompt: "新会话",
                              permission: .auto, environment: environment) { event in
        if case let .session(id) = event { sessionID = id }
    }
    #expect(sessionID == "01a265fc-8155-7363-b7f0-a548dd199c0f")
    #expect(try captured(in: home, "direct", "stdin") == "新会话")
    #expect(try captured(in: home, "direct", "args").split(separator: "\n").map(String.init) == [
        "exec", "--json", "--skip-git-repo-check", "-C", home.url.path, "--approve-for-me", "-"
    ])
}

@Test func directTurnResumesWithoutDelegation() throws {
    let home = TestHome()
    defer { home.remove() }
    let environment = try fakeAgent(in: home)
    let agent = try AgentRegistry(home: home.url).availableAgent("codex")
    let result = try Runner.Turn().run(agent: agent, cwd: home.url.path, sessionID: "existing", prompt: "继续",
                                       permission: .auto, model: "test", effort: "high", environment: environment)
    #expect(result == "PONG")
    #expect(try captured(in: home, "direct", "stdin") == "继续")
    #expect(try captured(in: home, "direct", "args").split(separator: "\n") == [
        "exec", "resume", "existing", "--json", "--skip-git-repo-check", "--approve-for-me",
        "-m", "test", "-c", "model_reasoning_effort=high", "-",
    ])
    let store = try TaskStore(home: home.url)
    #expect(try store.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM task") } == 0)
}

@Test func deletionUsesRegisteredCommandAndReportsFailure() throws {
    let home = TestHome()
    defer { home.remove() }
    var environment = try fakeAgent(in: home)
    let agent = try AgentRegistry(home: home.url).availableAgent("opencode")
    let session = Session(agent: "opencode", nativeID: "fixture", cwd: home.url.path, title: "测试",
                          startedAt: 1, updatedAt: 1, parentSessionID: nil, sourcePath: "")
    try agent.deleteSession(session, environment: environment)
    #expect(try captured(in: home, "direct", "args") == "session\ndelete\nfixture\n")
    environment["MICOD_TEST_SCENARIO"] = "stderr"
    #expect { try agent.deleteSession(session, environment: environment) } throws: {
        $0.localizedDescription.contains("END") && $0.localizedDescription.contains("退出码 2")
    }
}

// 两个用例都会同步等待子进程，串行运行以便调度管道写入。
@Suite(.serialized) struct NamingTests {
    @Test func batchNamingIsEphemeralAndProtectsManualTitles() throws {
        let home = TestHome()
        defer { home.remove() }
        var environment = try fakeAgent(in: home)
        environment["MICOD_TEST_SCENARIO"] = "naming"
        let registry = try AgentRegistry(home: home.url)
        let library = try SessionLibrary(environment: environment)
        let store = library.store
        let message = String(repeating: "文", count: 700)
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO session(id, agent, native_id, cwd, title, started_at, updated_at, origin, source_path, message_count, title_source)
                VALUES ('codex:one','codex','one','/private/proj','首条',1,unixepoch(),'indexed','',2,'fallback'),
                       ('codex:two','codex','two','/private/proj','已有标题',1,unixepoch(),'indexed','',0,'native'),
                       ('codex:old','codex','old','/private/proj','旧会话',1,1,'indexed','',0,'fallback'),
                       ('codex:child','codex','child','/private/proj','节点',1,unixepoch(),'launched','',0,'fallback');
                INSERT INTO message(session_id, seq, role, kind, text, ts)
                VALUES ('codex:one',0,'user','text',?,1),('codex:one',1,'assistant','text','回复正文',2);
                INSERT INTO chain(id,title,root_agent,root_session_id,cwd) VALUES ('c','链路','codex','one','/private/proj');
                INSERT INTO plan(id, chain_id, version, title, mode, status, goal, nodes_json)
                VALUES ('p','c',1,'完整方案','auto','confirmed','目标','[]');
                INSERT INTO task(id,chain_id,agent,permission,cwd,prompt,status,depth)
                VALUES ('t','c','claude','auto','/private/proj','检查测试','queued',1);
                """, arguments: [message])
        }
        let result = try library.generateTitles(using: registry.agents, models: ["codex": "test"], environment: environment)
        #expect(result.count == 2)
        #expect(throws: MicodError.self) { try registry.availableAgent("opencode").forNaming() }
        let input = try captured(in: home, "direct", "stdin")
        let json = try #require(input.split(separator: "\n").last)
        let items = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        #expect(items.count == 2)
        let chain = try #require(items.first { $0["id"] as? String == "c" })
        #expect(chain["firstMessage"] as? String == String(message.prefix(500)))
        #expect(chain["finalReply"] as? String == "回复正文")
        #expect(chain["directory"] as? String == "proj")
        #expect(chain["agent"] as? String == "codex")
        #expect(chain["plan"] as? String == "完整方案")
        #expect(chain["nodes"] as? [String] == ["claude · 检查测试"])
        let cwd = try captured(in: home, "direct", "cwd").trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(try captured(in: home, "direct", "args") == [
            "exec", "--json", "--skip-git-repo-check", "-C", store.namingDirectory.path, "--approve-for-me", "-m", "test",
            "--ephemeral", "--disable", "hooks", "--disable", "plugins", "-c", "model_reasoning_effort=low", "-"
        ].joined(separator: "\n") + "\n")
        #expect(URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path == store.namingDirectory.resolvingSymlinksInPath().path)
        #expect(try library.session(id: "codex:one")?.title == "梳理目录文件清单")
        #expect(try library.search("回复正文").first?.title == "梳理目录文件清单")
        #expect(try library.chainDetail(id: "c")?.summary.title == "审核目录统计结果")
        #expect(try library.activeChains().first?.title == "审核目录统计结果")
        #expect(try library.sessionChains(sessionIDs: ["codex:one"])["codex:one"]?.title == "审核目录统计结果")
        #expect(try library.sessionGroups()[nil]?.first(where: { $0.chainID == "c" })?.title == "审核目录统计结果")
        #expect(try library.generateTitles(using: registry.agents, environment: environment).count == 0)
        try library.rename(.session("codex:one"), title: "手动标题")
        environment["MICOD_TEST_SCENARIO"] = "suggestion"
        let suggestion = try library.generateTitles(using: registry.agents, target: .session("codex:one"), environment: environment)
        #expect(try captured(in: home, "direct", "calls") == "exec\nexec\n-p\n")
        #expect(suggestion.providers == ["Claude Code"])
        #expect(try captured(in: home, "direct", "args").split(separator: "\n") == [
            "-p", "--output-format", "stream-json", "--verbose", "--permission-mode", "auto",
            "--model", "haiku", "--no-session-persistence", "--settings", #"{"disableAllHooks":true}"#, "--strict-mcp-config"
        ])
        #expect(suggestion.count == 0)
        #expect(suggestion.suggestion == "建议标题")
        #expect(try library.session(id: "codex:one")?.title == "手动标题")
        environment["MICOD_TEST_SCENARIO"] = "naming"
        #expect {
            try library.generateTitles(using: registry.agents, target: .chain("c"), environment: environment)
        } throws: {
            $0.localizedDescription.contains("Codex") && $0.localizedDescription.contains("Claude Code")
                && $0.localizedDescription.contains("起名结果格式有误")
        }
        #expect(try captured(in: home, "direct", "calls") == "exec\nexec\n-p\nexec\n-p\n")
        #expect(try library.chainDetail(id: "c")?.summary.title == "审核目录统计结果")
    }

    @Test func namingGroupsByOwnerAndUsesOrderForUnsupportedAgents() throws {
        let home = TestHome()
        defer { home.remove() }
        var environment = try fakeAgent(in: home)
        environment["MICOD_TEST_SCENARIO"] = "naming"
        let registry = try AgentRegistry(home: home.url)
        let library = try SessionLibrary(environment: environment)
        try library.store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO session(id,agent,native_id,cwd,title,started_at,updated_at,origin,source_path,message_count,title_source)
                VALUES ('claude:one','claude','one','/proj','提问',1,unixepoch(),'indexed','',1,'fallback'),
                       ('codex:one','codex','one','/proj','提问',1,unixepoch(),'indexed','',1,'fallback'),
                       ('opencode:one','opencode','one','/proj','提问',1,unixepoch(),'indexed','',1,'fallback');
                INSERT INTO chain(id,title,root_agent,root_session_id,cwd) VALUES ('c','链路','codex','one','/proj');
                """)
        }
        let result = try library.generateTitles(using: registry.agents, environment: environment)
        #expect(result.count == 4)
        #expect(try captured(in: home, "direct", "calls") == "-p\nexec\n")
        #expect(try library.session(id: "claude:one")?.title == "整理项目依赖")
        #expect(try library.session(id: "opencode:one")?.title == "核对构建参数")
        #expect(try library.chainDetail(id: "c")?.summary.title == "审核目录统计结果")

        let reversed = Array(registry.agents.reversed())
        #expect {
            try library.generateTitles(using: reversed, target: .session("opencode:one"), environment: environment)
        } throws: { $0.localizedDescription.contains("起名结果格式有误") }
        #expect(try captured(in: home, "direct", "calls") == "-p\nexec\nexec\n-p\n")
    }
}
