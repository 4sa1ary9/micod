import Darwin
import Foundation

typealias HistoryJSON = [String: Any]

func historyObject(_ bytes: Data) throws -> HistoryJSON {
    guard let object = try JSONSerialization.jsonObject(with: bytes) as? HistoryJSON else {
        throw MicodError("会话记录不是 JSON 对象")
    }
    return object
}

func historyObject(_ text: String) throws -> HistoryJSON {
    try historyObject(Data(text.utf8))
}

func nonempty(_ text: String?) -> String? {
    text.flatMap { $0.isEmpty ? nil : $0 }
}

func firstLine(_ text: String?) -> String? {
    text.flatMap { $0.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).first }
        .flatMap { nonempty(String($0.prefix(80))) }
}

func historyTimestamp(_ text: String?) -> TimeInterval? {
    guard let text else { return nil }
    let iso = text.replacingOccurrences(of: " ", with: "T")
    return try? Date.ISO8601FormatStyle(includingFractionalSeconds: iso.contains(".")).parse(iso).timeIntervalSince1970
}

func historyText(_ value: Any?) -> String? {
    if let text = value as? String { return nonempty(text) }
    if let blocks = value as? [HistoryJSON] {
        return nonempty(blocks.compactMap { nonempty($0["text"] as? String) }.joined(separator: "\n"))
    }
    return nil
}

struct SessionTranscript {
    let sessionID: String
    private(set) var messages: [SessionMessage] = []

    mutating func append(_ role: SessionMessage.Role, _ kind: SessionMessage.Kind, _ text: String?, at ts: TimeInterval,
                         forkAfterID: String? = nil, checkpointID: String? = nil) {
        guard var text = nonempty(text) else { return }
        if role == .user, text.contains("pasted_content") {
            // 仅去掉独占一行的粘贴标记，保留正文里对标记的引用。
            let content = text.replacingOccurrences(of: #"(?m)^</?pasted_content id="[0-9a-f]+">\r?(?:\n|$)"#,
                                                    with: "", options: .regularExpression)
            guard let content = nonempty(content) else { return }
            text = content
        }
        let bounded = kind == .toolResult ? String(text.prefix(4_000)) : text
        let stored = bounded.replacingOccurrences(of: SessionSearchHit.highlightStart, with: "␁")
            .replacingOccurrences(of: SessionSearchHit.highlightEnd, with: "␂")
        messages.append(SessionMessage(sessionID: sessionID, seq: messages.count, role: role, kind: kind,
                                       text: stored, ts: ts, forkAfterID: forkAfterID, checkpointID: checkpointID))
    }

    mutating func toolCall(_ name: String?, input: Any?, at ts: TimeInterval) {
        guard let name = nonempty(name) else { return }
        let value: Any? = if let string = input as? String {
            (try? JSONSerialization.jsonObject(with: Data(string.utf8), options: .fragmentsAllowed)) ?? string
        } else {
            input
        }
        let keys = ["command", "cmd", "file_path", "path", "pattern", "query", "description"]
        let object = value as? HistoryJSON
        let preferred = keys.lazy.compactMap { nonempty(object?[$0] as? String) }.first
        let summary: String
        if let text = preferred ?? value as? String {
            summary = text
        } else if let value, let encoded = try? JSONSerialization.data(
            withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]
        ) {
            summary = String(decoding: encoded, as: UTF8.self)
        } else {
            summary = ""
        }
        append(.assistant, .toolCall, summary.isEmpty ? name : name + " " + summary.prefix(200), at: ts)
    }
}

struct HistoryLine {
    let type: String?
    let timestamp: String?
    let cwd: String?

    // Scan only top-level fields so ignored lines never decode their large payloads.
    init(_ bytes: UnsafeBufferPointer<UInt8>, metadata: Bool, needsCWD: Bool) throws {
        var index = 0
        var depth = 0
        var fields: [String: String] = [:]
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case 123, 91: depth += 1
            case 125, 93: depth -= 1
            case 34:
                let start = index
                index = try Self.stringEnd(bytes, from: start) + 1
                guard depth == 1, index - start <= 10 else { continue }
                let key = String(decoding: bytes[start..<(index - 1)], as: UTF8.self)
                guard key == "type" || (metadata && key == "timestamp") || (needsCWD && key == "cwd") else {
                    continue
                }
                Self.skipSpace(bytes, at: &index)
                guard index < bytes.count, bytes[index] == 58 else { continue }
                index += 1
                Self.skipSpace(bytes, at: &index)
                guard index < bytes.count, bytes[index] == 34 else { continue }
                let end = try Self.stringEnd(bytes, from: index + 1)
                let value = bytes[(index + 1)..<end]
                fields[key] = value.contains(92)
                    ? try JSONSerialization.jsonObject(with: Data(bytes[index...end]), options: .fragmentsAllowed) as? String
                    : String(decoding: value, as: UTF8.self)
                index = end + 1
                if fields["type"] != nil && (!metadata || fields["timestamp"] != nil)
                    && (!needsCWD || nonempty(fields["cwd"]) != nil) {
                    self.type = fields["type"]
                    self.timestamp = fields["timestamp"]
                    self.cwd = fields["cwd"]
                    return
                }
            default: break
            }
        }
        guard depth == 0, bytes.first(where: { !Self.isSpace($0) }) == 123 else {
            throw MicodError("会话记录不是完整的 JSON 对象")
        }
        type = fields["type"]
        timestamp = fields["timestamp"]
        cwd = fields["cwd"]
    }

    private static func stringEnd(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) throws -> Int {
        var offset = start
        while offset < bytes.count,
              let quote = memchr(bytes.baseAddress! + offset, 34, bytes.count - offset) {
            let end = bytes.baseAddress!.distance(to: quote.assumingMemoryBound(to: UInt8.self))
            var escape = end
            while escape > start, bytes[escape - 1] == 92 { escape -= 1 }
            if (end - escape).isMultiple(of: 2) { return end }
            offset = end + 1
        }
        throw MicodError("会话记录含有未闭合的 JSON 字符串")
    }

    private static func skipSpace(_ bytes: UnsafeBufferPointer<UInt8>, at index: inout Int) {
        while index < bytes.count, isSpace(bytes[index]) { index += 1 }
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 13 || byte == 10
    }
}

func readHistoryLines(
    _ url: URL, _ visit: (UnsafeBufferPointer<UInt8>, () -> Data) throws -> Void
) throws {
    let data = try Data(contentsOf: url)
    try data.withUnsafeBytes { raw in
        let bytes = raw.bindMemory(to: UInt8.self)
        guard let base = bytes.baseAddress else { return }
        var start = 0
        while start < bytes.count {
            let newline = memchr(base + start, 10, bytes.count - start)
            let end = newline.map { base.distance(to: $0.assumingMemoryBound(to: UInt8.self)) } ?? bytes.count
            let line = UnsafeBufferPointer(start: base + start, count: end - start)
            if line.contains(where: { $0 != 32 && $0 != 9 && $0 != 13 }) {
                try visit(line) { data[start..<end] }
            }
            start = end + 1
        }
    }
}
