import AppKit
import ServiceManagement
import SwiftUI

struct GeneralSettings: View {
    @AppStorage("showRunningTaskCount") private var showRunningTaskCount = true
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
        }
        .formStyle(.grouped)
        .onAppear { status = SMAppService.mainApp.status }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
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
