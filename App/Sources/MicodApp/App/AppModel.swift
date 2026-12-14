import Foundation
import MicodCore
import Observation
import notify

@Observable @MainActor
final class AppModel {
    enum SettingsTab: Hashable {
        case general, agents, collaboration, workspaces, index
    }

    struct Jump: Equatable {
        let sessionID: String
        let seq: Int
        let request = UUID()
    }

    static let agentIDs = ["claude", "codex", "opencode", "agy"]

    private(set) var agents: [String: AgentDefinition] = [:]
    private(set) var registeredAgents: [AgentDefinition] = []
    private(set) var pendingPlans: [PendingPlan] = []
    private(set) var activeChains: [ActiveChain] = []
    private(set) var activityError: String?
    private(set) var workspaces: [Workspace] = []
    private(set) var sessionGroups: [String?: [SessionGroup]] = [:]
    // 会话和编排共用查询入口，原生会话 ID 带有 Agent 前缀。
    private(set) var groupsByID: [String: SessionGroup] = [:]
    var expandedSubagents: Set<String> = []
    private(set) var chain: ChainDetail?
    private(set) var selectedNodeID: String?
    private(set) var selectedRoundID: String?
    private(set) var chainRevision = 0
    private(set) var isLoadingChain = false
    private(set) var statuses: [String: SessionIndexStatus] = [:]
    private(set) var installedAgents: Set<String> = []
    private(set) var hits: [SessionSearchHit] = []
    private(set) var reading: ReadingSession?
    private(set) var pinnedSessionIDs = UserDefaults.standard.stringArray(forKey: "pinnedSessions") ?? []
    var drafts: [String: SessionDraft] = [:]
    private(set) var terminals: [String: SessionTerminal] = [:]
    private(set) var sessionID = UserDefaults.standard.string(forKey: "selectedSession")
    private(set) var agent = UserDefaults.standard.string(forKey: "selectedAgent")
    private(set) var chainID = UserDefaults.standard.string(forKey: "selectedChain")
    private(set) var query = ""
    private(set) var jump: Jump?
    private(set) var selectedHitID: String?
    private(set) var isSyncing = false
    private(set) var isLoadingGroups = true
    private(set) var isLoadingSearch = false
    private(set) var isLoadingSession = false
    private(set) var isEditingWorkspaces = false
    private(set) var isUpdatingRegistry = false
    var automaticNaming = UserDefaults.standard.object(forKey: "automaticNaming") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automaticNaming, forKey: "automaticNaming") }
    }
    var namingOrder: [String] = [] {
        didSet { UserDefaults.standard.set(namingOrder, forKey: "namingOrder") }
    }
    var titleModels = UserDefaults.standard.dictionary(forKey: "titleModels") as? [String: String]
        ?? SessionLibrary.defaultNamingModels {
        didSet { UserDefaults.standard.set(titleModels, forKey: "titleModels") }
    }
    var codexNamingEffort = UserDefaults.standard.string(forKey: "codexNamingEffort")
        ?? SessionLibrary.defaultCodexNamingEffort {
        didSet { UserDefaults.standard.set(codexNamingEffort, forKey: "codexNamingEffort") }
    }
    private(set) var namingResult = UserDefaults.standard.string(forKey: "namingResult") {
        didSet { UserDefaults.standard.set(namingResult, forKey: "namingResult") }
    }
    private(set) var namingProcess: Runner.Turn?
    private(set) var namingTarget: TitleTarget?
    private(set) var namingPaused = false
    var renameTarget: TitleTarget?
    var renameText = ""
    var renameError: String?
    var settingsWorkspaceID: String?
    var hiddenSessions: [Session] = []
    var deletingSession: Session?
    private(set) var deletingID: String?
    var showSuggestions = false
    var settingsTab: SettingsTab = .general
    var searchFocusRequest = 0
    var errorMessage: String?
    let notifications = AppNotifications()

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var showingChain: Bool { chainID != nil }

    @ObservationIgnored private let sources = SessionSources()
    @ObservationIgnored private var library: SessionLibrary?
    @ObservationIgnored private var delegation: Delegation?
    @ObservationIgnored private var watcher: SessionWatcher?
    @ObservationIgnored private var notifyToken: Int32?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var queuedFullSync: Bool?
    @ObservationIgnored private var notificationTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var activityTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var readingTask: Task<Void, Never>?
    @ObservationIgnored private var chainTask: Task<Void, Never>?
    @ObservationIgnored private var requestedRoundID: String?

    deinit {
        if let notifyToken { notify_cancel(notifyToken) }
    }

    func start() {
        guard !started else { return }
        started = true
        Task {
            do {
                let library = try await Task.detached { try SessionLibrary() }.value
                self.library = library
                do {
                    let registry = try await Task.detached { try AgentRegistry() }.value
                    applyRegistry(registry)
                    delegation = try await Task.detached { try Delegation() }.value
                } catch {
                    report(error)
                }
                registerNotifications()
                refresh()
                requestSync()
            } catch {
                isLoadingGroups = false
                report(error)
            }
        }
    }

    func agentName(_ id: String) -> String {
        agents[id]?.name ?? id
    }

    func delegated(_ session: Session) -> Bool {
        activeChains.contains { chain in
            chain.tasks.contains { $0.status == .running && $0.agent == session.agent && $0.childSessionID == session.nativeID }
        }
    }

    func resumeBlocked(_ session: Session) -> String? {
        if drafts[session.id]?.restoring == true { return "Claude 正在恢复文件…" }
        if delegated(session) { return "委派任务正在使用此会话" }
        if drafts[session.id]?.running != nil { return "本轮正在运行" }
        if session.agent == "claude", session.parentSessionID != nil { return "Claude 子代理不支持单独续接" }
        guard let agent = agents[session.agent], agent.enabled else { return "\(agentName(session.agent)) 未启用" }
        if !agent.available { return agent.unavailableReason }
        if session.cwd.isEmpty { return "会话没有记录工作目录" }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: session.cwd, isDirectory: &directory), directory.boolValue else {
            return "工作目录已不存在或无法访问：\(session.cwd)"
        }
        return nil
    }

    func resume(_ session: Session, system: Bool = false) {
        Task {
            if terminals[session.id] == nil, let owner = await session.externalWriter() {
                errorMessage = owner
                return
            }
            openTerminal(session, system: system)
        }
    }

    private func openTerminal(_ session: Session, system: Bool) {
        guard resumeBlocked(session) == nil, let agent = agents[session.agent] else { return }
        if system {
            guard terminals[session.id] == nil else { return }
            Task {
                do { try await TerminalLauncher.resume(session, using: agent) }
                catch { report(error) }
            }
            return
        }
        if showingChain || sessionID != session.id { openSession(session.id) }
        if let terminal = terminals[session.id] {
            terminal.focus()
            return
        }
        do {
            terminals[session.id] = try SessionTerminal(session: session, agent: agent) { [weak self] code in
                self?.terminals[session.id] = nil
                self?.requestSync()
                if let code, code != 0 {
                    self?.errorMessage = "\(agent.name) 内置终端已退出（退出码 \(code)）。"
                }
            }
        } catch { report(error) }
    }

    func updateAvailability(id: String, enabled: Bool, reason: String?) async throws {
        guard !isUpdatingRegistry else { return }
        isUpdatingRegistry = true
        defer { isUpdatingRegistry = false }
        let registry = try await Task.detached {
            try AgentRegistry.updateAvailability(id: id, enabled: enabled, unavailableReason: reason)
        }.value
        applyRegistry(registry)
    }

    func plan(id: String) async throws -> Plan {
        let reader = try await reviewDelegation()
        return try await reader.plan(id: id)
    }

    func decidePlan(id: String, nodes: [PlanNode]?, confirm: Bool, note: String?) async throws {
        let reviewer = try await reviewDelegation()
        try await reviewer.decidePlan(id: id, nodes: nodes, confirm: confirm, note: note)
        refreshActivity()
    }

    private func applyRegistry(_ registry: AgentRegistry) {
        agents = Dictionary(registry.agents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        registeredAgents = registry.agents
        let saved = UserDefaults.standard.stringArray(forKey: "namingOrder") ?? []
        namingOrder = saved.filter { agents[$0] != nil } + registeredAgents.map(\.id).filter { !saved.contains($0) }
    }

    private func reviewDelegation() async throws -> Delegation {
        if let delegation { return delegation }
        let reader = try await Task.detached { try Delegation() }.value
        delegation = reader
        return reader
    }

    func selectAgent(_ id: String?) {
        guard id != agent else { return }
        agent = id
        UserDefaults.standard.set(id, forKey: "selectedAgent")
        if isSearching {
            hits = []
            selectedHitID = nil
            loadSearch(showProgress: true)
        }
    }

    func togglePin(_ id: String) {
        if let index = pinnedSessionIDs.firstIndex(of: id) {
            pinnedSessionIDs.remove(at: index)
        } else {
            pinnedSessionIDs.insert(id, at: 0)
        }
        UserDefaults.standard.set(pinnedSessionIDs, forKey: "pinnedSessions")
    }

    func setQuery(_ text: String) {
        guard text != query else { return }
        query = text
        selectedHitID = nil
        if !isSearching { jump = nil }
        hits = []
        loadSearch(debounce: true, showProgress: true)
    }

    func selectHit(_ hit: SessionSearchHit) {
        selectedHitID = hit.id
        openSession(hit.sessionID, jump: Jump(sessionID: hit.sessionID, seq: hit.seq))
    }

    func newSession(cwd: String, agent: String) {
        let pending = Session.pending(agent: agent, cwd: cwd)
        guard drafts[pending.id]?.running == nil else {
            errorMessage = "正在建立会话，请等主 Agent 返回会话 ID。"
            return
        }
        do {
            let draft = try drafts[pending.id] ?? SessionDraft(agent: agent)
            if let previous = reading?.session, previous.nativeID.isEmpty, previous.cwd == cwd, previous.id != pending.id {
                guard drafts[previous.id]?.running == nil else { return }
                draft.text = drafts.removeValue(forKey: previous.id)?.text ?? ""
            }
            drafts[pending.id] = draft
            setQuery("")
            openSession(nil)
            reading = ReadingSession(session: pending, parent: nil, children: [], chain: nil, turns: [])
        } catch { report(error) }
    }

    func bindSession(_ session: Session, nativeID: String) {
        guard let draft = drafts.removeValue(forKey: session.id) else { return }
        let bound = Session.pending(agent: session.agent, cwd: session.cwd, nativeID: nativeID)
        drafts[session.id] = draft.previous
        draft.didBindSession()
        drafts[bound.id] = draft
        guard !showingChain, reading?.session.id == session.id else { return }
        openSession(bound.id)
        reading = ReadingSession(session: bound, parent: nil, children: [], chain: nil, turns: [])
    }

    func openSession(_ id: String?, jump: Jump? = nil) {
        if showingChain {
            chainID = nil
            UserDefaults.standard.removeObject(forKey: "selectedChain")
            chainTask?.cancel()
            chain = nil
            isLoadingChain = false
            selectNode(nil)
            requestedRoundID = nil
        }
        if id != sessionID || id == nil {
            sessionID = id
            UserDefaults.standard.set(id, forKey: "selectedSession")
            reading = nil
        }
        if jump == nil { selectedHitID = nil }
        self.jump = jump
        loadReading()
    }

    func selectNode(_ id: String?, roundID: String? = nil) {
        selectedNodeID = id
        selectedRoundID = roundID
    }

    func openChain(id: String, taskID: String? = nil) {
        if isSearching { setQuery("") }
        if chainID != id {
            chainID = id
            UserDefaults.standard.set(id, forKey: "selectedChain")
            chain = nil
            selectNode(nil)
            requestedRoundID = nil
            jump = nil
            loadChain()
        }
        if let chain, chain.summary.id == id {
            selectTask(taskID, in: chain)
        } else {
            requestedRoundID = taskID
        }
    }

    private func selectTask(_ taskID: String?, in chain: ChainDetail) {
        let node = taskID.flatMap { id in
            chain.nodes.first { $0.rounds.contains { $0.id == id } }
        }
        selectNode(node?.id, roundID: node == nil ? nil : taskID)
    }

    func chainConversation(id: String) async throws -> ReadingSession? {
        guard let library else { return nil }
        return try await Task.detached(priority: .userInitiated) {
            try ReadingSession.load(id: id, library: library)
        }.value
    }

    func cancelTask(id: String) async throws {
        let reviewer = try await reviewDelegation()
        _ = try await reviewer.cancel(taskID: id)
        loadChain()
    }

    func requestSync(full: Bool = false) {
        guard let library else { return }
        if isSyncing {
            queuedFullSync = (queuedFullSync ?? false) || full
            return
        }
        isSyncing = true
        let indexer = SessionIndexer(library: library, sources: sources)
        Task { [self] in
            let refreshWhileSyncing = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { break }
                    refresh()
                }
            }
            defer {
                refreshWhileSyncing.cancel()
                isSyncing = false
                refresh()
            }
            var next: Bool? = full
            while let full = next {
                do {
                    let summaries = try await Task.detached(priority: .utility) { try indexer.sync(full: full) }.value
                    if automaticNaming, !namingPaused, watcher == nil || summaries.contains(where: { $0.updatedCount > 0 }) {
                        nameTitles(automatic: true)
                    }
                    if watcher == nil {
                        watcher = try SessionWatcher(sources: sources) { [weak self] in
                            Task { @MainActor in self?.requestSync() }
                        }
                    }
                    if !UserDefaults.standard.bool(forKey: "offeredWorkspaceSetup") {
                        let hasWorkspaces = try await Task.detached { try !library.workspaces().isEmpty }.value
                        UserDefaults.standard.set(true, forKey: "offeredWorkspaceSetup")
                        if !hasWorkspaces { showSuggestions = true }
                    }
                } catch {
                    report(error)
                }
                next = queuedFullSync
                queuedFullSync = nil
            }
        }
    }

    func linkSession(_ id: String, to root: Session?) {
        guard let library else { return }
        do {
            if let root {
                try library.linkSession(id, to: root)
            } else {
                try library.unlinkSession(id)
            }
            refresh()
        } catch { report(error) }
    }

    func beginRename(_ target: TitleTarget, title: String) {
        renameError = nil
        renameText = title
        renameTarget = target
    }

    func rename(_ target: TitleTarget) {
        guard let library else { return }
        do {
            try library.rename(target, title: renameText)
            renameTarget = nil
            refresh()
        } catch { renameError = error.localizedDescription }
    }

    func nameTitles(_ target: TitleTarget? = nil, automatic: Bool = false) {
        guard let library, namingProcess == nil else { return }
        if target != nil { renameError = nil }
        if !automatic, target == nil { namingPaused = false }
        let ordered = namingOrder.compactMap { agents[$0] }
        let process = Runner.Turn()
        namingTarget = target
        namingProcess = process
        let models = titleModels
        let effort = codexNamingEffort
        Task {
            defer { namingProcess = nil; namingTarget = nil }
            do {
                let result = try await Task.detached(priority: .utility) {
                    try library.generateTitles(using: ordered, models: models, codexEffort: effort,
                                               target: target, process: process)
                }.value
                if let target {
                    guard renameTarget == target else { return }
                    if let suggestion = result.suggestion { renameText = suggestion }
                    else { renameError = "找不到要重命名的会话或编排。" }
                } else if result.count > 0 {
                    namingResult = "\(result.providers.joined(separator: "、")) 已为 \(result.count) 项起名。"
                    refresh()
                } else if !automatic {
                    namingResult = "没有待起名的会话或编排。"
                }
            } catch {
                if let target {
                    if renameTarget == target { renameError = error.localizedDescription }
                    return
                }
                namingPaused = true
                namingResult = error.localizedDescription
                if !automatic { report(error) }
            }
        }
    }

    func openOrchestration(_ group: SessionGroup) {
        UserDefaults.standard.set(true, forKey: "showOrchestration")
        openSession(group.root.id)
    }

    func canDelete(_ session: Session) -> Bool {
        guard deletingID == nil, let agent = agents[session.agent],
              agent.deletionUnavailable(session) == nil else { return false }
        return !sessionGroups.values.joined().flatMap(\.sessions).contains { item in
            (item.id == session.id || agent.deleteChildren == true && item.parentSessionID == session.id)
                && (delegated(item) || drafts[item.id]?.restoring == true || drafts[item.id]?.running != nil || terminals[item.id]?.isRunning == true)
        }
    }

    func changeVisibility(_ session: Session, hidden: Bool, delete: Bool = false) {
        guard let library else { return }
        let agent = agents[session.agent]
        if delete {
            guard canDelete(session) else { return }
            deletingID = session.id
        }
        let sources = sources
        let visible = groupsByID[session.id].map { group in
            (sessionGroups[group.root.session.workspaceID] ?? []).flatMap(\.sessions)
        } ?? []
        let index = visible.firstIndex(of: session) ?? 0
        Task {
            defer {
                if delete { deletingID = nil }
                refresh()
            }
            do {
                let remaining = try await Task.detached {
                    if delete, let agent {
                        try agent.deleteSession(session, sources: sources)
                        try SessionIndexer(library: library, sources: sources).sync(only: session.agent)
                    } else {
                        try library.setHidden(hidden, id: session.id)
                    }
                    return try library.sessionGroups().values.joined().flatMap(\.sessions).map(\.id)
                }.value
                if let sessionID, !remaining.contains(sessionID) {
                    let adjacent = (Array(visible.dropFirst(index + 1)) + visible.prefix(index).reversed())
                        .first { remaining.contains($0.id) }
                    openSession(adjacent?.id ?? remaining.first)
                }
            } catch {
                if delete { requestSync() }
                report(error)
            }
        }
    }

    func suggestedRoots() async throws -> [SuggestedRoot] {
        guard let library else { return [] }
        return try await Task.detached(priority: .userInitiated) {
            let existing = try Set(library.workspaces().flatMap(\.roots).map {
                URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.path
            })
            return try library.suggestedRoots().filter { !existing.contains($0.path) }
        }.value
    }

    @discardableResult
    func changeWorkspaces(
        _ change: @escaping @Sendable (SessionLibrary) throws -> String?
    ) async throws -> String? {
        guard let library, !isEditingWorkspaces else { return nil }
        isEditingWorkspaces = true
        defer { isEditingWorkspaces = false }
        do {
            let id = try await Task.detached(priority: .userInitiated) { try change(library) }.value
            let workspaces = try await Task.detached { try library.workspaces() }.value
            applyWorkspaces(workspaces)
            refresh()
            return id
        } catch {
            refresh()
            throw error
        }
    }

    func report(_ error: Error) {
        errorMessage = error.localizedDescription
    }

    private func registerNotifications() {
        var token: Int32 = 0
        let status = notify_register_dispatch("app.micod.changed", &token, .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.notificationTask?.cancel()
                self.notificationTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    self?.refresh()
                }
            }
        }
        if status == NOTIFY_STATUS_OK {
            notifyToken = token
        } else {
            errorMessage = "无法监听索引更新（\(status)）"
        }
    }

    private func refresh() {
        guard let library else { return }
        refreshActivity()
        let sources = sources
        refreshTask?.cancel()
        refreshTask = Task {
            do {
                let (workspaces, statuses, installed, groups, hidden) = try await Task.detached(priority: .userInitiated) {
                    let paths = [
                        "claude": [sources.claudeProjects], "codex": [sources.codexState],
                        "opencode": [sources.openCode], "agy": [sources.antigravityDesktop, sources.antigravityCLI],
                    ]
                    let installed = Set(paths.compactMap { id, urls in
                        urls.contains { FileManager.default.fileExists(atPath: $0.path) } ? id : nil
                    })
                    return (try library.workspaces(), try library.indexStatus(), installed, try library.sessionGroups(),
                            try library.hiddenSessions())
                }.value
                guard !Task.isCancelled else { return }
                self.statuses = Dictionary(uniqueKeysWithValues: statuses.map { ($0.agent, $0) })
                installedAgents = installed
                hiddenSessions = hidden
                let previous = sessionID.flatMap { groupsByID[$0] }
                if sessionGroups != groups {
                    sessionGroups = groups
                    var lookup: [String: SessionGroup] = [:]
                    for group in groups.values.joined() {
                        if let id = group.chainID { lookup[id] = group }
                        for session in group.sessions { lookup[session.id] = group }
                    }
                    groupsByID = lookup
                }
                isLoadingGroups = false
                applyWorkspaces(workspaces)
                loadChain()
                loadSearch()
                if !showingChain, let id = sessionID, reading == nil || previous != groupsByID[id] {
                    loadReading()
                }
            } catch {
                guard !Task.isCancelled else { return }
                isLoadingGroups = false
                report(error)
            }
        }
    }

    private func refreshActivity() {
        guard let library else { return }
        activityTask?.cancel()
        activityTask = Task {
            do {
                let reader = try await reviewDelegation()
                async let pending = reader.pendingPlans()
                let (chains, taskActivity) = try await Task.detached(priority: .userInitiated) {
                    (try library.activeChains(), try library.chainTaskActivity())
                }.value
                let plans = try await pending
                guard !Task.isCancelled else { return }
                activeChains = chains
                pendingPlans = plans
                activityError = nil
                notifications.update(plans: plans, taskActivity: taskActivity, library: library,
                                     agentNames: agents.mapValues(\.name))
            } catch {
                if !Task.isCancelled { activityError = error.localizedDescription }
            }
        }
    }

    private func applyWorkspaces(_ workspaces: [Workspace]) {
        if !self.workspaces.elementsEqual(workspaces, by: {
            $0.id == $1.id && $0.name == $1.name && $0.roots == $1.roots
                && $0.gitRemotes == $1.gitRemotes && $0.createdAt == $1.createdAt
        }) {
            self.workspaces = workspaces
        }
    }

    private func loadChain() {
        guard let library, let id = chainID else { return }
        chainTask?.cancel()
        isLoadingChain = chain == nil
        chainTask = Task {
            do {
                let detail = try await Task.detached(priority: .userInitiated) { try library.chainDetail(id: id) }.value
                guard !Task.isCancelled else { return }
                isLoadingChain = false
                guard let detail else {
                    openSession(sessionID)
                    return
                }
                chain = detail
                if let requestedRoundID {
                    selectTask(requestedRoundID, in: detail)
                    self.requestedRoundID = nil
                } else if let selectedNodeID, !detail.nodes.contains(where: { $0.id == selectedNodeID }) {
                    selectNode(nil)
                }
                chainRevision += 1
            } catch {
                guard !Task.isCancelled else { return }
                isLoadingChain = false
                report(error)
            }
        }
    }

    private func loadSearch(debounce: Bool = false, showProgress: Bool = false) {
        searchTask?.cancel()
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let library, !query.isEmpty else {
            isLoadingSearch = false
            return
        }
        let agent = agent
        if showProgress { isLoadingSearch = true }
        searchTask = Task {
            do {
                if debounce { try await Task.sleep(for: .milliseconds(200)) }
                guard !Task.isCancelled else { return }
                let hits = try await Task.detached(priority: .userInitiated) { try library.search(query, agent: agent) }.value
                guard !Task.isCancelled else { return }
                self.hits = hits
                isLoadingSearch = false
            } catch {
                guard !Task.isCancelled else { return }
                isLoadingSearch = false
                report(error)
            }
        }
    }

    private func loadReading() {
        readingTask?.cancel()
        guard let library, let id = sessionID else {
            isLoadingSession = false
            return
        }
        isLoadingSession = reading == nil
        let group = groupsByID[id]
        readingTask = Task {
            do {
                let reading = try await Task.detached(priority: .userInitiated) {
                    try ReadingSession.load(id: id, library: library, group: group)
                }.value
                guard !Task.isCancelled else { return }
                isLoadingSession = false
                // 无头进程可先返回 ID，再写入原生记录。
                if reading == nil, self.reading?.session.sourcePath.isEmpty == true { return }
                self.reading = reading
                if reading == nil, !isSyncing {
                    sessionID = nil
                    UserDefaults.standard.removeObject(forKey: "selectedSession")
                }
            } catch {
                guard !Task.isCancelled else { return }
                isLoadingSession = false
                report(error)
            }
        }
    }
}
