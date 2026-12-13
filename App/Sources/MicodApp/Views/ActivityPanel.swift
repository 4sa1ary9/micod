import AppKit
import MicodCore
import SwiftUI

struct ActivityPanel: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var maxHeight: CGFloat = 430

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .vertical) {
                activity.fixedSize(horizontal: false, vertical: true)
                ScrollView { activity }
            }
            .frame(maxHeight: maxHeight - 106)
            Divider()
            VStack(spacing: 2) {
                panelButton("打开 micod", icon: "macwindow", action: showMain)
                panelButton("设置…", icon: "gearshape") {
                    AppDelegate.activate()
                    openSettings()
                }
                panelButton("退出", icon: "power") { NSApp.terminate(nil) }
            }
            .padding(8)
        }
        .frame(width: 360)
        .onAppear {
            let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            if let screen { maxHeight = screen.visibleFrame.height * 0.7 }
        }
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error = model.activityError {
                Label("无法读取任务状态", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .help(error)
            }
            if !model.pendingPlans.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    heading("待确认")
                    ForEach(model.pendingPlans) { plan in
                        Button {
                            AppDelegate.activate()
                            openWindow(id: "plan", value: plan.id)
                        } label: {
                            HStack(spacing: 8) {
                                StatusGlyph(status: .pendingPlan)
                                Text(plan.chainTitle).lineLimit(1).layoutPriority(1)
                                Spacer(minLength: 0)
                                Text("\(plan.nodeCount) 个节点")
                                    .font(.caption).foregroundStyle(.secondary)
                                RelativeTime(value: plan.createdAt.timeIntervalSince1970)
                            }
                            .padding(6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(plan.chainTitle)
                    }
                }
            }
            if !model.activeChains.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    heading("进行中")
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(group.title).font(.caption).foregroundStyle(.secondary)
                            ForEach(group.chains) { chain in
                                VStack(alignment: .leading, spacing: 4) {
                                    Button {
                                        showChain(chain.id)
                                    } label: {
                                        Text(chain.title).font(.callout.weight(.medium)).lineLimit(1)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                    }
                                    .help(chain.title)
                                    ForEach(tree(chain.tasks)) { row in
                                        Button {
                                            showChain(chain.id, taskID: row.task.id)
                                        } label: {
                                            HStack(spacing: 6) {
                                                AgentBadge(agent: row.task.agent, model: model, size: 17)
                                                Text(row.task.title).lineLimit(1)
                                                Spacer(minLength: 0)
                                                StatusGlyph(status: .task(row.task.status))
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .padding(.leading, CGFloat(row.depth) * 13)
                                        .help(row.task.title)
                                    }
                                }
                                .buttonStyle(.plain)
                                .padding(6)
                            }
                        }
                    }
                }
            } else if model.pendingPlans.isEmpty && model.activityError == nil {
                Text("没有进行中的任务")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    private func panelButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 5)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func showMain() {
        AppDelegate.activate()
        openWindow(id: "main")
    }

    private func showChain(_ chainID: String, taskID: String? = nil) {
        model.openChain(id: chainID, taskID: taskID)
        showMain()
    }

    private struct WorkspaceGroup: Identifiable {
        let id: String?
        let title: String
        let chains: [ActiveChain]
    }

    private var groups: [WorkspaceGroup] {
        let workspaces = Dictionary(uniqueKeysWithValues: model.workspaces.map { ($0.id, $0.name) })
        let grouped = Dictionary(grouping: model.activeChains) { chain -> String? in
            chain.workspaceID.flatMap { workspaces[$0] == nil ? nil : $0 }
        }
        let assigned = model.workspaces.compactMap { workspace in
            grouped[workspace.id].map { WorkspaceGroup(id: workspace.id, title: workspace.name, chains: $0) }
        }
        return assigned + (grouped[nil].map { [WorkspaceGroup(id: nil, title: "未归类", chains: $0)] } ?? [])
    }

    private struct TaskRow: Identifiable {
        let task: ActiveTask
        let depth: Int
        var id: String { task.id }
    }

    private func tree(_ tasks: [ActiveTask]) -> [TaskRow] {
        let ids = Set(tasks.map(\.id))
        let children = Dictionary(grouping: tasks) { task -> String? in
            task.parentID.flatMap { ids.contains($0) ? $0 : nil }
        }
        var rows: [TaskRow] = []
        func appendChildren(of parent: String?, depth: Int) {
            for task in children[parent] ?? [] {
                rows.append(TaskRow(task: task, depth: depth))
                appendChildren(of: task.id, depth: depth + 1)
            }
        }
        appendChildren(of: nil, depth: 0)
        return rows
    }
}

struct StatusGlyph: View {
    enum Status {
        case task(TaskStatus), pendingPlan, idle, linked, native

        static func chain(_ status: ChainStatus) -> Self {
            switch status {
            case .pending: .pendingPlan
            case .idle: .idle
            case .queued: .task(.queued)
            case .running: .task(.running)
            case .done: .task(.done)
            case .failed: .task(.failed)
            case .canceled: .task(.canceled)
            }
        }

        var appearance: (symbol: String, color: Color, name: String, pulses: Bool) {
            switch self {
            case .pendingPlan: ("circle", .orange, "待确认", false)
            case .native: ("bubble.left.and.bubble.right", .secondary, "子会话", false)
            case .linked: ("link", .secondary, "手动关联", false)
            case .idle: ("minus", .secondary, "未开始", false)
            case .task(.queued): ("clock", .secondary, "排队中", false)
            case .task(.running): ("circle.fill", .accentColor, "运行中", true)
            case .task(.done): ("checkmark", .green, "已完成", false)
            case .task(.failed): ("exclamationmark", .red, "失败", false)
            case .task(.canceled): ("xmark.circle", .secondary, "已取消", false)
            }
        }
    }
    let status: Status
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let style = status.appearance
        Image(systemName: style.symbol)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(style.color)
            .frame(width: 13, height: 13)
            .symbolEffect(.pulse, options: .repeating, isActive: style.pulses && !reduceMotion)
            .accessibilityLabel(style.name)
    }
}

@MainActor
enum StatusItemIcon {
    static func make(running: Int, pending: Bool) -> NSImage {
        let symbolSize = NSSize(width: 17, height: 17)
        let text = running > 0 ? String(running) : ""
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        let textWidth = text.isEmpty ? 0 : ceil((text as NSString).size(withAttributes: [.font: font]).width) + 3
        let width = symbolSize.width + textWidth + (pending ? 8 : 0)
        let image = NSImage(size: NSSize(width: width, height: 19), flipped: false) { _ in
            let color: NSColor = pending ? .labelColor : .black
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
                .applying(.init(paletteColors: [color]))
            let symbol = NSImage(systemSymbolName: "point.3.connected.trianglepath.dotted", accessibilityDescription: nil)
                ?? NSImage(systemSymbolName: "circle.hexagongrid", accessibilityDescription: nil)
            symbol?.withSymbolConfiguration(config)?.draw(in: NSRect(origin: NSPoint(x: 0, y: 1), size: symbolSize))
            if !text.isEmpty {
                (text as NSString).draw(at: NSPoint(x: symbolSize.width + 3, y: 3),
                                        withAttributes: [.font: font, .foregroundColor: color])
            }
            if pending {
                NSColor.systemOrange.setFill()
                NSBezierPath(ovalIn: NSRect(x: width - 5, y: 7, width: 5, height: 5)).fill()
            }
            return true
        }
        image.isTemplate = !pending
        return image
    }
}
