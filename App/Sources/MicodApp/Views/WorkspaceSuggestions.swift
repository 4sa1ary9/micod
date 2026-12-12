import MicodCore
import SwiftUI

struct WorkspaceSuggestions: View {
    let model: AppModel

    @Environment(\.dismiss) private var dismiss
    @State private var roots: [SuggestedRoot] = []
    @State private var selected: Set<String> = []
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("选择工作区")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text("勾选常用目录，micod 会把其中的会话归入对应的工作区。")
                .foregroundStyle(.secondary)
            if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if roots.isEmpty {
                ContentUnavailableView("没有可添加的目录", systemImage: "folder")
            } else {
                List(roots) { root in
                    Toggle(isOn: Binding(
                        get: { selected.contains(root.id) },
                        set: { if $0 { selected.insert(root.id) } else { selected.remove(root.id) } }
                    )) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(URL(fileURLWithPath: root.path).lastPathComponent)
                                    .lineLimit(1)
                                Text((root.path as NSString).abbreviatingWithTildeInPath)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .help(root.path)
                            Spacer(minLength: 0)
                            Text("\(root.sessionCount) 条会话")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize()
                            HStack(spacing: 4) {
                                ForEach(root.agents, id: \.self) { id in
                                    AgentBadge(agent: id, model: model, size: 17)
                                }
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                    .padding(.vertical, 3)
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
            }

            HStack {
                Spacer()
                if model.isEditingWorkspaces { ProgressView().controlSize(.small) }
                Button("以后再说") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("创建工作区") { createWorkspaces() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty || model.isEditingWorkspaces)
            }
        }
        .padding(20)
        .frame(width: 560, height: 420)
        .interactiveDismissDisabled(model.isEditingWorkspaces)
        .alert("无法添加工作区", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
        .task { await loadRoots() }
        .onChange(of: model.isSyncing) { _, syncing in
            if !syncing && roots.isEmpty { Task { await loadRoots() } }
        }
    }

    private func loadRoots() async {
        do {
            roots = try await model.suggestedRoots()
            selected = Set(roots.filter { $0.sessionCount >= 5 }.map(\.id))
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func createWorkspaces() {
        let chosen = roots.filter { selected.contains($0.id) }
        Task {
            do {
                let created = try await model.changeWorkspaces { library in
                    try library.createWorkspaces(from: chosen).first?.id
                }
                if created != nil { dismiss() }
            } catch {
                await loadRoots()
                self.error = error.localizedDescription
            }
        }
    }
}
