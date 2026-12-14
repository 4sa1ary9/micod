import Foundation
import GRDB

extension SessionSources {
    func readClaude(_ run: inout AgentSessionSync) throws {
        let sources: [(url: URL, id: String, parent: String?)]
        var archived = Set<String>()
        do {
            for account in try children(of: claudeDesktop) where account.hasDirectoryPath {
                for organization in try children(of: account) where organization.hasDirectoryPath {
                    for file in try children(of: organization) where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json" {
                        guard let meta = try? historyObject(Data(contentsOf: file)) else { continue }
                        guard meta["isArchived"] as? Bool == true else { continue }
                        if let id = meta["cliSessionId"] as? String { archived.insert(id) }
                        archived.formUnion(meta["priorCliSessionIds"] as? [String] ?? [])
                    }
                }
            }
            sources = try children(of: claudeProjects).filter(\.hasDirectoryPath).flatMap { project in
                try children(of: project).flatMap { entry -> [(URL, String, String?)] in
                    if entry.pathExtension == "jsonl", !entry.hasDirectoryPath {
                        return [(entry, entry.deletingPathExtension().lastPathComponent, nil)]
                    }
                    guard entry.hasDirectoryPath, !["memory", "model-calls"].contains(entry.lastPathComponent) else { return [] }
                    let files = try children(of: entry.appending(path: "subagents"))
                    return files.compactMap { file in
                        guard file.pathExtension == "jsonl", !file.hasDirectoryPath,
                              file.lastPathComponent.hasPrefix("agent-") else { return nil }
                        // 续接或分叉出的会话会复制子代理记录，agentId 会重复，所以用“父会话/agentId”作 ID。
                        let agentID = file.deletingPathExtension().lastPathComponent.dropFirst("agent-".count)
                        return (file, entry.lastPathComponent + "/" + agentID, "claude:" + entry.lastPathComponent)
                    }
                }
            }
        } catch {
            run.sourceFailed(error)
            return
        }
        for (url, id, parent) in sources {
            try run.visit(id, archived: archived.contains(id)) { old in
                guard var position = try SessionFilePosition.read(url) else {
                    throw MicodError("会话文件已移除")
                }
                let meta = url.deletingPathExtension().appendingPathExtension("meta.json")
                if parent != nil, let metaPosition = try SessionFilePosition.read(meta) {
                    position.metaModifiedAt = metaPosition.modifiedAt
                    position.metaSize = metaPosition.size
                }
                if let old, old.position == position, old.session.parentSessionID == parent {
                    return SessionUpdate(session: old.session, position: position)
                }
                let description = if position.metaSize != nil {
                    try historyObject(Data(contentsOf: meta))["description"] as? String
                } else { nil as String? }
                return try claudeSession(url, id: id, parent: parent, description: description, position: position)
            }
        }
    }

    private func claudeSession(
        _ url: URL, id: String, parent: String?, description: String?, position: SessionFilePosition
    ) throws -> SessionUpdate {
        var transcript = SessionTranscript(sessionID: "claude:" + id)
        var cwd = ""
        var start: TimeInterval?
        var end: TimeInterval?
        var previousAssistant: String?
        var checkpoints = Set<String>()
        var customTitle: String?
        var summary: String?
        try readHistoryLines(url) { line, data in
            let header = try HistoryLine(line, metadata: true, needsCWD: cwd.isEmpty)
            if cwd.isEmpty, let path = nonempty(header.cwd) { cwd = path }
            let ts = historyTimestamp(header.timestamp)
            if let ts {
                if start == nil { start = ts }
                end = ts
            }
            switch header.type {
            case "file-history-snapshot":
                if let id = try historyObject(data())["messageId"] as? String { checkpoints.insert(id) }
            case "custom-title":
                customTitle = try historyObject(data())["customTitle"] as? String
            case "summary":
                summary = try historyObject(data())["summary"] as? String
            case "user", "assistant":
                let row = try historyObject(data())
                guard row["isMeta"] as? Bool != true, row["isCompactSummary"] as? Bool != true,
                      parent != nil || row["isSidechain"] as? Bool != true else { return }
                let content = (row["message"] as? HistoryJSON)?["content"]
                let messageTime = ts ?? end ?? 0
                let uuid = row["uuid"] as? String
                if header.type == "user" {
                    let count = transcript.messages.count
                    // Claude Code 以用户身份注入的后台通知和系统提醒不是用户发的消息，归入工具结果，阅读时折叠在处理过程里。
                    let injected = ["<task-notification>", "<system-reminder>"]
                    if let text = content as? String {
                        let prefixes = ["<command-name>", "<command-message>", "<local-command-"]
                        if injected.contains(where: text.hasPrefix) {
                            transcript.append(.tool, .toolResult, text, at: messageTime)
                        } else if text.hasPrefix("<command-message>"),
                                  let command = text.firstMatch(of: /<command-name>(.+?)<\/command-name>/),
                                  let arguments = text.firstMatch(of: /<command-args>([\s\S]*)<\/command-args>/) {
                            let prompt = [command.1, arguments.1].filter { !$0.isEmpty }.joined(separator: " ")
                            transcript.append(.user, .text, prompt, at: messageTime,
                                              forkAfterID: previousAssistant, checkpointID: uuid)
                        } else if !prefixes.contains(where: text.hasPrefix) {
                            transcript.append(.user, .text, text, at: messageTime,
                                              forkAfterID: previousAssistant, checkpointID: uuid)
                        }
                    } else if let blocks = content as? [HistoryJSON] {
                        let userText = historyText(blocks.filter { $0["type"] as? String == "text" })
                        let isInjected = userText.map { text in injected.contains(where: text.hasPrefix) } ?? false
                        if isInjected {
                            transcript.append(.tool, .toolResult, userText, at: messageTime)
                        } else {
                            transcript.append(.user, .text, userText, at: messageTime,
                                              forkAfterID: previousAssistant, checkpointID: uuid)
                        }
                        for block in blocks where block["type"] as? String == "tool_result" {
                            let textBlocks = (block["content"] as? [HistoryJSON])?.filter { $0["type"] as? String == "text" }
                            transcript.append(.tool, .toolResult, historyText(textBlocks ?? block["content"]), at: messageTime)
                        }
                    }
                    if transcript.messages.count > count, transcript.messages[count].role == .user {
                        previousAssistant = nil
                    }
                } else {
                    previousAssistant = uuid
                    for block in content as? [HistoryJSON] ?? [] {
                        switch block["type"] as? String {
                        case "text": transcript.append(.assistant, .text, block["text"] as? String, at: messageTime)
                        case "thinking": transcript.append(.assistant, .thinking, block["thinking"] as? String, at: messageTime)
                        case "tool_use": transcript.toolCall(block["name"] as? String, input: block["input"], at: messageTime)
                        default: break
                        }
                    }
                }
            default: break
            }
        }
        var messages = transcript.messages
        for i in messages.indices {
            if let id = messages[i].checkpointID, !checkpoints.contains(id) { messages[i].checkpointID = nil }
        }
        let firstUser = messages.first { $0.role == .user && $0.kind == .text }
        let nativeTitle = nonempty(description) ?? nonempty(customTitle) ?? nonempty(summary)
        let title = nativeTitle ?? firstLine(firstUser?.text) ?? "（无标题）"
        let session = Session(agent: "claude", nativeID: id, cwd: cwd, title: title,
                              startedAt: start ?? 0, updatedAt: end ?? 0, parentSessionID: parent, sourcePath: url.path,
                              titleSource: nativeTitle == nil ? "fallback" : "native")
        return SessionUpdate(session: session, position: position, messages: messages)
    }

    func readCodex(_ run: inout AgentSessionSync) throws {
        let rows: [Row]
        do {
            rows = try readHistoryDB(codexState) { db in
                try Row.fetchAll(db, sql: """
                    SELECT id, archived, rollout_path, cwd, name, title, first_user_message, source, attached_thread_parent_id,
                           coalesce(created_at_ms, created_at * 1000) AS created_ms,
                           coalesce(updated_at_ms, updated_at * 1000) AS updated_ms
                    FROM threads
                    """)
            } ?? []
        } catch {
            run.sourceFailed(error)
            return
        }
        for row in rows {
            guard let id = nonempty(row["id"]) else {
                run.failures += 1
                continue
            }
            try run.visit(id, archived: row["archived"]) { old in
                let source: String? = row["source"]
                let sourceJSON = source.flatMap { try? historyObject($0) }
                let subagent = sourceJSON?["subagent"] as? HistoryJSON
                let spawn = subagent?["thread_spawn"] as? HistoryJSON
                let parent = nonempty(spawn?["parent_thread_id"] as? String) ?? (row["attached_thread_parent_id"] as String?)
                // Codex 派生的子代理没有标题，退回它的任务路径（如 /root/verify_multiply）或代号。
                let spawnName = (spawn?["agent_path"] as? String).flatMap { nonempty($0.split(separator: "/").last.map(String.init)) }
                    ?? nonempty(spawn?["agent_nickname"] as? String)
                let title = nonempty(row["name"]) ?? nonempty(row["title"]) ?? nonempty(row["first_user_message"])
                    ?? spawnName ?? "（无标题）"
                let path: String = row["rollout_path"] ?? ""
                let start = try row.decode(Double.self, forColumn: "created_ms") / 1000
                let end = try row.decode(Double.self, forColumn: "updated_ms") / 1000
                let session = Session(agent: "codex", nativeID: id, cwd: row["cwd"] ?? "", title: title,
                                      startedAt: start, updatedAt: end,
                                      parentSessionID: nonempty(parent).map { "codex:" + $0 }, sourcePath: path,
                                      titleSource: nonempty(row["name"]) == nil ? "fallback" : "native")
                let url = URL(fileURLWithPath: path)
                let position = path.isEmpty ? nil : try SessionFilePosition.read(url)
                if let old, old.position == position {
                    return SessionUpdate(session: session, position: position)
                }
                let messages = position == nil ? [] : try codexTranscript(url, sessionID: session.id)
                return SessionUpdate(session: session, position: position, messages: messages)
            }
        }
    }

    private func codexTranscript(_ url: URL, sessionID: String) throws -> [SessionMessage] {
        var transcript = SessionTranscript(sessionID: sessionID)
        var completedTurn: String?
        let completion = Data(#""task_complete""#.utf8)
        try readHistoryLines(url) { line, data in
            let header = try HistoryLine(line, metadata: false, needsCWD: false)
            if header.type == "event_msg" {
                let event = data()
                guard event.range(of: completion) != nil else { return }
                let payload = try historyObject(event)["payload"] as? HistoryJSON
                if payload?["type"] as? String == "task_complete" { completedTurn = payload?["turn_id"] as? String }
                return
            }
            guard header.type == "response_item" else { return }
            let row = try historyObject(data())
            guard let payload = row["payload"] as? HistoryJSON else { return }
            let ts = historyTimestamp(row["timestamp"] as? String) ?? 0
            switch payload["type"] as? String {
            case "message":
                let role = payload["role"] as? String
                guard role == "user" || role == "assistant" else { return }
                let metadata = payload["internal_chat_message_metadata_passthrough"] as? HistoryJSON
                let kinds = metadata?["content_item_kinds"] as? [Any]
                let parts = payload["content"] as? [HistoryJSON] ?? []
                if role == "assistant" {
                    for part in parts where part["type"] as? String == "output_text" {
                        transcript.append(.assistant, .text, part["text"] as? String, at: ts)
                    }
                    return
                }
                var fragments: [String] = []
                for (index, part) in parts.enumerated() {
                    let image = part["type"] as? String == "input_image"
                    if let kinds {
                        guard index < kinds.count, kinds[index] as? String == (image ? "user.image" : "user.text") else { continue }
                    }
                    if image {
                        fragments.append("[图片]")
                        continue
                    }
                    guard part["type"] as? String == "input_text", let text = nonempty(part["text"] as? String) else { continue }
                    if kinds == nil {
                        let prefixes = ["# AGENTS.md instructions", "<environment_context>", "<user_instructions>",
                                        "<permissions instructions>"]
                        if prefixes.contains(where: text.hasPrefix) { continue }
                    }
                    if text == "</image>" || (text.hasPrefix("<image name=") && text.hasSuffix(">")) { continue }
                    // Codex 桌面端带附件时，在正文前加了一段附件清单，只保留“My request”之后的正文。
                    if text.contains("# Files mentioned by the user:"), let request = text.range(of: "## My request:") {
                        fragments.append(text[request.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines))
                        continue
                    }
                    fragments.append(text)
                }
                if !fragments.isEmpty {
                    transcript.append(.user, .text, fragments.joined(separator: "\n"), at: ts, forkAfterID: completedTurn)
                    completedTurn = nil
                }
            case "reasoning":
                transcript.append(.assistant, .thinking, historyText(payload["summary"]), at: ts)
            case "function_call", "custom_tool_call":
                transcript.toolCall(payload["name"] as? String, input: payload["arguments"] ?? payload["input"], at: ts)
            case "function_call_output", "custom_tool_call_output":
                transcript.append(.tool, .toolResult, historyText(payload["output"]), at: ts)
            default: break
            }
        }
        return transcript.messages
    }

    func readOpenCode(_ run: inout AgentSessionSync) throws {
        let db: DatabaseQueue
        let rows: [Row]
        let messagesSQL = """
            SELECT m.type AS message_type, m.data AS message_data, p.type AS part_type, p.data AS part_data, p.time_created
            FROM session_message AS m LEFT JOIN session_part AS p ON p.message_id = m.id
                AND m.type = 'assistant' AND p.type IN ('text', 'reasoning', 'tool')
            WHERE m.session_id = ? AND m.type IN ('user', 'assistant') ORDER BY m.seq, p.ordinal
            """
        do {
            guard try SessionFilePosition.read(openCode) != nil else { return }
            db = try openHistoryDB(openCode)
            rows = try db.read { db in
                _ = try db.makeStatement(sql: messagesSQL)
                return try Row.fetchAll(db, sql: "SELECT id, parent_id, directory, title, time_created, time_updated, time_archived FROM session_v2")
            }
        } catch {
            run.sourceFailed(error)
            return
        }
        for row in rows {
            guard let id = nonempty(row["id"]) else {
                run.failures += 1
                continue
            }
            try run.visit(id, archived: (row["time_archived"] as Int64?) != nil) { old in
                let start = try row.decode(Double.self, forColumn: "time_created") / 1000
                let end = try row.decode(Double.self, forColumn: "time_updated") / 1000
                let session = Session(agent: "opencode", nativeID: id, cwd: row["directory"] ?? "",
                                      title: nonempty(row["title"]) ?? "（无标题）", startedAt: start, updatedAt: end,
                                      parentSessionID: nonempty(row["parent_id"]).map { "opencode:" + $0 }, sourcePath: openCode.path,
                                      titleSource: nonempty(row["title"]) == nil ? "fallback" : "native")
                if let old, old.session.sourcePath == session.sourcePath, session.updatedAt <= old.session.updatedAt {
                    return SessionUpdate(session: session)
                }
                let messages = try db.read { db in
                    let rows = try Row.fetchAll(db, sql: messagesSQL, arguments: [id])
                    return try openCodeTranscript(rows, sessionID: session.id)
                }
                return SessionUpdate(session: session, messages: messages)
            }
        }
    }

    private func openCodeTranscript(_ rows: [Row], sessionID: String) throws -> [SessionMessage] {
        var transcript = SessionTranscript(sessionID: sessionID)
        for row in rows {
            if (row["message_type"] as String) == "user" {
                let data = try historyObject(row.decode(String.self, forColumn: "message_data"))
                let time = data["time"] as? HistoryJSON
                let ts = (time?["created"] as? Double ?? 0) / 1000
                transcript.append(.user, .text, data["text"] as? String, at: ts)
            } else if let type = row["part_type"] as String? {
                let data = try historyObject(row.decode(String.self, forColumn: "part_data"))
                let ts = try row.decode(Double.self, forColumn: "time_created") / 1000
                switch type {
                case "text": transcript.append(.assistant, .text, data["text"] as? String, at: ts)
                case "reasoning": transcript.append(.assistant, .thinking, data["text"] as? String, at: ts)
                case "tool":
                    let state = data["state"] as? HistoryJSON
                    transcript.toolCall(data["name"] as? String, input: state?["input"], at: ts)
                    transcript.append(.tool, .toolResult, historyText(state?["content"]) ?? historyText(state?["output"]), at: ts)
                default: break
                }
            }
        }
        return transcript.messages
    }

    func readAntigravity(_ run: inout AgentSessionSync) throws {
        var sessions: [String: Session] = [:]
        var malformed: Set<String> = []
        for url in [antigravityDesktop, antigravityCLI] {
            let rows: [Row]
            do {
                rows = try readHistoryDB(url, immutableIfClosed: true) { db in
                    try Row.fetchAll(db, sql: """
                        SELECT conversation_id, title, preview, workspace_uris, last_modified_time, parent_conversation_id
                        FROM conversation_summaries
                        """)
                } ?? []
            } catch {
                run.sourceFailed(error, path: url.path)
                continue
            }
            for row in rows {
                guard let id = row["conversation_id"] as String?, !id.isEmpty else {
                    run.failures += 1
                    continue
                }
                do {
                    let session = try antigravitySession(row, id: id, sourcePath: url.path)
                    if sessions[id].map({ $0.updatedAt < session.updatedAt }) ?? true { sessions[id] = session }
                } catch {
                    run.failures += 1
                    malformed.insert(id)
                }
            }
        }
        for session in sessions.values {
            try run.visit(session.nativeID) { _ in SessionUpdate(session: session) }
        }
        run.seen.formUnion(malformed)
    }

    private func antigravitySession(_ row: Row, id: String, sourcePath: String) throws -> Session {
        guard let time = historyTimestamp(row["last_modified_time"] as String?) else {
            throw MicodError("无法读取 Antigravity 会话时间")
        }
        let rawURIs = try row.decode(String.self, forColumn: "workspace_uris")
        let uris = rawURIs.isEmpty ? [] : try JSONDecoder().decode([String].self, from: Data(rawURIs.utf8))
        let cwd = uris.first.flatMap { URL(string: $0) }.flatMap { $0.isFileURL ? $0.path : nil } ?? ""
        let title = nonempty(row["title"]) ?? firstLine(row["preview"]) ?? "（无标题）"
        return Session(agent: "agy", nativeID: id, cwd: cwd, title: title, startedAt: time, updatedAt: time,
                       parentSessionID: nonempty(row["parent_conversation_id"]).map { "agy:" + $0 }, sourcePath: sourcePath,
                       titleSource: nonempty(row["title"]) == nil ? "fallback" : "native")
    }
}

private func children(of directory: URL) throws -> [URL] {
    do {
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                                                           options: .skipsHiddenFiles)
    } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
        return []
    }
}

private func openHistoryDB(_ url: URL, immutable: Bool = false) throws -> DatabaseQueue {
    var configuration = Configuration()
    configuration.readonly = true
    let uri = url.absoluteString + "?mode=ro" + (immutable ? "&immutable=1" : "")
    return try DatabaseQueue(path: uri, configuration: configuration)
}

private func readHistoryDB<T>(
    _ url: URL, immutableIfClosed: Bool = false, _ read: (Database) throws -> T
) throws -> T? {
    guard try SessionFilePosition.read(url) != nil else { return nil }
    do {
        return try openHistoryDB(url).read(read)
    } catch let error as DatabaseError where immutableIfClosed && error.resultCode == .SQLITE_CANTOPEN
        && !FileManager.default.fileExists(atPath: url.path + "-wal")
        && !FileManager.default.fileExists(atPath: url.path + "-shm") {
        return try openHistoryDB(url, immutable: true).read(read)
    }
}
