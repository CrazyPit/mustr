import AppKit

/// The window: workspaces on the left, the selected one's agent on the right.
final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation {
    let split = NSSplitViewController()

    private let store = SnapshotStore()
    private let sidebar = Sidebar()
    private let content = NSViewController()
    private let placeholder = Placeholder()
    private let notifier = Notifier()
    private let tabs = NSSegmentedControl()
    private var sheet: NewWorkspaceSheet?

    /// Agents running in this app, by agent id, which survives renames.
    private var sessions: [String: TerminalView] = [:] {
        didSet {
            // Otherwise macOS slows the app down while it is hidden, and the agents'
            // output and notifications with it.
            if sessions.isEmpty, let token = awake {
                ProcessInfo.processInfo.endActivity(token)
                awake = nil
            } else if !sessions.isEmpty, awake == nil {
                awake = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiatedAllowingIdleSystemSleep, reason: "Agents are running")
            }
        }
    }
    private var awake: NSObjectProtocol?
    private var selected: String?
    /// The agent shown in each workspace, by workspace id. Defaults to the first.
    private var shownAgent: [String: String] = [:]
    /// Agents that finished while nobody was looking.
    private var unseen: Set<String> = []
    private var reportedError: String?

    var runningSessions: Int { sessions.count }
    var busySessions: Int {
        store.snapshot.projects.flatMap(\.workspaces).flatMap(\.agents)
            .filter { sessions[$0.id] != nil && ($0.activity == .working || $0.activity == .waiting) }.count
    }

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        super.init(window: window)
        let background = GhosttyRuntime.shared.background
        window.appearance = NSAppearance(named: background.isLight ? .aqua : .darkAqua)
        window.backgroundColor = background
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.minSize = NSSize(width: 640, height: 400)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self

        content.view = NSView()
        let side = NSSplitViewItem(sidebarWithViewController: sidebar)
        side.minimumThickness = 190
        side.maximumThickness = 420
        side.canCollapse = true
        split.addSplitViewItem(side)
        split.addSplitViewItem(NSSplitViewItem(viewController: content))
        split.splitView.autosaveName = "main"
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1180, height: 760))
        window.center()
        window.setFrameAutosaveName("main")

        let toolbar = NSToolbar(identifier: "main")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact

        tabs.segmentCount = 1  // the toolbar measures it before there is data
        tabs.setLabel("main", forSegment: 0)
        tabs.isHidden = true
        tabs.trackingMode = .selectOne
        tabs.target = self
        tabs.action = #selector(tabPicked)

        sidebar.onSelect = { [weak self] in self?.select($0) }
        sidebar.onNewWorkspace = { [weak self] in self?.askNewWorkspace(project: $0) }
        sidebar.menuFor = { [weak self] in self?.contextMenu(for: $0) ?? [] }
        notifier.onOpen = { [weak self] id in
            self?.showWindow(nil)
            self?.select(id)
        }
        store.onChange = { [weak self] in self?.changed(from: $0, to: $1) }
        store.onError = { [weak self] in self?.storeFailed($0) }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func start() {
        selected = UserDefaults.standard.string(forKey: "selected")
        showWindow(nil)
        store.start()
        render()
        if let problem = GhosttyRuntime.shared.problems.first {
            NSLog("ghostty config: %@", problem)
        }
    }

    func stopAll() {
        let all = sessions
        sessions = [:]
        all.values.forEach { $0.destroy() }
    }

    // MARK: State

    private var current: (project: Project, workspace: Workspace)? {
        selected.flatMap { store.snapshot.find($0) }.map { ($0.0, $0.1) }
    }

    private var currentAgent: Agent? { current.flatMap { agent(in: $0.workspace) } }

    private func agent(in ws: Workspace) -> Agent? {
        ws.agents.first { $0.id == shownAgent[ws.id] } ?? ws.agents.first { $0.slug == "main" } ?? ws.agents.first
    }

    private func status(of agent: Agent) -> Status {
        if unseen.contains(agent.id) { return .finished }
        guard agent.pid != nil else { return .stopped }
        switch agent.activity {
        case .waiting: return .waiting
        case .working: return .working
        case .done, .idle, nil: return .open
        }
    }

    private func status(of ws: Workspace) -> Status { ws.agents.map(status(of:)).min() ?? .stopped }

    private var ordered: [(project: Project, workspace: Workspace)] {
        store.snapshot.projects.flatMap { p in p.workspaces.map { (p, $0) } }
    }

    private func isOnScreen(_ agent: Agent, in ws: Workspace) -> Bool {
        NSApp.isActive && window?.isKeyWindow == true && selected == ws.id && self.agent(in: ws)?.id == agent.id
    }

    private func changed(from old: Snapshot, to new: Snapshot) {
        reportedError = nil
        var before: [String: Agent] = [:]
        for ws in old.projects.flatMap(\.workspaces) { for a in ws.agents { before[a.id] = a } }

        for (project, ws) in ordered {
            for agent in ws.agents {
                guard let was = before[agent.id] else { continue }
                if agent.activity != was.activity, !isOnScreen(agent, in: ws) {
                    let place = project.slug + " / " + ws.slug
                    switch agent.activity {
                    case .waiting: notifier.post(workspace: ws.id, title: place, body: "Waiting for you")
                    case .done where was.activity == .working || was.activity == .waiting:
                        unseen.insert(agent.id)
                        notifier.post(workspace: ws.id, title: place, body: "Finished")
                    default: break
                    }
                }
                if agent.activity == .working { unseen.remove(agent.id) }
            }
        }
        // Agents and workspaces can be removed from the command line too.
        let alive = Set(new.projects.flatMap(\.workspaces).flatMap(\.agents).map(\.id))
        for (id, terminal) in sessions where !alive.contains(id) {
            sessions[id] = nil
            terminal.destroy()
        }
        unseen.formIntersection(alive)
        render()
    }

    private func storeFailed(_ error: Error) {
        // Refreshes repeat; tell once per distinct problem.
        let text = error.localizedDescription
        guard reportedError != text else { return }
        reportedError = text
        show(error)
    }

    // MARK: Rendering

    private func render() {
        if current == nil { selected = ordered.first?.workspace.id }
        var rows: [SidebarRow] = []
        var index = 0
        for p in store.snapshot.projects {
            rows.append(.project(p.slug))
            for ws in p.workspaces {
                index += 1
                let name = ws.dir == "main" ? ws.slug : ws.dir + "/" + ws.slug
                let kinds = ws.agents.isEmpty ? "No agent yet" : ws.agents.map(\.kind).joined(separator: ", ")
                rows.append(
                    .workspace(
                        id: ws.id, name: name, detail: ws.description ?? kinds, status: status(of: ws),
                        index: index))
            }
        }
        sidebar.show(rows, selected: selected)
        renderTabs()
        renderContent()
        let waiting = ordered.filter { status(of: $0.workspace) == .waiting }.count
        NSApp.dockTile.badgeLabel = waiting > 0 ? "\(waiting)" : nil
    }

    private func renderTabs() {
        guard let (project, ws) = current else {
            window?.title = "mustr"
            window?.subtitle = ""
            tabs.isHidden = true
            return
        }
        window?.title = ws.slug
        if window?.subtitle.hasPrefix(project.slug) != true { window?.subtitle = project.slug }
        tabs.isHidden = ws.agents.count < 2
        tabs.segmentCount = ws.agents.count
        for (i, a) in ws.agents.enumerated() {
            tabs.setLabel(a.slug, forSegment: i)
            tabs.setToolTip(a.kind, forSegment: i)
        }
        if let shown = agent(in: ws), let i = ws.agents.firstIndex(of: shown) { tabs.selectedSegment = i }
    }

    private func renderContent() {
        guard let (project, ws) = current else {
            if store.snapshot.projects.isEmpty {
                placeholder.show(
                    "Create your first project", "A project groups workspaces and the repositories they use.",
                    button: "New Project…") { [weak self] in self?.newProject(nil) }
            } else {
                placeholder.show(
                    "No workspaces yet", "Each task gets its own workspace with its own agent.",
                    button: "New Workspace…") { [weak self] in self?.newWorkspace(nil) }
            }
            return put(placeholder)
        }
        guard let agent = agent(in: ws) else {
            placeholder.show("main", ws.description ?? ws.path, button: "Open \(project.defaultAgent)") {
                [weak self] in self?.openAgent(nil)
            }
            return put(placeholder)
        }
        if let terminal = sessions[agent.id] { return put(terminal) }
        if let pid = agent.pid {
            placeholder.show(
                "\(agent.slug) is running in another terminal", "\(agent.kind), pid \(pid)", button: "Stop It"
            ) { [weak self] in self?.close(agent, in: ws, project) }
        } else {
            placeholder.show(agent.slug, ws.description ?? ws.path, button: "Open \(agent.kind)") {
                [weak self] in self?.openAgent(nil)
            }
        }
        put(placeholder)
    }

    private func put(_ view: NSView) {
        guard view.superview !== content.view else { return }
        content.view.subviews.forEach { $0.removeFromSuperview() }
        let area = content.view.safeAreaLayoutGuide
        view.translatesAutoresizingMaskIntoConstraints = false
        content.view.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: area.topAnchor),
            view.bottomAnchor.constraint(equalTo: content.view.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: area.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: content.view.trailingAnchor),
        ])
        window?.makeFirstResponder(view)
    }

    private func select(_ id: String) {
        guard store.snapshot.find(id) != nil else { return }
        selected = id
        UserDefaults.standard.set(id, forKey: "selected")
        window?.subtitle = ""
        render()
        markSeen()
        loadBranch()
    }

    private func markSeen() {
        guard NSApp.isActive, window?.isKeyWindow == true, let ws = current?.workspace else { return }
        notifier.clear(workspace: ws.id)
        if let agent = agent(in: ws), unseen.remove(agent.id) != nil { render() }
    }

    private func loadBranch() {
        guard let (project, ws) = current else { return }
        Mustr.shared.call("workspace", ws.target(in: project.slug), as: WorkspaceDetail.self) {
            [weak self] result in
            guard let self, self.selected == ws.id, case .success(let detail) = result else { return }
            let mounts = detail.sources.map { $0.kind == "worktree" ? "\($0.slug) ⎇ \($0.detail)" : $0.slug }
            self.window?.subtitle = ([project.slug] + mounts).joined(separator: "  ·  ")
        }
    }

    func windowDidBecomeKey(_ notification: Notification) { markSeen() }

    // MARK: Agents

    private func open(_ agent: Agent, in ws: Workspace, _ project: Project, prompt: String = "") {
        guard sessions[agent.id] == nil, agent.pid == nil, let window else { return }
        var env = [
            "MUSTR_APP_LAUNCH": Bundle.main.path(forResource: "launch", ofType: "sh")!,
            "MUSTR_APP_BIN": Mustr.shared.binary,
            "MUSTR_APP_PROJECT": project.slug,
            "MUSTR_APP_WORKSPACE": ws.dir + "/" + ws.slug,
            "MUSTR_APP_AGENT": agent.slug,
            "MUSTR_APP_PROMPT": prompt,
        ]
        if let root = ProcessInfo.processInfo.environment["MUSTR_ROOT"] { env["MUSTR_ROOT"] = root }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let run = TerminalCommand(
            command: "\(shell) -lic 'exec /bin/sh \"$MUSTR_APP_LAUNCH\"'", directory: ws.path,
            environment: env)
        guard let view = TerminalView(frame: content.view.bounds, scale: window.backingScaleFactor, run: run)
        else { return show(MustrError(message: "Could not create a terminal.")) }

        let id = agent.id
        view.onExit = { [weak self] in self?.exited(id) }
        if agent.kind != "claude" {
            // Claude reports through hooks; the others only send notifications.
            view.onNotification = { [weak self] title, body in
                guard let self, let (p, ws) = self.store.snapshot.find(ws.id),
                    let agent = ws.agents.first(where: { $0.id == id }), !self.isOnScreen(agent, in: ws)
                else { return }
                self.unseen.insert(id)
                self.notifier.post(
                    workspace: ws.id, title: p.slug + " / " + ws.slug, body: body.isEmpty ? title : body)
                self.render()
            }
        }
        sessions[id] = view
        render()
    }

    private func exited(_ id: String) {
        guard let terminal = sessions.removeValue(forKey: id) else { return }
        terminal.removeFromSuperview()
        terminal.destroy()
        store.refresh { [weak self] in self?.render() }
    }

    private func close(_ agent: Agent, in ws: Workspace, _ project: Project) {
        if let terminal = sessions.removeValue(forKey: agent.id) {
            terminal.removeFromSuperview()
            terminal.destroy()
        } else if let pid = agent.pid {
            kill(pid, SIGTERM)
        }
        unseen.remove(agent.id)
        store.refresh { [weak self] in self?.render() }
    }

    @objc func openAgent(_ sender: Any?) {
        guard let (project, ws) = current else { return }
        if let agent = agent(in: ws) { return open(agent, in: ws, project) }
        addAgent("main", kind: project.defaultAgent, to: ws, project) { [weak self] in
            if let error = $0 { self?.show(error) }
        }
    }

    private func addAgent(
        _ name: String, kind: String, to ws: Workspace, _ project: Project, done: @escaping (Error?) -> Void
    ) {
        var args = ws.target(in: project.slug)
        args["name"] = name
        args["kind"] = kind
        Mustr.shared.call("add_agent", args, as: Created.self) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error): done(error)
            case .success(let made):
                done(nil)
                self.store.refresh {
                    guard let (p, ws) = self.store.snapshot.find(ws.id),
                        let agent = ws.agents.first(where: { $0.slug == made.slug })
                    else { return }
                    self.shownAgent[ws.id] = agent.id
                    self.open(agent, in: ws, p)
                    self.render()
                }
            }
        }
    }

    @objc func stopAgent(_ sender: Any?) {
        guard let (project, ws) = current, let agent = agent(in: ws) else { return }
        let text: String
        switch agent.activity {
        case _ where agent.pid == nil: return close(agent, in: ws, project)
        case .idle, .done: return close(agent, in: ws, project)
        case .working, .waiting: text = "It is in the middle of a turn. The session is kept."
        case nil: text = "\(agent.kind) does not report whether it is working. The session is kept."
        }
        ask("Stop \(agent.slug)?", text, button: "Stop") {
            [weak self] in self?.close(agent, in: ws, project)
        }
    }

    @objc func newAgent(_ sender: Any?) {
        guard let (project, ws) = current else { return }
        let kind = NSPopUpButton()
        kind.addItems(withTitles: agentKinds)
        prompt("New agent in \(ws.slug)", fields: [("Name", "review", "")], extra: kind, button: "Create") {
            [weak self] values, done in
            self?.addAgent(values[0], kind: kind.titleOfSelectedItem ?? "claude", to: ws, project, done: done)
        }
    }

    @objc func nextAgent(_ sender: Any?) {
        guard let ws = current?.workspace, let agent = agent(in: ws), let i = ws.agents.firstIndex(of: agent)
        else { return }
        shownAgent[ws.id] = ws.agents[(i + 1) % ws.agents.count].id
        render()
        markSeen()
    }

    @objc private func tabPicked() {
        guard let ws = current?.workspace, ws.agents.indices.contains(tabs.selectedSegment) else { return }
        shownAgent[ws.id] = ws.agents[tabs.selectedSegment].id
        render()
        markSeen()
    }

    @objc func removeAgent(_ sender: Any?) {
        guard let (project, ws) = current, let agent = agent(in: ws) else { return }
        ask("Remove \(agent.slug)?", "Its transcript stays with \(agent.kind), but mustr forgets it.", button: "Remove") {
            [weak self] in
            var args = ws.target(in: project.slug)
            args["agent"] = agent.slug
            self?.change("remove_agent", args)
        }
    }

    // MARK: Workspaces

    @objc func newWorkspace(_ sender: Any?) { askNewWorkspace(project: current?.project.slug) }

    private func askNewWorkspace(project: String?) {
        guard !store.snapshot.projects.isEmpty else { return newProject(nil) }
        guard let window, window.attachedSheet == nil else { return }
        sheet = NewWorkspaceSheet(projects: store.snapshot.projects, selected: project) {
            [weak self] answer, done in self?.create(answer, done)
        }
        sheet!.show(on: window)
    }

    private func create(_ answer: NewWorkspaceSheet.Answer, _ done: @escaping (Error?) -> Void) {
        // The sidebar needs a line to tell tasks apart; the task's first one will do.
        let summary = answer.prompt.split(separator: "\n").first.map { String($0.prefix(120)) } ?? ""
        let args: [String: Any] = [
            "project": answer.project, "name": answer.name, "description": summary,
            "worktrees": answer.worktrees, "links": answer.links, "agent": answer.agent,
        ]
        Mustr.shared.call("add_workspace", args, as: Created.self) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error): done(error)
            case .success(let made):
                done(nil)
                self.store.refresh {
                    guard let id = made.id, let (project, ws) = self.store.snapshot.find(id),
                        let agent = self.agent(in: ws)
                    else { return }
                    self.select(id)
                    self.open(agent, in: ws, project, prompt: answer.prompt)
                }
            }
        }
    }

    private func step(_ offset: Int) {
        let all = ordered.map(\.workspace.id)
        guard !all.isEmpty else { return }
        let i = all.firstIndex { $0 == selected } ?? 0
        select(all[(i + offset + all.count) % all.count])
    }

    @objc func nextWorkspace(_ sender: Any?) { step(1) }
    @objc func previousWorkspace(_ sender: Any?) { step(-1) }

    @objc func goToWorkspace(_ sender: NSMenuItem) {
        let all = ordered
        if all.indices.contains(sender.tag - 1) { select(all[sender.tag - 1].workspace.id) }
    }

    /// The next workspace that waits or finished, starting after the current one.
    @objc func nextAttention(_ sender: Any?) {
        let all = ordered.map(\.workspace)
        let start = (all.firstIndex { $0.id == selected } ?? -1) + 1
        let rotated = all[start...] + all[..<start]
        for wanted in [Status.waiting, .finished] {
            guard let ws = rotated.first(where: { $0.id != selected && status(of: $0) == wanted }) else { continue }
            if let agent = ws.agents.first(where: { status(of: $0) == wanted }) { shownAgent[ws.id] = agent.id }
            return select(ws.id)
        }
    }

    @objc func renameWorkspace(_ sender: Any?) {
        guard let (project, ws) = current else { return }
        prompt(
            "Rename workspace", fields: [("Name", "", ws.slug), ("Description", "", ws.description ?? "")],
            button: "Rename"
        ) { [weak self] values, done in
            var args = ws.target(in: project.slug)
            args["name"] = values[0]
            args["description"] = values[1]
            Mustr.shared.call("rename_workspace", args) { error in
                done(error)
                self?.store.refresh()
            }
        }
    }

    @objc func revealWorkspace(_ sender: Any?) {
        guard let ws = current?.workspace else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: ws.path)])
    }

    @objc func copyPath(_ sender: Any?) {
        guard let ws = current?.workspace else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ws.path, forType: .string)
    }

    @objc func togglePin(_ sender: Any?) {
        guard let (project, ws) = current else { return }
        var args = ws.target(in: project.slug)
        args["to"] = ws.dir == "pinned" ? "main" : "pinned"
        change("move_workspace", args)
    }

    @objc func trashWorkspace(_ sender: Any?) {
        guard let (project, ws) = current else { return }
        ask("Move \(ws.slug) to mustr's trash?", "Worktrees and branches are kept until the trash is emptied.", button: "Move to Trash") {
            [weak self] in
            guard let self else { return }
            let id = self.selected
            self.change("trash_workspace", ws.target(in: project.slug)) {
                if self.selected == id { self.render() }
            }
        }
    }

    // MARK: Projects

    @objc func newProject(_ sender: Any?) {
        prompt("New project", fields: [("Name", "webapp", "")], button: "Create") { [weak self] values, done in
            Mustr.shared.call("add_project", ["name": values[0]]) { error in
                done(error)
                self?.store.refresh { self?.render() }
            }
        }
    }

    @objc func addSource(_ sender: Any?) {
        guard let project = current?.project.slug ?? store.snapshot.projects.first?.slug else { return }
        addSource(to: project)
    }

    private func addSource(to project: String) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = "Choose repositories or folders that workspaces of \(project) can use"
        panel.prompt = "Add"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            for url in panel.urls { self?.change("add_source", ["project": project, "path": url.path]) }
        }
    }

    private func contextMenu(for row: SidebarRow) -> [NSMenuItem] {
        func item(_ title: String, _ run: @escaping () -> Void) -> NSMenuItem { ActionItem(title, run) }
        switch row {
        case .project(let slug):
            return [
                item("New Workspace…") { [weak self] in self?.askNewWorkspace(project: slug) },
                item("Add Source Folder…") { [weak self] in self?.addSource(to: slug) },
            ]
        case .workspace(let id, _, _, _, _):
            guard let (_, ws) = store.snapshot.find(id) else { return [] }
            // Every command acts on the selected workspace, so select it first.
            func on(_ title: String, _ action: @escaping (MainWindowController) -> (Any?) -> Void) -> NSMenuItem {
                item(title) { [weak self] in
                    guard let self else { return }
                    self.select(id)
                    action(self)(nil)
                }
            }
            return [
                on("New Agent…", MainWindowController.newAgent),
                .separator(),
                on(ws.dir == "pinned" ? "Unpin" : "Pin", MainWindowController.togglePin),
                on("Rename…", MainWindowController.renameWorkspace),
                on("Show in Finder", MainWindowController.revealWorkspace),
                on("Copy Path", MainWindowController.copyPath),
                .separator(),
                on("Move to Trash…", MainWindowController.trashWorkspace),
            ]
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(openAgent): return currentAgent.map { $0.pid == nil && sessions[$0.id] == nil } ?? (current != nil)
        case #selector(stopAgent): return currentAgent.map { $0.pid != nil || sessions[$0.id] != nil } ?? false
        case #selector(removeAgent): return currentAgent.map { $0.pid == nil } ?? false
        case #selector(nextAgent): return (current?.workspace.agents.count ?? 0) > 1
        case #selector(goToWorkspace): return item.tag <= ordered.count
        case #selector(renameWorkspace), #selector(revealWorkspace), #selector(copyPath),
            #selector(trashWorkspace), #selector(newAgent):
            return current != nil
        case #selector(addSource(_:)): return !store.snapshot.projects.isEmpty
        default: return true
        }
    }

    // MARK: Dialogs

    private func change(_ op: String, _ args: [String: Any], then: (() -> Void)? = nil) {
        Mustr.shared.call(op, args) { [weak self] error in
            if let error { self?.show(error) }
            self?.store.refresh(then: then)
        }
    }

    private func show(_ error: Error) {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = error.localizedDescription
        alert.beginSheetModal(for: window)
    }

    private func ask(_ title: String, _ text: String, button: String, then: @escaping () -> Void) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { then() } }
    }

    /// A small form. `submit` reports an error, or nil when it worked.
    private func prompt(
        _ title: String, fields: [(label: String, placeholder: String, value: String)], extra: NSView? = nil,
        button: String, submit: @escaping ([String], @escaping (Error?) -> Void) -> Void
    ) {
        guard let window, window.attachedSheet == nil else { return }
        let inputs = fields.map { field -> NSTextField in
            let input = NSTextField(string: field.value)
            input.placeholderString = field.placeholder
            input.widthAnchor.constraint(equalToConstant: 220).isActive = true
            return input
        }
        var rows: [[NSView]] = zip(fields, inputs).map { [NSTextField(labelWithString: $0.label), $1] }
        if let extra { rows.append([NSTextField(labelWithString: "Agent"), extra]) }
        let grid = NSGridView(views: rows)
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        grid.frame.size = grid.fittingSize

        let alert = NSAlert()
        alert.messageText = title
        alert.accessoryView = grid
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = inputs.first
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            submit(inputs.map(\.stringValue)) { if let error = $0 { self?.show(error) } }
        }
    }

    // MARK: Toolbar

    private static let tabsItem = NSToolbarItem.Identifier("agents")
    private static let addItem = NSToolbarItem.Identifier("new-agent")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, Self.tabsItem, Self.addItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        switch id {
        case Self.tabsItem:
            item.label = "Agents"
            item.view = tabs
        case Self.addItem:
            item.label = "New Agent"
            item.toolTip = "New agent in this workspace"
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New agent")
            item.target = self
            item.action = #selector(newAgent(_:))
        default: return nil
        }
        return item
    }

    #if DEBUG
        var debugSnapshot: Snapshot { store.snapshot }
        var debugTerminal: TerminalView? { currentAgent.flatMap { sessions[$0.id] } }
        var debugSheet: NewWorkspaceSheet? { sheet }
        func debugStatus() -> String {
            ordered.map { "\($0.workspace.slug)=\(status(of: $0.workspace))" }.joined(separator: " ")
        }
        func debugSelect(_ slug: String) {
            if let ws = ordered.first(where: { $0.workspace.slug == slug }) { select(ws.workspace.id) }
        }
    #endif
}

/// A menu item that runs a closure.
private final class ActionItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }
    @objc private func fire() { run() }
}

/// Shown where a terminal would be, with the one thing to do next.
private final class Placeholder: NSView {
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton(title: "", target: nil, action: nil)
    private var action: (() -> Void)?

    init() {
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .center
        detail.isSelectable = false
        detail.preferredMaxLayoutWidth = 420
        button.controlSize = .large
        button.target = self
        button.action = #selector(tapped)
        let stack = NSStackView(views: [title, detail, button])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.setCustomSpacing(18, after: detail)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ title: String, _ detail: String, button: String, action: @escaping () -> Void) {
        self.title.stringValue = title
        self.detail.stringValue = detail
        self.button.title = button
        self.action = action
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\r" { tapped() } else { super.keyDown(with: event) }
    }

    @objc private func tapped() { action?() }
}
