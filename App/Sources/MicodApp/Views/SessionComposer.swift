import AppKit
import MicodCore
import SwiftUI

@Observable @MainActor
final class SessionDraft {
    var text = ""
    var model: String?
    var effort: String?
    var permission: PermissionMode
    var running: Runner.Turn?
    var turn: TranscriptTurn?
    var error: String?
    private var firstSeq = 0

    init(agent: String) throws {
        let settings = try MicodSettings.load()
        permission = settings.permissionOverrides[agent] ?? settings.permissionMode
    }

    func send(_ reading: ReadingSession, app: AppModel) {
        let session = reading.session
        guard let agent = app.agents[session.agent],
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let process = Runner.Turn()
        running = process
        let prompt = text
        text = ""
        error = nil
        firstSeq = session.messageCount
        turn = TranscriptTurn(user: SessionMessage(sessionID: session.id, seq: -1, role: .user,
                                                   kind: .text, text: prompt, ts: Date.now.timeIntervalSince1970))
        Task { [permission, model, effort] in
            do {
                let (result, boundID) = try await Task.detached(priority: .userInitiated) {
                    let nativeID = session.nativeID.isEmpty ? nil : session.nativeID
                    var boundID = nativeID
                    let result = try process.run(agent: agent, cwd: session.cwd, sessionID: nativeID,
                                                 prompt: prompt, permission: permission, model: model, effort: effort) { event in
                        if case let .session(id) = event, boundID == nil {
                            boundID = id
                            DispatchQueue.main.async { app.bindSession(session, nativeID: id) }
                        } else {
                            DispatchQueue.main.async {
                                if self.running === process { self.receive(event, id: session.id) }
                            }
                        }
                    }
                    return (result, boundID)
                }.value
                receive(.final(result), id: session.id)
                if boundID == nil { error = "Agent 未返回会话 ID，下一条消息将开启新会话。" }
            } catch {
                self.error = error.localizedDescription
                text = prompt
            }
            running = nil
            app.requestSync()
        }
    }

    private func receive(_ event: OutputEvent, id: String) {
        guard var turn else { return }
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
        guard let index = native.firstIndex(where: {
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
    @State private var lookupError: String?
    private var session: Session { reading.session }
    private var agent: AgentDefinition? { app.agents[session.agent] }
    private var reason: String? {
        if let reason = app.resumeBlocked(session) { return reason }
        if app.terminals[session.id]?.isRunning == true { return "内置终端正在运行，请先结束终端再发送消息。" }
        if let agent {
            if session.nativeID.isEmpty && agent.start.isEmpty { return "\(agent.name) 不支持新建会话" }
            if !session.nativeID.isEmpty && agent.resume.isEmpty { return "\(agent.name) 不支持续接会话" }
        }
        return lookupError
    }

    private func submit() {
        guard reason == nil else { return }
        draft.send(reading, app: app)
    }

    var body: some View {
        let reason = reason
        VStack(alignment: .leading, spacing: 9) {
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
                MessageInput(text: $draft.text, submit: submit)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .topLeading) {
                        if draft.text.isEmpty {
                            Text("发送消息…").font(.system(size: 14)).foregroundStyle(.secondary).allowsHitTesting(false)
                        }
                    }
            }
            HStack(spacing: 6) {
                if session.nativeID.isEmpty {
                    Menu {
                        ForEach(app.registeredAgents, id: \.id) { item in
                            Button(item.name) { app.newSession(cwd: session.cwd, agent: item.id) }
                                .disabled(!item.available)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            AgentBadge(agent: session.agent, model: app, size: 15)
                            Text(app.agentName(session.agent))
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
                    .labelsHidden().controlSize(.small).disabled(reason != nil)
                }
                .scrollIndicators(.hidden)
                if draft.running != nil {
                    Button("停止", systemImage: "stop.fill") { draft.running?.stop() }
                } else {
                    Button("发送", systemImage: "arrow.up", action: submit)
                        .disabled(reason != nil || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .buttonStyle(.borderedProminent).buttonBorderShape(.circle).labelStyle(.iconOnly)
        }
        .padding(12)
        .background(.regularMaterial, in: .rect(cornerRadius: 15))
        .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(.quaternary).allowsHitTesting(false) }
        .frame(maxWidth: 760)
        .padding(.horizontal, 16).padding(.bottom, 14)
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
        return scroll
    }

    func updateNSView(_ scroll: EditorScrollView, context: Context) {
        context.coordinator.input = self
        let editor = scroll.editor
        if !editor.hasMarkedText(), editor.string != text {
            editor.string = text
            scroll.needsLayout = true
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: EditorScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: nsView.intrinsicContentSize.height)
    }

    final class EditorScrollView: NSScrollView {
        let editor = NSTextView()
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
            input.text = editor.string
            editor.enclosingScrollView?.needsLayout = true
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText(),
                  NSApp.currentEvent?.modifierFlags.contains(.shift) != true else { return false }
            input.submit()
            return true
        }
    }
}
