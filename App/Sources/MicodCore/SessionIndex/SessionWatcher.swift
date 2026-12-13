import CoreServices
import Foundation

public final class SessionWatcher {
    private let state: WatchState
    private var stream: FSEventStreamRef?

    public init(sources: SessionSources = SessionSources(), onChange: @escaping @Sendable () -> Void) throws {
        let files = FileManager.default
        let folders = [sources.claudeProjects, sources.claudeDesktop, sources.codexSessions].map(\.path)
            .filter { files.fileExists(atPath: $0) }
        let databases = [sources.codexState, sources.openCode, sources.antigravityDesktop, sources.antigravityCLI]
            .filter { files.fileExists(atPath: $0.path) }
        let paths = Set(folders + databases.map { $0.deletingLastPathComponent().path })
        state = WatchState(folders: folders, databases: databases.map(\.path), onChange: onChange)
        guard !paths.isEmpty else { return }

        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(state).toOpaque(),
            retain: { info in info.map { UnsafeRawPointer(Unmanaged<WatchState>.fromOpaque($0).retain().toOpaque()) } },
            release: { info in if let info { Unmanaged<WatchState>.fromOpaque(info).release() } },
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
        guard let stream = FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
            guard let info else { return }
            let state = Unmanaged<WatchState>.fromOpaque(info).takeUnretainedValue()
            let paths = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray
            let rescan = UnsafeBufferPointer(start: flags, count: count).contains {
                $0 & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0
            }
            state.receive(paths.compactMap { $0 as? String }, rescan: rescan)
        }, &context, Array(paths) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0, flags) else {
            throw MicodError("无法创建会话文件监听")
        }
        FSEventStreamSetDispatchQueue(stream, state.queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            throw MicodError("无法启动会话文件监听")
        }
        self.stream = stream
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        state.timer.cancel()
    }
}

private final class WatchState {
    let queue = DispatchQueue(label: "app.micod.session-watcher")
    let timer: any DispatchSourceTimer
    let folders: [String]
    let databases: [String]

    init(folders: [String], databases: [String], onChange: @escaping @Sendable () -> Void) {
        self.folders = folders
        self.databases = databases
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler(handler: onChange)
        timer.resume()
    }

    func receive(_ paths: [String], rescan: Bool) {
        if rescan || paths.contains(where: { path in
            folders.contains { WorkspaceMatcher.contains(path, in: $0) }
                || databases.contains { path == $0 || path.hasPrefix($0 + "-") }
        }) {
            timer.schedule(deadline: .now() + .seconds(2))
        }
    }
}
