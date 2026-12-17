import AppKit

/// The window: workspaces on the left, the selected one's agent on the right.
final class MainWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    let split = NSSplitViewController()

    private let store = SnapshotStore()
    private let sidebar = Sidebar()
    private let content = NSViewController()
    private let header = Header()
    /// Below the header: a terminal, the placeholder, or nothing.
    private let stage = NSView()
    private let placeholder = Placeholder()
    private let notifier = Notifier()
    private var collapse: NSKeyValueObservation?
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
    /// Projects whose workspaces are hidden in the sidebar, by slug.
    private var folded = Set(UserDefaults.standard.stringArray(forKey: "folded") ?? []) {
        didSet { UserDefaults.standard.set(folded.sorted(), forKey: "folded") }
    }
    /// The agent shown in each workspace, by workspace id. Defaults to the first.
    private var shownAgent: [String: String] = [:]
    /// Agents that finished while nobody was looking.
    private var unseen: Set<String> = []
    /// What agents said they do through their terminals, those that do.
    private var told: [String: Activity] = [:]
    /// Agents that ended here, so going back to them does not start them again.
    private var ended: Set<String> = []
    /// Agents whose start requests are being taken.
    private var starting: Set<String> = []
    /// Waits for the user to settle on a workspace before starting its agent.
    private var opening: DispatchWorkItem?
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
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.minSize = NSSize(width: 640, height: 400)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self

        content.view = NSView()
        for v in [header, stage] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.view.addSubview(v)
            v.leadingAnchor.constraint(equalTo: content.view.leadingAnchor).isActive = true
            v.trailingAnchor.constraint(equalTo: content.view.trailingAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.view.topAnchor),
            stage.topAnchor.constraint(equalTo: header.bottomAnchor),
            stage.bottomAnchor.constraint(equalTo: content.view.bottomAnchor),
        ])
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

        let toggle = NSButton(
            image: NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: "Toggle sidebar")!,
            target: split, action: #selector(NSSplitViewController.toggleSidebar(_:)))
        toggle.isBordered = false
        toggle.contentTintColor = .secondaryLabelColor
        toggle.toolTip = "Toggle sidebar"
        toggle.refusesFirstResponder = true
        toggle.frame = NSRect(x: 0, y: 0, width: 36, height: Header.titleHeight)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = toggle
        accessory.layoutAttribute = .left
        window.addTitlebarAccessoryViewController(accessory)
        collapse = side.observe(\.isCollapsed, options: .initial) { [weak self] _, _ in self?.makeRoomForButtons() }

        header.tabs.onSelect = { [weak self] in self?.showAgent($0) }
        header.tabs.onAdd = { [weak self] in self?.quickAgent($0) }
        header.tabs.onArrange = { [weak self] in self?.arrangeAgents($0) }
        header.tabs.onRename = { [weak self] in self?.rename(agent: $0, to: $1) }
        header.tabs.menuFor = { [weak self] in self?.tabMenu(for: $0) ?? [] }

        sidebar.onSelect = { [weak self] in self?.select($0) }
        sidebar.onNewWorkspace = { [weak self] in self?.askNewWorkspace(project: $0) }
        sidebar.onFold = { [weak self] in self?.fold($0) }
        sidebar.onRename = { [weak self] in self?.rename($0, to: $1) }
        NameEditor.onClose = { [weak self] in
            guard let self, let window = self.window, window.attachedSheet == nil else { return }
            window.makeFirstResponder(self.stage.subviews.first)
        }
        sidebar.onArrange = { [weak self] in self?.arrange($0) }
        sidebar.menuFor = { [weak self] in self?.contextMenu(for: $0) ?? [] }
        notifier.onOpen = { [weak self] id in
            self?.showWindow(nil)
            self?.select(id)
        }
        store.onChange = { [weak self] in self?.changed(from: $0, to: $1) }
        store.onError = { [weak self] in self?.storeFailed($0) }
        applyTheme()
        NotificationCenter.default.addObserver(
            self, selector: #selector(applyTheme), name: Settings.themeChanged, object: nil)
    }

    @objc private func applyTheme() {
        let theme = Settings.theme
        window?.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        window?.backgroundColor = NSColor(theme.background)
        sidebar.themeChanged()
        header.needsDisplay = true
        renderHeader()
    }

    private func makeRoomForButtons() {
        let hidden = split.splitViewItems.first?.isCollapsed == true
        let full = window?.styleMask.contains(.fullScreen) == true
        header.leadingInset = hidden && !full ? 108 : 0
    }

    func windowDidEnterFullScreen(_ notification: Notification) { makeRoomForButtons() }
    func windowDidExitFullScreen(_ notification: Notification) { makeRoomForButtons() }

    required init?(coder: NSCoder) { fatalError("not used") }

    func start() {
        selected = UserDefaults.standard.string(forKey: "selected")
        showWindow(nil)
        store.start { [weak self] in self?.openShown() }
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

    /// Those the sidebar has a row for.
    private var visible: [(project: Project, workspace: Workspace)] {
        ordered.filter { !isFolded($0.project) }
    }

    /// A project without a header has nothing to unfold it with.
    private func isFolded(_ project: Project) -> Bool { project.only == nil && folded.contains(project.slug) }

    private func fold(_ project: String) {
        if folded.remove(project) == nil { folded.insert(project) }
        render()
    }

    private func isOnScreen(_ agent: Agent, in ws: Workspace) -> Bool {
        NSApp.isActive && window?.isKeyWindow == true && selected == ws.id && self.agent(in: ws)?.id == agent.id
    }

    private func changed(from old: Snapshot, to new: Snapshot) {
        reportedError = nil
        let shown = selected.flatMap { old.find($0) }.flatMap { agent(in: $0.1)?.id }
        var before: [String: Agent] = [:]
        for ws in old.projects.flatMap(\.workspaces) { for a in ws.agents { before[a.id] = a } }

        for (project, ws) in ordered {
            for agent in ws.agents {
                guard let was = before[agent.id] else { continue }
                if agent.activity != was.activity, !isOnScreen(agent, in: ws) {
                    let place = project.path(to: ws).joined(separator: " / ")
                    switch agent.activity {
                    case .waiting: notifier.post(workspace: ws.id, title: place, body: "Waiting for you")
                    case .done where was.activity == .working || was.activity == .waiting:
                        unseen.insert(agent.id)
                        notifier.post(workspace: ws.id, title: place, body: "Finished")
                    default: break
                    }
                }
                if agent.activity == .working { unseen.remove(agent.id) }
                // Cursor asks for attention only if it knows that nobody looks.
                if agent.kind == "cursor", agent.activity == .working, was.activity != .working {
                    sessions[agent.id]?.reportAbsence()
                }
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
        for (project, ws) in ordered {
            for agent in ws.agents where agent.startRequested { startRequested(agent, in: ws, project) }
        }
        // The agent on screen was removed and another one took its place.
        if currentAgent?.id != shown { openShown() }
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
            let hidden = isFolded(p)
            if p.only == nil {
                let agents = hidden ? p.workspaces.flatMap(\.agents).map(status(of:)) : []
                rows.append(.project(slug: p.slug, name: p.name, folded: hidden, states: agents.filter { $0.label != nil }))
            }
            for ws in p.workspaces where !hidden {
                index += 1
                rows.append(
                    .workspace(
                        id: ws.id, name: p.path(to: ws).last!, about: ws.description,
                        states: ws.agents.map(status(of:)).filter { $0.label != nil },
                        index: index, only: p.only != nil))
            }
        }
        sidebar.show(rows, selected: selected)
        renderHeader()
        renderContent()
        let waiting = ordered.filter { status(of: $0.workspace).needsUser }.count
        NSApp.dockTile.badgeLabel = waiting > 0 ? "\(waiting)" : nil
    }

    private func renderHeader() {
        guard let (project, ws) = current else {
            window?.title = "mustr"
            header.show(path: ["mustr"], kind: nil)
            header.tabs.isHidden = true
            return
        }
        let shown = agent(in: ws)
        window?.title = project.path(to: ws).last!
        header.show(path: project.path(to: ws) + (shown.map { [$0.slug] } ?? []), kind: shown?.kind)
        header.tabs.isHidden = false
        header.tabs.show(
            ws.agents.map { Tab(id: $0.id, name: $0.slug, kind: $0.kind, status: status(of: $0)) },
            selected: shown?.id)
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
        // It is about to start: a button would only flash by.
        if opensByItself(agent) { return stage.subviews.forEach { $0.removeFromSuperview() } }
        if let pid = agent.pid {
            placeholder.show(
                "\(agent.slug) is running in another terminal", "\(agent.kind), pid \(pid)", button: "Close It"
            ) { [weak self] in self?.close(agent, in: ws, project) }
        } else {
            placeholder.show(agent.slug, ws.description ?? ws.path, button: "Open \(agent.kind)") {
                [weak self] in self?.openAgent(nil)
            }
        }
        put(placeholder)
    }

    private func put(_ view: NSView) {
        guard view.superview !== stage else { return }
        stage.subviews.forEach { $0.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: stage.topAnchor),
            view.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
        ])
        // A name being typed keeps the keyboard until it is done.
        if NameEditor.current == nil { window?.makeFirstResponder(view) }
    }

    private func select(_ id: String) {
        guard let (project, _) = store.snapshot.find(id) else { return }
        selected = id
        if isFolded(project) { folded.remove(project.slug) }
        UserDefaults.standard.set(id, forKey: "selected")
        header.show(branch: "")
        render()
        markSeen()
        loadBranch()
        openShown()
    }

    private func showAgent(_ id: String) {
        guard let ws = current?.workspace else { return }
        shownAgent[ws.id] = id
        render()
        markSeen()
        openShown()
    }

    private func opensByItself(_ agent: Agent) -> Bool {
        // A requested one starts with its prompt, so not from here.
        Settings.opensAgents && !agent.startRequested && agent.pid == nil && sessions[agent.id] == nil && !ended.contains(agent.id)
    }

    /// Starts the agent on screen, if it should start by itself. Passing through
    /// workspaces on the way to another one starts nothing.
    private func openShown() {
        opening?.cancel()
        guard let agent = currentAgent, opensByItself(agent) else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, let (project, ws) = self.current, let shown = self.currentAgent,
                shown.id == agent.id, self.opensByItself(shown)
            else { return }
            self.open(shown, in: ws, project)
        }
        opening = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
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
            self.header.show(branch: mounts.joined(separator: "  ·  "))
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
            "MUSTR_APP_WORKSPACE": ws.slug,
            "MUSTR_APP_AGENT": agent.id,
            "MUSTR_APP_PROMPT": prompt,
        ]
        if let root = ProcessInfo.processInfo.environment["MUSTR_ROOT"] { env["MUSTR_ROOT"] = root }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let run = TerminalCommand(
            command: "\(shell) -lic 'exec /bin/sh \"$MUSTR_APP_LAUNCH\"'", directory: ws.path,
            environment: env)
        guard let view = TerminalView(frame: stage.bounds, scale: window.backingScaleFactor, run: run)
        else { return show(MustrError(message: "Could not create a terminal.")) }

        let id = agent.id
        view.onExit = { [weak self] in self?.exited(id) }
        if agent.kind == "codex" { view.onTitle = { [weak self] in self?.codexTitle($0, agent: id, in: ws.id) } }
        if agent.kind != "claude" {
            // For those that report nothing else.
            view.onNotification = { [weak self] title, body in
                guard let self, self.told[id] == nil, let (p, ws) = self.store.snapshot.find(ws.id),
                    let agent = ws.agents.first(where: { $0.id == id }), !self.isOnScreen(agent, in: ws)
                else { return }
                // Cursor's hooks tell the rest, but not that it asks for something.
                if agent.kind == "cursor", agent.activity != nil {
                    if body != "Cursor is waiting for you" { self.mark(.waiting, agent: id, in: ws.id) }
                    return
                }
                self.unseen.insert(id)
                self.notifier.post(
                    workspace: ws.id, title: p.path(to: ws).joined(separator: " / "),
                    body: body.isEmpty ? title : body)
                self.render()
            }
        }
        ended.remove(id)
        told[id] = nil
        sessions[id] = view
        render()
    }

    /// Titles change with every turn of the spinner, so most say nothing new.
    private func codexTitle(_ title: String, agent id: String, in workspace: String) {
        var now = Activity(codexTitle: title)
        // Before its first turn there is nothing to tell.
        if now == .idle { now = told[id] == nil ? .idle : .done }
        guard now != .idle, told[id] != now else { return }
        told[id] = now
        mark(now, agent: id, in: workspace)
    }

    private func mark(_ activity: Activity, agent id: String, in workspace: String) {
        guard let (project, ws) = store.snapshot.find(workspace) else { return }
        var args = ws.target(in: project.slug)
        args["agent"] = id
        args["activity"] = activity.rawValue
        // Only a dot is at stake, and the next change tries again.
        Mustr.shared.call("mark_agent", args) { [weak self] _ in self?.store.refresh() }
    }

    /// Opens an agent that `mustr agent open --gui` asked for, without leaving the
    /// one on screen.
    private func startRequested(_ agent: Agent, in ws: Workspace, _ project: Project) {
        guard starting.insert(agent.id).inserted else { return }
        var args = ws.target(in: project.slug)
        args["agent"] = agent.id
        Mustr.shared.call("take_start", args, as: StartRequest.self) { [weak self] result in
            guard let self else { return }
            self.starting.remove(agent.id)
            switch result {
            case .failure(let error): self.show(error)
            case .success(let request):
                guard request.taken, let (project, ws) = self.store.snapshot.find(ws.id),
                    let now = ws.agents.first(where: { $0.id == agent.id })
                else { return }
                // What a failed start left on screen gives way.
                if now.pid == nil, self.sessions[now.id] != nil { self.close(now, in: ws, project) }
                self.open(now, in: ws, project, prompt: request.prompt)
            }
        }
    }

    private func exited(_ id: String) {
        guard let terminal = sessions.removeValue(forKey: id) else { return }
        ended.insert(id)
        terminal.removeFromSuperview()
        terminal.destroy()
        store.refresh { [weak self] in self?.render() }
    }

    private func close(_ agent: Agent, in ws: Workspace, _ project: Project) {
        ended.insert(agent.id)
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
        _ name: String, kind: String, to ws: Workspace, _ project: Project, naming: Bool = false,
        done: @escaping (Error?) -> Void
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
                    if naming, self.selected == ws.id { self.header.tabs.rename(agent.id) }
                }
            }
        }
    }

    @objc func closeAgent(_ sender: Any?) {
        // ⌘W in another window, such as Settings, is about that window.
        if let key = NSApp.keyWindow, key !== window {
            if key.sheetParent == nil { key.performClose(sender) }
            return
        }
        if let (project, ws) = current, let agent = agent(in: ws) { askToClose(agent, in: ws, project) }
    }

    /// Stops the agent and keeps its tab.
    private func askToClose(_ agent: Agent, in ws: Workspace, _ project: Project) {
        let text: String
        switch agent.activity {
        case _ where agent.pid == nil: return close(agent, in: ws, project)
        case .idle, .done: return close(agent, in: ws, project)
        case .working, .waiting: text = "It is in the middle of a turn. The session is kept."
        case nil: text = "\(agent.kind) does not report whether it is working. The session is kept."
        }
        ask("Close \(agent.slug)?", text, button: "Close") {
            [weak self] in self?.close(agent, in: ws, project)
        }
    }

    @objc func newAgent(_ sender: Any?) {
        guard let (project, ws) = current else { return }
        let kind = NSPopUpButton()
        kind.addItems(withTitles: agentKinds)
        prompt("New agent in \(project.path(to: ws).last!)", fields: [("Name", "review", "")], extra: kind, button: "Create") {
            [weak self] values, done in
            self?.addAgent(values[0], kind: kind.titleOfSelectedItem ?? "claude", to: ws, project, done: done)
        }
    }

    @objc func nextAgent(_ sender: Any?) {
        guard let ws = current?.workspace, let agent = agent(in: ws), let i = ws.agents.firstIndex(of: agent)
        else { return }
        showAgent(ws.agents[(i + 1) % ws.agents.count].id)
    }

    /// The buttons next to the tabs: mustr picks a free name, and the user may type
    /// another one while the agent starts.
    private func quickAgent(_ kind: String) {
        guard let (project, ws) = current else { return }
        addAgent("", kind: kind, to: ws, project, naming: true) { [weak self] in
            if let error = $0 { self?.show(error) }
        }
    }

    private func arrangeAgents(_ ids: [String]) {
        guard let (project, ws) = current else { return }
        var args = ws.target(in: project.slug)
        args["agents"] = ids.compactMap { id in ws.agents.first { $0.id == id }?.slug }
        saveOrder("reorder_agents", args)
    }

    /// Saves the order the user sees already.
    private func saveOrder(_ op: String, _ args: [String: Any]) {
        Mustr.shared.call(op, args) { [weak self] error in
            // Nothing changed on disk then, so put everything back.
            if let error {
                self?.show(error)
                self?.render()
            }
            self?.store.refresh()
        }
    }

    @objc func renameAgent(_ sender: Any?) {
        if let agent = currentAgent { header.tabs.rename(agent.id) }
    }

    private func rename(agent id: String, to name: String) {
        guard let (project, ws) = current, let agent = ws.agents.first(where: { $0.id == id }) else { return }
        var args = ws.target(in: project.slug)
        args["agent"] = agent.slug
        args["name"] = name
        change("rename_agent", args)
    }

    private func tabMenu(for id: String) -> [NSMenuItem] {
        guard let (project, ws) = current, let agent = ws.agents.first(where: { $0.id == id }) else { return [] }
        func copy(_ text: String) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        let session = ActionItem("Copy \(agent.kind.capitalized) Session ID") { copy(agent.sessionId ?? "") }
        session.isEnabled = agent.sessionId != nil
        return [
            ActionItem("Rename") { [weak self] in self?.header.tabs.rename(id) },
            ActionItem("Remove Agent") { [weak self] in self?.askToRemove(agent, in: ws, project) },
            .separator(),
            ActionItem("Copy Agent ID") { copy(agent.id) },
            session,
        ]
    }

    @objc func removeAgent(_ sender: Any?) {
        if let (project, ws) = current, let agent = agent(in: ws) { askToRemove(agent, in: ws, project) }
    }

    /// Takes the agent out of the workspace, its tab included.
    private func askToRemove(_ agent: Agent, in ws: Workspace, _ project: Project) {
        // Without a session there is nothing to lose, so no question either. Codex
        // names its sessions itself, and mustr may not know the name yet.
        if agent.pid == nil, agent.sessionId == nil, agent.kind != "codex" {
            return remove(agent, in: ws, project)
        }
        let state = agent.pid == nil ? "" : "It is running and will be stopped. "
        ask(
            "Remove \(agent.slug) from \(project.path(to: ws).last!)?",
            state + "Its transcript stays with \(agent.kind), but mustr forgets it.", button: "Remove"
        ) { [weak self] in self?.remove(agent, in: ws, project) }
    }

    private func remove(_ agent: Agent, in ws: Workspace, _ project: Project) {
        // The terminal first, or it would show the agent dying.
        if sessions[agent.id] != nil { close(agent, in: ws, project) }
        var args = ws.target(in: project.slug)
        args["agent"] = agent.slug
        change("remove_agent", args)
    }

    // MARK: Workspaces

    @objc func newWorkspace(_ sender: Any?) { askNewWorkspace(project: current?.project.slug) }

    private func askNewWorkspace(project: String?) {
        guard !store.snapshot.projects.isEmpty else { return newProject(nil) }
        let open = store.snapshot.projects.filter(\.takesWorkspaces)
        guard !open.isEmpty, let window, window.attachedSheet == nil else { return }
        sheet = NewWorkspaceSheet(projects: open, selected: open.first { $0.slug == project }?.slug) {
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
        let all = visible.map(\.workspace.id)
        guard !all.isEmpty else { return }
        let i = all.firstIndex { $0 == selected } ?? 0
        select(all[(i + offset + all.count) % all.count])
    }

    @objc func nextWorkspace(_ sender: Any?) { step(1) }
    @objc func previousWorkspace(_ sender: Any?) { step(-1) }

    @objc func goToWorkspace(_ sender: NSMenuItem) {
        let all = visible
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

    /// Lets the user change the workspace's name in the sidebar, or the project's if
    /// the workspace is shown as that.
    @objc func renameWorkspace(_ sender: Any?) {
        guard let (project, ws) = current else { return }
        split.splitViewItems[0].isCollapsed = false
        if folded.contains(project.slug) { fold(project.slug) }
        window?.layoutIfNeeded()
        sidebar.rename(ws.id)
    }

    private func rename(_ row: SidebarRow, to name: String) {
        if case .project(let slug, _, _, _) = row {
            return change("rename_project", ["project": slug, "name": name])
        }
        guard let (project, ws) = store.snapshot.find(row.id) else { return }
        if project.only != nil { return change("rename_project", ["project": project.slug, "name": name]) }
        var args = ws.target(in: project.slug)
        args["name"] = name
        change("rename_workspace", args)
    }

    @objc func describeWorkspace(_ sender: Any?) {
        guard let (project, ws) = current else { return }
        prompt(
            "Describe \(project.path(to: ws).last!)", fields: [("Description", "", ws.description ?? "")],
            button: "Save"
        ) { [weak self] values, done in
            var args = ws.target(in: project.slug)
            args["description"] = values[0]
            Mustr.shared.call("describe_workspace", args) { error in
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

    @objc func trashWorkspace(_ sender: Any?) {
        guard let (project, ws) = current else { return }
        ask("Move \(ws.name) to mustr's trash?", "Worktrees and branches are kept until the trash is emptied.", button: "Move to Trash") {
            [weak self] in
            guard let self else { return }
            let id = self.selected
            self.change("trash_workspace", ws.target(in: project.slug)) {
                if self.selected == id { self.render() }
            }
        }
    }

    // MARK: Projects

    /// Saves the new order of rows that changed places in the sidebar: projects, or
    /// the workspaces of one.
    private func arrange(_ rows: [SidebarRow]) {
        let found = rows.compactMap { store.snapshot.find($0.id) }
        if let project = found.first?.0, rows.allSatisfy({ !$0.isProject }) {
            let slugs = found.map(\.1.slug)
            return saveOrder("reorder_workspaces", ["project": project.slug, "workspaces": slugs])
        }
        let slugs = rows.compactMap { row -> String? in
            if case .project(let slug, _, _, _) = row { return slug }
            return store.snapshot.find(row.id)?.0.slug
        }
        saveOrder("reorder_projects", ["projects": slugs])
    }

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

    /// Switches single workspace mode, if the project has exactly one to keep.
    private func singleItem(_ project: Project) -> NSMenuItem {
        let item = ActionItem("Single Workspace") { [weak self] in
            self?.change("set_single_workspace", ["project": project.slug, "on": !project.singleWorkspace])
        }
        item.state = project.singleWorkspace ? .on : .off
        item.isEnabled = project.singleWorkspace || project.workspaces.count == 1
        item.toolTip = item.isEnabled
            ? "Keep all work in one workspace and show it as the project"
            : "Only for a project with exactly one workspace"
        return item
    }

    private func contextMenu(for row: SidebarRow) -> [NSMenuItem] {
        func item(_ title: String, _ run: @escaping () -> Void) -> NSMenuItem { ActionItem(title, run) }
        switch row {
        case .project(let slug, _, _, _):
            guard let project = store.snapshot.projects.first(where: { $0.slug == slug }) else { return [] }
            return [
                item("New Workspace…") { [weak self] in self?.askNewWorkspace(project: slug) },
                item("Add Source Folder…") { [weak self] in self?.addSource(to: slug) },
                .separator(),
                item("Rename") { [weak self] in self?.sidebar.rename(row.id) },
                singleItem(project),
            ]
        case .gap: return []
        case .workspace(let id, _, _, _, _, _):
            guard let (project, ws) = store.snapshot.find(id) else { return [] }
            // Every command acts on the selected workspace, so select it first.
            func on(_ title: String, _ action: @escaping (MainWindowController) -> (Any?) -> Void) -> NSMenuItem {
                item(title) { [weak self] in
                    guard let self else { return }
                    self.select(id)
                    action(self)(nil)
                }
            }
            if project.only != nil {
                return [
                    on("New Agent…", MainWindowController.newAgent),
                    item("Add Source Folder…") { [weak self] in self?.addSource(to: project.slug) },
                    .separator(),
                    item("Rename") { [weak self] in self?.sidebar.rename(id) },
                    on("Edit Description…", MainWindowController.describeWorkspace),
                    on("Show in Finder", MainWindowController.revealWorkspace),
                    on("Copy Path", MainWindowController.copyPath),
                    .separator(),
                    singleItem(project),
                ]
            }
            return [
                on("New Agent…", MainWindowController.newAgent),
                .separator(),
                item("Rename") { [weak self] in self?.sidebar.rename(id) },
                on("Edit Description…", MainWindowController.describeWorkspace),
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
        case #selector(closeAgent) where NSApp.keyWindow !== window: return true
        case #selector(closeAgent): return currentAgent.map { $0.pid != nil || sessions[$0.id] != nil } ?? false
        case #selector(removeAgent), #selector(renameAgent): return currentAgent != nil
        case #selector(nextAgent): return (current?.workspace.agents.count ?? 0) > 1
        case #selector(goToWorkspace): return item.tag <= visible.count
        case #selector(renameWorkspace), #selector(describeWorkspace), #selector(revealWorkspace), #selector(copyPath),
            #selector(newAgent):
            return current != nil
        // Shown as the project, it would look as if the project itself went.
        case #selector(trashWorkspace): return current.map { $0.project.only == nil } ?? false
        case #selector(newWorkspace):
            return store.snapshot.projects.isEmpty || store.snapshot.projects.contains(where: \.takesWorkspaces)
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

    #if DEBUG
        var debugSnapshot: Snapshot { store.snapshot }
        var debugTerminal: TerminalView? { currentAgent.flatMap { sessions[$0.id] } }
        var debugSheet: NewWorkspaceSheet? { sheet }
        var debugHeader: Header { header }
        func debugTabMenu(_ slug: String) -> [NSMenuItem] {
            current?.workspace.agents.first { $0.slug == slug }.map { tabMenu(for: $0.id) } ?? []
        }
        var debugRows: [SidebarRow] { sidebar.debugRows }
        var debugSidebar: Sidebar { sidebar }
        func debugRowMenu(_ row: SidebarRow) -> [NSMenuItem] { contextMenu(for: row) }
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
