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
        /bin/cat > "$capture.stdin"
        case "${MICOD_TEST_SCENARIO:-}" in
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
