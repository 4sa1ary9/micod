import Foundation
import Testing
@testable import MicodCore

private struct ParserFixture: Sendable {
    let format: String
    let name: String
    let session: String
    let activity: String
    let final: String
    let error: String
}

private let fixtures = [
    ParserFixture(
        format: "claude-stream-json", name: "claude", session: "f3a8a1fd-d442-467f-ac98-a6d987d0d3b2",
        activity: "Bash", final: "当前目录 `/tmp/micod-fixture` 是空的，`ls` 没有输出任何文件。",
        error: "There's an issue with the selected model (no-such-model). It may not exist or you may not have access to it. Run --model to pick a different model."
    ),
    ParserFixture(
        format: "codex-jsonl", name: "codex", session: "01a265fc-8155-7363-b7f0-a548dd199c0f",
        activity: "/bin/zsh -lc ls", final: "`a.txt`",
        error: "The 'no-such-model' model is not supported when using Codex with a ChatGPT account."
    ),
    ParserFixture(
        format: "opencode-json", name: "opencode", session: "ses_d9a031e7bffez5t30jJbQANq9L",
        activity: "shell", final: "The directory contains one file: `a.txt`",
        error: "Model unavailable: nosuch/model"
    ),
]

@Test(arguments: fixtures) private func parserMatchesFixture(_ fixture: ParserFixture) throws {
    let events = try parseFixture("\(fixture.name)-tool", format: fixture.format)
    #expect(events.filter { if case .session = $0 { true } else { false } } == [.session(fixture.session)])
    #expect(events.filter { if case .final = $0 { true } else { false } } == [.final(fixture.final)])
    #expect(events.contains {
        guard case .activity(let summary) = $0 else { return false }
        return summary.hasPrefix(fixture.activity)
    })

    let failure = try parseFixture("\(fixture.name)-error", format: fixture.format)
    let errors = failure.compactMap { event -> String? in
        if case .error(let message) = event { return message }
        return nil
    }
    #expect(errors == Array(repeating: fixture.error, count: fixture.name == "codex" ? 2 : 1))
}

@Test func codexPrefersFinalAnswerWhenStreamEnds() throws {
    var parser = try OutputParser(output: "codex-jsonl")
    #expect(parser.parse(Data("非 JSON 输出".utf8)).isEmpty)
    let lines = try fixtureLines("codex-resume")
    for line in lines.dropLast() {
        _ = parser.parse(Data(line.utf8))
    }
    let commentary = #"{"type":"item.completed","item":{"type":"agent_message","phase":"commentary","text":"later"}}"#
    #expect(parser.parse(Data(commentary.utf8)).isEmpty)
    #expect(parser.finish() == [.final("PONG")])
}

private func parseFixture(_ name: String, format: String) throws -> [OutputEvent] {
    var parser = try OutputParser(output: format)
    let events = try fixtureLines(name).flatMap { parser.parse(Data($0.utf8)) }
    return events + parser.finish()
}

private func fixtureLines(_ name: String) throws -> [Substring] {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "jsonl", subdirectory: "Fixtures/headless"))
    return try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline)
}
