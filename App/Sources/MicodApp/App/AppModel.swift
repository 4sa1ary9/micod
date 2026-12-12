import Foundation
import MicodCore
import Observation
import notify

@Observable @MainActor
final class AppModel {
    enum Scope: Hashable {
        case workspace(String)
        case unassigned
        case chain(String)
    }

    enum SettingsTab: Hashable {
        case general, agents, collaboration, workspaces, index
    }

    struct SidebarChain: Equatable, Identifiable {
        let id: String
        let title: String
        let status: ChainStatus

        init(_ chain: ChainSummary) {
            id = chain.id
            title = chain.title
            status = chain.status
        }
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
    private(set) var recentChains: [String?: [SidebarChain]] = [:]
    private(set) var chain: ChainDetail?
    private(set) var selectedNodeID: String?
    private(set) var selectedRoundID: String?
    private(set) var chainRevision = 0
    private(set) var isLoadingChain = false
    private(set) var statuses: [String: SessionIndexStatus] = [:]
    private(set) var installedAgents: Set<String> = []
    private(set) var sessions: [Session] = []
    private(set) var childCounts: [String: Int] = [:]
    private(set) var sessionChains: [String: SessionChain] = [:]
    private(set) var hits: [SessionSearchHit] = []
    private(set) var reading: ReadingSession?
    private(set) var terminals: [String: SessionTerminal] = [:]
    private(set) var sessionID = UserDefaults.standard.string(forKey: "selectedSession")
    private(set) var agent = UserDefaults.standard.string(forKey: "selectedAgent")
    private(set) var scope: Scope?
    private(set) var query = ""
    private(set) var jump: Jump?
    private(set) var selectedHitID: String?
    private(set) var isSyncing = false
    private(set) var isLoadingList = true
    private(set) var isLoadingSession = false
    private(set) var isEditingWorkspaces = false
    private(set) var isUpdatingRegistry = false
    var showSuggestions = false
    var settingsTab: SettingsTab = .general
    var searchFocusRequest = 0
    var errorMessage: String?
    let notifications = AppNotifications()

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var showingChain: Bool {
        if case .chain = scope { return !isSearching }
        return false
    }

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
    @ObservationIgnored private var listTask: Task<Void, Never>?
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
                isLoadingList = false
                report(error)
            }
        }
    }

    func agentName(_ id: String) -> String {
        agents[id]?.name ?? id
    }

    func openTerminal(for session: Session, using agent: AgentDefinition, restart: Bool = false) throws {
        if let terminal = terminals[session.id], !restart || terminal.isRunning {
            terminal.isShowing = true
            terminal.focus()
            return
        }
        terminals[session.id] = try SessionTerminal(session: session, agent: agent)
    }

    func closeTerminal(for sessionID: String) {
        if terminals[sessionID]?.isRunning == false { terminals.removeValue(forKey: sessionID) }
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
    }

    private func reviewDelegation() async throws -> Delegation {
        if let delegation { return delegation }
        let reader = try await Task.detached { try Delegation() }.value
        delegation = reader
        return reader
    }

    func selectScope(_ selection: Scope?) {
        guard let selection, scope != selection else { return }
        scope = selection
        chainTask?.cancel()
        chain = nil
        selectNode(nil)
        requestedRoundID = nil
        switch selection {
        case let .workspace(id): UserDefaults.standard.set(id, forKey: "selectedWorkspace")
        case .unassigned: UserDefaults.standard.set("", forKey: "selectedWorkspace")
        case let .chain(id):
            UserDefaults.standard.set(id, forKey: "selectedChain")
            jump = nil
            if isSearching { setQuery("") }
            loadChain()
            return
        }
        UserDefaults.standard.removeObject(forKey: "selectedChain")
        if !isSearching {
            openSession(nil)
            sessions = []
        }
        loadList()
    }

    func selectAgent(_ id: String?) {
        guard id != agent else { return }
        agent = id
        UserDefaults.standard.set(id, forKey: "selectedAgent")
        if !isSearching {
            sessions = []
            if let reading, let id, reading.session.agent != id { openSession(nil) }
        } else {
            hits = []
            selectedHitID = nil
        }
        loadList()
    }

    func setQuery(_ text: String) {
        guard text != query else { return }
        query = text
        selectedHitID = nil
        if !isSearching { jump = nil }
        hits = []
        loadList(debounce: isSearching)
    }

    func selectHit(_ id: String?) {
        guard let hit = hits.first(where: { $0.id == id }) else { return }
        selectedHitID = id
        openSession(hit.sessionID, jump: Jump(sessionID: hit.sessionID, seq: hit.seq))
    }

    func openSession(_ id: String?, jump: Jump? = nil) {
        if id != nil, showingChain {
            selectScope(chain?.summary.workspaceID.map { .workspace($0) } ?? .unassigned)
        }
        if id != sessionID {
            sessionID = id
            UserDefaults.standard.set(id, forKey: "selectedSession")
            reading = nil
            if jump == nil { selectedHitID = nil }
        }
        self.jump = jump
        loadReading()
    }

    func selectNode(_ id: String?, roundID: String? = nil) {
        selectedNodeID = id
        selectedRoundID = roundID
    }

    func openChain(id: String, taskID: String? = nil) {
        if isSearching { setQuery("") }
        selectScope(.chain(id))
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
                    _ = try await Task.detached(priority: .utility) { try indexer.sync(full: full) }.value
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
    ) async throws -> Bool {
        guard let library, !isEditingWorkspaces else { return false }
        isEditingWorkspaces = true
        defer { isEditingWorkspaces = false }
        do {
            let id = try await Task.detached(priority: .userInitiated) { try change(library) }.value
            let workspaces = try await Task.detached { try library.workspaces() }.value
            applyWorkspaces(workspaces)
            if let id { selectScope(.workspace(id)) }
            refresh()
            return true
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
                let (workspaces, statuses, installed, chains) = try await Task.detached(priority: .userInitiated) {
                    let paths = [
                        "claude": [sources.claudeProjects], "codex": [sources.codexState],
                        "opencode": [sources.openCode], "agy": [sources.antigravityDesktop, sources.antigravityCLI],
                    ]
                    let installed = Set(paths.compactMap { id, urls in
                        urls.contains { FileManager.default.fileExists(atPath: $0.path) } ? id : nil
                    })
                    return (try library.workspaces(), try library.indexStatus(), installed, try library.chains())
                }.value
                guard !Task.isCancelled else { return }
                self.statuses = Dictionary(uniqueKeysWithValues: statuses.map { ($0.agent, $0) })
                installedAgents = installed
                let recent = Dictionary(grouping: chains, by: \.workspaceID).mapValues { $0.prefix(20).map(SidebarChain.init) }
                if recentChains != recent { recentChains = recent }
                applyWorkspaces(workspaces)
                loadChain()
                loadList(showProgress: false)
                if !showingChain { loadReading() }
            } catch {
                guard !Task.isCancelled else { return }
                isLoadingList = false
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
        if scope == nil {
            scope = UserDefaults.standard.string(forKey: "selectedChain").map { .chain($0) } ?? savedSessionScope
        } else if case let .workspace(id) = scope, !workspaces.contains(where: { $0.id == id }) {
            selectScope(workspaces.first.map { .workspace($0.id) } ?? .unassigned)
        }
    }

    private var savedSessionScope: Scope {
        let saved = UserDefaults.standard.string(forKey: "selectedWorkspace")
        if saved == "" { return .unassigned }
        if let saved, workspaces.contains(where: { $0.id == saved }) { return .workspace(saved) }
        return workspaces.first.map { .workspace($0.id) } ?? .unassigned
    }

    private func loadChain() {
        guard let library, case let .chain(id) = scope else { return }
        chainTask?.cancel()
        isLoadingChain = chain == nil
        chainTask = Task {
            do {
                let detail = try await Task.detached(priority: .userInitiated) { try library.chainDetail(id: id) }.value
                guard !Task.isCancelled else { return }
                isLoadingChain = false
                guard let detail else {
                    selectScope(savedSessionScope)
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

    private func loadList(debounce: Bool = false, showProgress: Bool = true) {
        listTask?.cancel()
        guard !showingChain else { return }
        guard let library, let scope else { return }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let agent = agent
        let workspaceID = if case let .workspace(id) = scope { id } else { nil as String? }
        if showProgress { isLoadingList = true }
        listTask = Task {
            do {
                if debounce { try await Task.sleep(for: .milliseconds(200)) }
                guard !Task.isCancelled else { return }
                if query.isEmpty {
                    let (sessions, counts, links) = try await Task.detached(priority: .userInitiated) {
                        let sessions = try library.sessions(workspaceID: workspaceID, agent: agent, unassignedOnly: scope == .unassigned)
                        return (sessions, try library.childSessionCounts(), try library.sessionChains(sessionIDs: sessions.map(\.id)))
                    }.value
                    guard !Task.isCancelled else { return }
                    self.sessions = sessions
                    childCounts = counts
                    sessionChains = links
                } else {
                    let (hits, links) = try await Task.detached(priority: .userInitiated) {
                        let hits = try library.search(query, agent: agent)
                        return (hits, try library.sessionChains(sessionIDs: hits.map(\.sessionID)))
                    }.value
                    guard !Task.isCancelled else { return }
                    self.hits = hits
                    sessionChains = links
                }
                isLoadingList = false
            } catch {
                guard !Task.isCancelled else { return }
                isLoadingList = false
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
        readingTask = Task {
            do {
                let reading = try await Task.detached(priority: .userInitiated) {
                    try ReadingSession.load(id: id, library: library)
                }.value
                guard !Task.isCancelled else { return }
                self.reading = reading
                isLoadingSession = false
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
