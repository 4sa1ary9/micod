import Foundation
import MicodCore
import Observation
import OSLog
import UserNotifications

enum NotificationRoute: Sendable {
    case plan(String)
    case chain(String, taskID: String?)

    init?(userInfo: [AnyHashable: Any]) {
        if let id = userInfo["planID"] as? String {
            self = .plan(id)
        } else if let id = userInfo["chainID"] as? String {
            self = .chain(id, taskID: userInfo["taskID"] as? String)
        } else {
            return nil
        }
    }

    var userInfo: [String: String] {
        switch self {
        case let .plan(id): ["planID": id]
        case let .chain(id, taskID): ["chainID": id, "taskID": taskID].compactMapValues { $0 }
        }
    }
}

@Observable @MainActor
final class AppNotifications {
    static let preferenceKey = "sendNotifications"
    private(set) var authorization: UNAuthorizationStatus = .notDetermined

    private struct Snapshot {
        let planIDs: Set<String>
        let activity: [String: ChainTaskActivity]
    }

    private enum Event {
        case plan(PendingPlan)
        case finished(ChainTaskActivity)
        case failure(chainID: String, taskID: String)
    }

    @ObservationIgnored private var previous: Snapshot?
    @ObservationIgnored private var delivery: Task<Void, Never>?
    private let logger = Logger(subsystem: "app.micod", category: "notifications")

    static var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : .current()
    }

    private var enabled: Bool { UserDefaults.standard.object(forKey: Self.preferenceKey) as? Bool ?? true }

    func refreshAuthorization() async {
        if let center = Self.center { authorization = await center.notificationSettings().authorizationStatus }
    }

    func update(plans: [PendingPlan], taskActivity: [ChainTaskActivity], library: SessionLibrary, agentNames: [String: String]) {
        let snapshot = Snapshot(planIDs: Set(plans.map(\.id)),
                                activity: Dictionary(uniqueKeysWithValues: taskActivity.map { ($0.chainID, $0) }))
        let old = previous
        previous = snapshot
        guard let old, enabled else { return }

        var events = plans.filter { !old.planIDs.contains($0.id) }.map(Event.plan)
        for chain in taskActivity {
            let prior = old.activity[chain.chainID]
            if (prior?.activeCount ?? 0) > 0 && chain.activeCount == 0 {
                events.append(.finished(chain))
            } else {
                let previousFailures = Set(prior?.failedTaskIDs ?? [])
                events += chain.failedTaskIDs.filter { !previousFailures.contains($0) }
                    .map { .failure(chainID: chain.chainID, taskID: $0) }
            }
        }
        guard !events.isEmpty else { return }

        let queued = delivery
        delivery = Task {
            await queued?.value
            await send(events, library: library, agentNames: agentNames)
        }
    }

    private func send(_ events: [Event], library: SessionLibrary, agentNames: [String: String]) async {
        guard enabled, let center = Self.center else { return }
        do {
            await refreshAuthorization()
            if authorization == .notDetermined {
                _ = try await center.requestAuthorization(options: [.alert])
                await refreshAuthorization()
            }
            guard authorization == .authorized || authorization == .provisional else {
                return
            }
        } catch {
            logger.error("读取或请求通知授权失败：\(error.localizedDescription, privacy: .public)")
            return
        }

        var failedChains: [String: ChainDetail] = [:]
        for event in events {
            guard enabled else { return }
            let content = UNMutableNotificationContent()
            let route: NotificationRoute
            do {
                switch event {
                case let .plan(plan):
                    content.title = "方案待确认"
                    content.body = "\(plan.chainTitle) · \(plan.nodeCount) 个节点"
                    route = .plan(plan.id)
                case let .finished(chain):
                    content.title = "子任务全部结束"
                    content.body = "\(chain.title) · 完成 \(chain.completedCount)，失败 \(chain.failedTaskIDs.count)，取消 \(chain.canceledCount)"
                    route = .chain(chain.chainID, taskID: nil)
                case let .failure(chainID, taskID):
                    if failedChains[chainID] == nil {
                        failedChains[chainID] = try await Task.detached { try library.chainDetail(id: chainID) }.value
                    }
                    guard let detail = failedChains[chainID], let task = detail.tasks.first(where: { $0.id == taskID }) else {
                        continue
                    }
                    content.title = "任务失败"
                    content.body = "\(agentNames[task.agent] ?? task.agent) · \(detail.taskNodeTitles[taskID] ?? taskID)"
                    route = .chain(chainID, taskID: taskID)
                }
                content.userInfo = route.userInfo
                guard enabled else { return }
                try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            } catch {
                logger.error("发送通知失败：\(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
