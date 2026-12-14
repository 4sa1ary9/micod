import AppKit
import MicodCore
import SwiftUI

@Observable @MainActor
final class SessionDraft {
    enum Destination: Equatable {
        case fresh, branch(String), wholeCopy, append

        var description: String {
            switch self {
            case .fresh: "发送时新建会话，不带入原会话历史"
            case .branch: "发送时从这条消息之前分叉，保留原会话，不回退文件"
            case .wholeCopy: "发送时复制完整会话，保留所有历史"
            case .append: "编辑后追加到当前会话，保留所有历史"
            }
        }
    }

    var text = ""
    var model: String?
    var effort: String?
    var permission: PermissionMode
    var running: Runner.Turn?
    var turn: TranscriptTurn?
    var error: String?
    var status: String?
    var fileResult: String?
    var restoring = false
    var previous: SessionDraft?
    var destination: Destination?
    private var forkProcess: Process?
    private var firstSeq = 0

    init(agent: String) throws {
        let settings = try MicodSettings.load()
        permission = settings.permissionOverrides[agent] ?? settings.permissionMode
    }

    init(editing draft: SessionDraft, destination: Destination, text: String) {
        previous = draft.previous ?? draft
        self.destination = destination
        self.text = text
        model = draft.model
        effort = draft.effort
        permission = draft.permission
    }

    func didBindSession() {
        // 分叉前仍在原会话显示发送中的消息，不能拿原会话里的同文消息替换它。
        firstSeq = 0
        previous = nil
        destination = nil
    }

    func stop() {
        running?.stop()
        if let forkProcess, forkProcess.isRunning { forkProcess.terminate() }
    }

    func rewind(_ message: SessionMessage, in session: Session, app: AppModel) {
        guard let agent = app.agents[session.agent], app.resumeBlocked(session) == nil,
              app.terminals[session.id]?.isRunning != true else { return }
        restoring = true
        fileResult = nil
        Task {
            defer { restoring = false }
            do {
                if let owner = await session.externalWriter() {
                    fileResult = owner
                    return
                }
                fileResult = try await Task.detached {
                    try agent.rewindFiles(in: session, before: message)
                }.value
            } catch { fileResult = error.localizedDescription }
        }
    }

    func send(_ reading: ReadingSession, app: AppModel) {
        let session = reading.session
        guard running == nil, let agent = app.agents[session.agent],
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let process = Runner.Turn()
        running = process
        let prompt = text
        text = ""
        error = nil
        fileResult = nil
        status = "正在发送…"
        firstSeq = session.messageCount
        turn = TranscriptTurn(user: SessionMessage(sessionID: session.id, seq: -1, role: .user,
                                                   kind: .text, text: prompt, ts: Date.now.timeIntervalSince1970))
        Task { [permission, model, effort, destination] in
            defer {
                running = nil
                status = nil
                forkProcess = nil
                app.requestSync()
            }
            do {
                var command = agent
                var resumeID = session.nativeID.isEmpty ? nil : session.nativeID
                var needsID = resumeID == nil
                if let destination {
                    switch destination {
                    case .fresh:
                        resumeID = nil
                        needsID = true
                    case .branch(let anchor) where agent.id == "codex":
                        status = "正在创建 Codex 分支…"
                        let server = Process()
                        forkProcess = server
                        let id = try await agent.forkCodex(session, after: anchor, process: server)
                        resumeID = id
                        app.bindSession(session, nativeID: id)
                    case .branch(let anchor):
                        command = try agent.forking(after: anchor)
                        needsID = true
                    case .wholeCopy:
                        command = try agent.forking(after: nil)
                        needsID = true
                    case .append:
                        break
                    }
                }
                status = "正在发送…"
                let (reply, missingID) = try await Task.detached(priority: .userInitiated) { [command, resumeID, needsID] in
                    var environment = ProcessInfo.processInfo.environment
                    if command.id == "claude" { environment["CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING"] = "1" }
                    var waitingForID = needsID
                    let reply = try process.run(agent: command, cwd: session.cwd, sessionID: resumeID,
                                                prompt: prompt, permission: permission, model: model, effort: effort,
                                                environment: environment) { event in
                        if case let .session(id) = event, waitingForID, id != session.nativeID {
                            waitingForID = false
                            DispatchQueue.main.async { app.bindSession(session, nativeID: id) }
                        }
                        DispatchQueue.main.async {
                            if self.running === process { self.receive(event, id: session.id) }
                        }
                    }
                    return (reply, waitingForID)
                }.value
                receive(.final(reply), id: session.id)
                if missingID {
                    error = "Agent 未返回新的会话 ID，请检查原生会话后再发送。"
                    text = prompt
                } else if destination == .append {
                    text = previous?.text ?? ""
                    previous = nil
                    self.destination = nil
                }
            } catch {
                self.error = error.localizedDescription
                text = prompt
            }
        }
    }

    private func receive(_ event: OutputEvent, id: String) {
        guard var turn else { return }
        status = "正在回复…"
        let text: String
        let tool: Bool
        switch event {
        case .activity(let value): text = value; tool = true
        case .text(let value): text = value; tool = false
        case .final(let value):
            while turn.replies.last?.kind == .text { turn.replies.removeLast() }
            text = value
            tool = false
        default: return
        }
        turn.replies.append(SessionMessage(sessionID: id, seq: -2 - turn.replies.count,
                                           role: tool ? .tool : .assistant, kind: tool ? .toolCall : .text,
                                           text: text, ts: Date.now.timeIntervalSince1970))
        self.turn = turn
    }

    func turns(in reading: ReadingSession) -> [TranscriptTurn] {
        guard let turn else { return reading.turns }
        let native = reading.turns
        guard let index = native.lastIndex(where: {
            guard let user = $0.user, user.seq >= firstSeq else { return false }
            return user.text.trimmingCharacters(in: .whitespacesAndNewlines)
                == turn.user?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }) else { return native + [turn] }
        if running == nil, error != nil || native[index].finalReply != nil { return native }
        var turns = native
        turns[index] = turn
        return turns
    }
}

struct SessionComposer: View {
    let app: AppModel
    let reading: ReadingSession
    @Bindable var draft: SessionDraft
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openSettings) private var openSettings
    @State private var lookupError: String?
    @State private var occupied: String?
    @State private var checking = false
    @State private var sendAfterCheck = false
    @State private var completion = PromptCompletion()
    @State private var showingCapabilities = false

    private var appends: Bool { draft.destination == nil || draft.destination == .append }

    private func checkWriter() async {
        guard !checking else { return }
        checking = true
        defer { checking = false; sendAfterCheck = false }
        let writer = appends ? await session.externalWriter() : nil
        guard !Task.isCancelled, app.reading?.session.id == session.id else { return }
        occupied = writer
        if sendAfterCheck, writer == nil, reason == nil { draft.send(reading, app: app) }
    }

    private var session: Session { reading.session }
    private var agent: AgentDefinition? { app.agents[session.agent] }
    private var reason: String? {
        if let reason = app.resumeBlocked(session) { return reason }
        if app.terminals[session.id]?.isRunning == true { return "请在内置终端点击「返回对话」，待终端退出后再发送消息。" }
        if let agent {
            if session.nativeID.isEmpty && agent.start.isEmpty { return "\(agent.name) 不支持新建会话" }
            if !session.nativeID.isEmpty && agent.resume.isEmpty { return "\(agent.name) 不支持续接会话" }
        }
        return lookupError
    }

    private func submit() {
        guard reason == nil, !sendAfterCheck else { return }
        completion.close()
        sendAfterCheck = true
        if !checking { Task { await checkWriter() } }
    }

    var body: some View {
        let reason = reason
        VStack(alignment: .leading, spacing: 9) {
            if let destination = draft.destination, draft.running == nil {
                HStack {
                    Text(destination.description).foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { app.drafts[session.id] = draft.previous }
                        .buttonStyle(.link)
                }.font(.caption)
            }
            if let result = draft.fileResult {
                Text(verbatim: result).font(.callout).textSelection(.enabled)
            }
            if let reason {
                Label(reason, systemImage: draft.running == nil ? "info.circle" : "clock")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .textSelection(.enabled)
                if !draft.text.isEmpty {
                    Text(verbatim: draft.text).lineLimit(3).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } else {
                if let occupied, appends {
                    HStack {
                        Label(occupied, systemImage: "lock").fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("重新检查") { Task { await checkWriter() } }
                            .buttonStyle(.link).disabled(checking)
                    }
                    .font(.callout).foregroundStyle(.secondary)
                }
                MessageInput(text: $draft.text, focusOnAppear: draft.destination != nil,
                             session: session, completion: completion, submit: submit)
                    .id(ObjectIdentifier(draft))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
            }
            HStack(spacing: 6) {
                if session.nativeID.isEmpty {
                    AgentBadge(agent: session.agent, model: app, size: 14)
                    Menu(app.agentName(session.agent)) {
                        ForEach(app.registeredAgents, id: \.id) { item in
                            if item.available {
                                Button(item.name) { app.newSession(cwd: session.cwd, agent: item.id) }
                            } else {
                                Text("\(item.name) · \(item.unavailableReason ?? "未启用")").disabled(true)
                            }
                        }
                        Divider()
                        Button("在设置中管理 Agent…") {
                            app.settingsTab = .agents
                            openSettings()
                        }
                    }
                    .menuStyle(.borderlessButton).fixedSize().disabled(draft.running != nil)
                    .help("选择主 Agent").accessibilityLabel("主 Agent，" + app.agentName(session.agent))
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        picker("模型", placeholder: "默认模型", values: agent?.models ?? [], selection: $draft.model)
                        Menu(draft.permission == .full ? "完全放行" : "Auto") {
                            Picker("权限", selection: $draft.permission) {
                                Text("完全放行").tag(PermissionMode.full)
                                Text("Auto").tag(PermissionMode.auto)
                            }
                            .pickerStyle(.inline)
                        }
                        .menuStyle(.borderlessButton).fixedSize().help("权限")
                        if agent?.effort != nil {
                            picker("思考强度", placeholder: "默认强度",
                                   values: ["low", "medium", "high", session.agent == "codex" ? "xhigh" : "max"],
                                   selection: $draft.effort)
                        }
                    }
                    .labelsHidden().controlSize(.small).foregroundStyle(.secondary).disabled(reason != nil)
                }
                .scrollIndicators(.hidden)
                if let agent, let catalog = completion.catalog {
                    Button("MCP 与 Skill", systemImage: "puzzlepiece.extension") {
                        completion.close()
                        showingCapabilities.toggle()
                    }
                    .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
                    .frame(width: 28, height: 28).help("MCP 与 Skill")
                    .popover(isPresented: $showingCapabilities, arrowEdge: .top) {
                        AgentCapabilities(catalog: catalog, agent: agent)
                    }
                }
                let running = draft.running != nil
                let disabled = !running && (sendAfterCheck || reason != nil
                    || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button {
                    if running { draft.stop() } else { submit() }
                } label: {
                    Image(systemName: running ? "stop.fill" : "arrow.up")
                        .font(.system(size: running ? 12 : 15, weight: .semibold))
                        .foregroundStyle(disabled ? Color.secondary : .white)
                        .frame(width: 29, height: 29)
                        .background(disabled ? Color.primary.opacity(0.07) : Color.accentColor, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(running ? "停止" : "发送")
                .help(running ? "停止" : "发送")
                .disabled(disabled)
            }
        }
        .padding(.horizontal, 15).padding(.top, 14).padding(.bottom, 10)
        .background(colorScheme == .light ? Color.white : Color(nsColor: .controlBackgroundColor),
                    in: .rect(cornerRadius: 21))
        .overlay { RoundedRectangle(cornerRadius: 21).strokeBorder(.primary.opacity(0.1)).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.09), radius: 12, y: 3)
        .overlay(alignment: .topLeading) {
            if completion.visible, reason == nil {
                PromptChoices(completion: completion)
            }
        }
        .frame(maxWidth: 760)
        .padding(.horizontal, 20).padding(.bottom, 18)
        .task(id: session.cwd) {
            let session = session
            let catalog = await Task.detached {
                PromptCatalog(agent: session.agent, cwd: session.cwd)
            }.value
            if !Task.isCancelled { completion.loaded(catalog, session: session) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if reason == nil, appends { Task { await checkWriter() } }
        }
        .task(id: draft.destination) {
            if reason == nil { await checkWriter() }
        }
        .task(id: agent?.executable) {
            guard let agent, agent.available else { return }
            do {
                _ = try await Task.detached { try agent.executableURL() }.value
                lookupError = nil
            } catch { lookupError = error.localizedDescription }
        }
    }

    private func picker(_ name: String, placeholder: String, values: [String], selection: Binding<String?>) -> some View {
        Menu(selection.wrappedValue ?? placeholder) {
            Picker(name, selection: selection) {
                Text(placeholder).tag(nil as String?)
                ForEach(values, id: \.self) { Text($0).tag(Optional($0)) }
            }
            .pickerStyle(.inline)
        }
        .menuStyle(.borderlessButton).fixedSize().help(name)
    }
}

private struct MessageInput: NSViewRepresentable {
    @Binding var text: String
    let focusOnAppear: Bool
    let session: Session
    let completion: PromptCompletion
    let submit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> EditorScrollView {
        let scroll = EditorScrollView()
        scroll.drawsBackground = false
        let editor = scroll.editor
        editor.drawsBackground = false
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.minSize = NSSize(width: 0, height: 36)
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.font = .systemFont(ofSize: 14)
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.heightTracksTextView = false
        editor.setAccessibilityLabel("发送消息")
        editor.delegate = context.coordinator
        scroll.documentView = editor
        if focusOnAppear {
            DispatchQueue.main.async {
                editor.window?.makeFirstResponder(editor)
                editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            }
        }
        return scroll
    }

    func updateNSView(_ scroll: EditorScrollView, context: Context) {
        context.coordinator.input = self
        let editor = scroll.editor
        if !editor.hasMarkedText(), editor.string != text {
            editor.string = text
            editor.needsDisplay = true
            scroll.needsLayout = true
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: EditorScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: nsView.intrinsicContentSize.height)
    }

    final class Editor: NSTextView {
        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            if string.isEmpty && !hasMarkedText() {
                ("发送消息…" as NSString).draw(at: textContainerOrigin, withAttributes: [
                    .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.placeholderTextColor
                ])
            }
        }

        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            needsDisplay = true
        }
    }

    final class EditorScrollView: NSScrollView {
        let editor = Editor()
        private var visibleHeight: CGFloat = 36

        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: visibleHeight)
        }

        override func layout() {
            super.layout()
            // SwiftUI 会用多种宽度试算布局，只有实际视口宽度才决定编辑区和文本容器的宽度。
            let width = contentSize.width
            guard width > 0 else { return }
            let height = editor.measuredTextHeight(for: width, minimum: 36)
            let size = NSSize(width: width, height: height)
            if editor.frame.size != size { editor.setFrameSize(size) }
            if visibleHeight != min(144, height) {
                visibleHeight = min(144, height)
                invalidateIntrinsicContentSize()
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var input: MessageInput
        init(_ input: MessageInput) { self.input = input }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            editor.needsDisplay = true
            if !editor.hasMarkedText() { input.text = editor.string }
            input.completion.update(editor, session: input.session)
            editor.enclosingScrollView?.needsLayout = true
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard input.completion.visible, let editor = notification.object as? NSTextView else { return }
            input.completion.update(editor, session: input.session)
        }

        func textDidEndEditing(_ notification: Notification) {
            input.completion.close()
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText(), NSApp.currentEvent?.modifierFlags.contains(.shift) != true else { return false }
            if input.completion.handle(selector) { return true }
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            input.submit()
            return true
        }
    }
}
