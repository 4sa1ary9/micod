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
    @State private var showingSearch = false
    @State private var hoveredWorkspace: String?
    private let previewCount = 5
    @State private var workspaceExpansion = UserDefaults.standard.dictionary(forKey: "sidebarWorkspaceExpansion") as? [String: Bool] ?? [:]
    @State private var visibleCounts: [String: Int] = [:]
    @State private var chainExpansion = UserDefaults.standard.dictionary(forKey: "sidebarChainExpansion") as? [String: Bool] ?? [:]

    @State private var workspaceOrder = UserDefaults.standard.stringArray(forKey: "sidebarWorkspaceOrder") ?? []
    @State private var workspaceFrames: [String: CGRect] = [:]
    private struct Folder: Codable, Equatable, Identifiable {
        var id = UUID().uuidString
        var name: String
        var members: Set<String> = []
        var collapsed = false
    }

    @State private var folders = UserDefaults.standard.data(forKey: "sidebarWorkspaceFolders")
        .flatMap { try? JSONDecoder().decode([Folder].self, from: $0) } ?? []
    @State private var editingFolder: Folder?
    @State private var folderName = ""
    @GestureState private var drag: (id: String, name: String, point: CGPoint)?

    @State private var sessionFrames: [String: CGRect] = [:]
    @GestureState private var sessionDrag: (session: Session, point: CGPoint)?

    private func dropTarget(at point: CGPoint, excluding source: String) -> SessionGroup? {
        guard let id = sessionFrames.first(where: { $0.key != source && $0.value.contains(point) })?.key else { return nil }
        return model.groupsByID[id]
    }

    private func draggableRow(_ node: SessionGroup.Node, now: Date, pinned: Bool = false) -> some View {
        SidebarSessionRow(model: model, node: node, now: now, pinned: pinned)
            .opacity(sessionDrag?.session.id == node.id ? 0.45 : 1)
            .highPriorityGesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .named("workspaceList"))
                    .updating($sessionDrag) { value, state, _ in state = (node.session, value.location) }
                    .onEnded { value in
                        if let target = dropTarget(at: value.location, excluding: node.id) {
                            model.linkSession(node.id, to: target.root.session)
                        }
                    }
            )
            .background(dropArea(node.id))
    }

    private func dropArea(_ id: String) -> some View {
        Color.clear
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("workspaceList")) } action: {
                sessionFrames[id] = $0
            }
            .onDisappear { sessionFrames[id] = nil }
    }

    private var orderedIDs: [String] {
        let ids = folders.map(\.id) + model.workspaces.map(\.id)
        if !workspaceOrder.isEmpty {
            let positions = Dictionary(uniqueKeysWithValues: workspaceOrder.enumerated().map { ($1, $0) })
            return ids.sorted { positions[$0, default: .max] < positions[$1, default: .max] }
        }
        var activity = Dictionary(uniqueKeysWithValues: model.workspaces.map {
            ($0.id, model.sessionGroups[$0.id]?.first?.updatedAt ?? 0)
        })
        for folder in folders { activity[folder.id] = folder.members.compactMap { activity[$0] }.max() ?? 0 }
        return ids.sorted { activity[$0, default: 0] > activity[$1, default: 0] }
    }

    private func saveOrder(_ ids: [String]) {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) { workspaceOrder = ids }
        UserDefaults.standard.set(ids, forKey: "sidebarWorkspaceOrder")
    }

    private func parent(of id: String) -> String? {
        folders.first { $0.members.contains(id) }?.id
    }

    private struct Drop {
        let id: String
        let inside: Bool
        let after: Bool
    }

    private func insertion(_ source: String, at point: CGPoint) -> Drop? {
        guard let (id, frame) = workspaceFrames.first(where: { $0.value.contains(point) }), source != id else { return nil }
        let movingFolder = folders.contains { $0.id == source }
        if movingFolder && parent(of: id) != nil { return nil }
        let inside = !movingFolder && folders.contains { $0.id == id } && abs(point.y - frame.midY) < 10
        return Drop(id: id, inside: inside, after: id != "unassigned" && point.y > frame.midY)
    }

    private func reorder(_ id: String, name: String) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named("workspaceList"))
            .updating($drag) { value, drag, _ in drag = (id, name, value.location) }
            .onEnded { value in
                guard let drop = insertion(id, at: value.location) else { return }
                let destination = drop.inside ? drop.id : parent(of: drop.id)
                let grouping = drop.inside || destination != parent(of: id)
                var ids = orderedIDs.filter { $0 != id }
                let index = ids.firstIndex(of: drop.id) ?? ids.count
                ids.insert(id, at: drop.inside ? ids.count : index + (drop.after ? 1 : 0))
                for i in folders.indices {
                    folders[i].members.remove(id)
                    if folders[i].id == destination {
                        folders[i].members.insert(id)
                        folders[i].collapsed = false
                    }
                }
                if !workspaceOrder.isEmpty || !grouping { saveOrder(ids) }
            }
    }

    private func trackRow(_ id: String) -> some View {
        Color.clear
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("workspaceList")) } action: {
                workspaceFrames[id] = $0
            }
            .onDisappear { workspaceFrames[id] = nil }
    }

    private func folderRow(_ folder: Folder, inside: Bool) -> some View {
        Button {
            if let i = folders.firstIndex(where: { $0.id == folder.id }) {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { folders[i].collapsed.toggle() }
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: folder.collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold)).frame(width: 10)
                Image(systemName: "square.stack.3d.up.fill").foregroundStyle(.secondary)
                Text(folder.name).fontWeight(.semibold).lineLimit(1)
                Spacer()
                Text("\(folder.members.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8).frame(height: 34).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(folder.collapsed ? "已折叠" : "已展开")
        .highPriorityGesture(reorder(folder.id, name: folder.name))
        .opacity(drag?.id == folder.id ? 0.4 : 1)
        .background(trackRow(folder.id))
        .background(inside ? Color.accentColor.opacity(0.16) : Color.primary.opacity(hoveredWorkspace == folder.id ? 0.06 : 0),
                    in: .rect(cornerRadius: 8))
        .onHover { hoveredWorkspace = $0 ? folder.id : nil }
        .contextMenu {
            Button("重命名…", systemImage: "pencil") {
                folderName = folder.name
                editingFolder = folder
            }
            Button("删除文件夹", systemImage: "trash", role: .destructive) {
                let ids = orderedIDs
                let members = ids.filter(folder.members.contains)
                let order = ids.filter { !folder.members.contains($0) }.flatMap { $0 == folder.id ? members : [$0] }
                folders.removeAll { $0.id == folder.id }
                if !workspaceOrder.isEmpty { saveOrder(order) }
            }
        }
    }

    private func workspaceList(now: Date) -> some View {
        let ids = orderedIDs
        let drop = drag.flatMap { insertion($0.id, at: $0.point) }
        let workspaces = Dictionary(uniqueKeysWithValues: model.workspaces.map { ($0.id, $0) })
        return ForEach(ids.filter { parent(of: $0) == nil } + ["unassigned"], id: \.self) { id in
            VStack(spacing: 0) {
                if let folder = folders.first(where: { $0.id == id }) {
                    folderRow(folder, inside: drop?.id == id && drop?.inside == true)
                    if !folder.collapsed {
                        ForEach(ids.filter(folder.members.contains), id: \.self) { member in
                            project(workspaces[member], now: now)
                                .overlay(alignment: drop?.after == true ? .bottom : .top) {
                                    if drop?.id == member { insertionLine }
                                }
                                .padding(.leading, 17)
                        }
                    }
                } else {
                    project(workspaces[id], now: now)
                }
            }
            .overlay(alignment: drop?.after == true ? .bottom : .top) {
                if drop?.id == id && drop?.inside == false { insertionLine }
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            TimelineView(.periodic(from: .now, by: 60)) { context in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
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
                            let pins = pinnedSessions
                            if !pins.isEmpty {
                                sectionTitle("已置顶")
                                ForEach(pins) { node in
                                    draggableRow(node, now: context.date, pinned: true)
                                }
                            }
                            HStack {
                                sectionTitle("工作区")
                                Spacer()
                                if !workspaceOrder.isEmpty {
                                    Button("恢复按活动排序", systemImage: "arrow.counterclockwise") { saveOrder([]) }
                                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                                        .frame(width: 28, height: 28).help("恢复按活动排序")
                                }
                                Button("新建文件夹", systemImage: "square.stack.3d.up") {
                                    folderName = ""
                                    editingFolder = Folder(name: "")
                                }
                                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                                .frame(width: 28, height: 28).help("新建文件夹")
                                Button("新建工作区", systemImage: "folder.badge.plus", action: newWorkspace)
                                    .disabled(model.isEditingWorkspaces)
                                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                                    .frame(width: 28, height: 28).help("新建工作区")
                            }
                            .padding(.top, pins.isEmpty ? 0 : 10)
                            workspaceList(now: context.date)
                            if model.workspaces.isEmpty {
                                SidebarButton { model.showSuggestions = true } label: {
                                    Label("从常用目录添加…", systemImage: "folder.badge.plus")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .coordinateSpace(name: "workspaceList")
                    .overlay(alignment: .topLeading) {
                        if let drag = sessionDrag {
                            let target = dropTarget(at: drag.point, excluding: drag.session.id)
                            if let target, let frame = sessionFrames[target.root.id] {
                                RoundedRectangle(cornerRadius: 11)
                                    .fill(Color.accentColor.opacity(0.1))
                                    .strokeBorder(Color.accentColor, lineWidth: 2)
                                    .frame(width: frame.width, height: frame.height)
                                    .offset(x: frame.minX, y: frame.minY)
                                    .allowsHitTesting(false)
                            }
                            HStack(spacing: 6) {
                                AgentBadge(agent: drag.session.agent, model: model, size: 14)
                                if let target {
                                    Text(target.chainID == nil ? "组成编排" : "加入编排").foregroundStyle(Color.accentColor)
                                    Text(target.title)
                                } else {
                                    Text(drag.session.title)
                                }
                            }
                            .font(.callout).lineLimit(1).padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.regularMaterial, in: .rect(cornerRadius: 9))
                            .shadow(color: .black.opacity(0.16), radius: 5, y: 2)
                            .offset(x: 8, y: drag.point.y - 48)
                            .allowsHitTesting(false)
                        } else if let drag {
                            Label(drag.name, systemImage: folders.contains { $0.id == drag.id } ? "square.stack.3d.up.fill" : "folder.fill")
                                .lineLimit(1).padding(.horizontal, 10).padding(.vertical, 6)
                                .background(.regularMaterial, in: .rect(cornerRadius: 9))
                                .shadow(color: .black.opacity(0.16), radius: 5, y: 2)
                                .offset(x: 14, y: drag.point.y - 14)
                                .allowsHitTesting(false)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }
            footer
        }
        .alert(editingFolder?.name.isEmpty == true ? "新建文件夹" : "重命名文件夹", isPresented: Binding(
            get: { editingFolder != nil }, set: { if !$0 { editingFolder = nil } }
        ), presenting: editingFolder) { folder in
            TextField("文件夹名称", text: $folderName)
            Button("取消", role: .cancel) {}
            let name = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
            Button("保存") {
                if let index = folders.firstIndex(where: { $0.id == folder.id }) {
                    folders[index].name = name
                } else {
                    let order = [folder.id] + orderedIDs
                    folders.append(Folder(id: folder.id, name: name))
                    if !workspaceOrder.isEmpty { saveOrder(order) }
                }
            }
            .disabled(name.isEmpty).keyboardShortcut(.defaultAction)
        }
        .onChange(of: folders) {
            UserDefaults.standard.set(folders.isEmpty ? nil : try? JSONEncoder().encode(folders), forKey: "sidebarWorkspaceFolders")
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
        .onChange(of: model.workspaces.map(\.id)) { _, _ in
            let ids = Set(model.workspaces.map(\.id))
            for i in folders.indices { folders[i].members.formIntersection(ids) }
            if !workspaceOrder.isEmpty { saveOrder(orderedIDs) }
        }
        .onChange(of: model.searchFocusRequest) { _, _ in
            showingSearch = true
            searchFocused = true
        }
    }

    private var insertionLine: some View {
        Capsule().fill(Color.accentColor).frame(height: 2)
            .overlay(alignment: .leading) { Circle().fill(Color.accentColor).frame(width: 7, height: 7) }
            .allowsHitTesting(false)
    }

    private var pinnedSessions: [SessionGroup.Node] {
        model.pinnedSessionIDs.compactMap { id in
            guard let group = model.groupsByID[id], group.chainID == nil, group.root.id == id,
                  model.agent == nil || group.root.session.agent == model.agent else { return nil }
            return group.root
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.leading, 8).frame(height: 30)
    }

    private func newSession(in workspace: Workspace? = nil) {
        let available = model.registeredAgents.filter(\.available)
        guard let agent = available.first(where: { $0.id == model.reading?.session.agent }) ?? available.first else { return }
        if let workspace, workspace.roots.count == 1, let root = workspace.roots.first {
            model.newSession(cwd: (root as NSString).expandingTildeInPath, agent: agent.id)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "选择工作目录"
        if let cwd = workspace?.roots.first ?? model.reading?.session.cwd {
            panel.directoryURL = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath)
        }
        if panel.runModal() == .OK, let url = panel.url {
            model.newSession(cwd: url.path, agent: agent.id)
        }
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

    private var header: some View {
        VStack(spacing: 6) {
            HStack(spacing: 12) {
                Text("micod").font(.system(size: 19, weight: .bold, design: .rounded))
                Spacer()
                agentFilter
                Button("搜索会话", systemImage: "magnifyingglass") {
                    if showingSearch { closeSearch() } else { showingSearch = true }
                }
                .buttonStyle(.plain).labelStyle(.iconOnly)
                .foregroundStyle(showingSearch ? Color.primary : .secondary)
                .help("搜索会话 ⌘F")
            }
            .padding(.horizontal, 8).frame(height: 32)
            if showingSearch {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索会话", text: Binding(get: { model.query }, set: model.setQuery))
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .onAppear { searchFocused = true }
                        .onExitCommand { closeSearch() }
                    Button("关闭搜索", systemImage: "xmark.circle.fill", action: closeSearch)
                        .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
                }
                .padding(7)
                .background(.primary.opacity(0.06), in: .rect(cornerRadius: 8))
            }
            SidebarButton { newSession() } label: {
                Label("新建会话", systemImage: "square.and.pencil").fontWeight(.medium).frame(height: 33)
            }
            .keyboardShortcut("n")
            .disabled(!model.registeredAgents.contains(where: \.available))
        }
        .font(.system(size: 13))
        .padding(.horizontal, 8).padding(.vertical, 9)
    }

    private func closeSearch() {
        model.setQuery("")
        showingSearch = false
    }

    private var agentFilter: some View {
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

    private func project(_ workspace: Workspace?, now: Date) -> some View {
        let id = workspace?.id
        let key = id ?? "unassigned"
        let name = workspace?.name ?? "未归类"
        let all = model.sessionGroups[id] ?? []
        let latest = all.first?.updatedAt ?? 0
        let expanded = workspaceExpansion[key] ?? (latest > 0 && now.timeIntervalSince1970 - latest < 7 * 86_400)
        let groups = all.filter { group in
            (model.agent == nil || group.root.session.agent == model.agent)
                && (group.chainID != nil || !model.pinnedSessionIDs.contains(group.root.id))
        }
        let limit = visibleCounts[key] ?? previewCount
        let hovered = hoveredWorkspace == key
        return LazyVStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                let toggle = Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                        visibleCounts[key] = nil
                        workspaceExpansion[key] = !expanded
                    }
                    UserDefaults.standard.set(workspaceExpansion, forKey: "sidebarWorkspaceExpansion")
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: workspace == nil ? "tray" : expanded ? "folder.fill" : "folder")
                            .foregroundStyle(expanded ? Color.accentColor.opacity(0.85) : .secondary)
                            .frame(width: 15)
                        Text(name).fontWeight(.medium).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityValue(expanded ? "已展开" : "已折叠")
                .help(expanded ? "收起 \(name)" : "展开 \(name)")
                if let workspace {
                    toggle.highPriorityGesture(reorder(workspace.id, name: workspace.name))
                        .opacity(drag?.id == id ? 0.4 : 1)
                } else {
                    toggle
                }
                if hovered, let workspace {
                    Menu { workspaceActions(workspace) } label: {
                        Image(systemName: "ellipsis").frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("工作区操作").accessibilityLabel("工作区操作")
                    Button { newSession(in: workspace) } label: {
                        Image(systemName: "square.and.pencil").frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .disabled(!model.registeredAgents.contains(where: \.available))
                    .help("在 \(name) 新建会话").accessibilityLabel("在 \(name) 新建会话")
                }
            }
            .buttonStyle(.plain).font(.system(size: 13))
            .padding(.leading, 8).padding(.trailing, 5)
            .background(.primary.opacity(hovered ? 0.06 : 0), in: .rect(cornerRadius: 8))
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { hoveredWorkspace = key }
                else if hovered { hoveredWorkspace = nil }
            }
            .background(trackRow(key))
            .contextMenu { if let workspace { workspaceActions(workspace) } }
            if expanded {
                ForEach(groups.prefix(limit)) { group in
                    if let chainID = group.chainID {
                        card(group, chainID: chainID, now: now)
                            .background(dropArea(group.root.id))
                            .padding(.leading, 23).padding(.vertical, 3)
                    } else {
                        draggableRow(group.root, now: now)
                    }
                }
                if groups.count > limit {
                    SidebarButton {
                        visibleCounts[key] = limit + previewCount
                    } label: {
                        Text("显示更多")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                            .padding(.leading, 23).frame(height: 30)
                    }
                }
            }
        }
        .padding(.bottom, expanded && !groups.isEmpty ? 7 : 0)
    }

    @ViewBuilder
    private func workspaceActions(_ workspace: Workspace) -> some View {
        Button("新建会话", systemImage: "square.and.pencil") { newSession(in: workspace) }
            .disabled(!model.registeredAgents.contains(where: \.available))
        Button("工作区设置…", systemImage: "gearshape") {
            model.settingsWorkspaceID = workspace.id
            model.settingsTab = .workspaces
            openSettings()
        }
        Button("在 Finder 中显示", systemImage: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting(workspace.roots.map { URL(fileURLWithPath: $0) })
        }.disabled(workspace.roots.isEmpty)
        Divider()
        Button("删除工作区…", systemImage: "trash", role: .destructive) { deletingWorkspace = workspace }
    }

    private func card(_ group: SessionGroup, chainID: String, now: Date) -> some View {
        let expanded = chainExpansion[chainID] ?? (group.chainStatus == .running || group.hasPendingPlan
            || now.timeIntervalSince1970 - group.updatedAt < 86_400)
        return VStack(spacing: 1) {
            HStack(spacing: 0) {
                SidebarButton { model.openSession(group.root.id) } label: {
                    HStack(spacing: 6) {
                        if !expanded {
                            AgentStack(agents: [group.root.session.agent] + group.delegated.map(\.agent), model: model)
                        }
                        Text(group.title)
                            .font(.system(size: 13, weight: .semibold))
                            .multilineTextAlignment(.leading)
                            .lineLimit(expanded ? 2 : 1)
                            .padding(.vertical, 5)
                        Spacer(minLength: 0)
                        if group.hasPendingPlan { StatusGlyph(status: .pendingPlan) }
                        if group.lastTaskFailed { StatusGlyph(status: .task(.failed)) }
                        if group.chainStatus == .running { ProgressView().controlSize(.mini) }
                    }.frame(minHeight: 34)
                }
                .help(group.title)
                .contextMenu { ChainActions(model: model, chainID: chainID) }
                Button {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) { chainExpansion[chainID] = !expanded }
                    UserDefaults.standard.set(chainExpansion, forKey: "sidebarChainExpansion")
                } label: {
                    Image(systemName: "chevron.down")
                        .rotationEffect(.degrees(expanded ? 0 : -90))
                        .font(.caption).foregroundStyle(.secondary).frame(width: 24, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(expanded ? "折叠编排" : "展开编排")
                .accessibilityLabel(expanded ? "折叠编排" : "展开编排")
            }
            if expanded {
                SidebarTree(model: model, group: group, now: now)
                    .padding(.horizontal, 5)
                    .padding(.bottom, 5)
            }
        }
        .padding(4)
        .background(.thinMaterial, in: .rect(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.07)).allowsHitTesting(false) }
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
            SessionActions(model: model, sessionID: hit.sessionID)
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

private struct SidebarTree: View {
    let model: AppModel
    let group: SessionGroup
    let now: Date

    private struct Branch: Identifiable {
        let task: SessionGroup.Delegated?
        let parent: Int?
        var row: CGFloat = 0
        var id: String { task?.id ?? "root" }
        var depth: Int { task?.depth ?? 0 }
    }

    // 分组已按深度优先排列。每个叶子占一行，父节点对齐整组叶子的中心。
    private var branches: [Branch] {
        var result: [Branch] = []
        var next = 0
        var row = 0
        func place(_ task: SessionGroup.Delegated?, parent: Int?) {
            let index = result.count
            let start = row
            result.append(Branch(task: task, parent: parent))
            while next < group.delegated.count, group.delegated[next].depth > result[index].depth {
                let child = group.delegated[next]
                assert(child.depth == result[index].depth + 1)
                next += 1
                place(child, parent: index)
            }
            if row == start { row += 1 }
            result[index].row = CGFloat(start + row - 1) / 2
        }
        place(nil, parent: nil)
        return result
    }

    var body: some View {
        let nodes = branches
        let columns = CGFloat((nodes.map(\.depth).max() ?? 0) + 1)
        let height = ((nodes.last?.row ?? 0) + 1) * 52
        GeometryReader { bounds in
            let gap: CGFloat = 16
            let width = max(86, (bounds.size.width - gap * (columns - 1)) / columns)
            let canvasWidth = columns * (width + gap) - gap
            let center = { (node: Branch) in
                CGPoint(x: CGFloat(node.depth) * (width + gap) + width / 2, y: node.row * 52 + 26)
            }
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in
                        for node in nodes {
                            guard let parent = node.parent else { continue }
                            let a = center(nodes[parent]), b = center(node)
                            let path = Path.callLink(from: CGPoint(x: a.x + width / 2, y: a.y),
                                                     to: CGPoint(x: b.x - width / 2, y: b.y))
                            let color = node.task?.status == .running ? Color.accentColor : .secondary.opacity(0.55)
                            context.stroke(path, with: .color(color), lineWidth: 1.5)
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    ForEach(nodes) { node in
                        branch(node.task)
                            .frame(width: width, height: 44)
                            .position(center(node))
                    }
                }
                .frame(width: canvasWidth, height: height)
            }
            .scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
        }
        .frame(height: min(260, height))
    }

    private func branch(_ task: SessionGroup.Delegated?) -> some View {
        let node = task == nil ? group.root : task?.node
        let agent = task?.agent ?? group.root.session.agent
        let selected = !model.showingChain && node != nil && model.sessionID == node?.id
        let status = task.map { $0.status.map(StatusGlyph.Status.task) ?? .linked } ?? (group.chainStatus == .idle && !group.delegated.isEmpty ? .linked : .chain(group.chainStatus ?? .idle))
        let shape = RoundedRectangle(cornerRadius: 10)
        return Button {
            if let node { model.openSession(node.id) }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    AgentBadge(agent: agent, model: model, size: 14)
                    Text(task?.title ?? "主会话").font(.caption.weight(.medium)).lineLimit(1)
                }
                HStack(spacing: 4) {
                    if let node, model.drafts[node.id]?.running != nil {
                        ProgressView().controlSize(.mini)
                    } else {
                        StatusGlyph(status: status)
                    }
                    ViewThatFits(in: .horizontal) {
                        SidebarTime(value: task?.updatedAt ?? group.root.session.updatedAt, now: now)
                        Color.clear.frame(width: 0, height: 12)
                    }
                }
                .padding(.trailing, node?.children.isEmpty == false ? 40 : 0)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(node == nil)
        .background(selected ? Color.accentColor.opacity(0.11) : .clear, in: shape)
        .background(Color(nsColor: .controlBackgroundColor), in: shape)
        .overlay {
            shape.strokeBorder(selected ? Color.accentColor.opacity(0.5) : Color.primary.opacity(0.06), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomTrailing) {
            if let node {
                SubagentButton(model: model, node: node, now: now).padding(3)
            }
        }
        .contextMenu {
            if let node { SessionActions(model: model, sessionID: node.id) }
        }
        .help(model.agentName(agent) + " · " + (task?.title ?? group.root.session.title))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SidebarSessionRow: View {
    let model: AppModel
    let node: SessionGroup.Node
    let now: Date
    var pinned = false
    var number: Int?
    @Environment(\.dismiss) private var dismiss
    @State private var hovered = false

    var body: some View {
        let session = node.session
        let selected = !model.showingChain && model.sessionID == session.id
        HStack(spacing: 0) {
            Button {
                model.openSession(session.id)
                if number != nil { dismiss() }
            } label: {
                HStack(spacing: 7) {
                    if let number {
                        Text("\(number)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 18)
                    } else {
                        AgentBadge(agent: session.agent, model: model, size: 15)
                    }
                    Text(verbatim: session.title).lineLimit(number == nil ? 1 : 2)
                    Spacer(minLength: 0)
                    if model.terminals[session.id]?.isRunning == true {
                        Image(systemName: "terminal").font(.caption2).help("内置终端运行中")
                    }
                    if model.drafts[session.id]?.running != nil { ProgressView().controlSize(.mini) }
                }
                .padding(.leading, 8)
                .padding(.trailing, 4)
                .frame(height: number == nil ? 33 : 42)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(session.title)
            SubagentButton(model: model, node: node, now: now)
            if hovered && number == nil {
                Button { model.togglePin(session.id) } label: {
                    Image(systemName: pinned ? "pin.slash" : "pin")
                        .frame(width: 23, height: 26).contentShape(Rectangle())
                }
                .help(pinned ? "取消置顶" : "置顶")
                .accessibilityLabel(pinned ? "取消置顶" : "置顶")
                Button { model.changeVisibility(session, hidden: true) } label: {
                    Image(systemName: "archivebox").frame(width: 23, height: 26).contentShape(Rectangle())
                }
                .help("从 micod 移除，可在设置中恢复").accessibilityLabel("移除会话")
            } else if number == nil {
                SidebarTime(value: session.updatedAt, now: now)
                    .frame(minWidth: 43, alignment: .trailing)
                    .padding(.trailing, 3)
                    .onTapGesture { model.openSession(session.id) }
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 13))
        .padding(.trailing, 5)
        .background(selected ? Color.accentColor.opacity(0.14) : .primary.opacity(hovered ? 0.055 : 0), in: .rect(cornerRadius: 9))
        .contentShape(Rectangle())
        .padding(.leading, pinned || number != nil ? 0 : 23)
        .onHover { hovered = $0 }
        .contextMenu { SessionActions(model: model, sessionID: session.id) }
    }
}

private struct SubagentButton: View {
    let model: AppModel
    let node: SessionGroup.Node
    let now: Date
    @State private var showing = false

    var body: some View {
        if !node.children.isEmpty {
            let active = !model.showingChain && node.id != model.sessionID && node.sessions.contains { $0.id == model.sessionID }
            Button { showing.toggle() } label: {
                HStack(spacing: 3) {
                    Image(systemName: "bubble.left.and.bubble.right")
                    Text("\(node.children.count)").monospacedDigit()
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(active || showing ? Color.accentColor : .secondary)
                .padding(.horizontal, 5)
                .frame(height: 19)
                .background(.primary.opacity(0.055), in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("查看 \(node.children.count) 个子会话")
            .accessibilityLabel("\(node.children.count) 个子会话")
            .popover(isPresented: $showing, arrowEdge: .trailing) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("子会话").font(.headline)
                        Text("\(node.children.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(Array(node.children.enumerated()), id: \.element.id) { index, child in
                                SidebarSessionRow(model: model, node: child, now: now, number: index + 1)
                            }
                        }
                    }
                    .frame(height: min(344, CGFloat(node.children.count) * 43))
                }
                .frame(width: 320)
                .padding(10)
                .onChange(of: model.sessionID) { showing = false }
            }
        }
    }
}

private struct TitleActions: View {
    let model: AppModel
    let target: TitleTarget
    let title: String

    var body: some View {
        Button("重命名…", systemImage: "pencil") { model.beginRename(target, title: title) }
    }
}

struct ChainActions: View {
    let model: AppModel
    let chainID: String

    var body: some View {
        if let group = model.groupsByID[chainID], group.chainID == nil {
            SessionActions(model: model, sessionID: group.root.id)
        } else if let group = model.groupsByID[chainID] {
            Button("打开主会话", systemImage: "bubble.left") { model.openSession(group.root.id) }
            Button("显示编排", systemImage: "list.bullet") { model.openOrchestration(group) }
            if model.chainID != chainID {
                Button("进入全尺寸链路视图", systemImage: "arrow.up.left.and.arrow.down.right") { model.openChain(id: chainID) }
            }
            Divider()
            TitleActions(model: model, target: .chain(chainID), title: group.title)
        }
    }
}

struct SessionActions: View {
    let model: AppModel
    let sessionID: String?

    var body: some View {
        if let sessionID,
           let group = model.groupsByID[sessionID],
           let session = group.sessions.first(where: { $0.id == sessionID }) {
            actions(session, group: group)
        }
    }

    @ViewBuilder
    private func actions(_ session: Session, group: SessionGroup) -> some View {
        if model.showingChain || model.sessionID != session.id {
            Button("打开会话", systemImage: "bubble.left") { model.openSession(session.id) }
        }
        TitleActions(model: model, target: .session(session.id), title: session.title)
        if group.delegated.contains(where: { $0.status == nil && $0.node?.id == session.id }) {
            Button("移出编排", systemImage: "minus.circle") { model.linkSession(session.id, to: nil) }
        }
        if group.chainID == nil && group.root.id == session.id {
            let pinned = model.pinnedSessionIDs.contains(session.id)
            Button(pinned ? "取消置顶" : "置顶", systemImage: pinned ? "pin.slash" : "pin") {
                model.togglePin(session.id)
            }
        }
        Divider()
        Group {
            Button("在内置终端打开", systemImage: "terminal") { model.resume(session) }
            Button("在系统终端打开", systemImage: "macwindow") { model.resume(session, system: true) }
                .disabled(model.terminals[session.id] != nil)
        }
        .disabled(model.resumeBlocked(session) != nil || model.agents[session.agent]?.terminalResume.isEmpty != false)
        Divider()
        Button("在 Finder 中显示工作目录", systemImage: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.cwd)])
        }.disabled(!FileManager.default.fileExists(atPath: session.cwd))
        Button("在 Finder 中显示原文件", systemImage: "doc") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.sourcePath)])
        }.disabled(!FileManager.default.fileExists(atPath: session.sourcePath))
        Button("复制会话 ID", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(session.nativeID, forType: .string)
        }
        Divider()
        Button("移除会话", systemImage: "archivebox") { model.changeVisibility(session, hidden: true) }
        Button("删除会话…", systemImage: "trash", role: .destructive) { model.deletingSession = session }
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
                .padding(.horizontal, 8)
                .background(.primary.opacity(selected ? 0.10 : (hovered ? 0.06 : 0)), in: .rect(cornerRadius: 8))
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
