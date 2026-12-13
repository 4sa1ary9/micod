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

    @AppStorage("showOrchestration") private var showPanel = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var childrenExpanded = false
    @State private var expandedTurns: Set<Int> = []
    @State private var expandedEntries: Set<Int> = []
    @State private var expandedUser: Int?
    @State private var highlightedMessage: Int?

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
                transcript.overlay(alignment: .topTrailing) {
                    if showPanel, !model.showingChain, let chain = reading.chain {
                        ChainView(model: model, chain: chain, compact: true)
                            .frame(maxWidth: 340)
                            .background(.regularMaterial)
                            .clipShape(.rect(cornerRadius: 16))
                            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.quaternary).allowsHitTesting(false) }
                            .shadow(color: .black.opacity(0.16), radius: 12, y: 5)
                            .padding(.horizontal, 16).padding(.vertical, 8)
                    }
                }
                if let draft { SessionComposer(app: model, reading: reading, draft: draft) }
            }
        }
        .task {
            guard draft == nil else { return }
            do {
                model.drafts[session.id] = try SessionDraft(agent: session.agent)
            } catch { model.report(error) }
        }
        .onChange(of: target?.jump, initial: true) { _, jump in
            if jump != nil { terminal?.isShowing = false }
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            if draft?.running != nil {
                ProgressView().controlSize(.mini)
                Text("运行中").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if !model.showingChain, let chain = reading.chain {
                Button { showPanel.toggle() } label: {
                    VStack(spacing: 3) {
                        ForEach(0..<2) { _ in
                            HStack(spacing: 3) {
                                Circle().strokeBorder(lineWidth: 1.4).frame(width: 6, height: 6)
                                Capsule().frame(width: 9, height: 1.5)
                            }
                        }
                    }
                    .frame(width: 30, height: 28)
                    .contentShape(Rectangle())
                    .background(.primary.opacity(showPanel ? 0.08 : 0), in: .rect(cornerRadius: 7))
                    .overlay(alignment: .topTrailing) {
                        if chain.pendingPlanID != nil || chain.summary.status == .failed {
                            Circle().fill(chain.pendingPlanID != nil ? Color.orange : .red).frame(width: 6, height: 6)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showPanel ? "隐藏编排" : "显示编排")
                .help(chain.summary.title)
            }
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
                        if reading.session.agent == "agy", turns.isEmpty {
                            Text("暂不支持读取 Antigravity 的会话正文")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else if turns.isEmpty {
                            Text(session.nativeID.isEmpty ? "在下方选择主 Agent，发送第一条消息。" : "没有可显示的消息")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(turns) { turn in
                                turnView(turn, width: width, proxy: proxy)
                                    .id(Anchor.turn(turn.id))
                            }
                        }
                        if let status = draft?.status {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("\(model.agentName(session.agent)) · \(status)")
                                Button("停止") { draft?.stop() }.buttonStyle(.link)
                            }.font(.callout).foregroundStyle(.secondary)
                        }
                        if let error = draft?.error {
                            Label(error, systemImage: "exclamationmark.circle")
                                .foregroundStyle(.red).textSelection(.enabled)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(width: width, alignment: .leading)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity)
                }
                .task(id: draft?.turn?.user?.ts) {
                    guard draft?.turn != nil, target == nil || draft?.running != nil else { return }
                    await Task.yield()
                    proxy.scrollTo("bottom", anchor: .bottom)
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
            if !session.sourcePath.isEmpty {
                time("开始", value: session.startedAt, compact: compact).layoutPriority(1)
                time("最后活动", value: session.updatedAt, compact: compact).layoutPriority(1)
                if session.agent != "agy" {
                    Text("\(session.messageCount) 条消息").layoutPriority(1)
                }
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
        TranscriptStep.group(turn.replies.filter { $0.seq != final?.seq })
    }

    private func turnView(_ turn: TranscriptTurn, width: CGFloat, proxy: ScrollViewProxy) -> some View {
        let final = finalReply(for: turn)
        let steps = steps(for: turn, final: final)
        return VStack(alignment: .leading, spacing: 12) {
            if let user = turn.user {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    UserMessageBubble(model: model, reading: reading, message: user, expandedUser: $expandedUser,
                                      highlighted: highlightedMessage == user.seq)
                        .frame(maxWidth: width * 0.8, alignment: .trailing)
                        .modifier(MessageAnchor(seq: user.seq, highlighted: $highlightedMessage, proxy: proxy))
                }
            }
            if !steps.isEmpty {
                process(turn, steps: steps, proxy: proxy)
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
        _ turn: TranscriptTurn, steps: [TranscriptStep], proxy: ScrollViewProxy
    ) -> some View {
        let expanded = expansion(turn.id, in: $expandedTurns)
        return DisclosureGroup(isExpanded: expanded) {
            if expanded.wrappedValue {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(steps) { step in
                        switch step {
                        case let .message(message):
                            let content = Text(verbatim: message.text)
                                .font(.system(size: 12))
                                .lineSpacing(3)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(highlight(message.seq), in: .rect(cornerRadius: 5))
                                .modifier(MessageAnchor(seq: message.seq, highlighted: $highlightedMessage, proxy: proxy))
                            if message.kind == .thinking {
                                DisclosureGroup("思考", isExpanded: expansion(message.seq, in: $expandedEntries)) { content }
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                content
                            }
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
            return
        }
        let seq = jump.seq
        highlightedMessage = seq
        let final = finalReply(for: turn)
        if turn.user?.seq == seq {
            expandedUser = seq
        } else if final?.seq != seq {
            expandedTurns.insert(turn.id)
            expandedEntries.insert(seq)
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
    let model: AppModel
    let reading: ReadingSession
    let message: SessionMessage
    @Binding var expandedUser: Int?
    let highlighted: Bool
    @State private var hovered = false
    @State private var confirmingRestore = false

    private var session: Session { reading.session }
    private var draft: SessionDraft? { model.drafts[session.id] }
    private var destination: SessionDraft.Destination {
        if let anchor = message.forkAfterID { return .branch(anchor) }
        if reading.turns.first?.user?.seq == message.seq { return .fresh }
        return .append
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(verbatim: message.text.trimmingCharacters(in: .newlines))
                .font(.system(size: 14))
                .lineSpacing(3)
                .lineLimit(expandedUser == message.seq ? nil : 4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.horizontal, 13).padding(.vertical, 7)
                .background(Color.accentColor.opacity(0.1), in: .rect(cornerRadius: 14))
                .overlay {
                    if highlighted { RoundedRectangle(cornerRadius: 14).strokeBorder(Color.accentColor) }
                }
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { expandedUser = message.seq })
                .accessibilityAction { expandedUser = message.seq }
            HStack(spacing: 9) {
                Text(messageTime(message.ts)).lineLimit(1)
                actions
            }
            .buttonStyle(.plain).labelStyle(.iconOnly)
            .font(.caption).foregroundStyle(.secondary)
            .frame(height: 22)
            .opacity(hovered ? 1 : 0)
            .allowsHitTesting(hovered)
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu { actions }
        .background {
            if expandedUser == message.seq {
                OutsideClick { expandedUser = nil }.allowsHitTesting(false)
            }
        }
        .alert("恢复到这条消息之前的文件状态？", isPresented: $confirmingRestore) {
            Button("取消", role: .cancel) {}
            Button("恢复文件", role: .destructive) { draft?.rewind(message, in: session, app: model) }
        } message: {
            Text("Claude Code 将在 \(session.cwd) 恢复检查点跟踪的文件，可能覆盖后续修改或删除新建文件。Shell 命令造成的改动可能保留。对话历史不变。")
        }
    }

    @ViewBuilder
    private var actions: some View {
        Button("复制", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(message.text, forType: .string)
        }.help("复制消息")
        if message.seq >= 0, draft != nil, model.resumeBlocked(session) == nil,
           model.terminals[session.id]?.isRunning != true {
            Button("编辑后重发", systemImage: "pencil") {
                prepare(destination, text: message.text)
            }.help("编辑后重发 · \(destination.description)")
            if case .branch = destination {
                Button("从这条消息前分叉", systemImage: "arrow.triangle.branch") {
                    prepare(destination)
                }.help("回到这条消息之前，在新分支继续。保留原会话，不恢复文件。")
            } else if session.agent == "opencode", reading.turns.last?.user?.seq == message.seq {
                Button("从完整会话分叉", systemImage: "arrow.triangle.branch") {
                    prepare(.wholeCopy)
                }.help("从 OpenCode 完整会话分叉，保留所有历史")
            }
            if message.checkpointID != nil {
                Button("恢复文件…", systemImage: "arrow.uturn.backward") {
                    confirmingRestore = true
                }.help("用 Claude 检查点恢复到这条消息之前的文件状态…")
            }
        }
    }

    private func prepare(_ destination: SessionDraft.Destination, text: String = "") {
        guard let draft else { return }
        model.drafts[session.id] = SessionDraft(editing: draft, destination: destination, text: text)
    }
}

// 点击原生文本、输入框或按钮也应收起气泡，并让原控件照常收到点击。
private struct OutsideClick: NSViewRepresentable {
    let dismiss: () -> Void

    final class Coordinator {
        var monitor: Any?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak view] event in
            if let view, event.window !== view.window || !view.bounds.contains(view.convert(event.locationInWindow, from: nil)) {
                dismiss()
            }
            return event
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }
}

private func messageTime(_ value: TimeInterval) -> String {
    value > 0 && value.isFinite
        ? Date(timeIntervalSince1970: value).formatted(date: .abbreviated, time: .standard) : "—"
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
