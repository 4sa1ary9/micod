import MicodCore
import SwiftUI

struct MainWindow: View {
    @Bindable var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @FocusState private var searchFocused: Bool
    @State private var expandedWorkspaces = Set(UserDefaults.standard.stringArray(forKey: "expandedSidebarWorkspaces") ?? [])
    @State private var showingMore: Set<String?> = []

    private enum SidebarRow: Hashable {
        case scope(AppModel.Scope)
        case more(String?)
        case suggestions
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 178, ideal: 210, max: 290)
        } content: {
            Group {
                if model.showingChain {
                    if let chain = model.chain {
                        ChainView(model: model, chain: chain).id(chain.summary.id)
                    } else if model.isLoadingChain {
                        ProgressView()
                    } else {
                        ContentUnavailableView("无法读取链路", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                } else {
                    content
                        .navigationTitle(model.isSearching ? "搜索结果" : scopeTitle)
                        .toolbar { agentFilter }
                }
            }
            .navigationSplitViewColumnWidth(min: model.showingChain ? 540 : 235,
                                            ideal: model.showingChain ? 640 : 295,
                                            max: model.showingChain ? 960 : 420)
        } detail: {
            Group {
                if model.showingChain {
                    if let chain = model.chain {
                        ChainInspector(model: model, chain: chain).id(chain.summary.id)
                    }
                } else if let reading = model.reading {
                    SessionReader(model: model, reading: reading)
                        .id(reading.session.id)
                } else if model.isLoadingSession {
                    ProgressView()
                } else {
                    ContentUnavailableView("未选择会话", systemImage: "text.bubble")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
        }
        .navigationSplitViewStyle(.balanced)
        .sheet(isPresented: $model.showSuggestions) { WorkspaceSuggestions(model: model) }
        .alert("micod", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var scopeTitle: String {
        guard case let .workspace(id) = model.scope else { return "未归类" }
        return model.workspaces.first { $0.id == id }?.name ?? "全部会话"
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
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
                    Button { model.setQuery(""); searchFocused = true } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(8)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 7))
            .padding(.horizontal, 10)
            .padding(.vertical, 9)

            List(selection: sidebarSelection) {
                ForEach(model.workspaces) { workspace in
                    workspaceRow(id: workspace.id, name: workspace.name, icon: "folder")
                }
                workspaceRow(id: nil, name: "未归类", icon: "tray")
                if model.workspaces.isEmpty {
                    Label("从常用目录添加…", systemImage: "folder.badge.plus")
                        .tag(SidebarRow.suggestions)
                }
            }
            .listStyle(.sidebar)
            Divider()
            if let first = model.pendingPlans.first {
                Button {
                    AppDelegate.activate()
                    openWindow(id: "plan", value: first.id)
                } label: {
                    HStack(spacing: 6) {
                        StatusGlyph(status: .pendingPlan)
                        Text("\(model.pendingPlans.count) 个方案待确认")
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.caption)
                .padding(.horizontal, 13)
                .padding(.top, 8)
            }
            syncStatus.padding(.horizontal, 13).padding(.vertical, 9)
        }
        .onChange(of: model.searchFocusRequest) { _, _ in searchFocused = true }
        .onChange(of: model.scope) { _, scope in
            // 从会话、菜单栏或通知跳到链路时，展开它所在的工作区。
            guard case let .chain(id) = scope,
                  let workspace = model.recentChains.first(where: { $0.value.contains { $0.id == id } })?.key
            else { return }
            setExpanded(workspace ?? "unassigned", true)
        }
    }

    private var sidebarSelection: Binding<SidebarRow?> {
        Binding(get: { model.scope.map(SidebarRow.scope) }, set: { row in
            switch row {
            case let .scope(scope): model.selectScope(scope)
            case let .more(id): showingMore.insert(id)
            case .suggestions: model.showSuggestions = true
            case nil: break
            }
        })
    }

    /// 工作区本身是一行：点它看全部会话；有链路时可以展开，链路缩进列在下面。
    @ViewBuilder private func workspaceRow(id: String?, name: String, icon: String) -> some View {
        let key = id ?? "unassigned"
        let chains = model.recentChains[id] ?? []
        let label = Label(name, systemImage: icon)
            .lineLimit(1)
            .help(name)
            .tag(SidebarRow.scope(id.map(AppModel.Scope.workspace) ?? .unassigned))
        if chains.isEmpty {
            label
        } else {
            let more = showingMore.contains(id) || chains.dropFirst(8).contains { model.scope == .chain($0.id) }
            DisclosureGroup(isExpanded: Binding(
                get: { expandedWorkspaces.contains(key) },
                set: { setExpanded(key, $0) }
            )) {
                ForEach(chains.prefix(more ? 20 : 8)) { chain in
                    HStack(spacing: 6) {
                        StatusGlyph(status: .chain(chain.status))
                        Text(chain.title).lineLimit(1)
                    }
                    .help(chain.title)
                    .tag(SidebarRow.scope(.chain(chain.id)))
                }
                if !more && chains.count > 8 {
                    Label("显示更多（\(chains.count - 8)）", systemImage: "ellipsis")
                        .foregroundStyle(.secondary)
                        .tag(SidebarRow.more(id))
                }
            } label: {
                label
            }
        }
    }

    private func setExpanded(_ key: String, _ expanded: Bool) {
        guard expandedWorkspaces.contains(key) != expanded else { return }
        if expanded { expandedWorkspaces.insert(key) } else { expandedWorkspaces.remove(key) }
        UserDefaults.standard.set(expandedWorkspaces.sorted(), forKey: "expandedSidebarWorkspaces")
    }

    private var syncStatus: some View {
        HStack(spacing: 6) {
            if model.isSyncing {
                ProgressView().controlSize(.small).scaleEffect(0.8)
                    .frame(width: 13, height: 13)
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
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private var content: some View {
        if model.isSearching {
            if model.hits.isEmpty {
                emptyList(title: "没有匹配的结果", icon: "magnifyingglass")
            } else {
                List(selection: Binding(get: { model.selectedHitID }, set: model.selectHit)) {
                    ForEach(model.hits) { hit in
                        hitRow(hit).tag(hit.id)
                    }
                }
                .listStyle(.plain)
            }
        } else if model.sessions.isEmpty {
            emptyList(title: "没有会话", icon: "text.bubble")
        } else {
            List(selection: Binding(get: { model.sessionID }, set: { model.openSession($0) })) {
                ForEach(model.sessions) { session in
                    HStack(spacing: 8) {
                        AgentBadge(agent: session.agent, model: model)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(session.title).lineLimit(1)
                            sessionChainLabel(session.id)
                        }
                        .layoutPriority(1)
                        Spacer(minLength: 0)
                        RelativeTime(value: session.updatedAt).layoutPriority(1)
                        if let count = model.childCounts[session.id] {
                            Label("\(count)", systemImage: "arrow.branch")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .help("\(count) 个子会话")
                                .accessibilityLabel("\(count) 个子会话")
                        }
                        terminalIndicator(session.id)
                    }
                    .padding(.vertical, 4)
                    .tag(session.id)
                }
            }
            .listStyle(.plain)
        }
    }

    @ViewBuilder private func emptyList(title: String, icon: String) -> some View {
        if model.isLoadingList { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        else { ContentUnavailableView(title, systemImage: icon) }
    }

    private func hitRow(_ hit: SessionSearchHit) -> some View {
        HStack(alignment: .top, spacing: 8) {
            AgentBadge(agent: hit.agent, model: model)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(hit.title).lineLimit(1)
                    Spacer(minLength: 0)
                    RelativeTime(value: hit.ts).layoutPriority(1)
                    terminalIndicator(hit.sessionID)
                }
                Text(highlightedSnippet(hit.snippet))
                    .font(.caption)
                    .lineLimit(2)
                sessionChainLabel(hit.sessionID)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func terminalIndicator(_ sessionID: String) -> some View {
        if model.terminals[sessionID]?.isRunning == true {
            Image(systemName: "terminal")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("内置终端运行中")
                .accessibilityLabel("内置终端运行中")
        }
    }

    @ViewBuilder private func sessionChainLabel(_ sessionID: String) -> some View {
        if let chain = model.sessionChains[sessionID] {
            Label(chain.title, systemImage: "arrow.branch")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(chain.title)
        }
    }

    private var agentFilter: some ToolbarContent {
        ToolbarItem {
            Menu {
                Picker("Agent", selection: Binding(get: { model.agent }, set: model.selectAgent)) {
                    Text("全部").tag(nil as String?)
                    ForEach(AppModel.agentIDs, id: \.self) { id in
                        AgentLabel(agent: id, model: model).tag(Optional(id))
                    }
                }
                .pickerStyle(.inline)
            } label: {
                if let id = model.agent {
                    AgentLabel(agent: id, model: model)
                } else {
                    Label("全部 Agent", systemImage: "line.3.horizontal.decrease")
                }
            }
            .help("筛选 Agent")
        }
    }

    private func highlightedSnippet(_ value: String) -> AttributedString {
        var snippet = AttributedString()
        var highlighted = false
        var segment = ""
        func appendSegment() {
            var part = AttributedString(segment)
            if highlighted {
                part.font = .caption.bold()
                part.backgroundColor = Color.accentColor.opacity(0.22)
            }
            snippet += part
            segment = ""
        }
        for character in value {
            if String(character) == SessionSearchHit.highlightStart || String(character) == SessionSearchHit.highlightEnd {
                appendSegment()
                highlighted = String(character) == SessionSearchHit.highlightStart
            } else {
                segment.append(character)
            }
        }
        appendSegment()
        return snippet
    }
}

struct AgentBadge: View {
    let agent: String
    let model: AppModel
    var size: CGFloat = 21

    var body: some View {
        let fallback = AgentDefinition.defaultAppearance(for: agent)
        let definition = model.agents[agent]
        let tint = Self.tint(for: agent, model: model)
        Image(systemName: definition?.icon ?? fallback.icon)
            .font(.system(size: size * 0.52, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.14), in: .rect(cornerRadius: size * 0.25))
            .accessibilityLabel(model.agentName(agent))
    }

    static func tint(for agent: String, model: AppModel) -> Color {
        color(model.agents[agent]?.color) ?? color(AgentDefinition.defaultAppearance(for: agent).color) ?? .secondary
    }

    private static func color(_ hex: String?) -> Color? {
        guard let hex, hex.count == 7, hex.hasPrefix("#"), let rgb = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

struct AgentLabel: View {
    let agent: String
    let model: AppModel
    var size: CGFloat = 21

    var body: some View {
        Label {
            Text(model.agentName(agent))
        } icon: {
            AgentBadge(agent: agent, model: model, size: size).accessibilityHidden(true)
        }
    }
}

struct RelativeTime: View {
    let value: TimeInterval

    private static let formatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    var body: some View {
        if value > 0 {
            let date = Date(timeIntervalSince1970: value)
            TimelineView(.periodic(from: .now, by: 60)) { context in
                // 索引时间可能比当前时刻略晚，一分钟以内统一显示“刚刚”，避免出现“0秒钟后”。
                Text(context.date.timeIntervalSince(date) < 60 ? "刚刚"
                     : Self.formatter.localizedString(for: date, relativeTo: context.date))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(date.formatted(date: .abbreviated, time: .standard))
            }
        }
    }
}
