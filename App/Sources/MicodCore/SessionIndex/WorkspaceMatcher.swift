import Foundation

struct WorkspaceMatcher {
    private let roots: [(path: String, workspaceID: String)]
    private let remotes: [String: String]
    private var cache: [String: String?] = [:]

    init(_ workspaces: [Workspace]) {
        roots = workspaces.flatMap { workspace in
            workspace.roots.filter { !$0.isEmpty }.map {
                (Self.standardPath($0), workspace.id)
            }
        }.sorted { $0.path.count > $1.path.count }
        remotes = Dictionary(workspaces.flatMap { workspace in
            workspace.gitRemotes.compactMap { remote in
                Self.normalizedRemote(remote).map { ($0, workspace.id) }
            }
        }, uniquingKeysWith: { first, _ in first })
    }

    mutating func workspaceID(for cwd: String) -> String? {
        guard !cwd.isEmpty else { return nil }
        if let cached = cache[cwd] { return cached }
        let path = Self.standardPath(cwd)
        let match = roots.first { Self.contains(path, in: $0.path) }?.workspaceID
            ?? (remotes.isEmpty ? nil : Self.git(cwd, ["config", "--get", "remote.origin.url"])
                .flatMap(Self.normalizedRemote).flatMap { remotes[$0] })
        cache[cwd] = .some(match)
        return match
    }

    static func standardPath(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    static func contains(_ path: String, in root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? root : root + "/")
    }

    static func normalizedRemote(_ value: String) -> String? {
        let remote = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remote.isEmpty else { return nil }
        let address: String
        if remote.contains("://") {
            guard let url = URLComponents(string: remote), let host = url.host else { return nil }
            address = host + (url.port.map { ":\($0)" } ?? "") + url.path
        } else if let colon = remote.firstIndex(of: ":"),
                  !remote[..<colon].contains("/") {
            let host = remote[..<colon].split(separator: "@").last ?? ""
            address = host + "/" + remote[remote.index(after: colon)...]
        } else {
            address = remote
        }
        guard let slash = address.firstIndex(of: "/"), slash != address.startIndex else { return nil }
        let host = address[..<slash].split(separator: "@").last?.lowercased() ?? ""
        var path = address[slash...].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix(".git") { path.removeLast(4) }
        return host.isEmpty || path.isEmpty ? nil : host + "/" + path
    }

    static func git(_ cwd: String, _ arguments: [String]) -> String? {
        guard FileManager.default.fileExists(atPath: cwd) else { return nil }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", cwd] + arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let result = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
            return result.isEmpty ? nil : result
        } catch {
            return nil
        }
    }
}
