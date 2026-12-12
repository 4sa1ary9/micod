import AppKit
import ServiceManagement
import SwiftUI

struct GeneralSettings: View {
    let notifications: AppNotifications
    @AppStorage("showRunningTaskCount") private var showRunningTaskCount = true
    @AppStorage(AppNotifications.preferenceKey) private var sendNotifications = true
    @AppStorage(TerminalDestination.preferenceKey) private var terminalDestination = TerminalDestination.embedded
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
            Picker("在终端继续", selection: $terminalDestination) {
                Text("内置终端").tag(TerminalDestination.embedded)
                Text("系统终端").tag(TerminalDestination.system)
            }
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
