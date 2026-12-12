import Foundation

public enum OutputEvent: Equatable, Sendable {
    case session(String)
    case activity(String)
    case text(String)
    case final(String)
    case error(String)
}

struct OutputParser {
    private enum Format: String {
        case claude = "claude-stream-json"
        case codex = "codex-jsonl"
        case opencode = "opencode-json"
    }

    private let format: Format
    private var sessionID: String?
    private var codexMessage: (text: String, isFinal: Bool)?
    private var opencodeText = ""

    init(output: String) throws {
        guard let format = Format(rawValue: output) else { throw MicodError("不支持的输出格式：\(output)") }
        self.format = format
    }

    mutating func parse(_ line: Data) -> [OutputEvent] {
        guard let json = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return [] }
        switch format {
        case .claude: return claude(json)
        case .codex: return codex(json)
        case .opencode: return opencode(json)
        }
    }

    mutating func finish() -> [OutputEvent] {
        guard let message = codexMessage else { return [] }
        codexMessage = nil
        return [.final(message.text)]
    }

    private mutating func bind(_ id: String?) -> [OutputEvent] {
        guard let id, !id.isEmpty, id != sessionID else { return [] }
        sessionID = id
        return [.session(id)]
    }

    private mutating func claude(_ json: [String: Any]) -> [OutputEvent] {
        var events = bind(json["session_id"] as? String)
        switch json["type"] as? String {
        case "assistant":
            let message = json["message"] as? [String: Any]
            for block in message?["content"] as? [[String: Any]] ?? [] {
                if block["type"] as? String == "text", let text = block["text"] as? String {
                    events.append(.text(text))
                }
                guard block["type"] as? String == "tool_use", let name = block["name"] as? String else { continue }
                let input = block["input"] as? [String: Any] ?? [:]
                if !input.isEmpty, let data = try? JSONSerialization.data(withJSONObject: input, options: .sortedKeys) {
                    events.append(.activity("\(name) \(String(decoding: data, as: UTF8.self).prefix(160))"))
                } else {
                    events.append(.activity(name))
                }
            }
        case "result":
            if let text = json["result"] as? String, let isError = json["is_error"] as? Bool {
                events.append(isError ? .error(text) : .final(text))
            }
        default: break
        }
        return events
    }

    private mutating func codex(_ json: [String: Any]) -> [OutputEvent] {
        let item = json["item"] as? [String: Any]
        switch json["type"] as? String {
        case "thread.started":
            return bind(json["thread_id"] as? String)
        case "item.started":
            switch item?["type"] as? String {
            case "command_execution":
                if let command = item?["command"] as? String { return [.activity(command)] }
            case "mcp_tool_call":
                if let server = item?["server"] as? String, let tool = item?["tool"] as? String {
                    return [.activity("\(server).\(tool)")]
                }
            default: break
            }
        case "item.completed":
            if item?["type"] as? String == "agent_message", let text = item?["text"] as? String {
                let isFinal = item?["phase"] as? String == "final_answer"
                if isFinal || codexMessage?.isFinal != true {
                    codexMessage = (text, isFinal)
                    return [.text(text)]
                }
            }
        case "turn.completed":
            return finish()
        case "turn.failed":
            let error = json["error"] as? [String: Any]
            if let message = error?["message"] as? String { return [.error(message)] }
        case "error":
            if let message = json["message"] as? String { return [.error(message)] }
        default: break
        }
        return []
    }

    private mutating func opencode(_ json: [String: Any]) -> [OutputEvent] {
        var events = sessionID == nil ? bind(json["sessionID"] as? String) : []
        let part = json["part"] as? [String: Any]
        switch json["type"] as? String {
        case "tool_use":
            if let tool = part?["tool"] as? String { events.append(.activity(tool)) }
        case "step_start":
            opencodeText = ""
        case "text":
            if let text = part?["text"] as? String {
                opencodeText += text
                events.append(.text(text))
            }
        case "step_finish":
            if part?["reason"] as? String == "stop" { events.append(.final(opencodeText)) }
        case "error":
            let error = json["error"] as? [String: Any]
            if let message = error?["message"] as? String { events.append(.error(message)) }
        default: break
        }
        return events
    }
}
