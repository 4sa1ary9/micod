import AppKit
import MicodCore
import SwiftUI

struct AgentSettings: View {
    let model: AppModel
    @State private var installPresented = false
    @State private var installStatus: CommandLineInstall.LinkStatus?
    @State private var pathIsConfigured: Bool?
    @State private var pathError: String?
    @State private var installError: String?
    @State private var installing = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                ForEach(model.registeredAgents, id: \.id) { agent in
                    AgentSettingsRow(model: model, agent: agent)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Button("安装命令行工具…") {
                    installError = nil
                    installPresented = true
                }
                .disabled(installStatus == .installed)
                if installStatus == .installed {
                    Label("已安装", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                } else if installStatus == .occupied {
                    Label("安装路径已被占用", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(pathMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(pathError ?? pathMessage)
            }
            .padding(12)
        }
        .sheet(isPresented: $installPresented) { installSheet }
        .task { await refreshInstallStatus() }
    }

    private var pathMessage: String {
        if let pathIsConfigured {
            return pathIsConfigured ? "~/.local/bin 已加入 PATH" : "~/.local/bin 未加入 PATH"
        }
        return pathError == nil ? "正在检查 PATH…" : "无法读取 PATH"
    }

    private var installSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("安装命令行工具").font(.headline)
            LabeledContent("链接", value: CommandLineInstall.link.path)
                .textSelection(.enabled)
            LabeledContent("目标", value: AgentSetup.helper.path)
                .textSelection(.enabled)
            Text(pathMessage).font(.caption).foregroundStyle(.secondary)
            if installStatus == .occupied {
                Text("安装路径已有其他文件。").foregroundStyle(.orange)
            }
            if let installError {
                Text(installError).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                if installing { ProgressView().controlSize(.small) }
                Button(installStatus == .occupied ? "关闭" : "取消") { installPresented = false }
                    .keyboardShortcut(.cancelAction)
                    .disabled(installing)
                Button("安装") { install() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(installStatus != .available || installing)
            }
        }
        .padding(20)
        .frame(width: 490)
        .interactiveDismissDisabled(installing)
        .task { await refreshInstallStatus() }
    }

    private func refreshInstallStatus() async {
        installStatus = await Task.detached { CommandLineInstall.status() }.value
        do {
            pathIsConfigured = try await Task.detached { try CommandLineInstall.directoryIsInPath() }.value
            pathError = nil
        } catch {
            pathIsConfigured = nil
            pathError = error.localizedDescription
        }
    }

    private func install() {
        guard !installing, installStatus == .available else { return }
        installing = true
        Task {
            defer { installing = false }
            do {
                try await Task.detached { try CommandLineInstall.install() }.value
                await refreshInstallStatus()
                installPresented = false
            } catch {
                installError = error.localizedDescription
                await refreshInstallStatus()
            }
        }
    }
}

private struct AgentSettingsRow: View {
    let model: AppModel
    let agent: AgentDefinition
    @State private var info: AgentSetup.Info?
    @State private var availabilityError: String?
    @State private var saving = false
    @State private var reason = ""
    @FocusState private var editingReason: Bool
    @State private var request: RegistrationRequest?

    private var isUnavailable: Bool { agent.unavailableReason?.isEmpty == false }
    private var canChangeRegistration: Bool {
        guard let info else { return false }
        switch info.registration {
        case .registered(let file, _) where agent.id == "opencode": return file != nil
        case .unsupported, .failed: return false
        default: return info.executable != nil
        }
    }

    var body: some View {
        Section {
            Toggle("启用", isOn: Binding(
                get: { agent.enabled },
                set: { update(enabled: $0, reason: agent.unavailableReason) }
            ))
            .disabled(model.isUpdatingRegistry || saving)
            Toggle("暂不可用", isOn: Binding(
                get: { isUnavailable },
                set: { update(enabled: agent.enabled, reason: $0 ? "暂不可用" : nil) }
            ))
            .disabled(model.isUpdatingRegistry || saving)
            if isUnavailable {
                TextField("暂不可用原因", text: $reason)
                    .focused($editingReason)
                    .onSubmit { editingReason = false; saveReason() }
                    .onChange(of: editingReason) { _, editing in
                        if !editing { saveReason() }
                    }
                    .disabled(model.isUpdatingRegistry || saving)
            }
            if let availabilityError {
                Text(availabilityError).font(.caption).foregroundStyle(.red)
            }

            LabeledContent("可执行文件") {
                if let info {
                    Text(info.executable?.path ?? "未找到")
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(info.executable?.path ?? "")
                } else { ProgressView().controlSize(.small) }
            }
            if let version = info?.version {
                LabeledContent("版本", value: version)
                    .textSelection(.enabled)
            }
            LabeledContent("MCP 注册") {
                HStack(spacing: 8) {
                    Text(registrationLabel).foregroundStyle(.secondary)
                    Button(info?.registration.isRegistered == true ? "撤销注册…" : "注册到 Agent…",
                           action: presentRegistration)
                        .disabled(!canChangeRegistration)
                }
            }
            // 放在单行上并用 item 传值：挂在 Form 的 Section 上时，sheet 读到的是旧状态，内容为空。
            .sheet(item: $request) { request in
                RegistrationSheet(request: request) { await refresh() }
            }
        } header: {
            AgentLabel(agent: agent.id, model: model)
        }
        .task(id: agent.executable) { await refresh() }
        .onChange(of: agent.unavailableReason, initial: true) { _, value in
            if !editingReason { reason = value ?? "" }
        }
    }

    private var registrationLabel: String {
        guard let info else { return "正在检测…" }
        switch info.registration {
        case .registered: return "已注册"
        case .unregistered: return "未注册"
        case .unsupported: return "不支持"
        case let .failed(message): return message
        }
    }

    private func presentRegistration() {
        guard let info else { return }
        let withdraw = info.registration.isRegistered
        if agent.id == "opencode", case let .registered(file, key) = info.registration, let file {
            request = RegistrationRequest(agent: agent, withdraw: true, command: nil, manualFile: file, manualKey: key)
        } else if let executable = info.executable,
                  let command = AgentSetup.mcpCommand(agent: agent.id, executable: executable, registered: withdraw) {
            request = RegistrationRequest(agent: agent, withdraw: withdraw, command: command, manualFile: nil, manualKey: nil)
        }
    }

    private func refresh() async {
        let agent = agent
        let info = await Task.detached(priority: .utility) { AgentSetup.inspect(agent) }.value
        if !Task.isCancelled { self.info = info }
    }

    private func saveReason() {
        let value = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        if isUnavailable, value != agent.unavailableReason {
            update(enabled: agent.enabled, reason: value.isEmpty ? "暂不可用" : value)
        }
    }

    private func update(enabled: Bool, reason: String?) {
        guard !saving, !model.isUpdatingRegistry else { return }
        saving = true
        availabilityError = nil
        Task {
            defer { saving = false }
            do { try await model.updateAvailability(id: agent.id, enabled: enabled, reason: reason) }
            catch { availabilityError = error.localizedDescription }
        }
    }
}

private struct RegistrationRequest: Identifiable {
    let id = UUID()
    let agent: AgentDefinition
    let withdraw: Bool
    let command: SetupCommand?
    let manualFile: URL?
    let manualKey: String?
}

private struct RegistrationSheet: View {
    let request: RegistrationRequest
    let finished: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var result: SetupCommand.Result?
    @State private var commandError: String?
    @State private var executing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.withdraw ? "撤销 \(request.agent.name) 的 MCP 注册" : "注册到 \(request.agent.name)")
                .font(.headline)
            if let manualFile = request.manualFile {
                Text(request.manualKey.map { "请在配置中手动删除 \($0)。" } ?? "请在配置中手动删除 micod 的 MCP 条目。")
                Text(manualFile.path)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                HStack {
                    Spacer()
                    Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([manualFile]) }
                }
            } else if let command = request.command {
                Text(verbatim: command.display)
                    .font(.system(.callout, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 6))
                    .textSelection(.enabled)
                if let result {
                    Text(result.timedOut ? "命令超时，退出码 \(result.exitCode)" : "退出码 \(result.exitCode)")
                        .font(.callout)
                    ScrollView {
                        Text(verbatim: result.output.isEmpty ? "没有输出" : result.output)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 133)
                }
                if let commandError {
                    Text(commandError).font(.callout).foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    if executing { ProgressView().controlSize(.small) }
                    Button(result == nil ? "取消" : "关闭") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(executing)
                    if result == nil {
                        Button("执行") { execute(command) }.keyboardShortcut(.defaultAction).disabled(executing)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 515)
        .interactiveDismissDisabled(executing)
    }

    private func execute(_ command: SetupCommand) {
        guard !executing else { return }
        commandError = nil
        executing = true
        let removing = request.withdraw
        let id = request.agent.id
        Task {
            defer { executing = false }
            do {
                result = try await Task.detached {
                    if !removing && !FileManager.default.isExecutableFile(atPath: AgentSetup.helper.path) {
                        throw SetupError(message: "应用包中找不到 micod 命令行工具。")
                    }
                    let registration = try AgentSetup.detectMCP(id, executable: command.executable)
                    switch registration {
                    case .registered where removing, .unregistered where !removing:
                        return try command.run(timeout: 30)
                    case let .failed(message):
                        throw SetupError(message: message)
                    default:
                        throw SetupError(message: "MCP 注册状态已变化，请重新打开确认窗口。")
                    }
                }.value
                await finished()
            } catch {
                commandError = error.localizedDescription
                await finished()
            }
        }
    }

}
