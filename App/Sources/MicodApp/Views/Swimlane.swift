import AppKit
import MicodCore
import SwiftUI

struct Swimlane: View {
    let model: AppModel
    let chain: ChainDetail
    let rows: [String: [SessionGroup.SubagentRow]]
    var compactHeight: CGFloat?
    private var compact: Bool { compactHeight != nil }
    @State private var zoom: CGFloat = 1

    private var labelWidth: CGFloat { compact ? 102 : 116 }
    private let rulerHeight: CGFloat = 32
    private let rowHeight: CGFloat = 40
    private let barHeight: CGFloat = 26
    private let rightPadding: CGFloat = 56
    private let unit: CGFloat = 4
    private var origin: Date {
        let start = rows.values.joined().map(\.session.startedAt).min()
        return min(chain.timelineStart, start.map(Date.init(timeIntervalSince1970:)) ?? chain.timelineStart)
    }

    private struct Span {
        let start: TimeInterval
        let end: TimeInterval

        func overlaps(_ other: Span) -> Bool {
            if start == other.start { return true }
            return start < other.end && other.start < end
        }
    }

    private struct Bar: Identifiable {
        let node: ChainNode
        let task: TaskRecord?
        let span: Span
        let y: CGFloat
        var id: String { task?.id ?? node.id }
    }

    private struct Lane: Identifiable {
        let agent: String
        let top: CGFloat
        let height: CGFloat
        var id: String { agent }
    }

    private struct Layout {
        let children: [String: CGFloat]
        let lanes: [Lane]
        let bars: [Bar]
        let rootEnd: TimeInterval
        let duration: TimeInterval
        let now: TimeInterval?
        let height: CGFloat
    }

    var body: some View {
        if chain.summary.status == .running {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                timeline(now: context.date.timeIntervalSince(origin))
            }
        } else {
            timeline(now: nil)
        }
    }

    private func timeline(now: TimeInterval?) -> some View {
        let layout = layout(now: now)
        let nativeWidth = labelWidth + layout.duration * unit + rightPadding
        return ChainCanvas(size: CGSize(width: nativeWidth, height: layout.height),
                           zoom: $zoom, fixedWidth: labelWidth + rightPadding,
                           chainNeedsFit: !rows.isEmpty || chain.nodes.contains { $0.linkedSession != nil }, compactHeight: compactHeight) { scale in
            plot(layout, pointsPerSecond: unit * scale)
        }
    }

    private func layout(now: TimeInterval?) -> Layout {
        let origin = self.origin
        func span(_ task: TaskRecord) -> Span {
            let start = (task.startedAt ?? task.createdAt).timeIntervalSince(origin)
            let end = task.endedAt?.timeIntervalSince(origin) ?? (task.status == .running ? now : nil) ?? start
            return Span(start: max(0, start), end: max(0, start, end))
        }

        var agents: Set<String> = []
        let order = chain.nodes.map(\.agent).filter { agents.insert($0).inserted }
        let groups = Dictionary(grouping: chain.nodes, by: \.agent)
        var lanes: [Lane] = []
        var bars: [Bar] = []
        var children: [String: CGFloat] = [:]
        func reserveChildren(_ id: String?, at y: CGFloat) -> CGFloat {
            guard let id, let items = rows[id] else { return 0 }
            children[id] = y
            return SubagentList.height(items)
        }
        var top = rulerHeight + rowHeight
        top += reserveChildren(chain.sessionID(for: nil), at: top)
        for agent in order {
            let nodes = (groups[agent] ?? []).map { node -> (ChainNode, [(TaskRecord?, Span)]) in
                if let session = node.linkedSession {
                    let start = session.startedAt - origin.timeIntervalSince1970
                    let end = session.updatedAt - origin.timeIntervalSince1970
                    return (node, [(nil, Span(start: start, end: end))])
                }
                return (node, node.rounds.map { ($0, span($0)) }.sorted { $0.1.start < $1.1.start })
            }.sorted { $0.1[0].1.start < $1.1[0].1.start }
            let hasChildren = nodes.contains { rows[$0.0.sessionID ?? ""] != nil }
            var occupied: [[Span]] = []
            var extra: CGFloat = 0
            for (node, rounds) in nodes {
                let spans = rounds.map { $0.1 }
                let row = compact || hasChildren ? occupied.count : occupied.firstIndex { existing in
                    !spans.contains { next in existing.contains { $0.overlaps(next) } }
                } ?? occupied.count
                if row == occupied.count { occupied.append([]) }
                occupied[row].append(contentsOf: spans)
                let y = top + extra + (CGFloat(row) + 0.5) * rowHeight
                extra += reserveChildren(node.sessionID, at: y + rowHeight / 2)
                bars += rounds.map { Bar(node: node, task: $0.0, span: $0.1, y: y) }
            }
            let height = CGFloat(max(1, occupied.count)) * rowHeight + extra
            lanes.append(Lane(agent: agent, top: top, height: height))
            top += height
        }
        let lastChild = rows.values.joined().map(\.session.updatedAt).max().map { $0 - origin.timeIntervalSince1970 }
        let rootEnd = max(chain.summary.createdAt.timeIntervalSince(origin), now ?? 0, bars.map(\.span.end).max() ?? 0, lastChild ?? 0)
        let duration = max(1, rootEnd)
        return Layout(children: children, lanes: lanes, bars: bars, rootEnd: rootEnd, duration: duration, now: now, height: top + 8)
    }

    private func plot(_ layout: Layout, pointsPerSecond: CGFloat) -> some View {
        func x(_ seconds: TimeInterval) -> CGFloat { labelWidth + seconds * pointsPerSecond }
        let plotWidth = x(layout.duration) + rightPadding
        let rootY = rulerHeight + rowHeight / 2
        let tick = tickSpacing(pointsPerSecond: pointsPerSecond, duration: layout.duration)
        let ticks = compact && tick > layout.duration
            ? [0, layout.duration]
            : Array(stride(from: 0.0, through: layout.duration, by: tick))
        let taskBars = Dictionary(uniqueKeysWithValues: layout.bars.map { ($0.id, $0) })
        return ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                let separator = Color.primary.opacity(0.09)
                func line(_ from: CGPoint, _ to: CGPoint, tint: Color = separator, dash: [CGFloat] = []) {
                    let path = Path { path in
                        path.move(to: from)
                        path.addLine(to: to)
                    }
                    context.stroke(path, with: .color(tint), style: StrokeStyle(lineWidth: 1, dash: dash))
                }
                for seconds in ticks {
                    let position = x(seconds)
                    line(CGPoint(x: position, y: rulerHeight - 4),
                         CGPoint(x: position, y: layout.height), tint: separator.opacity(0.6))
                }
                for y in [rulerHeight] + layout.lanes.map(\.top) {
                    line(CGPoint(x: 0, y: y), CGPoint(x: plotWidth, y: y))
                }

                let connectors = Dictionary(grouping: layout.bars, by: { $0.node.id })
                for group in connectors.values {
                    for (previous, next) in zip(group, group.dropFirst()) where previous.span.end < next.span.start {
                        line(CGPoint(x: x(previous.span.end), y: previous.y),
                             CGPoint(x: x(next.span.start), y: next.y), tint: .secondary, dash: [3, 3])
                    }
                }
                for item in layout.bars {
                    let parent = item.task?.parentTaskId.flatMap { taskBars[$0] }
                    let start = parent?.span.start ?? 0
                    let end = parent?.span.end ?? layout.rootEnd
                    let from = CGPoint(x: x(max(start, min(end, item.span.start))), y: parent?.y ?? rootY)
                    let to = CGPoint(x: x(item.span.start), y: item.y)
                    let angle = atan2(to.y - from.y, to.x - from.x)
                    let path = Path { path in
                        path.move(to: from)
                        path.addLine(to: to)
                        for offset in [-CGFloat.pi / 6, CGFloat.pi / 6] {
                            path.move(to: to)
                            path.addLine(to: CGPoint(x: to.x - 6 * cos(angle + offset),
                                                     y: to.y - 6 * sin(angle + offset)))
                        }
                    }
                    context.stroke(path, with: .color(.secondary), lineWidth: 1)
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)

            ForEach(ticks, id: \.self) { seconds in
                Text(tickLabel(seconds))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .position(x: x(seconds), y: rulerHeight / 2)
            }
            laneLabel(agent: chain.rootAgent, root: true)
                .position(x: labelWidth / 2, y: rootY)
            if !compact {
                ForEach(layout.lanes) { lane in
                    laneLabel(agent: lane.agent)
                        .position(x: labelWidth / 2, y: lane.top + rowHeight / 2)
                }
            }

            let rootWidth = max(20, layout.rootEnd * pointsPerSecond)
            bar(agent: chain.rootAgent, title: "主会话", status: chain.rootStatus,
                width: rootWidth, selected: compact ? chain.sessionID(for: nil) == model.sessionID : model.selectedNodeID == nil) {
                if compact { model.openSession(chain.sessionID(for: nil)) } else { model.selectNode(nil) }
            }
                .disabled(compact && chain.sessionID(for: nil) == nil)
                .contextMenu { SessionActions(model: model, sessionID: chain.sessionID(for: nil)) }
                .position(x: x(0) + rootWidth / 2, y: rootY)

            ForEach(layout.children.keys.sorted(), id: \.self) { id in
                if let items = rows[id], let top = layout.children[id] {
                    SubagentList(model: model, rows: items, width: plotWidth,
                                 timeline: (origin.timeIntervalSince1970, pointsPerSecond, labelWidth))
                        .position(x: plotWidth / 2, y: top + SubagentList.height(items) / 2)
                }
            }
            ForEach(layout.bars) { item in
                let width = max(20, (item.span.end - item.span.start) * pointsPerSecond)
                if compact, item.task?.id == item.node.rounds.first?.id {
                    HStack(spacing: 4) {
                        AgentBadge(agent: item.node.agent, model: model, size: 14)
                        Text(item.node.title).font(.caption).lineLimit(1).truncationMode(.middle)
                    }
                    .frame(width: labelWidth - 8, alignment: .leading)
                    .help(item.node.title)
                    .position(x: labelWidth / 2, y: item.y)
                }
                if compact, item.task?.id == item.node.rounds.last?.id, item.span.end > item.span.start {
                    LaneDuration(seconds: item.span.end - item.span.start)
                        .position(x: plotWidth - 24, y: item.y)
                }
                let deviation = chain.deviationDescription(for: item.node, model: model)
                let selectedRound = model.selectedRoundID ?? item.node.rounds.last?.id
                let session = chain.sessionID(for: item.node.id)
                bar(agent: item.node.agent, title: item.node.title, status: item.task.map { .task($0.status) } ?? .linked,
                    width: width, selected: compact ? session == model.sessionID : model.selectedNodeID == item.node.id && selectedRound == item.task?.id,
                    deviation: deviation) {
                    if compact { model.openSession(session) }
                    else { model.selectNode(item.node.id, roundID: item.task?.id) }
                }
                .disabled(compact && session == nil)
                .contextMenu { SessionActions(model: model, sessionID: session) }
                .help(item.task?.prompt ?? item.node.title)
                .position(x: min(x(item.span.start), x(layout.duration) - width) + width / 2, y: item.y)
            }
            if let now = layout.now {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(width: 1, height: layout.height - rulerHeight)
                    .position(x: x(max(0, now)), y: (layout.height + rulerHeight) / 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                Text("现在").font(.caption2.weight(.medium)).foregroundStyle(Color.accentColor)
                    .fixedSize()
                    .position(x: x(max(0, now)) + 17, y: rulerHeight / 2 + 10)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: plotWidth, height: layout.height, alignment: .topLeading)
    }

    private func laneLabel(agent: String?, root: Bool = false) -> some View {
        HStack(spacing: 5) {
            if let agent { AgentBadge(agent: agent, model: model, size: 17) }
            Text(root ? "主会话" : agent.map { model.agentName($0) } ?? "未知 Agent")
                .lineLimit(1).minimumScaleFactor(0.82)
                .font(.caption.weight(.medium))
        }
        .frame(width: labelWidth - 15, alignment: .leading)
    }

    private func bar(
        agent: String?, title: String, status: StatusGlyph.Status, width: CGFloat,
        selected: Bool, deviation: String? = nil, action: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        let tint = agent.map { AgentBadge.tint(for: $0, model: model) } ?? .secondary
        let state = status.appearance
        return Button(action: action) {
            HStack(spacing: 4) {
                StatusGlyph(status: status).accessibilityHidden(true)
                if width >= 47 {
                    Text(title).font(.caption).lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, width >= 47 ? 5 : 1)
            .frame(width: width, height: barHeight, alignment: width >= 47 ? .leading : .center)
            .clipped()
            .background((selected ? Color.accentColor : tint).opacity(0.13), in: shape)
            .background(Color(nsColor: .controlBackgroundColor), in: shape)
            .overlay {
                shape.strokeBorder(selected ? Color.accentColor.opacity(0.7) : state.color.opacity(0.35),
                                   style: StrokeStyle(lineWidth: 1, dash: deviation == nil ? [] : [4, 2]))
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help([title, state.name, deviation].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityLabel("\(title)，\(state.name)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func tickSpacing(pointsPerSecond: CGFloat, duration: TimeInterval) -> TimeInterval {
        let minimum = max(60 / pointsPerSecond, duration / 240)
        let intervals: [TimeInterval] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 21600, 43200, 86400]
        return intervals.first { $0 >= minimum } ?? ceil(minimum / 86400) * 86400
    }

    private func tickLabel(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
