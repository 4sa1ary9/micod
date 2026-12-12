import AppKit
import MicodCore
import SwiftUI

struct ReadingSession: Sendable {
    let session: Session
    let parent: Session?
    let children: [Session]
    let chain: ChainDetail?
    let turns: [TranscriptTurn]

    static func load(id: String, library: SessionLibrary) throws -> Self? {
        guard let session = try library.session(id: id) else { return nil }
        let parent = try session.parentSessionID.flatMap { try library.session(id: $0) }
        let children = try library.childSessions(of: id)
        let messages = try library.messages(sessionID: id)
        let chain = try library.sessionChains(sessionIDs: [id])[id]
        return Self(session: session, parent: parent, children: children,
                    chain: try chain.flatMap { try library.chainDetail(id: $0.chainID) }, turns: TranscriptTurn.group(messages))
    }
}

struct TranscriptTurn: Identifiable, Sendable {
    var user: SessionMessage?
    var replies: [SessionMessage] = []

    var id: Int { user?.seq ?? replies[0].seq }

    var finalReply: SessionMessage? {
        guard let last = replies.last, last.role == .assistant, last.kind == .text else { return nil }
        return last
    }

    var elapsed: String? {
        guard let first = user ?? replies.first, let last = replies.last,
              first.ts > 0, last.ts >= first.ts, last.ts.isFinite else { return nil }
        let seconds = Int(last.ts - first.ts)
        return "\(seconds / 60) 分 \(seconds % 60) 秒"
    }

    func contains(_ seq: Int) -> Bool { user?.seq == seq || replies.contains { $0.seq == seq } }

    static func group(_ messages: [SessionMessage]) -> [Self] {
        var turns: [Self] = []
        var current = Self()
        for message in messages {
            if message.role == .user && message.kind == .text {
                if current.user != nil || !current.replies.isEmpty { turns.append(current) }
                current = Self(user: message)
            } else {
                current.replies.append(message)
            }
        }
        if current.user != nil || !current.replies.isEmpty { turns.append(current) }
        return turns
    }
}

private enum TranscriptStep: Identifiable {
    struct ToolEntry {
        let first: SessionMessage
        var results: [SessionMessage] = []
    }

    case message(SessionMessage)
    case tool(ToolEntry)

    var id: Int {
        switch self {
        case let .message(message): message.seq
        case let .tool(entry): entry.first.seq
        }
    }

    static func group(_ messages: [SessionMessage]) -> [Self] {
        var steps: [Self] = []
        var attachResults = false
        var previousKind: SessionMessage.Kind?
        for message in messages {
            switch message.kind {
            case .toolCall:
                // Consecutive calls have no indexed call IDs to identify their results.
                attachResults = previousKind != .toolCall
                steps.append(.tool(ToolEntry(first: message)))
            case .toolResult:
                if attachResults, case var .tool(entry) = steps.last {
                    entry.results.append(message)
                    steps[steps.count - 1] = .tool(entry)
                } else {
                    steps.append(.tool(ToolEntry(first: message)))
                }
            case .text, .thinking:
                attachResults = false
                steps.append(.message(message))
            }
            previousKind = message.kind
        }
        return steps
    }
}

struct SessionReader: View {
    let model: AppModel
    let reading: ReadingSession
    var showsHeader = true

    @AppStorage("showThinking") private var showThinking = false
    @AppStorage("showOrchestration") private var showPanel = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var childrenExpanded = false
    @State private var expandedTurns: [Int: Bool] = [:]
    @State private var expandedEntries: Set<Int> = []
    @State private var expandedUsers: Set<Int> = []
    @State private var highlightedMessage: Int?
    @State private var revealedThinking: Int?

    private enum Anchor: Hashable { case turn(Int), message(Int) }

    private var target: (jump: AppModel.Jump, turn: TranscriptTurn)? {
        guard let jump = model.jump, jump.sessionID == reading.session.id,
              let turn = reading.turns.first(where: { $0.contains(jump.seq) }) else { return nil }
        return (jump, turn)
    }

    private var session: Session { reading.session }
    private var terminal: SessionTerminal? { model.terminals[session.id] }
    private var draft: SessionDraft? { model.drafts[session.id] }
    private var turns: [TranscriptTurn] { draft?.turns(in: reading) ?? reading.turns }

    var body: some View {
        VStack(spacing: 0) {
            if let terminal, terminal.isShowing {
                SessionTerminalPane(terminal: terminal, agentName: model.agentName(session.agent),
                                    canRestart: model.resumeBlocked(session) == nil,
                                    onRestart: { model.resume(session, restart: true) },
                                    onClose: { model.closeTerminal(for: session.id) }, onError: model.report)
            } else {
                controls
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        transcript
                        if let draft { SessionComposer(app: model, reading: reading, draft: draft) }
                    }
                    if showPanel, !model.showingChain, let chain = reading.chain {
                        Divider()
                        ChainView(model: model, chain: chain, compact: true)
                            .frame(minWidth: 300, idealWidth: 320, maxWidth: 340)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
        .task {
            guard draft == nil else { return }
            do {
                let settings = try MicodSettings.load()
                let draft = SessionDraft()
                draft.permission = settings.permissionOverrides[session.agent] ?? settings.permissionMode
                model.drafts[session.id] = draft
            } catch { model.report(error) }
        }
        .onChange(of: target?.jump, initial: true) { _, jump in
            if jump != nil { terminal?.isShowing = false }
        }
        .toolbar {
            if terminal?.isShowing != true, !reading.turns.isEmpty {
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

    private var controls: some View {
        HStack(spacing: 8) {
            if draft?.running != nil {
                ProgressView().controlSize(.mini)
                Text("运行中").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let terminal {
                Button {
                    terminal.isShowing = true
                    terminal.focus()
                } label: {
                    Label(terminal.isRunning ? "终端运行中" : "终端已退出", systemImage: "terminal")
                }
                .buttonBorderShape(.capsule)
            }
            if !model.showingChain, let chain = reading.chain {
                Button { showPanel.toggle() } label: {
                    HStack(spacing: 6) {
                        AgentStack(agents: [chain.rootAgent].compactMap { $0 } + chain.nodes.map(\.agent), model: model)
                        Text(chain.summary.title).lineLimit(1).frame(maxWidth: 160)
                        if chain.summary.status == .running { ProgressView().controlSize(.mini) }
                        if chain.pendingPlanID != nil || chain.summary.status == .failed {
                            Circle().fill(chain.pendingPlanID != nil ? Color.orange : Color.red).frame(width: 7, height: 7)
                        }
                    }.padding(.vertical, 2)
                }
                .buttonBorderShape(.capsule)
                .help(showPanel ? "收起编排" : "显示编排")
            }
            Menu {
                TerminalActions(model: model, session: session)
                Button("在 Finder 中显示原文件") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.sourcePath)])
                }.disabled(!FileManager.default.fileExists(atPath: session.sourcePath))
            } label: {
                Label("更多操作", systemImage: "ellipsis")
            }
            .labelStyle(.iconOnly).menuIndicator(.hidden).fixedSize()
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 16).padding(.top, 10)
    }

    private var transcript: some View {
        GeometryReader { viewport in
            let width = min(760, max(1, viewport.size.width - 40))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 25) {
                        if showsHeader {
                            VStack(alignment: .leading, spacing: 9) {
                                header
                                if !reading.children.isEmpty { children }
                            }
                        }
                        if reading.session.agent == "agy" {
                            Text("暂不支持读取 Antigravity 的会话正文")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else if turns.isEmpty {
                            Text("没有可显示的消息").foregroundStyle(.secondary)
                        } else {
                            ForEach(turns) { turn in
                                turnView(turn, width: width, proxy: proxy)
                                    .id(Anchor.turn(turn.id))
                            }
                        }
                        if let error = draft?.error {
                            Text(error).foregroundStyle(.red).textSelection(.enabled)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(width: width, alignment: .leading)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: draft?.turn?.replies.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: draft?.error) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .task(id: target?.jump) { await revealTarget(using: proxy) }
            }
        }
    }

    private var header: some View {
        let session = reading.session
        return VStack(alignment: .leading, spacing: 10) {
            if let parent = reading.parent {
                Button {
                    model.openSession(parent.id)
                } label: {
                    Label("父会话：\(parent.title)", systemImage: "arrow.uturn.backward")
                        .lineLimit(1)
                }
                .buttonStyle(.link)
                .font(.caption)
                .help(parent.title)
            }
            // 子会话的标题往往是整段任务说明，只显示前两行，完整内容在第一条消息里。
            Text(session.title)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(2)
                .help(session.title)
                .accessibilityAddTraits(.isHeader)

            ViewThatFits(in: .horizontal) {
                metadata(session, compact: false).fixedSize(horizontal: true, vertical: false)
                metadata(session, compact: true)
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Divider()
        }
    }

    private func metadata(_ session: Session, compact: Bool) -> some View {
        HStack(spacing: compact ? 5 : 9) {
            AgentBadge(agent: session.agent, model: model, size: 16)
            Text(session.cwd.isEmpty ? "工作目录未知" : session.cwd)
                .truncationMode(.middle)
                .frame(maxWidth: 245, alignment: .leading)
                .help(session.cwd)
            time("开始", value: session.startedAt, compact: compact).layoutPriority(1)
            time("最后活动", value: session.updatedAt, compact: compact).layoutPriority(1)
            if session.agent != "agy" {
                Text("\(session.messageCount) 条消息").layoutPriority(1)
            }
        }
        .lineLimit(1)
    }

    private var children: some View {
        DisclosureGroup("子会话（\(reading.children.count)）", isExpanded: $childrenExpanded) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(reading.children) { child in
                    Button {
                        model.openSession(child.id)
                    } label: {
                        HStack(spacing: 6) {
                            AgentBadge(agent: child.agent, model: model, size: 16)
                            Text(child.title).lineLimit(1)
                            Spacer(minLength: 0)
                            RelativeTime(value: child.updatedAt)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(child.title)
                }
            }
            .padding(.top, 3)
        }
        .font(.caption)
    }

    private func finalReply(for turn: TranscriptTurn) -> SessionMessage? {
        if turn.id == reading.turns.last?.id && model.delegated(session) { return nil }
        return turn.finalReply
    }

    private func steps(for turn: TranscriptTurn, final: SessionMessage?) -> [TranscriptStep] {
        TranscriptStep.group(turn.replies.filter {
            $0.seq != final?.seq && ($0.kind != .thinking || showThinking || $0.seq == revealedThinking)
        })
    }

    private func turnView(_ turn: TranscriptTurn, width: CGFloat, proxy: ScrollViewProxy) -> some View {
        let final = finalReply(for: turn)
        let steps = steps(for: turn, final: final)
        return VStack(alignment: .leading, spacing: 12) {
            if let user = turn.user {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    UserMessageBubble(message: user, expanded: expansion(user.seq, in: $expandedUsers),
                                      highlighted: highlightedMessage == user.seq)
                        .frame(maxWidth: width * 0.8, alignment: .trailing)
                        .modifier(MessageAnchor(seq: user.seq, highlighted: $highlightedMessage, proxy: proxy))
                }
            }
            if !steps.isEmpty {
                process(turn, steps: steps, defaultExpanded: final == nil, proxy: proxy)
            }
            if let final {
                SessionMarkdown(content: final.text, language: nil)
                    .padding(.vertical, 3)
                    .background(highlight(final.seq), in: .rect(cornerRadius: 6))
                    .help(messageTime(final.ts))
                    .modifier(MessageAnchor(seq: final.seq, highlighted: $highlightedMessage, proxy: proxy))
            }
        }
    }

    private func process(
        _ turn: TranscriptTurn, steps: [TranscriptStep], defaultExpanded: Bool, proxy: ScrollViewProxy
    ) -> some View {
        let expanded = Binding(
            get: { expandedTurns[turn.id] ?? defaultExpanded },
            set: { expandedTurns[turn.id] = $0 }
        )
        return DisclosureGroup(isExpanded: expanded) {
            if expanded.wrappedValue {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(steps) { step in
                        switch step {
                        case let .message(message):
                            Text(verbatim: (message.kind == .thinking ? "思考  " : "") + message.text)
                                .font(.system(size: 12))
                                .lineSpacing(3)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(highlight(message.seq), in: .rect(cornerRadius: 5))
                                .modifier(MessageAnchor(seq: message.seq, highlighted: $highlightedMessage, proxy: proxy))
                        case let .tool(entry):
                            toolEntry(entry, proxy: proxy)
                        }
                    }
                }
                .padding(.top, 8)
            }
        } label: {
            let duration = turn.elapsed.map { " · 用时 \($0)" } ?? ""
            Text("已处理 · \(steps.count) 步\(duration)")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(9)
        .background(.quaternary.opacity(0.32), in: .rect(cornerRadius: 8))
    }

    private func toolEntry(_ entry: TranscriptStep.ToolEntry, proxy: ScrollViewProxy) -> some View {
        DisclosureGroup(isExpanded: expansion(entry.first.seq, in: $expandedEntries)) {
            VStack(alignment: .leading, spacing: 4) {
                toolText(entry.first, proxy: proxy)
                ForEach(entry.results) { result in toolText(result, proxy: proxy) }
            }
            .padding(.vertical, 4)
        } label: {
            Text(verbatim: entry.first.kind == .toolCall ? entry.first.text : "工具结果")
                .lineLimit(1)
                .help(entry.first.kind == .toolCall ? entry.first.text : "工具结果")
        }
        .font(.system(.caption, design: .monospaced))
        .foregroundStyle(.secondary)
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
        .modifier(MessageAnchor(seq: message.seq, highlighted: $highlightedMessage, proxy: proxy))
    }

    private func revealTarget(using proxy: ScrollViewProxy) async {
        guard let (jump, turn) = target else {
            highlightedMessage = nil
            revealedThinking = nil
            return
        }
        let seq = jump.seq
        highlightedMessage = seq
        revealedThinking = turn.replies.contains { $0.seq == seq && $0.kind == .thinking } ? seq : nil
        let final = finalReply(for: turn)
        if turn.user?.seq == seq {
            expandedUsers.insert(seq)
        } else if final?.seq != seq {
            expandedTurns[turn.id] = true
            for step in steps(for: turn, final: final) {
                if case let .tool(entry) = step, entry.first.seq == seq || entry.results.contains(where: { $0.seq == seq }) {
                    expandedEntries.insert(entry.first.seq)
                    break
                }
            }
        }
        proxy.scrollTo(Anchor.turn(turn.id), anchor: .top)
        await Task.yield()
        guard !Task.isCancelled else { return }
        Self.center(seq, using: proxy, reduceMotion: reduceMotion)
        try? await Task.sleep(for: .milliseconds(1500))
        if !Task.isCancelled { highlightedMessage = nil }
    }

    private struct MessageAnchor: ViewModifier {
        let seq: Int
        @Binding var highlighted: Int?
        let proxy: ScrollViewProxy
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        func body(content: Content) -> some View {
            content
                .id(Anchor.message(seq))
                .task {
                    guard highlighted == seq else { return }
                    await Task.yield()
                    if !Task.isCancelled && highlighted == seq {
                        SessionReader.center(seq, using: proxy, reduceMotion: reduceMotion)
                    }
                }
        }
    }

    private func highlight(_ seq: Int) -> Color {
        highlightedMessage == seq ? .accentColor.opacity(0.16) : .clear
    }

    private static func center(_ seq: Int, using proxy: ScrollViewProxy, reduceMotion: Bool) {
        if reduceMotion { proxy.scrollTo(Anchor.message(seq), anchor: .center) }
        else { withAnimation(.easeOut(duration: 0.22)) { proxy.scrollTo(Anchor.message(seq), anchor: .center) } }
    }

    private func expansion(_ id: Int, in set: Binding<Set<Int>>) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(id) }, set: { expanded in
            if expanded { set.wrappedValue.insert(id) } else { set.wrappedValue.remove(id) }
        })
    }

    private func time(_ title: String, value: TimeInterval, compact: Bool) -> some View {
        let formatted = value > 0 ? Date(timeIntervalSince1970: value)
            .formatted(date: compact ? .omitted : .abbreviated, time: .shortened) : "—"
        return Text(compact ? formatted : "\(title) \(formatted)")
            .help("\(title) \(messageTime(value))")
            .accessibilityLabel("\(title) \(messageTime(value))")
    }
}

private struct UserMessageBubble: View {
    let message: SessionMessage
    @Binding var expanded: Bool
    let highlighted: Bool
    @State private var comparisonHeight: CGFloat = 0
    @State private var visibleHeight: CGFloat = 0

    private var text: some View {
        Text(verbatim: message.text)
            .font(.system(size: 14))
            .lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        let fullHeight = expanded ? visibleHeight : comparisonHeight
        let limitedHeight = expanded ? comparisonHeight : visibleHeight
        VStack(alignment: .trailing, spacing: 6) {
            text
                .lineLimit(expanded ? nil : 12)
                .textSelection(.enabled)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { visibleHeight = $0 }
                .background {
                    text
                        .lineLimit(expanded ? 12 : nil)
                        .hidden()
                        .accessibilityHidden(true)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { comparisonHeight = $0 }
                }
            if limitedHeight > 0 && fullHeight > limitedHeight + 0.5 {
                Button(expanded ? "收起" : "展开") { expanded.toggle() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
        .padding(12)
        .background(.quaternary, in: .rect(cornerRadius: 14))
        .overlay {
            if highlighted {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .help(messageTime(message.ts))
    }
}

private func messageTime(_ value: TimeInterval) -> String {
    value > 0 && value.isFinite
        ? Date(timeIntervalSince1970: value).formatted(date: .abbreviated, time: .standard) : "—"
}

struct TerminalActions: View {
    let model: AppModel
    let session: Session

    var body: some View {
        Group {
            Button("在内置终端打开") { model.resume(session) }
            Button("在系统终端打开") { model.resume(session, system: true) }
        }
        .disabled(model.resumeBlocked(session) != nil || model.agents[session.agent]?.terminalResume.isEmpty != false)
    }
}

struct AgentStack: View {
    let agents: [String]
    let model: AppModel

    var body: some View {
        HStack(spacing: -5) {
            ForEach(Array(NSOrderedSet(array: agents).array.prefix(4).compactMap { $0 as? String }), id: \.self) { id in
                AgentBadge(agent: id, model: model, size: 15)
                    .padding(2).background(.background, in: Circle())
            }
        }
    }
}
