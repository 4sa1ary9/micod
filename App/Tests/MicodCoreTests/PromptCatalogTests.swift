import Foundation
import Testing
@testable import MicodCore

@Test func promptCatalogUsesAgentSpecificSourcesAndTokens() throws {
    let home = TestHome()
    defer { home.remove() }
    func put(_ path: String, _ text: String) throws {
        let file = home.url.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: false, encoding: .utf8)
    }
    func catalog(_ agent: String) -> PromptCatalog {
        PromptCatalog(agent: agent, cwd: home.url.appending(path: "repo").path, home: home.url)
    }
    try put(".claude/commands/check.md", "检查")
    try put("repo/.claude/skills/review/SKILL.md", "检查")
    try put(".claude/skills/internal/SKILL.md", "---\nuser-invocable: false\n---")
    try put("repo/.mcp.json", #"{"mcpServers":{"issues":{}}}"#)
    try put(".agents/skills/test/SKILL.md", "---\nname: tests\n---\n执行")
    try put(".codex/config.toml", """
        [plugins."visual@local"]
        enabled = true
        [mcp_servers.tools]
        [mcp_servers.tools.env]
        """)
    try put(".codex/plugins/cache/local/visual/1.0/skills/chart/SKILL.md", "绘图")
    try put(".config/opencode/opencode.jsonc", "{// test\nmcp:{servers:{docs:{}}}}")
    try put(".gemini/config/mcp_config.json", #"{"mcpServers":{"demo":{}}}"#)
    #expect(catalog("claude").items.map(\.insertion) == ["/check", "/review"])
    #expect(catalog("claude").servers == ["issues"])
    #expect(catalog("codex").items.map(\.insertion) == ["$chart", "$tests"])
    #expect(catalog("codex").servers == ["tools"])
    #expect(catalog("opencode").items.map(\.insertion) == ["/review", "/tests"])
    #expect(catalog("opencode").servers == ["docs"])
    #expect(catalog("agy").servers == ["demo"])
    #expect(PromptCatalog.fileToken("a b.swift") == #"@"a b.swift""#)
}
