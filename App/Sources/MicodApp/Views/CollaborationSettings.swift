import MicodCore
import SwiftUI

struct CollaborationSettings: View {
    let model: AppModel
    @State private var settings: MicodSettings?
    @State private var error: String?

    var body: some View {
        Form {
            if let settings {
                Picker("方案默认模式", selection: field(\.planMode)) {
                    Text("审核").tag(PlanMode.review)
                    Text("自动").tag(PlanMode.auto)
                }
                .pickerStyle(.segmented)

                Section("权限模式") {
                    Picker("默认权限", selection: field(\.permissionMode)) {
                        Text("完全放行").tag(PermissionMode.full)
                        Text("Auto").tag(PermissionMode.auto)
                    }
                    .pickerStyle(.segmented)
                    ForEach(model.registeredAgents, id: \.id) { agent in
                        Picker(selection: Binding(
                            get: { self.settings?.permissionOverrides[agent.id] },
                            set: { value in save { $0.permissionOverrides[agent.id] = value } }
                        )) {
                            Text("跟随默认").tag(nil as PermissionMode?)
                            Text("完全放行").tag(Optional(PermissionMode.full))
                            Text("Auto").tag(Optional(PermissionMode.auto))
                        } label: {
                            AgentLabel(agent: agent.id, model: model)
                        }
                    }
                }

                Stepper("嵌套上限：\(settings.maxDepth)", value: field(\.maxDepth), in: 1...4)

                instructions("子 Agent 前置说明", value: \.childPreamble, resolved: \.resolvedChildPreamble,
                             help: "放在每次委派给子 Agent 的指令之前。")
                instructions("主 Agent 使用原则", value: \.mcpInstructions, resolved: \.resolvedMCPInstructions,
                             help: "作为 MCP instructions 提供给连接 micod 的主 Agent。")
            } else if error == nil {
                ProgressView()
            }

            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .task {
            do { settings = try await Task.detached { try MicodSettings.load() }.value }
            catch { self.error = error.localizedDescription }
        }
    }

    private func field<Value>(_ key: WritableKeyPath<MicodSettings, Value>) -> Binding<Value> {
        Binding(get: { (settings ?? .defaults)[keyPath: key] },
                set: { value in save { $0[keyPath: key] = value } })
    }

    private func instructions(
        _ title: String, value: WritableKeyPath<MicodSettings, String?>,
        resolved: KeyPath<MicodSettings, String>, help: String
    ) -> some View {
        Section {
            TextEditor(text: Binding(
                get: { (settings ?? .defaults)[keyPath: resolved] },
                set: { text in save { $0[keyPath: value] = text } }
            ))
            .font(.system(.body, design: .monospaced))
            .frame(height: 110)
            .accessibilityLabel(title)
        } header: {
            HStack {
                Text(title).help(help)
                Spacer()
                Button("恢复默认") { save { $0[keyPath: value] = nil } }
                    .buttonStyle(.borderless)
                    .disabled(settings?[keyPath: value] == nil)
            }
        }
    }

    private func save(_ change: (inout MicodSettings) -> Void) {
        guard var updated = settings else { return }
        change(&updated)
        do {
            try updated.save()
            settings = updated
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
