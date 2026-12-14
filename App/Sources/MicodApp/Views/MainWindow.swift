import AppKit
import MicodCore
import SwiftUI

struct MainWindow: View {
    @Bindable var model: AppModel
    @State private var showsInspector = true

    private var detailTitle: String {
        if model.showingChain { return "链路" }
        guard let session = model.reading?.session else { return "会话" }
        if session.nativeID.isEmpty { return "新会话 · " + URL(fileURLWithPath: session.cwd).lastPathComponent }
        let workspace = model.groupsByID[session.id]?.root.session.workspaceID ?? session.workspaceID
        return "工作区 · " + (model.workspaces.first { $0.id == workspace }?.name ?? "未归类")
    }

    var body: some View {
        NavigationSplitView {
            SessionSidebar(model: model)
                .navigationSplitViewColumnWidth(min: 260, ideal: 284, max: 440)
        } detail: {
            Group {
                if model.showingChain {
                    if let chain = model.chain {
                        ChainView(model: model, chain: chain)
                            .id(chain.summary.id)
                            .frame(minWidth: 245)
                            .inspector(isPresented: $showsInspector) {
                                ChainInspector(model: model, chain: chain)
                                    .id(chain.summary.id)
                                    .inspectorColumnWidth(min: 360, ideal: 400, max: 560)
                            }
                            .toolbar {
                                Button {
                                    showsInspector.toggle()
                                } label: {
                                    Label("节点检查器", systemImage: "sidebar.right")
                                }
                                .help(showsInspector ? "隐藏节点检查器" : "显示节点检查器")
                            }
                    } else if model.isLoadingChain || model.isLoadingGroups {
                        ProgressView()
                    } else {
                        ContentUnavailableView("无法读取链路", systemImage: "point.3.connected.trianglepath.dotted")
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
            .navigationTitle(detailTitle)
        }
        .navigationSplitViewStyle(.balanced)
        .sheet(isPresented: $model.showSuggestions) { WorkspaceSuggestions(model: model) }
        .sheet(isPresented: Binding(
            get: { model.renameTarget != nil }, set: { if !$0 { model.renameTarget = nil } }
        )) {
            if let target = model.renameTarget {
                VStack(alignment: .leading, spacing: 16) {
                    Text("重命名").font(.headline)
                    TextField("标题", text: $model.renameText).textFieldStyle(.roundedBorder)
                    if let error = model.renameError {
                        Text(error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Button("自动生成", systemImage: "sparkles") { model.nameTitles(target) }
                            .disabled(model.namingProcess != nil)
                        if model.namingProcess != nil {
                            ProgressView().controlSize(.small)
                            Text(model.namingTarget == target ? "正在生成标题…" : "等待后台起名完成…")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("取消", role: .cancel) { model.renameTarget = nil }.keyboardShortcut(.cancelAction)
                        Button("保存") { model.rename(target) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(model.renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(22).frame(width: 420)
            }
        }
        .alert("删除会话？", isPresented: Binding(
            get: { model.deletingSession != nil }, set: { if !$0 { model.deletingSession = nil } }
        ), presenting: model.deletingSession) { session in
            Button("取消", role: .cancel) {}
            Button("删除会话", role: .destructive) { model.changeVisibility(session, hidden: true, delete: true) }
        } message: { session in
            Text("\(model.agentName(session.agent)) · \(session.title)\n\(model.agents[session.agent]?.deletionDescription(session) ?? "")")
        }
        .alert("micod", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

struct AgentBadge: View {
    let agent: String
    let model: AppModel
    var size: CGFloat = 21

    private static let icons: [String: NSImage] = {
        guard let directory = Bundle.main.resourceURL?.appending(path: "AgentIcons"),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return [:] }
        var icons: [String: NSImage] = [:]
        for file in files where file.pathExtension == "svg" {
            let name = file.deletingPathExtension().lastPathComponent
            let template = name.hasSuffix("-template")
            let id = template ? String(name.dropLast("-template".count)) : name
            guard !template || icons[id] == nil, let image = NSImage(contentsOfFile: file.path) else { continue }
            image.isTemplate = template
            icons[id] = image
        }
        return icons
    }()

    var body: some View {
        Group {
            if let icon = Self.icons[agent] {
                Image(nsImage: icon)
                    .renderingMode(icon.isTemplate ? .template : .original)
                    .resizable()
                    .scaledToFit()
            } else {
                let symbol = model.agents[agent]?.icon ?? AgentDefinition.defaultAppearance(for: agent).icon
                Image(systemName: symbol)
                    .font(.system(size: size * 0.8, weight: .medium))
                    .foregroundStyle(Self.tint(for: agent, model: model))
            }
        }
        .frame(width: size, height: size)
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
