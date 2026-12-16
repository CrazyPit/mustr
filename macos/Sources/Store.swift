import CoreServices
import Foundation

/// Keeps the current snapshot fresh. Nothing polls: the data directory is
/// watched with FSEvents, and agents started elsewhere are watched by pid.
final class SnapshotStore {
    private(set) var snapshot = Snapshot()
    /// Called on the main queue, only when something really changed.
    var onChange: ((_ old: Snapshot, _ new: Snapshot) -> Void)?
    var onError: ((Error) -> Void)?

    private var loading = false
    private var dirty = false
    private var stream: FSEventStreamRef?
    private var exits: [Int32: DispatchSourceProcess] = [:]
    private var waiters: [() -> Void] = []
    private var projectsPath = ""

    /// `then` runs once the first snapshot is there.
    func start(then: @escaping () -> Void) {
        refresh { [weak self] in
            self?.watch()
            then()
        }
    }

    /// Reloads. Requests that arrive while one is running collapse into one more.
    func refresh(then: (() -> Void)? = nil) {
        if let then { waiters.append(then) }
        if loading { dirty = true; return }
        loading = true
        let served = waiters
        waiters = []
        Mustr.shared.call("snapshot", as: Snapshot.self) { [weak self] result in
            guard let self else { return }
            self.loading = false
            switch result {
            case .success(let new):
                let old = self.snapshot
                if old != new {
                    self.snapshot = new
                    self.watchExits()
                    self.onChange?(old, new)
                }
            case .failure(let error): self.onError?(error)
            }
            served.forEach { $0() }
            if self.dirty || !self.waiters.isEmpty {
                self.dirty = false
                self.refresh()
            }
        }
    }

    // MARK: Watching

    private func watch() {
        guard stream == nil else { return }
        let path = Mustr.shared.root + "/projects"
        // FSEvents reports real paths, e.g. /private/var for /var.
        guard let real = realpath(path, nil) else { return }
        projectsPath = String(cString: real)
        free(real)

        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            let store = Unmanaged<SnapshotStore>.fromOpaque(info!).takeUnretainedValue()
            let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            if paths.contains(where: store.matters) { store.refresh() }
        }
        stream = FSEventStreamCreate(
            nil, callback, &context, [projectsPath] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer))
        guard let stream else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }

    /// Agents write constantly inside `src/` and `docs/`; none of it shows in the
    /// sidebar. Paths are directories: <project>/<dir>/<workspace>/<folder>/…
    private func matters(_ path: String) -> Bool {
        let rest = path.dropFirst(projectsPath.count).split(separator: "/")
        return rest.count < 4 || rest[3] == "agents"
    }

    /// A killed agent leaves its lock behind and no file changes, so watch pids.
    private func watchExits() {
        let live = Set(snapshot.projects.flatMap(\.workspaces).flatMap(\.agents).compactMap(\.pid))
        for (pid, source) in exits where !live.contains(pid) {
            source.cancel()
            exits[pid] = nil
        }
        for pid in live where exits[pid] == nil {
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
            source.setEventHandler { [weak self] in
                // The process is still a zombie until its parent reaps it.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self?.refresh() }
            }
            source.resume()
            exits[pid] = source
            // It may have died between the snapshot and this point, and then no
            // event ever comes.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                if kill(pid, 0) != 0 { self?.refresh() }
            }
        }
    }
}
