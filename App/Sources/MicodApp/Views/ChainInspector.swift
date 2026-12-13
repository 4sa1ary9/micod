import AppKit
import MicodCore
import SwiftUI

struct ChainInspector: View {
    let model: AppModel
    let chain: ChainDetail

    var body: some View {
        if let node = chain.nodes.first(where: { $0.id == model.selectedNodeID }) {
            if let session = node.linkedSession {
                ChainConversation(model: model, sessionID: session.id, showsHeader: true)
            } else {
                NodeInspector(model: model, chain: chain, node: node)
                    .id(node.id)
            }
        } else if let agent = chain.rootAgent, let id = chain.rootSessionID {
            ChainConversation(model: model, sessionID: "\(agent):\(id)", showsHeader: true)
        } else {
            ContentUnavailableView("正在同步", systemImage: "arrow.clockwise")
        }
    }
}

private struct NodeInspector: View {
    let model: AppModel
    let chain: ChainDetail
    let node: ChainNode

    private enum Tab: Hashable { case task, result, conversation }

    @State private var tab = Tab.task
    @State private var cancelTarget: TaskRecord?
    @State private var canceling = false
    @State private var error: String?

    private var latest: TaskRecord { node.rounds[node.rounds.count - 1] }
    private var round: TaskRecord { node.rounds.first { $0.id == model.selectedRoundID } ?? latest }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            switch tab {
            case .task: taskPage
            case .result: resultPage
            case .conversation:
                if let id = round.childSessionId, !id.isEmpty {
                    ChainConversation(model: model, sessionID: "\(round.agent):\(id)", showsHeader: false)
                } else {
                    ContentUnavailableView("子会话尚未建立", systemImage: "text.bubble")
                }
            }
        }
        .confirmationDialog("取消任务？", isPresented: Binding(
            get: { cancelTarget != nil },
            set: { if !$0 { cancelTarget = nil } }
        ), titleVisibility: .visible, presenting: cancelTarget) { task in
            Button("取消任务", role: .destructive) { cancel(task) }
        } message: { task in
            Text("将结束 \(model.agentName(task.agent)) 的这次任务，已做的改动不会撤销。")
        }
        .alert("操作失败", isPresented: Binding(
            get: { error != nil },
            set: { if !$0 { error = nil } }
        )) {
            Button("好", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                AgentLabel(agent: node.agent, model: model, size: 19)
                    .lineLimit(1)
                StatusGlyph(status: .task(latest.status))
                Spacer(minLength: 2)
                if latest.status == .queued || latest.status == .running {
                    Button("取消任务") { cancelTarget = latest }
                        .controlSize(.small)
                        .disabled(canceling)
                }
            }
            Text(node.title)
                .font(.headline)
                .lineLimit(2)
                .help(node.title)
                .accessibilityAddTraits(.isHeader)
            if node.rounds.count > 1 {
                Picker("轮次", selection: Binding(
                    get: { round.id },
                    set: { model.selectNode(node.id, roundID: $0) }
                )) {
                    ForEach(Array(node.rounds.enumerated()), id: \.element.id) { index, task in
                        Text("第 \(index + 1) 轮").tag(task.id)
                    }
                }
                .controlSize(.small)
                .fixedSize()
            }
            Picker("节点检查器", selection: $tab) {
                Text("任务").tag(Tab.task)
                Text("结果").tag(Tab.result)
                Text("对话").tag(Tab.conversation)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 380)
        }
        .padding(13)
    }

    private var taskPage: some View {
        let task = round
        let caller = chain.nodes.first { $0.id == node.parentID }?.title ?? "主会话"
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: task.prompt)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 7))
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 9, verticalSpacing: 7) {
                    metadata("模型", value: task.model.flatMap { $0.isEmpty ? nil : $0 } ?? "默认")
                    metadata("推理强度", value: task.effort ?? "—")
                    metadata("权限模式", value: permission(task.permission))
                    metadata("深度", value: String(task.depth))
                    metadata("调用方", value: caller)
                    metadata("工作目录", value: task.cwd)
                    metadata("创建", value: date(task.createdAt))
                    metadata("开始", value: date(task.startedAt))
                    metadata("结束", value: date(task.endedAt))
                }
                .font(.callout)
                .textSelection(.enabled)
                if let deviation = chain.deviationDescription(for: node, model: model) {
                    Label(deviation, systemImage: "arrow.branch").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(chain.concurrentDescriptions(for: node), id: \.self) { description in
                    Label(description, systemImage: "square.stack").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(13)
        }
    }

    private var resultPage: some View {
        let task = round
        let url = chain.logDirectory.appending(component: "\(task.id).log")
        return VStack(spacing: 0) {
            ScrollView {
                // LazyVStack 给 NSTextView 一个确定的宽度；普通 Group 首次测量时宽度为空，Markdown 会被压成很窄的一列。
                LazyVStack(alignment: .leading) {
                    switch task.status {
                    case .done:
                        if let result = task.result, !result.isEmpty {
                            SessionMarkdown(content: result, language: nil)
                        } else {
                            Text("没有回复").foregroundStyle(.secondary)
                        }
                    case .failed:
                        Text(task.error ?? task.result ?? "任务失败").foregroundStyle(.red)
                            .textSelection(.enabled)
                    case .canceled:
                        Text("任务已取消").foregroundStyle(.secondary)
                    case .running, .queued:
                        Text("任务尚未结束").foregroundStyle(.secondary)
                    }
                }
                .padding(13)
            }
            Divider()
            HStack {
                Button {
                    if !NSWorkspace.shared.open(url) { error = "无法打开原始日志。" }
                } label: {
                    Label("查看原始日志", systemImage: "doc.text")
                }
                .disabled(!FileManager.default.fileExists(atPath: url.path))
                Spacer(minLength: 0)
            }
            .padding(10)
        }
    }

    private func metadata(_ label: String, value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).fixedSize()
            Text(value).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func date(_ value: Date?) -> String {
        value?.formatted(date: .abbreviated, time: .standard) ?? "—"
    }

    private func permission(_ value: String) -> String {
        switch value {
        case "full": "完全放行"
        case "auto": "Auto"
        default: value
        }
    }

    private func cancel(_ task: TaskRecord) {
        guard !canceling else { return }
        canceling = true
        Task {
            defer { canceling = false }
            do { try await model.cancelTask(id: task.id) }
            catch { self.error = error.localizedDescription }
        }
    }
}

private struct ChainConversation: View {
    let model: AppModel
    let sessionID: String
    let showsHeader: Bool
    @State private var reading: ReadingSession?
    @State private var error: String?

    private struct Request: Equatable {
        let sessionID: String
        let revision: Int
    }

    var body: some View {
        Group {
            if let reading, reading.session.id == sessionID {
                SessionReader(model: model, reading: reading, showsHeader: showsHeader)
                    .id(sessionID)
            } else if let error {
                ContentUnavailableView("无法读取会话", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else {
                ContentUnavailableView("正在同步", systemImage: "arrow.clockwise")
            }
        }
        .task(id: Request(sessionID: sessionID, revision: model.chainRevision)) {
            do {
                let result = try await model.chainConversation(id: sessionID)
                guard !Task.isCancelled else { return }
                reading = result
                error = nil
            } catch {
                guard !Task.isCancelled else { return }
                reading = nil
                self.error = error.localizedDescription
            }
        }
    }
}
