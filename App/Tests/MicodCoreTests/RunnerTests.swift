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
        capture="$MICOD_HOME/$MICOD_TASK_ID"
        printf '%s\n' "$@" > "$capture.args"
        printf '%s\n' "$MICOD_CHAIN_ID" "$MICOD_TASK_ID" "$MICOD_DEPTH" "$MICOD_AGENT" > "$capture.context"
        /bin/cat > "$capture.stdin"
        case "${MICOD_TEST_SCENARIO:-}" in
          error)
            /bin/cat "$MICOD_TEST_FIXTURES/codex-error.jsonl"
            exit 2 ;;
          stderr)
            printf '%02050d' 0 | /usr/bin/tr 0 x >&2
            printf END >&2
            exit 2 ;;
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
