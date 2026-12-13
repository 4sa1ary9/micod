import AppKit
import MicodCore
import SwiftUI

@Observable @MainActor
final class PromptCompletion {
    struct Choice: Identifiable {
        let title: String
        let detail: String
        let insertion: String
        var id: String { insertion }
    }

    var catalog: PromptCatalog?
    var choices: [Choice] = []
    var index = 0
    var hint: String?
    var visible: Bool { hint != nil || !choices.isEmpty }
    var listHeight: CGFloat { hint == nil ? CGFloat(min(6, choices.count)) * 32 : 32 }
    private(set) var isFile = false
    private weak var editor: NSTextView?
    private var range = NSRange()
    private var files: [String]?
    private var loading = false

    func close() {
        choices = []
        hint = nil
        index = 0
    }

    func update(_ view: NSTextView, session: Session) {
        close()
        guard !view.hasMarkedText(), view.selectedRange().length == 0,
              let caret = Range(view.selectedRange(), in: view.string)?.lowerBound else { return }
        let line = view.string[..<caret]
        let start = line.lastIndex(where: \.isWhitespace).map { line.index(after: $0) } ?? line.startIndex
        let token = line[start...]
        guard let trigger = token.first, "@/$".contains(trigger) else { return }
        if trigger == "/", !line[..<start].allSatisfy(\.isWhitespace) { return }
        if trigger == "$", session.agent != "codex" { return }
        editor = view
        range = NSRange(start..<caret, in: view.string)
        isFile = trigger == "@"
        let query = String(token.dropFirst())
        if isFile {
            guard let files else {
                hint = "正在查找文件…"
                if !loading {
                    loading = true
                    Task {
                        files = await Task.detached { PromptCatalog.files(in: session.cwd) }.value
                        loading = false
                        if isFile, visible, let editor { update(editor, session: session) }
                    }
                }
                return
            }
            choices = files.lazy.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
                .prefix(80).map { path in
                    let url = path as NSString
                    return Choice(title: url.lastPathComponent, detail: url.deletingLastPathComponent,
                                  insertion: PromptCatalog.fileToken(path))
                }
        } else {
            guard let catalog else {
                hint = "正在读取 Skill…"
                return
            }
            choices = catalog.items.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }.map {
                Choice(title: $0.insertion, detail: $0.source, insertion: $0.insertion)
            }
        }
        if choices.isEmpty { hint = isFile ? "没有匹配的文件" : "没有可用的命令或 Skill" }
    }

    func loaded(_ result: PromptCatalog, session: Session) {
        catalog = result
        if visible, !isFile, let editor { update(editor, session: session) }
    }

    func insert(_ choice: Choice) {
        guard let editor, !editor.hasMarkedText() else { return }
        let replacement = range
        close()
        editor.window?.makeFirstResponder(editor)
        editor.insertText(choice.insertion + " ", replacementRange: replacement)
    }

    func handle(_ selector: Selector) -> Bool {
        guard visible else { return false }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            close()
            return true
        }
        guard choices.indices.contains(index) else {
            if selector == #selector(NSResponder.insertNewline(_:)) {
                close()
                return true
            }
            return false
        }
        switch selector {
        case #selector(NSResponder.moveUp(_:)): index = max(0, index - 1)
        case #selector(NSResponder.moveDown(_:)): index = min(choices.count - 1, index + 1)
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)): insert(choices[index])
        default: return false
        }
        return true
    }
}

struct PromptChoices: View {
    let completion: PromptCompletion
    var body: some View {
        let choices = completion.choices
        let selected = completion.index
        VStack(alignment: .leading, spacing: 3) {
            if let hint = completion.hint {
                Text(hint).foregroundStyle(.secondary).padding(8)
            } else if choices.indices.contains(selected) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                                Button { completion.insert(choice) } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: completion.isFile ? "doc" : "command")
                                            .frame(width: 16).foregroundStyle(.secondary)
                                        Text(choice.title).truncationMode(.middle).layoutPriority(1)
                                        Spacer(minLength: 0)
                                        Text(choice.detail).font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                                    }
                                    .lineLimit(1).padding(.horizontal, 9).frame(height: 32)
                                    .background(selected == index ? Color.accentColor.opacity(0.15) : .clear,
                                                in: .rect(cornerRadius: 8))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).id(choice.id)
                                .onHover { if $0 { completion.index = index } }
                            }
                        }
                    }
                    .onChange(of: choices[selected].id) { _, id in proxy.scrollTo(id) }
                }
            }
        }
        .frame(height: completion.listHeight)
        .padding(6)
        .frame(maxWidth: 460, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.1)) }
        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
        .offset(y: -completion.listHeight - 20)
    }
}

struct AgentCapabilities: View {
    let catalog: PromptCatalog
    let agent: AgentDefinition

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(agent.name).font(.headline)
            Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("MCP 服务器").font(.subheadline.weight(.semibold))
                    if agent.mcp != nil || agent.mcpEnv != nil {
                        Label("micod · 发送时挂载", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    ForEach(catalog.servers, id: \.self) { server in
                        Label(server, systemImage: "server.rack")
                    }
                    if catalog.servers.isEmpty { Text("未找到其他本地配置").foregroundStyle(.secondary) }
                    Divider().padding(.vertical, 2)
                    Text("命令与 Skill · \(catalog.items.count)").font(.subheadline.weight(.semibold))
                    ForEach(catalog.items) { item in
                        HStack {
                            Text(item.insertion)
                            Spacer()
                            Text(item.source).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 310)
        }.padding(16).frame(width: 320)
    }

    private var note: String {
        switch agent.id {
        case "claude": "在消息开头输入 / 调用命令或 Skill。仅显示本地配置，连接状态以运行时为准。"
        case "codex": "输入 $ 选择 Skill，由 Codex 识别。仅显示本地配置，连接状态以运行时为准。"
        case "opencode": "输入 / 提示模型调用 Skill，执行由模型决定。仅显示本地配置。"
        default: "仅显示本地配置，无头调用待实测。"
        }
    }
}
