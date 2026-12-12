import AppKit
import MicodCore
import SwiftUI

struct SettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        TabView(selection: $model.settingsTab) {
            GeneralSettings(notifications: model.notifications)
                .tabItem { Label("通用", systemImage: "gearshape") }
                .tag(AppModel.SettingsTab.general)
            AgentSettings(model: model)
                .tabItem { Label("Agent", systemImage: "cpu") }
                .tag(AppModel.SettingsTab.agents)
            CollaborationSettings(model: model)
                .tabItem { Label("协作", systemImage: "person.2") }
                .tag(AppModel.SettingsTab.collaboration)
            WorkspaceSettings(model: model)
                .tabItem { Label("工作区", systemImage: "folder") }
                .tag(AppModel.SettingsTab.workspaces)
            IndexSettings(model: model)
                .tabItem { Label("索引", systemImage: "list.bullet.rectangle") }
                .tag(AppModel.SettingsTab.index)
        }
        .frame(width: 675, height: 490)
    }
}

private struct WorkspaceSettings: View {
    let model: AppModel
    private var selection: String? {
        get { model.settingsWorkspaceID }
        nonmutating set { model.settingsWorkspaceID = newValue }
    }
    @State private var deleting: Workspace?
    @State private var showSuggestions = false
    @State private var error: String?

    private var selected: Workspace? { model.workspaces.first { $0.id == selection } }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(model.workspaces, selection: Binding(get: { selection }, set: { selection = $0 })) { workspace in
                    Text(workspace.name).lineLimit(1).tag(workspace.id)
                }
                .listStyle(.plain)
                Divider()
                HStack(spacing: 0) {
                    iconButton("添加工作区", symbol: "plus") { addWorkspace() }
                    Divider().frame(height: 17)
                    iconButton("删除工作区", symbol: "minus") { deleting = selected }
                        .disabled(selected == nil)
                    Spacer()
                }
                .padding(4)
            }
            .frame(width: 178)
            .overlay { Rectangle().strokeBorder(.quaternary) }

            if let selected {
                WorkspaceEditor(workspace: selected, onChange: updateWorkspace)
                    .id(selected.id)
            } else {
                ContentUnavailableView("未选择工作区", systemImage: "folder")
            }
        }
        .padding([.horizontal, .top], 14)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button("从常用目录添加…") { showSuggestions = true }
                Spacer()
                if model.isEditingWorkspaces { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .disabled(model.isEditingWorkspaces)
        .onChange(of: model.workspaces.map(\.id), initial: true) { _, ids in
            if selection.map({ ids.contains($0) }) != true { selection = ids.first }
        }
        .sheet(isPresented: $showSuggestions) { WorkspaceSuggestions(model: model) }
        .confirmationDialog("删除工作区“\(deleting?.name ?? "")”？", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { workspace in
            Button("删除工作区", role: .destructive) {
                save { library in
                    try library.deleteWorkspace(id: workspace.id)
                    return nil
                }
            }
        } message: { _ in
            Text("此工作区下的会话将重新归类。")
        }
        .alert("无法保存工作区", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private func iconButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 24, height: 21)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
        .help(title)
    }

    private func addWorkspace() {
        let names = Set(model.workspaces.map(\.name))
        var name = "新工作区"
        var number = 2
        while names.contains(name) {
            name = "新工作区 \(number)"
            number += 1
        }
        let newName = name
        save { library in try library.createWorkspace(name: newName, roots: []).id }
    }

    private func updateWorkspace(_ id: String, _ name: String?, _ roots: [String]?, _ remotes: [String]?) {
        save { library in
            try library.updateWorkspace(id: id, name: name, roots: roots, gitRemotes: remotes)
            return nil
        }
    }

    private func save(_ change: @escaping @Sendable (SessionLibrary) throws -> String?) {
        Task {
            do {
                if let id = try await model.changeWorkspaces(change) { selection = id }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct WorkspaceEditor: View {
    let workspace: Workspace
    let onChange: (String, String?, [String]?, [String]?) -> Void
    @State private var rootSelection: Int?
    @State private var remoteSelection: Int?
    @State private var addingRemote = false
    @State private var newRemote = ""
    @FocusState private var newRemoteFocused: Bool

    var body: some View {
        Form {
            CommitField("名称", value: workspace.name) { name in
                onChange(workspace.id, name, nil, nil)
            }

            Section("根目录") {
                VStack(spacing: 0) {
                    List(selection: $rootSelection) {
                        ForEach(Array(workspace.roots.enumerated()), id: \.offset) { index, path in
                            Text((path as NSString).abbreviatingWithTildeInPath)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(path)
                                .tag(index)
                        }
                    }
                    .listStyle(.plain)
                    .frame(height: 96)
                    rowButtons(
                        add: "添加根目录", remove: "移除根目录", selection: rootSelection,
                        insert: addRoot
                    ) {
                        guard let rootSelection, workspace.roots.indices.contains(rootSelection) else { return }
                        var roots = workspace.roots
                        roots.remove(at: rootSelection)
                        onChange(workspace.id, nil, roots, nil)
                        self.rootSelection = nil
                    }
                }
            }

            Section("Git remote") {
                VStack(spacing: 0) {
                    List(selection: $remoteSelection) {
                        ForEach(Array(workspace.gitRemotes.enumerated()), id: \.offset) { index, remote in
                            CommitField("Git remote", value: remote) { value in
                                var remotes = workspace.gitRemotes
                                remotes[index] = value
                                onChange(workspace.id, nil, nil, remotes)
                            }
                            .labelsHidden()
                            .tag(index)
                        }
                    }
                    .listStyle(.plain)
                    .frame(height: 96)
                    rowButtons(
                        add: "添加 Git remote", remove: "移除 Git remote", selection: remoteSelection,
                        insert: { newRemote = ""; addingRemote = true }
                    ) {
                        guard let remoteSelection, workspace.gitRemotes.indices.contains(remoteSelection) else { return }
                        var remotes = workspace.gitRemotes
                        remotes.remove(at: remoteSelection)
                        onChange(workspace.id, nil, nil, remotes)
                        self.remoteSelection = nil
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $addingRemote) {
            VStack(alignment: .leading, spacing: 12) {
                Text("添加 Git remote").font(.headline)
                TextField("Git remote", text: $newRemote)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .focused($newRemoteFocused)
                HStack {
                    Spacer()
                    Button("取消") { addingRemote = false }.keyboardShortcut(.cancelAction)
                    Button("添加") {
                        let value = newRemote.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !workspace.gitRemotes.contains(value) {
                            onChange(workspace.id, nil, nil, workspace.gitRemotes + [value])
                        }
                        addingRemote = false
                    }
                    .disabled(newRemote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 385)
            .onAppear { newRemoteFocused = true }
        }
    }

    private func rowButtons(
        add: String, remove: String, selection: Int?, insert: @escaping () -> Void, delete: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Button(action: insert) { Image(systemName: "plus") }
                    .accessibilityLabel(add).help(add)
                Button(action: delete) { Image(systemName: "minus") }
                    .accessibilityLabel(remove).help(remove)
                    .disabled(selection == nil)
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(5)
        }
    }

    private func addRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "添加"
        guard panel.runModal() == .OK else { return }
        let added = panel.urls.map { $0.standardizedFileURL.path }.filter { !workspace.roots.contains($0) }
        if !added.isEmpty { onChange(workspace.id, nil, workspace.roots + added, nil) }
    }
}

private struct CommitField: View {
    let title: String
    let value: String
    let save: (String) -> Void
    @State private var draft: String
    @FocusState private var focused: Bool

    init(_ title: String, value: String, save: @escaping (String) -> Void) {
        self.title = title
        self.value = value
        self.save = save
        _draft = State(initialValue: value)
    }

    var body: some View {
        TextField(title, text: $draft)
            .accessibilityLabel(title)
            .focused($focused)
            .onSubmit { focused = false }
            .onChange(of: focused) { _, focused in
                guard !focused else { return }
                let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty { draft = value }
                else if text != value { save(text) }
            }
            .onChange(of: value) { _, value in
                if !focused { draft = value }
            }
    }
}

private struct IndexSettings: View {
    let model: AppModel

    private struct Row: Identifiable {
        let id: String
        let status: SessionIndexStatus?
    }

    private var rows: [Row] {
        AppModel.agentIDs.map { Row(id: $0, status: model.statuses[$0]) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Table(rows) {
                TableColumn("Agent") { row in
                    AgentLabel(agent: row.id, model: model)
                }.width(min: 101, ideal: 129)
                TableColumn("会话数") { row in
                    Text(row.status.map { String($0.sessionCount) } ?? "—").monospacedDigit()
                }.width(50)
                TableColumn("最近同步") { row in
                    if let status = row.status { RelativeTime(value: status.syncedAt) }
                    else { Text("—").foregroundStyle(.secondary) }
                }.width(min: 75, ideal: 100)
                TableColumn("解析失败") { row in
                    Text(row.status.map { String($0.failureCount) } ?? "—").monospacedDigit()
                }.width(62)
                TableColumn("状态") { row in
                    if let error = row.status?.storageError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .help(error)
                    } else if model.installedAgents.contains(row.id) && row.status != nil {
                        Text("正常")
                    } else if model.installedAgents.contains(row.id) || model.isSyncing && row.status == nil {
                        Text("等待同步").foregroundStyle(.secondary)
                    } else {
                        Text("未安装").foregroundStyle(.secondary)
                    }
                }.width(min: 88, ideal: 155)
            }
            if !model.hiddenSessions.isEmpty {
                Text("已移除的会话").font(.headline)
                List(model.hiddenSessions) { session in
                    HStack {
                        AgentBadge(agent: session.agent, model: model, size: 16)
                        Text(session.title).lineLimit(1)
                        Spacer()
                        Button("恢复") { model.changeVisibility(session, hidden: false) }
                    }
                }
                .frame(maxHeight: 130)
            }
            HStack(spacing: 8) {
                Button("重新索引") { model.requestSync(full: true) }
                    .disabled(model.isSyncing)
                if model.isSyncing {
                    ProgressView().controlSize(.small)
                    Text("正在同步…").foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
    }
}
