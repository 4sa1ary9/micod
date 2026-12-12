import AppKit
import MicodCore
import SwiftUI

struct SessionSidebar: View {
    let model: AppModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var deletingWorkspace: Workspace?
    @FocusState private var searchFocused: Bool
    @State private var workspaceExpansion = UserDefaults.standard.dictionary(forKey: "sidebarWorkspaceExpansion") as? [String: Bool] ?? [:]
    @State private var expandedProjects: Set<String> = []
    @State private var chainExpansion = UserDefaults.standard.dictionary(forKey: "sidebarChainExpansion") as? [String: Bool] ?? [:]

    private var selectedSessionID: String? { model.showingChain ? nil : model.sessionID }

    private var orderedWorkspaces: [Workspace] {
        model.workspaces.sorted {
            let lhs = model.sessionGroups[$0.id]?.first?.updatedAt ?? 0
            let rhs = model.sessionGroups[$1.id]?.first?.updatedAt ?? 0
            if lhs != rhs { return lhs > rhs }
            return $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            SidebarButton { newWorkspace() } label: {
                Label("新建工作区", systemImage: "folder.badge.plus")
                    .font(.callout).foregroundStyle(.secondary).frame(minHeight: 30)
            }
            .padding(.horizontal, 8)
            .disabled(model.isEditingWorkspaces)
            TimelineView(.periodic(from: .now, by: 60)) { context in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if model.isSearching {
                            if model.isLoadingSearch {
                                statusMessage { ProgressView().controlSize(.small) }
                            } else if model.hits.isEmpty {
                                statusMessage { Text("没有匹配的结果") }
                            } else {
                                ForEach(model.hits) { hit in
                                    searchRow(hit, now: context.date)
                                }
                            }
                        } else if model.isLoadingGroups {
                            statusMessage { ProgressView().controlSize(.small) }
                        } else {
                            ForEach(orderedWorkspaces) { workspace in
                                project(id: workspace.id, name: workspace.name, icon: "folder", now: context.date)
                            }
                            project(id: nil, name: "未归类", icon: "tray", now: context.date)
                            if model.workspaces.isEmpty {
                                SidebarButton { model.showSuggestions = true } label: {
                                    Label("从常用目录添加…", systemImage: "folder.badge.plus")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }
            footer
        }
        .alert("重命名", isPresented: Binding(
            get: { model.renameTarget != nil }, set: { if !$0 { model.renameTarget = nil } }
        ), presenting: model.renameTarget) { target in
            TextField("标题", text: Binding(get: { model.renameText }, set: { model.renameText = $0 }))
            Button("取消", role: .cancel) {}
            Button("保存") { model.rename(target) }
                .disabled(model.renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("删除工作区？", isPresented: Binding(
            get: { deletingWorkspace != nil }, set: { if !$0 { deletingWorkspace = nil } }
        ), presenting: deletingWorkspace) { workspace in
            Button("取消", role: .cancel) {}
            Button("删除工作区", role: .destructive) {
                Task {
                    do {
                        try await model.changeWorkspaces {
                            try $0.deleteWorkspace(id: workspace.id)
                            return nil
                        }
                    } catch { model.report(error) }
                }
            }
        } message: { workspace in
            Text("“\(workspace.name)”中的会话会移到“未归类”，匹配其他工作区的会话会重新归类。不会删除会话或文件。")
        }
        .alert("删除会话？", isPresented: Binding(
            get: { model.deletingSession != nil }, set: { if !$0 { model.deletingSession = nil } }
        ), presenting: model.deletingSession) { session in
            Button("取消", role: .cancel) {}
            Button("删除会话", role: .destructive) { model.changeVisibility(session, hidden: true, delete: true) }
        } message: { session in
            Text("\(model.agentName(session.agent)) · \(session.title)\n\(model.agents[session.agent]?.deletionDescription(session) ?? "")")
        }
        .onChange(of: model.searchFocusRequest) { _, _ in searchFocused = true }
    }

    private func newWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "新建工作区"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                if let id = try await model.changeWorkspaces({
                    try $0.createWorkspace(name: url.lastPathComponent, roots: [url.path]).id
                }) {
                    workspaceExpansion[id] = true
                    model.setQuery("")
                }
            } catch { model.report(error) }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("搜索会话", text: Binding(get: { model.query }, set: model.setQuery))
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onExitCommand {
                        if model.query.isEmpty { searchFocused = false } else { model.setQuery("") }
                    }
                if !model.query.isEmpty {
                    Button {
                        model.setQuery("")
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(7)
            .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 7))

            Menu {
                Picker("Agent", selection: Binding(get: { model.agent }, set: model.selectAgent)) {
                    Text("全部").tag(nil as String?)
                    ForEach(model.registeredAgents, id: \.id) { agent in
                        AgentLabel(agent: agent.id, model: model).tag(Optional(agent.id))
                    }
                }
                .pickerStyle(.inline)
            } label: {
                if let agent = model.agent {
                    AgentBadge(agent: agent, model: model, size: 15)
                } else {
                    Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("筛选 Agent")
            .accessibilityValue(model.agent.map(model.agentName) ?? "全部")
            .help("筛选 Agent · \(model.agent.map(model.agentName) ?? "全部")")
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
    }

    private func project(id: String?, name: String, icon: String, now: Date) -> some View {
        let key = id ?? "unassigned"
        let all = model.sessionGroups[id] ?? []
        let latest = all.first?.updatedAt ?? 0
        let expanded = workspaceExpansion[key] ?? (latest > 0 && now.timeIntervalSince1970 - latest < 7 * 86_400)
        let groups = model.agent.map { agent in all.filter { $0.root.session.agent == agent } } ?? all
        let more = expandedProjects.contains(key) || groups.dropFirst(8).contains {
            $0.sessions.contains { $0.id == selectedSessionID }
        }

        return LazyVStack(alignment: .leading, spacing: 3) {
            SidebarButton {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                    workspaceExpansion[key] = !expanded
                }
                UserDefaults.standard.set(workspaceExpansion, forKey: "sidebarWorkspaceExpansion")
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .frame(width: 10)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .foregroundStyle(.secondary)
                    Image(systemName: icon).foregroundStyle(.secondary)
                    Text(name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                }
                .frame(minHeight: 26)
            }
            .contextMenu {
                if let workspace = model.workspaces.first(where: { $0.id == id }) {
                    Button("工作区设置…") {
                        model.settingsWorkspaceID = workspace.id
                        model.settingsTab = .workspaces
                        openSettings()
                    }
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting(workspace.roots.map { URL(fileURLWithPath: $0) })
                    }.disabled(workspace.roots.isEmpty)
                    Button("删除工作区…", role: .destructive) { deletingWorkspace = workspace }
                }
            }
            .help(name)
            .accessibilityLabel(name)
            .accessibilityValue(expanded ? "已展开" : "已折叠")
            if expanded {
                ForEach(groups.prefix(more ? groups.count : 8)) { group in
                    if let chainID = group.chainID {
                        card(group, chainID: chainID, now: now)
                    } else {
                        SidebarSessionRow(model: model, node: group.root, now: now)
                    }
                }
                if !more && groups.count > 8 {
                    SidebarButton { expandedProjects.insert(key) } label: {
                        Text("显示更多").font(.caption).foregroundStyle(.secondary)
                            .padding(.leading, 17)
                            .frame(minHeight: 24)
                    }
                }
            }
        }
    }

    private func card(_ group: SessionGroup, chainID: String, now: Date) -> some View {
        let expanded = chainExpansion[chainID] ?? (group.chainStatus == .running || group.hasPendingPlan
            || now.timeIntervalSince1970 - group.updatedAt < 86_400)
        return VStack(spacing: 1) {
            HStack(spacing: 0) {
                SidebarButton { model.openOrchestration(group) } label: {
                    HStack(spacing: 6) {
                        AgentStack(agents: [group.root.session.agent] + group.delegated.map(\.agent), model: model)
                        Text(group.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 0)
                        if group.hasPendingPlan { StatusGlyph(status: .pendingPlan) }
                        if group.lastTaskFailed { StatusGlyph(status: .task(.failed)) }
                        if group.chainStatus == .running { ProgressView().controlSize(.mini) }
                    }.frame(minHeight: 34)
                }
                .help(group.title)
                .contextMenu {
                    Button("打开主会话") { model.openSession(group.root.id) }
                    Button("显示编排") { model.openOrchestration(group) }
                    Button("进入全尺寸链路视图") { model.openChain(id: chainID) }
                    Divider()
                    TitleActions(model: model, target: .chain(chainID), title: group.title)
                }
                Button {
                    chainExpansion[chainID] = !expanded
                    UserDefaults.standard.set(chainExpansion, forKey: "sidebarChainExpansion")
                } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption).foregroundStyle(.secondary).frame(width: 24, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "折叠编排" : "展开编排")
            }
            if expanded {
                SidebarSessionRow(model: model, node: group.root, now: now,
                                  status: group.chainStatus.map(StatusGlyph.Status.chain))
                ForEach(group.delegated) { task in
                    Group {
                        if let node = task.node {
                            SidebarSessionRow(model: model, node: node, now: now, status: .task(task.status),
                                              updatedAt: task.updatedAt)
                        } else {
                            HStack(spacing: 7) {
                                AgentBadge(agent: task.agent, model: model, size: 16)
                                Text(task.title).lineLimit(1)
                                Spacer(minLength: 0)
                                StatusGlyph(status: .task(task.status))
                                SidebarTime(value: task.updatedAt, now: now)
                            }
                            .foregroundStyle(.secondary).padding(.horizontal, 7).frame(minHeight: 31)
                            .help(task.title)
                        }
                    }
                    .padding(.leading, CGFloat(task.depth) * 13)
                }
            }
        }
        .padding(4)
        .background(Color.primary.opacity(0.055), in: .rect(cornerRadius: 11))
    }

    private func searchRow(_ hit: SessionSearchHit, now: Date) -> some View {
        SidebarButton(selected: model.selectedHitID == hit.id) { model.selectHit(hit) } label: {
            HStack(alignment: .top, spacing: 8) {
                AgentBadge(agent: hit.agent, model: model, size: 16)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(hit.title).font(.system(size: 13)).lineLimit(1)
                        Spacer(minLength: 0)
                        SidebarTime(value: hit.ts, now: now)
                    }
                    Text(highlightedSnippet(hit.snippet))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(.vertical, 4)
        }
        .contextMenu {
            if let session = model.sessionGroups.values.joined().flatMap(\.sessions).first(where: { $0.id == hit.sessionID }) {
                SessionActions(model: model, session: session)
            }
        }
        .help(hit.title)
    }

    private func highlightedSnippet(_ value: String) -> AttributedString {
        var snippet = AttributedString()
        for (index, part) in value.components(separatedBy: SessionSearchHit.highlightStart).enumerated() {
            let segments = part.split(separator: Character(SessionSearchHit.highlightEnd), maxSplits: 1, omittingEmptySubsequences: false)
            if let first = segments.first {
                var text = AttributedString(first)
                if index > 0 {
                    text.font = .caption.bold()
                    text.backgroundColor = Color.accentColor.opacity(0.22)
                }
                snippet += text
            }
            if segments.count == 2 { snippet += AttributedString(segments[1]) }
        }
        return snippet
    }

    private func statusMessage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let first = model.pendingPlans.first {
                Button {
                    AppDelegate.activate()
                    openWindow(id: "plan", value: first.id)
                } label: {
                    HStack(spacing: 6) {
                        StatusGlyph(status: .pendingPlan)
                        Text("\(model.pendingPlans.count) 个方案待确认")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 6) {
                if model.isSyncing {
                    ProgressView().controlSize(.small).scaleEffect(0.8).frame(width: 13, height: 13)
                    Text("正在同步…")
                } else if let lastSync = model.statuses.values.map(\.syncedAt).max() {
                    Image(systemName: "checkmark.circle")
                    Text("已同步")
                    RelativeTime(value: lastSync)
                } else {
                    Image(systemName: "arrow.clockwise")
                    Text("等待同步")
                }
                Spacer(minLength: 0)
                if model.namingPaused {
                    Button("起名已暂停") {
                        model.settingsTab = .general
                        openSettings()
                    }
                    .foregroundStyle(.orange)
                    .help(model.namingResult ?? "")
                }
                if model.statuses.values.contains(where: { $0.storageError != nil }) {
                    Button {
                        model.settingsTab = .index
                        openSettings()
                    } label: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain)
                    .help("查看索引错误")
                    .accessibilityLabel("查看索引错误")
                }
            }
            .foregroundStyle(.secondary)
        }
        .font(.caption)
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
    }
}

private struct SidebarSessionRow: View {
    let model: AppModel
    let node: SessionGroup.Node
    let now: Date
    var status: StatusGlyph.Status?
    var updatedAt: TimeInterval?
    var number: Int?
    @State private var expanded = false

    var body: some View {
        let session = node.session
        let selected = !model.showingChain && model.sessionID == session.id
        SidebarButton(selected: selected) { model.openSession(session.id) } label: {
            HStack(spacing: 7) {
                if let number {
                    Text("\(number).").monospacedDigit().foregroundStyle(.secondary)
                } else {
                    AgentBadge(agent: session.agent, model: model, size: 16)
                }
                Text(session.title).lineLimit(1)
                    .foregroundStyle(number == nil ? Color.primary : .secondary)
                Spacer(minLength: 0)
                if model.terminals[session.id]?.isRunning == true {
                    Image(systemName: "terminal").font(.caption2).help("内置终端运行中")
                }
                if model.drafts[session.id]?.running != nil {
                    ProgressView().controlSize(.mini)
                } else if let status {
                    StatusGlyph(status: status)
                }
                if number == nil { SidebarTime(value: updatedAt ?? session.updatedAt, now: now) }
            }
            .font(.system(size: number == nil ? 13 : 12))
            .frame(minHeight: number == nil ? 32 : 26)
        }
        .help(session.title)
        .contextMenu { SessionActions(model: model, session: session) }
        if !node.children.isEmpty {
            VStack(spacing: 1) {
                if node.children.count > 3 {
                    SidebarButton { expanded.toggle() } label: {
                        Label("\(node.children.count) 个子代理", systemImage: expanded ? "chevron.down" : "chevron.right")
                            .font(.caption).foregroundStyle(.secondary).frame(minHeight: 25)
                    }
                }
                if expanded || node.children.count <= 3 {
                    ForEach(Array(node.children.enumerated()), id: \.element.id) { index, child in
                        SidebarSessionRow(model: model, node: child, now: now, number: index + 1)
                    }
                }
            }.padding(.leading, 16)
        }
    }
}

private struct TitleActions: View {
    let model: AppModel
    let target: TitleTarget
    let title: String

    var body: some View {
        Button("重命名…") { model.beginRename(target, title: title) }
        Button("重新起名") { model.nameTitles(target) }.disabled(model.namingProcess != nil)
    }
}

private struct SessionActions: View {
    let model: AppModel
    let session: Session

    var body: some View {
        TerminalActions(model: model, session: session)
        Divider()
        TitleActions(model: model, target: .session(session.id), title: session.title)
        Button("在 Finder 中显示工作目录") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.cwd)])
        }.disabled(!FileManager.default.fileExists(atPath: session.cwd))
        Button("拷贝会话 ID") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(session.nativeID, forType: .string)
        }
        Divider()
        Button("移除") { model.changeVisibility(session, hidden: true) }
        Button("删除会话…", role: .destructive) { model.deletingSession = session }
            .disabled(!model.canDelete(session))
        if let reason = model.agents[session.agent]?.deletionUnavailable(session) {
            Text(reason).foregroundStyle(.secondary)
        }
    }
}

private struct SidebarButton<Content: View>: View {
    var selected = false
    let action: () -> Void
    @ViewBuilder let label: () -> Content
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 7)
                .background(Color.primary.opacity(selected ? 0.08 : (hovered ? 0.04 : 0)),
                            in: .rect(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SidebarTime: View {
    let value: TimeInterval
    let now: Date

    var body: some View {
        if value > 0 {
            let date = Date(timeIntervalSince1970: value)
            Text(label(for: date))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .help(date.formatted(date: .abbreviated, time: .standard))
        }
    }

    private func label(for date: Date) -> String {
        let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
        switch minutes {
        case 0: return "刚刚"
        case ..<60: return "\(minutes) 分钟"
        case ..<1_440: return "\(minutes / 60) 小时"
        case ..<10_080: return "\(minutes / 1_440) 天"
        case ..<40_320: return "\(minutes / 10_080) 周"
        default: return date.formatted(date: .abbreviated, time: .omitted)
        }
    }
}
