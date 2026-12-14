import AppKit
import MicodCore
import SwiftUI

struct ChainView: View {
    let model: AppModel
    let chain: ChainDetail
    var compactHeight: CGFloat?
    private var compact: Bool { compactHeight != nil }
    var chartOnly = false

    private enum Presentation: String { case tree, timeline }

    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var fullPresentation = Presentation.tree
    @AppStorage("floatingChart") private var floatingPresentation = Presentation.tree
    @AppStorage("floatingChartCollapsed") private var collapsed = false

    private var presentation: Binding<Presentation> { compact ? $floatingPresentation : $fullPresentation }

    private var workspaceName: String {
        model.workspaces.first { $0.id == chain.summary.workspaceID }?.name ?? "未归类"
    }

    var body: some View {
        if chartOnly {
            VStack(spacing: 8) {
                pendingPlan
                compactChart
            }
            .padding(.top, 12)
        } else {
            VStack(spacing: 0) {
                header
                if !compact {
                    Divider()
                    chart
                } else if !collapsed {
                    compactChart.transition(.opacity.combined(with: .offset(y: -6)))
                }
            }
        }
    }

    private var compactChart: some View {
        VStack(spacing: 7) {
            viewPicker.controlSize(.small)
            chart
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var chart: some View {
        let group = model.groupsByID[chain.summary.id]
        let rows = group?.subagentRows(expanded: model.expandedSubagents) ?? [:]
        switch presentation.wrappedValue {
        case .tree:
            CallTree(model: model, chain: chain, rows: rows, compactHeight: compactHeight)
        case .timeline:
            Swimlane(model: model, chain: chain, rows: rows, compactHeight: compactHeight)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            if compact {
                HStack(spacing: 8) {
                    title
                    Spacer(minLength: 0)
                    let status = chain.rootStatus
                    HStack(spacing: 2) {
                        StatusGlyph(status: status)
                        Text(status.appearance.name).font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize().padding(.horizontal, 7).padding(.vertical, 4)
                    .background(.primary.opacity(0.045), in: Capsule())
                    if !chain.nativeOnly {
                        Button("进入全尺寸链路视图", systemImage: "arrow.up.left.and.arrow.down.right") {
                            model.openChain(id: chain.summary.id)
                        }
                        .labelStyle(.iconOnly).buttonStyle(.plain)
                        .frame(width: 20, height: 22).help("进入全尺寸链路视图")
                    }
                    Button {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.26)) { collapsed.toggle() }
                    } label: {
                        Image(systemName: "chevron.down")
                            .rotationEffect(.degrees(collapsed ? 0 : 180))
                            .frame(width: 24, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(collapsed ? "展开图表" : "折叠图表")
                    .help(collapsed ? "展开图表" : "折叠图表")
                }
            } else {
                fullHeader
            }
            pendingPlan
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    @ViewBuilder
    private var pendingPlan: some View {
        if let id = chain.pendingPlanID {
            HStack(spacing: 7) {
                StatusGlyph(status: .pendingPlan)
                Text("方案待确认").foregroundStyle(.orange)
                Spacer()
                Button("审核方案") {
                    AppDelegate.activate()
                    openWindow(id: "plan", value: id)
                }
                .controlSize(.small)
            }
            .font(.callout)
        }
    }

    private var fullHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                title
                metadata
                Spacer(minLength: 0)
                viewPicker
            }
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 12) {
                    title
                    Spacer(minLength: 0)
                    viewPicker
                }
                metadata
            }
        }
    }

    private var title: some View {
        Text(chain.summary.title)
            .font(.headline)
            .lineLimit(compact ? 2 : 1)
            .help(chain.summary.title)
            .contextMenu { ChainActions(model: model, chainID: chain.summary.id) }
            .accessibilityAddTraits(.isHeader)
    }

    private var metadata: some View {
        HStack(spacing: 12) {
            Text(workspaceName).lineLimit(1).help(workspaceName)
            Text("开始 \(chain.timelineStart.formatted(date: .abbreviated, time: .shortened))")
                .lineLimit(1)
            if chain.summary.status == .running {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    elapsed(ending: context.date)
                }
            } else {
                elapsed(ending: chain.timelineEnd)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var viewPicker: some View {
        Picker("链路视图", selection: presentation) {
            Text("调用树").tag(Presentation.tree)
            Text("泳道").tag(Presentation.timeline)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    private func elapsed(ending end: Date?) -> Text {
        guard let start = chain.activityStart, let end else { return Text("耗时 —") }
        let elapsed = Duration.seconds(max(0, end.timeIntervalSince(start)))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
        return Text("耗时 \(elapsed)")
    }
}

extension Path {
    static func callLink(from: CGPoint, to: CGPoint) -> Path {
        let middle = (from.x + to.x) / 2
        return Path { path in
            path.move(to: from)
            path.addCurve(to: to, control1: CGPoint(x: middle, y: from.y),
                          control2: CGPoint(x: middle, y: to.y))
        }
    }
}

struct LaneDuration: View {
    let seconds: TimeInterval

    var body: some View {
        let value = Int(seconds)
        let label = value >= 3600 ? "\(value / 3600)时\(value / 60 % 60)分"
            : value >= 60 ? "\(value / 60)分\(value % 60)秒" : value > 0 ? "\(value)秒" : "<1秒"
        Text(label).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            .lineLimit(1).minimumScaleFactor(0.8)
            .frame(width: 48, alignment: .trailing)
            .allowsHitTesting(false)
    }
}

struct SubagentList: View {
    let model: AppModel
    let rows: [SessionGroup.SubagentRow]
    let width: CGFloat
    var timeline: (origin: TimeInterval, scale: CGFloat, labelWidth: CGFloat)?
    private static let rowHeight: CGFloat = 30

    static func height(_ rows: [SessionGroup.SubagentRow]) -> CGFloat {
        CGFloat(rows.count) * rowHeight
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(rows) { row in
                let expanded = model.expandedSubagents.contains(row.id)
                let selected = row.depth > 0 && model.sessionID == row.id && !model.showingChain
                HStack(spacing: 3) {
                    if row.childCount > 0 {
                        Button {
                            if expanded { model.expandedSubagents.remove(row.id) }
                            else { model.expandedSubagents.insert(row.id) }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 9, weight: .semibold)).frame(width: 12)
                                Text(row.depth == 0 ? "\(row.childCount) 个子代理" : "\(row.childCount)")
                            }
                            .frame(height: 26).contentShape(Rectangle())
                        }
                        .help(expanded ? "收起子代理" : "展开 \(row.childCount) 个子代理")
                    }
                    if row.depth > 0 {
                        Button { model.openSession(row.id) } label: {
                            Text(row.session.title).lineLimit(1).truncationMode(.tail)
                                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .help(row.session.title)
                        .contextMenu { SessionActions(model: model, sessionID: row.id) }
                    }
                }
                .font(.caption).buttonStyle(.plain)
                .foregroundStyle(selected ? Color.accentColor : .secondary)
                .padding(.horizontal, 4)
                .padding(.leading, min(CGFloat(row.depth), 5) * 9)
                .frame(width: row.depth == 0 ? width : (timeline?.labelWidth ?? width), height: Self.rowHeight, alignment: .leading)
                .frame(width: width, alignment: .leading)
                .overlay(alignment: .leading) {
                    if let timeline, row.depth > 0 {
                        let start = (row.session.startedAt - timeline.origin) * timeline.scale
                        let length = (row.session.updatedAt - row.session.startedAt) * timeline.scale
                        Capsule().fill(Color.accentColor.opacity(selected ? 0.95 : 0.55))
                            .frame(width: max(6, length), height: 8)
                            .padding(.vertical, 8).contentShape(Rectangle())
                            .onTapGesture { model.openSession(row.id) }
                            .help(row.session.title)
                            .offset(x: timeline.labelWidth + start)
                    }
                }
                .overlay(alignment: .trailing) {
                    if timeline != nil, row.depth > 0, row.session.updatedAt > row.session.startedAt {
                        LaneDuration(seconds: row.session.updatedAt - row.session.startedAt)
                    }
                }
                .background {
                    if row.depth > 0 {
                        Path { path in
                            let x = min(CGFloat(row.depth), 5) * 9 - 5
                            path.move(to: CGPoint(x: x, y: 0))
                            path.addLine(to: CGPoint(x: x, y: Self.rowHeight / 2))
                            path.addLine(to: CGPoint(x: x + 6, y: Self.rowHeight / 2))
                        }.stroke(.secondary.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                    }
                }
                .background(Color.accentColor.opacity(selected ? 0.11 : 0), in: .rect(cornerRadius: 7))
            }
        }
        .frame(width: width, height: Self.height(rows), alignment: .topLeading)
    }
}

private struct CallTree: View {
    let model: AppModel
    let chain: ChainDetail
    let rows: [String: [SessionGroup.SubagentRow]]
    var compactHeight: CGFloat?
    private var compact: Bool { compactHeight != nil }
    @State private var zoom: CGFloat = 1

    private var nodeWidth: CGFloat { chain.nativeOnly ? 208 : (compact ? 126 : 200) }
    private var nodeHeight: CGFloat { compact ? 66 : 78 }
    private var columnWidth: CGFloat { compact ? 146 : 255 }
    private var rowHeight: CGFloat { compact ? 76 : 94 }
    private var margin: CGFloat { compact ? 8 : 16 }

    var body: some View {
        let layout = layout
        ChainCanvas(size: layout.size, zoom: $zoom, compactHeight: compactHeight) { scale in
            canvas(layout)
                .frame(width: layout.size.width, height: layout.size.height)
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: layout.size.width * scale, height: layout.size.height * scale, alignment: .topLeading)
        }
    }

    private struct Layout {
        let root: CGPoint
        let nodes: [String: CGPoint]
        let placeholders: [String: CGPoint]
        let size: CGSize
    }

    private var layout: Layout {
        var extra: CGFloat = 0
        func center(column: Int, row: Int) -> CGPoint {
            CGPoint(x: margin + CGFloat(column) * columnWidth + nodeWidth / 2,
                    y: margin + CGFloat(row) * rowHeight + nodeHeight / 2 + extra)
        }

        let root = center(column: 0, row: 0)
        extra += subagentHeight(nil)
        var columns: [String: Int] = [:]
        var nodes: [String: CGPoint] = [:]
        var lastColumn = chain.placeholders.isEmpty ? 0 : 1
        for (index, node) in chain.nodes.enumerated() {
            let column = (node.parentID.flatMap { columns[$0] } ?? 0) + 1
            columns[node.id] = column
            nodes[node.id] = center(column: column, row: index + 1)
            extra += subagentHeight(node.id)
            lastColumn = max(lastColumn, column)
        }
        let placeholders = Dictionary(uniqueKeysWithValues: chain.placeholders.enumerated().map {
            ($1.key, center(column: 1, row: chain.nodes.count + $0 + 1))
        })
        return Layout(root: root, nodes: nodes, placeholders: placeholders,
                      size: CGSize(width: margin * 2 + CGFloat(lastColumn) * columnWidth + nodeWidth,
                                   height: margin * 2 + CGFloat(nodes.count + placeholders.count) * rowHeight + nodeHeight + extra))
    }

    private func subagentHeight(_ id: String?) -> CGFloat {
        SubagentList.height(rows[chain.sessionID(for: id) ?? ""] ?? [])
    }

    private func canvas(_ layout: Layout) -> some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                for node in chain.nodes {
                    guard let point = layout.nodes[node.id] else { continue }
                    let parent = node.parentID.flatMap { layout.nodes[$0] } ?? layout.root
                    let from = CGPoint(x: parent.x + nodeWidth / 2, y: parent.y)
                    let to = CGPoint(x: point.x - nodeWidth / 2, y: point.y)
                    let path = Path.callLink(from: from, to: to)
                    let color = node.status == .running ? Color.accentColor : Color(nsColor: .separatorColor)
                    context.stroke(path, with: .color(color), lineWidth: 1.5)
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)

            card(id: nil, agent: chain.rootAgent, title: "主会话", status: chain.rootStatus)
                .position(layout.root)
            ForEach(chain.nodes) { node in
                if let point = layout.nodes[node.id] {
                    let deviation = chain.deviationDescription(for: node, model: model)
                    let peers = chain.concurrentDescriptions(for: node)
                    card(id: node.id, agent: node.agent, title: node.title, status: node.status.map(StatusGlyph.Status.task) ?? .linked,
                         rounds: node.rounds.count, deviation: deviation, peers: peers)
                        .position(point)
                }
            }
            ForEach(chain.placeholders, id: \.key) { node in
                if let point = layout.placeholders[node.key] {
                    placeholder(node).position(point)
                }
            }
        }
    }

    private func card(
        id: String?, agent: String?, title: String, status: StatusGlyph.Status,
        rounds: Int = 0, deviation: String? = nil, peers: [String] = []
    ) -> some View {
        let session = chain.sessionID(for: id)
        let selected = compact ? model.sessionID == session : model.selectedNodeID == id
        let shape = RoundedRectangle(cornerRadius: 12)
        let border = selected ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.09)
        let prompt = chain.nodes.first { $0.id == id }?.rounds.last?.prompt
        let hints = ([prompt ?? title] + [deviation].compactMap { $0 } + peers).joined(separator: "\n")
        return Button {
            if compact { model.openSession(session) } else { model.selectNode(id) }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    if let agent {
                        AgentLabel(agent: agent, model: model, size: compact ? 14 : 18)
                            .font(.caption)
                            .lineLimit(1).minimumScaleFactor(0.82)
                    } else {
                        Label("未知 Agent", systemImage: "circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    StatusGlyph(status: status)
                    if !peers.isEmpty {
                        Image(systemName: "square.stack")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(peers.joined(separator: "；"))
                    }
                }
                HStack(alignment: .bottom, spacing: 4) {
                    Text(title)
                        .font(.callout.weight(.medium)).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if rounds > 1 {
                        Text("×\(rounds)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .accessibilityLabel("\(rounds) 轮")
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(compact ? 7 : 9)
            .frame(width: nodeWidth, height: nodeHeight, alignment: .topLeading)
            .contentShape(shape)
            .background(selected ? Color.accentColor.opacity(0.09) : .primary.opacity(0.03), in: shape)
            .background(Color(nsColor: .controlBackgroundColor), in: shape)
            .shadow(color: .black.opacity(0.06), radius: 3, y: 1)
            .overlay {
                shape.strokeBorder(border, style: StrokeStyle(lineWidth: selected ? 1.25 : 1, dash: deviation == nil ? [] : [5, 3]))
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(compact && session == nil)
        .help(hints)
        .contextMenu { SessionActions(model: model, sessionID: session) }
        .overlay(alignment: .top) {
            if let session, let children = rows[session] {
                SubagentList(model: model, rows: children, width: nodeWidth)
                    .offset(y: nodeHeight)
            }
        }
    }

    private func placeholder(_ node: PlanNode) -> some View {
        Text("\(node.title) · \(model.agentName(node.agent))")
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .padding(compact ? 7 : 9)
            .frame(width: nodeWidth, height: nodeHeight, alignment: .leading)
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
            }
            .accessibilityLabel("计划节点，\(node.title)，\(model.agentName(node.agent))")
    }

}

struct ChainCanvas<Content: View>: View {
    let size: CGSize
    @Binding var zoom: CGFloat
    var fixedWidth: CGFloat? = nil
    var chainNeedsFit = false
    var compactHeight: CGFloat?
    private var compact: Bool { compactHeight != nil }
    @ViewBuilder let content: (CGFloat) -> Content
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        GeometryReader { viewport in
            let scrolling = compact && size.height > viewport.size.height
            let width = viewport.size.width - (scrolling && NSScroller.preferredScrollerStyle == .legacy
                ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0)
            let fit = if let fixedWidth {
                max(1, width - fixedWidth) / max(1, size.width - fixedWidth)
            } else {
                min(viewport.size.width / size.width, viewport.size.height / size.height)
            }
            let minimum = fixedWidth == nil || chainNeedsFit ? 0.5 : min(0.5, fit)
            let maximum: CGFloat = fixedWidth == nil ? 2 : (chainNeedsFit ? max(8, 1 / fit) : 8)
            ScrollView([.horizontal, .vertical]) {
                let fitted = fixedWidth == nil ? max(0.7, min(1, width / size.width)) : fit
                let fitTimeline = fixedWidth != nil && chainNeedsFit
                content(compact || fitTimeline ? fitted * zoom * magnification : max(minimum, min(maximum, zoom * magnification)))
                    .frame(minWidth: width, minHeight: viewport.size.height,
                           alignment: compact && fixedWidth == nil ? .top : .topLeading)
            }
            .simultaneousGesture(
                MagnifyGesture()
                    .updating($magnification) { value, state, _ in state = value.magnification }
                    .onEnded { zoom = max(compact ? 0.5 : minimum, min(maximum, zoom * $0.magnification)) }
            )
            .toolbar {
                if !compact {
                    ToolbarItemGroup {
                    Button {
                        zoom = chainNeedsFit ? 1 : max(minimum, min(maximum, fit))
                    } label: {
                        Label("适合窗口", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    .help("适合窗口")
                    Button {
                        zoom = chainNeedsFit ? 1 / fit : 1
                    } label: {
                        Label("实际大小", systemImage: "1.magnifyingglass")
                    }
                    .help("实际大小")
                    }
                }
            }
        }
        // 浮卡按内容定高，避免收起或内容较少时卡片被撑高。
        .frame(height: compactHeight.map { min($0, max(160, size.height)) })
        .background(compact ? Color.clear : Color(nsColor: .controlBackgroundColor))
    }
}

extension ChainDetail {
    var activityStart: Date? {
        (tasks.compactMap(\.startedAt) + nodes.compactMap(\.linkedSession).map { Date(timeIntervalSince1970: $0.startedAt) }).min()
    }

    var timelineStart: Date { min(summary.createdAt, activityStart ?? summary.createdAt) }

    var timelineEnd: Date? {
        (tasks.compactMap(\.endedAt) + nodes.compactMap(\.linkedSession).map { Date(timeIntervalSince1970: $0.updatedAt) }).max()
    }

    var rootStatus: StatusGlyph.Status {
        nativeOnly ? .native : (summary.status == .idle && !nodes.isEmpty ? .linked : .chain(summary.status))
    }

    func sessionID(for nodeID: String?) -> String? {
        if let nodeID {
            return nodes.first { $0.id == nodeID }?.sessionID
        }
        guard let rootAgent, let rootSessionID else { return nil }
        return "\(rootAgent):\(rootSessionID)"
    }

    @MainActor
    func deviationDescription(for node: ChainNode, model: AppModel) -> String? {
        switch node.deviation {
        case let .reassigned(plannedAgent):
            plannedAgent.map { "已改派：方案为 \(model.agentName($0))" } ?? "已改派"
        case .offPlan: "方案外调用"
        case nil: nil
        }
    }

    func concurrentDescriptions(for node: ChainNode) -> [String] {
        let ids = Set(node.rounds.map(\.id))
        var seen: Set<String> = []
        return concurrency.compactMap { event in
            let peer: String
            if ids.contains(event.taskID) { peer = event.otherTaskID }
            else if ids.contains(event.otherTaskID) { peer = event.taskID }
            else { return nil }
            if ids.contains(peer) { return nil }
            let title = taskNodeTitles[peer] ?? peer
            let directory = URL(fileURLWithPath: event.cwd, isDirectory: true).lastPathComponent
            let text = "与 \(title) 同时在 \(directory) 中运行"
            return seen.insert(text).inserted ? text : nil
        }
    }
}
