import AppKit
import MicodCore
import SwiftUI

struct ReadingSession: Sendable {
    let session: Session
    let parent: Session?
    let children: [Session]
    let chain: ChainDetail?
    let turns: [TranscriptTurn]

    static func load(id: String, library: SessionLibrary, group: SessionGroup? = nil) throws -> Self? {
        guard let session = try library.session(id: id) else { return nil }
        let parent = try session.parentSessionID.flatMap { try library.session(id: $0) }
        let children = try library.childSessions(of: id)
        let messages = try library.messages(sessionID: id)
        return Self(session: session, parent: parent, children: children,
                    chain: try group.flatMap { try library.sessionChart(for: $0) }, turns: TranscriptTurn.group(messages))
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
        if seconds >= 3600 { return "\(seconds / 3600) 小时 \(seconds / 60 % 60) 分" }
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
    @State private var showingChart = false
    @State private var chartOnRight = false
    @State private var chartClosedAt = Date.distantPast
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
            if let terminal {
                SessionTerminalPane(terminal: terminal, agentName: model.agentName(session.agent), onError: model.report)
            } else {
                GeometryReader { viewport in
                    let width = viewport.size.width
                    let cardWidth = min(324, (width - 760) / 2 - 40)
                    let narrow = cardWidth < 236
                    let chartHeight = min(520, viewport.size.height * 0.58)
                    VStack(spacing: 0) {
                        transcript(width: min(760, width - 40))
                        if let draft { SessionComposer(app: model, reading: reading, draft: draft) }
                    }
                    .overlay(alignment: .topTrailing) {
                        if showPanel, !model.showingChain, let chain = reading.chain {
                            if narrow {
                                // 弹窗锚在阅读区边缘，给正文留出完整的阅读宽度。
                                Color.clear.frame(width: 1, height: 1)
                                    .popover(isPresented: chartPresented, arrowEdge: chartOnRight ? .trailing : .leading) {
                                        ChainView(model: model, chain: chain, compactHeight: chartHeight, chartOnly: true)
                                            .frame(width: chartOnRight ? 300 : 240)
                                    }
                                    .padding(.top, chartHeight / 2 + 64)
                                    .frame(maxWidth: .infinity, alignment: chartOnRight ? .trailing : .leading)
                            } else {
                                panel(chain, width: cardWidth, chartHeight: chartHeight)
                            }
                        }
                    }
                    .onChange(of: narrow) { showingChart = false }
                    .animation(panelAnimation, value: showPanel)
                    .toolbar {
                        if !model.showingChain, reading.chain != nil || draft?.running != nil {
                            ToolbarItem(placement: .primaryAction) { controls(narrow: narrow) }
                        }
                    }
                }
            }
        }
        .task {
            guard draft == nil else { return }
            do {
                model.drafts[session.id] = try SessionDraft(agent: session.agent)
            } catch { model.report(error) }
        }
    }

    /// 弹窗因点击外部关闭时同步记下时间，胶囊按钮据此忽略同一次点击。
    private var chartPresented: Binding<Bool> {
        Binding {
            showingChart
        } set: { open in
            if !open, showingChart { chartClosedAt = .now }
            showingChart = open
        }
    }

    private var panelAnimation: Animation? {
        reduceMotion ? nil : .smooth(duration: 0.22)
    }

    private func panel(_ chain: ChainDetail, width: CGFloat, chartHeight: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return ChainView(model: model, chain: chain, compactHeight: chartHeight)
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .background(.regularMaterial, in: shape)
            .background(.background.opacity(0.6), in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.08)).allowsHitTesting(false) }
            .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
            .shadow(color: .black.opacity(0.06), radius: 2, y: 1)
            .padding(.trailing, 26).padding(.top, 12)
            .transition(.scale(scale: 0.92, anchor: .topTrailing).combined(with: .opacity))
    }

    private func controls(narrow: Bool) -> some View {
        HStack(spacing: 8) {
            if draft?.running != nil {
                ProgressView().controlSize(.mini)
                Text("运行中").foregroundStyle(.secondary)
            }
            if !model.showingChain, let chain = reading.chain {
                if narrow && showPanel {
                    Button {
                        // 点胶囊时弹窗已在按下鼠标时因点击外部而关闭，松开时不要再把它打开。
                        guard showingChart || Date.now.timeIntervalSince(chartClosedAt) > 0.3 else { return }
                        if let window = NSApp.windows.first(where: { $0.frameAutosaveName == "micod-main" }),
                           let screen = window.screen {
                            chartOnRight = screen.visibleFrame.maxX - window.frame.maxX >= 320
                        }
                        showingChart.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            StatusGlyph(status: chain.rootStatus)
                            Text(chain.summary.title).lineLimit(1).frame(maxWidth: 156)
                            Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                                .rotationEffect(.degrees(showingChart ? 180 : 0))
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.primary.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(chain.summary.title)
                    .accessibilityLabel(showingChart ? "折叠图表" : "展开图表")
                    .transition(.scale(scale: 0.9, anchor: .trailing).combined(with: .opacity))
                }
                Button {
                    showingChart = false
                    showPanel.toggle()
                } label: {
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
                    .foregroundStyle(showPanel ? Color.accentColor : .primary)
                    .overlay(alignment: .topTrailing) {
                        if chain.pendingPlanID != nil || chain.summary.status == .failed {
                            Circle().fill(chain.pendingPlanID != nil ? Color.orange : .red).frame(width: 6, height: 6)
                        }
                    }
                }
                .accessibilityLabel(showPanel ? "隐藏编排" : "显示编排")
                .help(chain.summary.title)
                .contextMenu { ChainActions(model: model, chainID: chain.summary.id) }
            }
        }
        .font(.callout)
        .animation(panelAnimation, value: showPanel)
    }

    private func transcript(width: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 30) {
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
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    if draft != nil {
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 14)
                    }
                }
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
                .font(.system(size: 21, weight: .semibold))
                .lineLimit(2)
                .help(session.title)
                .contextMenu { SessionActions(model: model, sessionID: session.id) }
                .accessibilityAddTraits(.isHeader)

            ViewThatFits(in: .horizontal) {
                metadata(session, compact: false).fixedSize(horizontal: true, vertical: false)
                metadata(session, compact: true)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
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
                if compact { Text("–") }
                time("最后活动", value: session.updatedAt, compact: compact).layoutPriority(1)
                if session.agent != "agy" {
                    Text("·")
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
                    .contextMenu { SessionActions(model: model, sessionID: child.id) }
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
        return VStack(alignment: .leading, spacing: 8) {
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
        return VStack(alignment: .leading, spacing: 6) {
            let duration = turn.elapsed.map { " · 用时 \($0)" } ?? ""
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                    expanded.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Text("已处理 \(steps.count) 步\(duration)")
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(expanded.wrappedValue ? 90 : 0))
                }
                .font(.callout).foregroundStyle(.secondary)
                .frame(minHeight: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded.wrappedValue ? "已展开" : "已折叠")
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
                .padding(.leading, 13)
                .overlay(alignment: .leading) { Capsule().fill(.quaternary).frame(width: 2) }
            }
        }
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
        let date = Date(timeIntervalSince1970: value)
        let sameDay = Calendar.current.isDate(Date(timeIntervalSince1970: session.startedAt),
                                              inSameDayAs: Date(timeIntervalSince1970: session.updatedAt))
        let formatted = compact && !sameDay
            ? date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
            : date.formatted(date: compact ? .omitted : .abbreviated, time: .shortened)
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
                .font(.system(size: 14.5))
                .lineSpacing(4)
                .lineLimit(expandedUser == message.seq ? nil : 4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.105), in: .rect(cornerRadius: 16))
                .overlay {
                    if highlighted { RoundedRectangle(cornerRadius: 16).strokeBorder(Color.accentColor) }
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
            .frame(height: 19)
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
