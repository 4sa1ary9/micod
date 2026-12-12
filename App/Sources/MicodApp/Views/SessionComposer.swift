import AppKit
import MicodCore
import SwiftUI

@Observable @MainActor
final class SessionDraft {
    var text = ""
    var model: String?
    var effort: String?
    var permission: PermissionMode = .full
    var running: Runner.Turn?
    var turn: TranscriptTurn?
    var error: String?
    private var firstSeq = 0

    func send(_ reading: ReadingSession, app: AppModel) {
        let session = reading.session
        guard app.resumeBlocked(session) == nil, app.terminals[session.id]?.isRunning != true,
              let agent = app.agents[session.agent], !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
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
                let result = try await Task.detached(priority: .userInitiated) {
                    try process.run(agent: agent, cwd: session.cwd, sessionID: session.nativeID,
                                    prompt: prompt, permission: permission, model: model, effort: effort) { event in
                        DispatchQueue.main.async {
                            if self.running === process { self.receive(event, id: session.id) }
                        }
                    }
                }.value
                receive(.final(result), id: session.id)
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
        if app.terminals[session.id]?.isRunning == true { return "内置终端正在运行" }
        return app.resumeBlocked(session) ?? lookupError
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            MessageInput(text: $draft.text, enabled: reason == nil) {
                if reason == nil { draft.send(reading, app: app) }
            }
            .overlay(alignment: .topLeading) {
                if draft.text.isEmpty {
                    Text(reason ?? "发送消息…").foregroundStyle(.secondary).allowsHitTesting(false)
                }
            }
            HStack(spacing: 6) {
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
                    Button("发送", systemImage: "arrow.up") { draft.send(reading, app: app) }
                        .disabled(reason != nil || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .buttonStyle(.borderedProminent).buttonBorderShape(.circle).labelStyle(.iconOnly)
            if !draft.text.isEmpty, let reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(12)
        .background(.regularMaterial, in: .rect(cornerRadius: 15))
        .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(.quaternary) }
        .frame(maxWidth: 760)
        .padding(.horizontal, 16).padding(.bottom, 14)
        .task(id: agent?.executable) {
            guard let agent else { return }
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
    let enabled: Bool
    let submit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let editor = scroll.documentView as! NSTextView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        editor.drawsBackground = false
        editor.isRichText = false
        editor.allowsUndo = true
        editor.font = .systemFont(ofSize: 14)
        editor.textContainer?.lineFragmentPadding = 0
        editor.setAccessibilityLabel("发送消息")
        editor.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.input = self
        let editor = scroll.documentView as! NSTextView
        editor.isEditable = enabled
        if !editor.hasMarkedText(), editor.string != text { editor.string = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, let editor = nsView.documentView as? NSTextView,
              let layout = editor.layoutManager, let container = editor.textContainer else { return nil }
        editor.setFrameSize(NSSize(width: width, height: editor.frame.height))
        layout.ensureLayout(for: container)
        let height = max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY)
        return CGSize(width: width, height: min(144, max(36, ceil(height))))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var input: MessageInput
        init(_ input: MessageInput) { self.input = input }

        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView { input.text = editor.string }
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText(),
                  NSApp.currentEvent?.modifierFlags.contains(.shift) != true else { return false }
            input.submit()
            return true
        }
    }
}
