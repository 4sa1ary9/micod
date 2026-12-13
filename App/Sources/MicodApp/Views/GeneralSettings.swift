import AppKit
import MicodCore
import ServiceManagement
import SwiftUI

struct GeneralSettings: View {
    @Bindable var model: AppModel
    private var notifications: AppNotifications { model.notifications }
    @AppStorage("showRunningTaskCount") private var showRunningTaskCount = true
    @AppStorage(AppNotifications.preferenceKey) private var sendNotifications = true
    @State private var status = SMAppService.mainApp.status
    @State private var error: String?

    var body: some View {
        Form {
            Toggle("开机启动", isOn: Binding(
                get: { status == .enabled || status == .requiresApproval },
                set: changeLoginRegistration
            ))
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            } else if status == .requiresApproval {
                Text("请在系统设置的「登录项与扩展」中允许 micod。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Toggle("在菜单栏显示运行中的任务数", isOn: $showRunningTaskCount)
            Toggle("发送通知", isOn: $sendNotifications)
            if notifications.authorization == .denied {
                VStack(alignment: .leading, spacing: 6) {
                    Text("通知已在系统设置中关闭")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("打开通知设置…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
            Section("会话与编排标题") {
                Toggle("自动起名", isOn: $model.automaticNaming)
                Text("会话优先由自己的 Agent 起名，编排用根会话的 Agent。不可用或失败时，按以下顺位尝试其他 Agent。")
                    .font(.caption).foregroundStyle(.secondary)
                VStack(spacing: 8) {
                    ForEach(Array(model.namingOrder.enumerated()), id: \.element) { index, id in
                        if let agent = model.agents[id] {
                            namingRow(agent, at: index)
                        }
                    }
                }
                Text("每次最多处理近 30 天的 20 项。接手的 Agent 会收到目录名、消息片段和编排信息。起名时禁用钩子，不保存原生会话。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("立即起名") { model.nameTitles() }
                        .disabled(model.namingProcess != nil || model.isSyncing)
                    if model.namingProcess != nil { ProgressView().controlSize(.small) }
                    if model.namingPaused { Text("自动起名已暂停").foregroundStyle(.orange) }
                }
                if let result = model.namingResult {
                    Text(result).font(.caption).textSelection(.enabled)
                        .foregroundStyle(model.namingPaused ? Color.red : .secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { status = SMAppService.mainApp.status }
        .task { await notifications.refreshAuthorization() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
            Task { await notifications.refreshAuthorization() }
        }
    }

    private func namingRow(_ agent: AgentDefinition, at index: Int) -> some View {
        HStack(spacing: 8) {
            Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
            AgentLabel(agent: agent.id, model: model, size: 16)
            Spacer()
            if let reason = agent.namingUnavailableReason {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            } else {
                TextField("起名模型", text: Binding(
                    get: { model.titleModels[agent.id] ?? "" },
                    set: { model.titleModels[agent.id] = $0 }
                ), prompt: Text("默认模型"))
                .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 110)
                if agent.id == "codex" {
                    Picker("推理强度", selection: $model.codexNamingEffort) {
                        Text("默认").tag("")
                        ForEach(["low", "medium", "high", "xhigh"], id: \.self) { Text($0).tag($0) }
                    }.labelsHidden().fixedSize().help("推理强度")
                } else if !agent.models.isEmpty {
                    Menu("选择模型") {
                        Button("默认") { model.titleModels[agent.id] = "" }
                        ForEach(agent.models, id: \.self) { name in
                            Button(name) { model.titleModels[agent.id] = name }
                        }
                    }.fixedSize()
                }
            }
            Button("上移 \(agent.name)", systemImage: "chevron.up") {
                model.namingOrder.swapAt(index, index - 1)
            }.labelStyle(.iconOnly).disabled(index == 0)
            Button("下移 \(agent.name)", systemImage: "chevron.down") {
                model.namingOrder.swapAt(index, index + 1)
            }.labelStyle(.iconOnly).disabled(index + 1 == model.namingOrder.count)
        }
        .controlSize(.small)
    }

    private func changeLoginRegistration(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled { try service.register() }
            else { try service.unregister() }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        status = service.status
    }
}
