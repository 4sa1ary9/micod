import Foundation

/// 仅展示本地声明的名称，不运行插件、连接 MCP 或读取服务的认证信息。
public struct PromptCatalog: Sendable {
    public struct Item: Identifiable, Sendable {
        public let name: String
        public let source: String
        public let insertion: String
        public var id: String { insertion }
    }

    public let items: [Item]
    public let servers: [String]

    public init(agent: String, cwd: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let fm = FileManager.default
        let project = URL(fileURLWithPath: cwd, isDirectory: true)
        var entries: [String: Item] = [:]
        var names = Set<String>()
        typealias JSON = [String: Any]

        func json(_ file: URL) -> JSON {
            guard let data = try? Data(contentsOf: file) else { return [:] }
            return (try? JSONSerialization.jsonObject(with: data, options: .json5Allowed)) as? JSON ?? [:]
        }
        func mcp(_ config: JSON) {
            if let servers = config["mcpServers"] as? JSON { names.formUnion(servers.keys) }
        }
        func children(_ directory: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        }
        func add(_ name: String, source: String, prefix: String = "") {
            let token = (agent == "codex" ? "$" : "/") + prefix + name
            entries[token] = Item(name: prefix + name, source: source, insertion: token)
        }
        func skills(_ folder: URL, _ source: String, prefix: String = "") {
            for dir in children(folder) {
                let file = dir.appending(path: "SKILL.md")
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                let header = text.hasPrefix("---") ? text.components(separatedBy: "---").dropFirst().first ?? "" : ""
                if header.contains(/(?m)^user-invocable:\h*false\b/) { continue }
                let declared = header.firstMatch(of: /(?m)^name:\h*["']?([\w.:-]+)/)
                let name = agent == "claude" ? dir.lastPathComponent : declared.map { String($0.1) } ?? dir.lastPathComponent
                add(name, source: source, prefix: prefix)
            }
        }
        func claude(_ base: URL, _ source: String, prefix: String = "") {
            let commands = base.appending(path: "commands")
            if let files = fm.enumerator(at: commands, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                for case let url as URL in files where url.pathExtension == "md" {
                    add(url.deletingPathExtension().lastPathComponent, source: source + "命令", prefix: prefix)
                }
            }
            skills(base.appending(path: "skills"), source, prefix: prefix)
            mcp(json(base.appending(path: ".mcp.json")))
        }
        func codex(_ config: URL) {
            guard let toml = try? String(contentsOf: config, encoding: .utf8) else { return }
            var section = ""
            for line in toml.components(separatedBy: .newlines) {
                let value = line.trimmingCharacters(in: .whitespaces)
                if value.hasPrefix("[") {
                    section = String(value.dropFirst().prefix { $0 != "]" })
                    if let match = section.firstMatch(of: /^mcp_servers\.["']?([\w-]+)["']?$/) {
                        names.insert(String(match.1))
                    }
                } else if value.hasPrefix("enabled"), let plugin = section.firstMatch(of: /^plugins\."([^@]+)@([^"]+)"$/),
                          value.contains(/^enabled\h*=\h*true\b/) {
                    let base = home.appending(path: ".codex/plugins/cache/\(plugin.2)/\(plugin.1)")
                    if let version = children(base).max(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                        skills(version.appending(path: "skills"), String(plugin.1))
                        mcp(json(version.appending(path: ".mcp.json")))
                    }
                }
            }
        }
        func openCode(_ config: URL) {
            guard let servers = json(config)["mcp"] as? JSON else { return }
            names.formUnion((servers["servers"] as? JSON ?? servers).keys)
        }

        switch agent {
        case "claude":
            let settings = json(home.appending(path: ".claude.json"))
            mcp(settings)
            if let projects = settings["projects"] as? JSON, let local = projects[cwd] as? JSON { mcp(local) }
            let base = home.appending(path: ".claude")
            let enabled = json(base.appending(path: "settings.json"))["enabledPlugins"] as? [String: Bool] ?? [:]
            let plugins = json(base.appending(path: "plugins/installed_plugins.json"))["plugins"] as? [String: [JSON]] ?? [:]
            for (id, installs) in plugins where enabled[id] == true {
                for item in installs where item["projectPath"] == nil || item["projectPath"] as? String == cwd {
                    if let path = item["installPath"] as? String {
                        claude(URL(fileURLWithPath: path), "插件", prefix: String(id.prefix { $0 != "@" }) + ":")
                    }
                }
            }
            claude(base, "用户")
            claude(project.appending(path: ".claude"), "项目")
            mcp(json(project.appending(path: ".mcp.json")))
        case "codex":
            codex(home.appending(path: ".codex/config.toml"))
            skills(home.appending(path: ".codex/skills"), "用户")
            skills(home.appending(path: ".agents/skills"), "用户")
            skills(project.appending(path: ".agents/skills"), "项目")
        case "opencode":
            let base = home.appending(path: ".config/opencode")
            for directory in [base, project, project.appending(path: ".opencode")] {
                for file in ["opencode.json", "opencode.jsonc"] { openCode(directory.appending(path: file)) }
            }
            for directory in [".agents", ".claude", ".config/opencode"] {
                skills(home.appending(path: directory + "/skills"), "用户")
            }
            for directory in [".agents", ".claude", ".opencode"] {
                skills(project.appending(path: directory + "/skills"), "项目")
            }
        case "agy":
            let base = home.appending(path: ".gemini/config")
            mcp(json(base.appending(path: "mcp_config.json")))
            skills(base.appending(path: "skills"), "用户")
            skills(home.appending(path: ".agents/skills"), "用户")
            skills(project.appending(path: ".agents/skills"), "项目")
            skills(project.appending(path: ".agent/skills"), "项目")
        default: break
        }
        items = entries.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        servers = names.sorted()
    }

    public static func fileToken(_ path: String) -> String {
        path.contains(where: \.isWhitespace) ? "@\"\(path)\"" : "@" + path
    }

    public static func files(in cwd: String) -> [String] {
        let root = URL(fileURLWithPath: cwd, isDirectory: true)
        let limit = 10_000
        if WorkspaceMatcher.git(cwd, ["rev-parse", "--is-inside-work-tree"]) == "true" {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", cwd, "ls-files", "--cached", "--others", "--exclude-standard", "-z"]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                let data = pipe.fileHandleForReading.readData(ofLength: 1_048_576)
                pipe.fileHandleForReading.closeFile()
                process.waitUntilExit()
                guard let end = data.lastIndex(of: 0) else { return [] }
                return data[..<end].split(separator: 0).prefix(limit).map { String(decoding: $0, as: UTF8.self) }
            } catch { return [] }
        }
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                         options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var paths: [String] = []
        for case let file as URL in files.prefix(limit) {
            if ["node_modules", "build", "DerivedData"].contains(file.lastPathComponent) {
                files.skipDescendants()
            } else if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                paths.append(String(file.path.dropFirst(root.path.count + 1)))
            }
        }
        return paths
    }
}
