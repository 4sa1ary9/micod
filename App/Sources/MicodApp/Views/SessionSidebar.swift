import MicodCore
import SwiftUI

struct SessionSidebar: View {
    let model: AppModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @FocusState private var searchFocused: Bool
    @State private var workspaceExpansion = UserDefaults.standard.dictionary(forKey: "sidebarWorkspaceExpansion") as? [String: Bool] ?? [:]
    @State private var expandedProjects: Set<String> = []
    @State private var expandedChildren: Set<String> = []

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
        .onChange(of: model.searchFocusRequest) { _, _ in searchFocused = true }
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
            $0.root.contains(selectedSessionID)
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
            .help(name)
            .accessibilityLabel(name)
            .accessibilityValue(expanded ? "已展开" : "已折叠")
            if expanded {
                ForEach(groups.prefix(more ? groups.count : 8)) { group in
                    if group.root.children.isEmpty {
                        SidebarSessionRow(model: model, node: group.root, group: group, now: now)
                    } else {
                        VStack(spacing: 1) {
                            SidebarSessionRow(model: model, node: group.root, group: group, now: now)
                            SidebarChildren(model: model, nodes: group.root.children, parentID: group.id,
                                            selectedID: selectedSessionID, now: now, expanded: $expandedChildren)
                        }
                        .padding(3)
                        .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 10))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1 / displayScale)
                                .allowsHitTesting(false)
                        }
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

private struct SidebarChildren: View {
    let model: AppModel
    let nodes: [SessionGroup.Node]
    let parentID: String
    let selectedID: String?
    let now: Date
    @Binding var expanded: Set<String>
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let more = expanded.contains(parentID) || nodes.dropFirst(5).contains { $0.contains(selectedID) }
        VStack(spacing: 1) {
            ForEach(nodes.prefix(more ? nodes.count : 5)) { node in
                SidebarSessionRow(model: model, node: node, now: now)
                if !node.children.isEmpty {
                    SidebarChildren(model: model, nodes: node.children, parentID: node.id,
                                    selectedID: selectedID, now: now, expanded: $expanded)
                }
            }
            if !more && nodes.count > 5 {
                SidebarButton { expanded.insert(parentID) } label: {
                    Text("还有 \(nodes.count - 5) 个子会话")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 23)
                }
            }
        }
        .padding(.leading, 14)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1 / displayScale)
                .padding(.leading, 8)
                .padding(.vertical, 3)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct SidebarSessionRow: View {
    let model: AppModel
    let node: SessionGroup.Node
    var group: SessionGroup? = nil
    var now: Date? = nil

    private var isCardHeader: Bool { group != nil && !node.children.isEmpty }
    private var isRunning: Bool { node.status == .running || group?.chainStatus == .running }

    var body: some View {
        let session = node.session
        let selected = !model.showingChain && model.sessionID == session.id
        SidebarButton(selected: selected) { model.openSession(session.id) } label: {
            HStack(spacing: 7) {
                AgentBadge(agent: session.agent, model: model, size: isCardHeader ? 18 : (node.depth == 0 ? 16 : 14))
                Text(session.title)
                    .font(.system(size: node.depth == 0 ? 13 : 12.5, weight: isCardHeader ? .semibold : .regular))
                    .lineLimit(isCardHeader ? 2 : 1)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, isCardHeader ? 3 : 0)
                    .help(session.title)
                Spacer(minLength: 0)
                if model.terminals[session.id]?.isRunning == true {
                    Image(systemName: "terminal").font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .help("内置终端运行中")
                        .accessibilityLabel("内置终端运行中")
                }
                if isCardHeader, group?.hasPendingPlan == true {
                    dot(.orange, label: "方案待确认")
                }
                if isCardHeader ? group?.lastTaskFailed == true || node.status == .failed : node.status == .failed {
                    dot(.red, label: isCardHeader ? "最近一次任务失败" : "任务失败")
                }
                if isRunning {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 12, height: 12)
                        .help("任务运行中")
                        .accessibilityLabel("任务运行中")
                } else if let now {
                    SidebarTime(value: group?.updatedAt ?? session.updatedAt, now: now)
                }
            }
            .frame(minHeight: isCardHeader ? 31 : (node.depth == 0 ? 28 : 25))
        }
    }

    private func dot(_ color: Color, label: String) -> some View {
        Circle().fill(color).frame(width: 5, height: 5)
            .padding(2)
            .help(label)
            .accessibilityLabel(label)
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

private extension SessionGroup.Node {
    func contains(_ selection: String?) -> Bool {
        guard let selection else { return false }
        return id == selection || children.contains { $0.contains(selection) }
    }
}
