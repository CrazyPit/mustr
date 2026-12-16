import AppKit

let agentKinds = ["claude", "codex", "cursor"]

/// Asks for everything a new task needs: name, sources, agent and first prompt.
final class NewWorkspaceSheet: NSObject, NSTextFieldDelegate {
    struct Answer {
        let project: String
        let name: String
        let prompt: String
        let worktrees: [String]
        let links: [String]
        let agent: String
    }

    private let panel = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 520, height: 380), styleMask: [.titled], backing: .buffered,
        defer: true)
    private let projects: [Project]
    private let project = NSPopUpButton()
    private let name = NSTextField()
    private let prompt = NSTextView()
    private let agent = NSPopUpButton()
    private let sources = NSStackView()
    private let error = NSTextField(wrappingLabelWithString: "")
    private let create = NSButton(title: "Create", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private var boxes: [(source: Source, box: NSButton)] = []
    /// Creates the workspace and reports back; the sheet stays open on failure.
    private let submit: (Answer, @escaping (Error?) -> Void) -> Void

    init(projects: [Project], selected: String?, submit: @escaping (Answer, @escaping (Error?) -> Void) -> Void) {
        self.projects = projects
        self.submit = submit
        super.init()
        build()
        // Not by title: two projects may show the same name.
        projects.forEach { project.menu!.addItem(NSMenuItem(title: $0.name, action: nil, keyEquivalent: "")) }
        project.selectItem(at: projects.firstIndex { $0.slug == selected } ?? 0)
        agent.addItems(withTitles: agentKinds)
        projectChanged()
        validate()
    }

    func show(on window: NSWindow) {
        window.beginSheet(panel)
        panel.makeFirstResponder(name)
    }

    private func build() {
        let scroll = NSScrollView()
        scroll.documentView = prompt
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        prompt.font = .systemFont(ofSize: 13)
        prompt.isRichText = false
        prompt.allowsUndo = true
        prompt.textContainerInset = NSSize(width: 2, height: 5)
        prompt.autoresizingMask = [.width]
        prompt.isAutomaticQuoteSubstitutionEnabled = false
        prompt.isAutomaticDashSubstitutionEnabled = false
        scroll.heightAnchor.constraint(equalToConstant: 110).isActive = true
        name.placeholderString = "Fix login redirect"
        name.delegate = self
        sources.orientation = .vertical
        sources.alignment = .leading
        sources.spacing = 6
        error.textColor = .systemRed
        error.isHidden = true
        project.target = self
        project.action = #selector(projectChanged)

        let label = { (s: String) in NSTextField(labelWithString: s) }
        let grid = NSGridView(views: [
            [label("Project"), project],
            [label("Name"), name],
            [label("Task"), scroll],
            [label("Worktrees"), sources],
            [label("Agent"), agent],
            [NSGridCell.emptyContentView, error],
        ])
        grid.rowSpacing = 12
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.row(at: 2).rowAlignment = .none
        grid.row(at: 2).yPlacement = .top

        create.keyEquivalent = "\r"
        create.target = self
        create.action = #selector(createTapped)
        cancel.keyEquivalent = "\u{1b}"
        cancel.target = self
        cancel.action = #selector(close)
        let buttons = NSStackView(views: [cancel, create])
        let content = panel.contentView!
        for v in [grid, buttons] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: 520),
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            name.widthAnchor.constraint(greaterThanOrEqualToConstant: 380),
            buttons.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 18),
            buttons.trailingAnchor.constraint(equalTo: grid.trailingAnchor),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
        ])
    }

    private var current: Project { projects[max(0, project.indexOfSelectedItem)] }
    private var rememberKey: String { "worktrees." + current.slug }

    @objc private func projectChanged() {
        agent.selectItem(withTitle: current.defaultAgent)
        show(sources: [], note: "Loading…")
        let slug = current.slug
        Mustr.shared.call("sources", ["project": slug], as: [Source].self) { [weak self] result in
            guard let self, self.current.slug == slug else { return }
            switch result {
            case .success(let found):
                self.show(sources: found, note: found.isEmpty ? "No sources yet. Add one with ⇧⌘O." : nil)
            case .failure(let e): self.show(sources: [], note: e.localizedDescription)
            }
        }
    }

    private func show(sources found: [Source], note: String?) {
        sources.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let remembered = UserDefaults.standard.stringArray(forKey: rememberKey)
        boxes = found.map { source in
            let title = source.git ? source.slug : source.slug + "  (linked folder)"
            let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            box.toolTip = source.path
            box.state = remembered?.contains(source.slug) ?? (found.count == 1) ? .on : .off
            sources.addArrangedSubview(box)
            return (source, box)
        }
        if let note {
            let label = NSTextField(labelWithString: note)
            label.textColor = .secondaryLabelColor
            sources.addArrangedSubview(label)
        }
    }

    func controlTextDidChange(_ notification: Notification) { validate() }

    private func validate() {
        create.isEnabled = name.stringValue.contains { $0.isLetter || $0.isNumber }
    }

    @objc private func createTapped() {
        let chosen = boxes.filter { $0.box.state == .on }.map(\.source)
        if !boxes.isEmpty { UserDefaults.standard.set(chosen.map(\.slug), forKey: rememberKey) }
        let answer = Answer(
            project: current.slug, name: name.stringValue,
            prompt: prompt.string.trimmingCharacters(in: .whitespacesAndNewlines),
            worktrees: chosen.filter(\.git).map(\.slug), links: chosen.filter { !$0.git }.map(\.slug),
            agent: agent.titleOfSelectedItem ?? current.defaultAgent)
        create.isEnabled = false
        create.title = "Creating…"
        error.isHidden = true
        submit(answer) { [weak self] failure in
            guard let self else { return }
            guard let failure else { return self.close() }
            self.create.title = "Create"
            self.error.stringValue = failure.localizedDescription
            self.error.isHidden = false
            self.validate()
        }
    }

    @objc private func close() { panel.sheetParent?.endSheet(panel) }

    #if DEBUG
        func fill(name: String, prompt: String) {
            self.name.stringValue = name
            self.prompt.string = prompt
            validate()
        }
        func press() { create.performClick(nil) }
    #endif
}
