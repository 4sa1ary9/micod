import MicodCore
import SwiftUI

struct PlanReview: View {
    let model: AppModel
    let planID: String
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var plan: Plan?
    @State private var nodes: [PlanNode] = []
    @State private var briefIndex: Int?
    @State private var rejection = false
    @State private var note = ""
    @State private var isSaving = false
    @State private var error: String?

    private var editable: Bool { plan?.status == .pending && !isSaving }
    private var availableAgents: [AgentDefinition] { model.registeredAgents.filter(\.available) }
    private var canConfirm: Bool {
        editable && nodes.allSatisfy { model.agents[$0.agent]?.available == true }
    }

    var body: some View {
        Group {
            if let plan {
                VStack(alignment: .leading, spacing: 12) {
                    header(plan)
                    nodeTable
                    footer(plan)
                }
                .padding(18)
            } else if let error {
                ContentUnavailableView("无法读取方案", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else {
                ProgressView("正在读取方案…")
            }
        }
        .frame(minWidth: 740, minHeight: 420)
        .task(id: model.pendingPlans.map(\.id)) { await load() }
        .sheet(isPresented: $rejection) { rejectionSheet }
        .alert("无法审核方案", isPresented: Binding(
            get: { error != nil && plan != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("好", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private func header(_ plan: Plan) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(plan.title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("版本 \(plan.version)").font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                Text(verbatim: plan.goal)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 62)
        }
    }

    private struct Row: Identifiable {
        let id: Int
    }

    private var nodeTable: some View {
        Table(nodes.indices.map { Row(id: $0) }) {
            TableColumn("节点") { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(nodes[row.id].title).lineLimit(1)
                    Text(nodes[row.id].key).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
                .help(nodes[row.id].title)
            }.width(min: 115, ideal: 150)
            TableColumn("依赖") { row in
                let dependencies = nodes[row.id].dependsOn.joined(separator: "、")
                Text(dependencies.isEmpty ? "—" : dependencies)
                    .lineLimit(1)
                    .help(dependencies)
            }.width(min: 60, ideal: 70)
            TableColumn("Agent") { row in
                agentCell(row.id)
            }.width(min: 125, ideal: 155)
            TableColumn("模型") { row in
                modelCell(row.id)
            }.width(min: 125, ideal: 150)
            TableColumn("任务说明") { row in
                Text(verbatim: nodes[row.id].brief)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .help(nodes[row.id].brief)
                    .onTapGesture(count: 2) { briefIndex = row.id }
                    .popover(isPresented: Binding(
                        get: { briefIndex == row.id }, set: { if !$0 { briefIndex = nil } }
                    )) {
                        ScrollView {
                            Text(verbatim: nodes[row.id].brief)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(14)
                        }
                        .frame(width: 385, height: 210)
                    }
            }.width(min: 145, ideal: 240)
        }
        .frame(minHeight: 190)
    }

    private func agentCell(_ index: Int) -> some View {
        let agent = nodes[index].agent
        return HStack(spacing: 4) {
            changeDot(plan?.nodes[index].agent != agent)
            if editable {
                Picker("Agent", selection: Binding(
                    get: { nodes[index].agent },
                    set: { id in
                        guard id != nodes[index].agent else { return }
                        nodes[index].agent = id
                        if let current = nodes[index].model, model.agents[id]?.models.contains(current) != true {
                            nodes[index].model = nil
                        }
                    }
                )) {
                    if model.agents[agent]?.available != true {
                        AgentLabel(agent: agent, model: model, size: 16)
                            .tag(agent)
                            .disabled(true)
                    }
                    ForEach(availableAgents, id: \.id) { candidate in
                        AgentLabel(agent: candidate.id, model: model, size: 16).tag(candidate.id)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
            } else {
                AgentLabel(agent: agent, model: model, size: 16)
            }
        }
    }

    private func modelCell(_ index: Int) -> some View {
        let models = model.agents[nodes[index].agent]?.models ?? []
        return HStack(spacing: 4) {
            changeDot(plan?.nodes[index].model != nodes[index].model)
            if editable {
                TextField("默认模型", text: Binding(
                    get: { nodes[index].model ?? "" },
                    set: { nodes[index].model = $0.isEmpty ? nil : $0 }
                ))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("模型")
                Menu {
                    Button("默认模型") { nodes[index].model = nil }
                    ForEach(Array(Set(models)).sorted(), id: \.self) { model in
                        Button(model) { nodes[index].model = model }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                }
                .menuIndicator(.hidden)
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("选择模型")
                .accessibilityLabel("选择模型")
            } else {
                Text(nodes[index].model ?? "默认模型").lineLimit(1)
            }
        }
        .controlSize(.small)
    }

    private func changeDot(_ changed: Bool) -> some View {
        Circle().fill(changed ? Color.accentColor : Color.clear)
            .frame(width: 5, height: 5)
            .accessibilityHidden(true)
    }

    private func footer(_ plan: Plan) -> some View {
        HStack {
            if let description = statusDescription(plan) {
                Text(description).font(.callout).foregroundStyle(.secondary)
            } else if !isSaving && !canConfirm {
                Text("请为每个节点选择可用的 Agent").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if isSaving { ProgressView().controlSize(.small) }
            Button("驳回…") { rejection = true }.disabled(!editable)
            Button("确认执行") { decide(confirm: true) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canConfirm)
        }
    }

    private func statusDescription(_ plan: Plan) -> String? {
        switch plan.status {
        case .pending: nil
        case .confirmed: "已确认"
        case .rejected: plan.userNote.map { "已驳回：\($0)" } ?? "已驳回"
        case .superseded: "该方案已被新版本取代"
        }
    }

    private var rejectionSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("驳回方案").font(.headline)
            Text("意见（可选）").font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $note)
                .frame(height: 102)
                .accessibilityLabel("意见")
                .overlay(Rectangle().strokeBorder(.quaternary))
            HStack {
                Spacer()
                Button("取消") { rejection = false }.keyboardShortcut(.cancelAction)
                Button("确认驳回", role: .destructive) {
                    rejection = false
                    decide(confirm: false)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!editable)
            }
        }
        .padding(18)
        .frame(width: 380)
    }

    private func load() async {
        do {
            let updated = try await model.plan(id: planID)
            guard !Task.isCancelled else { return }
            if plan == nil || updated.status != .pending { nodes = updated.nodes }
            plan = updated
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func decide(confirm: Bool) {
        guard editable, !rejection, !confirm || canConfirm else { return }
        let models = nodes.map { node in
            var node = node
            let value = node.model?.trimmingCharacters(in: .whitespacesAndNewlines)
            node.model = value == "" ? nil : value
            return node
        }
        let reason = note.trimmingCharacters(in: .whitespacesAndNewlines)
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                try await model.decidePlan(id: planID, nodes: confirm ? models : nil,
                                           confirm: confirm, note: confirm || reason.isEmpty ? nil : reason)
                dismissWindow(id: "plan", value: planID)
            } catch {
                self.error = error.localizedDescription
                await load()
            }
        }
    }
}
