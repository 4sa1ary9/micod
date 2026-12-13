import AppKit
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
                Picker("起名 Agent", selection: $model.namingAgent) {
                    ForEach(model.registeredAgents, id: \.id) { agent in
                        if let reason = agent.namingUnavailableReason {
                            Text("\(agent.name) · \(reason)").tag(agent.id).disabled(true)
                        } else {
                            Text(agent.name).tag(agent.id)
                        }
                    }
                }
                HStack {
                    TextField("模型", text: $model.namingModel, prompt: Text("默认"))
                    if let models = model.agents[model.namingAgent]?.models, !models.isEmpty {
                        Menu("选择模型") {
                            Button("默认") { model.namingModel = "" }
                            ForEach(models, id: \.self) { name in
                                Button(name) { model.namingModel = name }
                            }
                        }.fixedSize()
                    }
                }
                Text("同步后将最近 30 天待起名的目录名、消息片段及编排信息交给所选 Agent，每次最多 20 项。起名时禁用钩子，不保存原生会话。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("立即起名") { model.nameTitles() }
                        .disabled(model.namingProcess != nil || model.isSyncing
                                  || model.agents[model.namingAgent]?.namingUnavailableReason != nil)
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
