import Foundation
import Testing
@testable import MicodCore

@Test func mcpAttachmentFillsEachAgentTemplate() throws {
    let home = TestHome()
    defer { home.remove() }
    try FileManager.default.createDirectory(at: home.url, withIntermediateDirectories: true)
    let registry = try AgentRegistry(home: home.url)
    let mcp = MCPAttachment(executable: #"/Apps/m "x"/micod"#, instructionsFile: "/home/session-instructions.md")

    let claude = try registry.availableAgent("claude").arguments(
        cwd: "/w", sessionID: "s1", permission: "full", model: nil, mcp: mcp
    )
    let config = try #require(claude.firstIndex(of: "--mcp-config").map { claude[$0 + 1] })
    let servers = try JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: [String: [String: Any]]]
    #expect(servers?["mcpServers"]?["micod"]?["command"] as? String == #"/Apps/m "x"/micod"#)
    #expect(Array(claude.suffix(2)) == ["--append-system-prompt-file", "/home/session-instructions.md"])

    let codex = try registry.availableAgent("codex").arguments(
        cwd: "/w", sessionID: nil, permission: "full", model: nil, effort: "high", mcp: mcp
    )
    #expect(codex.last == "-")
    #expect(codex.contains(#"mcp_servers.micod.command="/Apps/m \"x\"/micod""#))
    #expect(codex.contains { $0.hasPrefix(#"developer_instructions="本会话由 micod 启动"#) })

    let opencode = try registry.availableAgent("opencode")
    #expect(try opencode.arguments(cwd: "/w", sessionID: nil, permission: "full", model: nil, mcp: mcp)
        == opencode.arguments(cwd: "/w", sessionID: nil, permission: "full", model: nil))
    let content = try #require(opencode.environment(["PATH": "/bin"], mcp: mcp)["OPENCODE_CONFIG_CONTENT"])
    let json = try JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any]
    let server = (json?["mcp"] as? [String: [String: [String: Any]]])?["servers"]?["micod"]
    #expect(server?["command"] as? [String] == [#"/Apps/m "x"/micod"#, "mcp"])
    #expect(json?["instructions"] as? [String] == ["/home/session-instructions.md"])
    #expect(opencode.environment(["PATH": "/bin"], mcp: nil) == ["PATH": "/bin"])
}
