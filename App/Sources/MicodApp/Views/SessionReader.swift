import AppKit
import MicodCore
import SwiftUI

struct ReadingSession: Sendable {
    let session: Session
    let parent: Session?
    let children: [Session]
    let chain: SessionChain?
    let blocks: [TranscriptBlock]
    /// 隐藏思考过程时使用：去掉思考消息后再分组，被思考隔开的工具调用合并成一组。
    let compactBlocks: [TranscriptBlock]

    static func load(id: String, library: SessionLibrary) throws -> Self? {
        guard let session = try library.session(id: id) else { return nil }
        let parent = try session.parentSessionID.flatMap { try library.session(id: $0) }
        let children = try library.childSessions(of: id)
        let messages = try library.messages(sessionID: id)
        let chain = try library.sessionChains(sessionIDs: [id])[id]
        return Self(session: session, parent: parent, children: children, chain: chain,
                    blocks: TranscriptBlock.group(messages),
                    compactBlocks: TranscriptBlock.group(messages.filter { $0.kind != .thinking }))
    }
}

enum TranscriptBlock: Sendable, Identifiable {
    case message(SessionMessage)
    case tools(ToolGroup)

    var id: Int {
        switch self {
        case let .message(message): message.seq
        case let .tools(group): group.id
        }
    }

    static func group(_ messages: [SessionMessage]) -> [Self] {
        var blocks: [Self] = []
        var tools: [SessionMessage] = []
        for message in messages {
            if message.kind == .toolCall || message.kind == .toolResult {
                tools.append(message)
            } else {
                if !tools.isEmpty {
                    blocks.append(.tools(ToolGroup(messages: tools)))
                    tools.removeAll(keepingCapacity: true)
                }
                blocks.append(.message(message))
            }
        }
        if !tools.isEmpty { blocks.append(.tools(ToolGroup(messages: tools))) }
        return blocks
    }
}

struct ToolGroup: Sendable {
    struct Entry: Identifiable, Sendable {
        let first: SessionMessage
        var results: [SessionMessage] = []
        var id: Int { first.seq }
    }

    let entries: [Entry]
    let names: [String]
    let callCount: Int
    var id: Int { entries[0].id }

    init(messages: [SessionMessage]) {
        var entries: [Entry] = []
        var names: [String] = []
        var seenNames: Set<String> = []
        var callCount = 0
        var attachResults = false
        var previousKind: SessionMessage.Kind?
        for message in messages {
            if message.kind == .toolCall {
                callCount += 1
                let name = String(message.text.prefix(while: { !$0.isWhitespace }))
                if seenNames.insert(name).inserted { names.append(name) }
                // Consecutive calls have no indexed call IDs to identify their results.
                attachResults = previousKind != .toolCall
                entries.append(Entry(first: message))
            } else if attachResults {
                entries[entries.count - 1].results.append(message)
            } else {
                entries.append(Entry(first: message))
            }
            previousKind = message.kind
        }
        self.entries = entries
        self.names = names
        self.callCount = callCount
    }
}

struct SessionReader: View {
    let model: AppModel
    let reading: ReadingSession
    var showsHeader = true

    @AppStorage("showThinking") private var showThinking = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var childrenExpanded = false
    @State private var expandedGroups: Set<Int> = []
    @State private var expandedEntries: Set<Int> = []
    @State private var highlightedMessage: Int?
    @State private var revealedThinking: Int?

    private enum Anchor: Hashable { case block(Int), message(Int) }

    private struct ScrollTarget {
        let jump: AppModel.Jump
        var groupID: Int?
        var entryID: Int?
        var thinking = false
    }

    private func blocks(revealingThinking: Bool) -> [TranscriptBlock] {
        showThinking || revealingThinking ? reading.blocks : reading.compactBlocks
    }

    private var target: ScrollTarget? {
        guard let jump = model.jump, jump.sessionID == reading.session.id else { return nil }
        let hitsThinking = reading.blocks.contains {
            if case let .message(message) = $0 { message.seq == jump.seq && message.kind == .thinking } else { false }
        }
        for block in blocks(revealingThinking: hitsThinking) {
            switch block {
            case let .message(message) where message.seq == jump.seq:
                return ScrollTarget(jump: jump, thinking: message.kind == .thinking)
            case let .tools(group):
                if let entry = group.entries.first(where: {
                    $0.first.seq == jump.seq || $0.results.contains { $0.seq == jump.seq }
                }) {
                    return ScrollTarget(jump: jump, groupID: group.id, entryID: entry.id)
                }
            default: break
            }
        }
        return nil
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 17) {
                    if showsHeader {
                        header
                        if !reading.children.isEmpty { children }
                    }
                    if reading.session.agent == "agy" {
                        Text("暂不支持读取 Antigravity 的会话正文")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 6)
                    } else if reading.blocks.isEmpty {
                        Text("没有可显示的消息").foregroundStyle(.secondary)
                    } else {
                        ForEach(blocks(revealingThinking: revealedThinking != nil)) { block in
                            switch block {
                            case let .message(message):
                                if message.kind != .thinking || showThinking || revealedThinking == message.seq {
                                    messageRow(message).id(Anchor.block(block.id))
                                }
                            case let .tools(group):
                                toolGroup(group, proxy: proxy).id(Anchor.block(block.id))
                            }
                        }
                    }
                }
                .padding(22)
                .frame(maxWidth: 900)
                .frame(maxWidth: .infinity)
            }
            .task(id: target?.jump) {
                guard let target else {
                    highlightedMessage = nil
                    revealedThinking = nil
                    return
                }
                let seq = target.jump.seq
                highlightedMessage = seq
                revealedThinking = target.thinking ? seq : nil
                if let groupID = target.groupID, let entryID = target.entryID {
                    expandedGroups.insert(groupID)
                    expandedEntries.insert(entryID)
                    proxy.scrollTo(Anchor.block(groupID), anchor: .center)
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    center(.message(seq), using: proxy)
                } else {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    center(.block(seq), using: proxy)
                }
                try? await Task.sleep(for: .milliseconds(1500))
                if !Task.isCancelled { highlightedMessage = nil }
            }
        }
        .toolbar {
            if !reading.blocks.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Toggle(isOn: $showThinking) {
                        Label("思考过程", systemImage: "brain")
                    }
                    .toggleStyle(.button)
                    .help(showThinking ? "隐藏思考过程" : "显示思考过程")
                        .onChange(of: showThinking) { _, shown in
                            if !shown { revealedThinking = nil }
                        }
                }
            }
        }
    }

    private var header: some View {
        let session = reading.session
        return VStack(alignment: .leading, spacing: 11) {
            if let parent = reading.parent {
                Button {
                    model.openSession(parent.id)
                } label: {
                    Label("父会话：\(parent.title)", systemImage: "arrow.uturn.backward")
                        .lineLimit(1)
                }
                .buttonStyle(.link)
                .help(parent.title)
            }
            Text(session.title)
                .font(.title2.weight(.semibold))
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    AgentLabel(agent: session.agent, model: model, size: 16)
                        .fixedSize()
                    Text(session.cwd.isEmpty ? "工作目录未知" : session.cwd)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(session.cwd)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        time("开始", value: session.startedAt)
                        time("最后活动", value: session.updatedAt)
                        if session.agent != "agy" { Text("\(session.messageCount) 条消息") }
                    }.fixedSize()
                    VStack(alignment: .leading, spacing: 4) {
                        time("开始", value: session.startedAt)
                        time("最后活动", value: session.updatedAt)
                        if session.agent != "agy" { Text("\(session.messageCount) 条消息") }
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            // 已经在这条链路的检查器里时不再显示跳转。
            if let chain = reading.chain, !(model.showingChain && model.chain?.summary.id == chain.chainID) {
                Button {
                    model.openChain(id: chain.chainID, taskID: chain.taskID)
                } label: {
                    Label("所属链路：\(chain.title)", systemImage: "arrow.branch")
                        .lineLimit(1)
                }
                .buttonStyle(.link)
                .font(.caption)
                .help(chain.title)
            }

            HStack(spacing: 8) {
                if let agent = model.agents[session.agent], !agent.terminalResume.isEmpty,
                   session.agent != "claude" || session.parentSessionID == nil {
                    Button {
                        Task {
                            do { try await TerminalLauncher.resume(session, using: agent) }
                            catch { model.report(error) }
                        }
                    } label: {
                        Label("在终端继续", systemImage: "terminal")
                    }
                }
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.sourcePath)])
                } label: {
                    Label("在 Finder 中显示原文件", systemImage: "folder")
                }
                .disabled(!FileManager.default.fileExists(atPath: session.sourcePath))
                .help(session.sourcePath)
            }
            .controlSize(.small)
            Divider()
        }
    }

    private var children: some View {
        DisclosureGroup("子会话（\(reading.children.count)）", isExpanded: $childrenExpanded) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(reading.children) { child in
                    Button {
                        model.openSession(child.id)
                    } label: {
                        HStack(spacing: 7) {
                            AgentBadge(agent: child.agent, model: model, size: 18)
                            Text(child.title).lineLimit(1)
                            Spacer(minLength: 0)
                            RelativeTime(value: child.updatedAt)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(child.title)
                }
            }
            .padding(.vertical, 4)
        }
        .font(.callout)
    }

    private func messageRow(_ message: SessionMessage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                if message.role == .user {
                    Text("用户").fontWeight(.medium)
                } else {
                    AgentLabel(agent: reading.session.agent, model: model, size: 17)
                    if message.kind == .thinking { Text("思考") }
                }
                RelativeTime(value: message.ts)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if message.role == .user {
                Text(verbatim: message.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 8))
            } else if message.kind == .thinking {
                Text(verbatim: message.text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else {
                SessionMarkdown(content: message.text, language: nil)
            }
        }
        .padding(4)
        .background(highlight(message.seq), in: .rect(cornerRadius: 8))
    }

    private func toolGroup(_ group: ToolGroup, proxy: ScrollViewProxy) -> some View {
        let names = group.names.prefix(4).joined(separator: "、") + (group.names.count > 4 ? "…" : "")
        return DisclosureGroup(isExpanded: expansion(group.id, in: $expandedGroups)) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(group.entries) { entry in
                    DisclosureGroup(isExpanded: expansion(entry.id, in: $expandedEntries)) {
                        VStack(alignment: .leading, spacing: 6) {
                            toolText(entry.first, proxy: proxy)
                            ForEach(entry.results) { result in
                                toolText(result, proxy: proxy)
                            }
                        }
                        .padding(.vertical, 5)
                    } label: {
                        Text(verbatim: entry.first.kind == .toolCall ? entry.first.text : "工具结果")
                            .lineLimit(1)
                    }
                }
            }
            .padding(.top, 6)
        } label: {
            Text(group.callCount == 0 ? "工具 · 结果" : "工具 · \(group.callCount) 次调用：\(names)")
                .lineLimit(1)
        }
        .font(.system(.caption, design: .monospaced))
        .foregroundStyle(.secondary)
        .padding(9)
        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 8))
    }

    private func toolText(_ message: SessionMessage, proxy: ScrollViewProxy) -> some View {
        let text = Text(verbatim: message.text)
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(.primary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        return ViewThatFits(in: .vertical) {
            text.fixedSize(horizontal: false, vertical: true)
            ScrollView { text }
        }
        .frame(maxHeight: 180)
        .padding(7)
        .background(highlight(message.seq), in: .rect(cornerRadius: 5))
        .id(Anchor.message(message.seq))
        .onAppear {
            if highlightedMessage == message.seq {
                Task { @MainActor in
                    await Task.yield()
                    if highlightedMessage == message.seq { center(.message(message.seq), using: proxy) }
                }
            }
        }
    }

    private func highlight(_ seq: Int) -> Color {
        highlightedMessage == seq ? .accentColor.opacity(0.16) : .clear
    }

    private func center(_ anchor: Anchor, using proxy: ScrollViewProxy) {
        if reduceMotion { proxy.scrollTo(anchor, anchor: .center) }
        else { withAnimation(.easeOut(duration: 0.22)) { proxy.scrollTo(anchor, anchor: .center) } }
    }

    private func expansion(_ id: Int, in set: Binding<Set<Int>>) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(id) }, set: { expanded in
            if expanded { set.wrappedValue.insert(id) } else { set.wrappedValue.remove(id) }
        })
    }

    private func time(_ title: String, value: TimeInterval) -> some View {
        let formatted = value > 0 ? Date(timeIntervalSince1970: value).formatted(date: .abbreviated, time: .shortened) : "—"
        return Text("\(title) \(formatted)")
    }
}
