import AppKit

/// What a workspace's dot shows, most urgent first.
enum Status: Int, Comparable {
    case waiting, finished, working, open, stopped

    static func < (a: Status, b: Status) -> Bool { a.rawValue < b.rawValue }

    var color: NSColor? {
        switch self {
        case .waiting: return .systemOrange
        case .finished: return .systemGreen
        case .working: return .systemBlue
        case .open: return .secondaryLabelColor
        case .stopped: return nil
        }
    }

    var label: String? {
        switch self {
        case .waiting: return "Waiting for you"
        case .finished: return "Finished"
        case .working: return "Working…"
        case .open, .stopped: return nil
        }
    }
}

enum SidebarRow: Equatable {
    case project(String)
    case workspace(id: String, name: String, detail: String, status: Status, index: Int)

    var id: String {
        switch self {
        case .project(let slug): return "project/" + slug
        case .workspace(let id, _, _, _, _): return id
        }
    }
}

/// The list of projects and workspaces. A plain table over value rows: a status
/// change redraws one row and lays out nothing else.
final class Sidebar: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    var onSelect: ((String) -> Void)?
    var onNewWorkspace: ((_ project: String) -> Void)?
    /// Fills the context menu for a row id.
    var menuFor: ((SidebarRow) -> [NSMenuItem])?

    private let table = NSTableView()
    private var rows: [SidebarRow] = []
    private var updating = false

    override func loadView() {
        table.style = .sourceList
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowSizeStyle = .custom
        table.selectionHighlightStyle = .none  // SelectionRow draws it
        table.intercellSpacing = NSSize(width: 0, height: 1)
        table.allowsEmptySelection = true
        table.addTableColumn(NSTableColumn(identifier: .init("row")))
        table.dataSource = self
        table.delegate = self
        table.refusesFirstResponder = true  // typing always belongs to the terminal
        table.menu = NSMenu()
        table.menu!.delegate = self
        table.menu!.autoenablesItems = false

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        view = ChromeView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    func themeChanged() {
        view.needsDisplay = true
        table.enumerateAvailableRowViews { row, _ in row.needsDisplay = true }
    }

    func show(_ new: [SidebarRow], selected: String?) {
        updating = true
        defer { updating = false }
        if new.map(\.id) == rows.map(\.id) {
            let changed = IndexSet(new.indices.filter { new[$0] != rows[$0] })
            rows = new
            if !changed.isEmpty { table.reloadData(forRowIndexes: changed, columnIndexes: [0]) }
        } else {
            rows = new
            table.reloadData()
        }
        let index = rows.firstIndex { $0.id == selected }
        if let index, table.selectedRow != index {
            table.selectRowIndexes([index], byExtendingSelection: false)
            table.scrollRowToVisible(index)
        } else if index == nil {
            table.deselectAll(nil)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ t: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { SelectionRow() }

    func tableView(_ t: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .project = rows[row] { return 30 }
        return 42
    }

    func tableView(_ t: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .workspace = rows[row] { return true }
        return false
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updating, rows.indices.contains(table.selectedRow) else { return }
        onSelect?(rows[table.selectedRow].id)
    }

    func tableView(_ t: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        func cell<T: NSView>(_ type: T.Type) -> T {
            let id = NSUserInterfaceItemIdentifier(String(describing: type))
            if let old = t.makeView(withIdentifier: id, owner: nil) as? T { return old }
            let new = T(frame: .zero)
            new.identifier = id
            return new
        }
        switch rows[row] {
        case .project(let slug):
            let view = cell(ProjectCell.self)
            view.show(slug) { [weak self] in self?.onNewWorkspace?(slug) }
            return view
        case .workspace(_, let name, let detail, let status, let index):
            let view = cell(WorkspaceCell.self)
            view.show(name: name, detail: detail, status: status, index: index)
            return view
        }
    }

    #if DEBUG
        var debugRows: [SidebarRow] { rows }
    #endif

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard rows.indices.contains(table.clickedRow) else { return }
        menuFor?(rows[table.clickedRow]).forEach(menu.addItem)
    }
}

/// A plain themed background, instead of the translucent system one.
private final class ChromeView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor(Settings.theme.chrome).setFill()
        dirtyRect.fill()
    }
}

/// Marks the selected workspace softly, so that status colours stay readable.
private final class SelectionRow: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override var isSelected: Bool { didSet { needsDisplay = true } }
    override func drawBackground(in dirtyRect: NSRect) {
        guard isSelected else { return }
        let theme = Settings.theme
        NSColor(theme.accent).withAlphaComponent(theme.isDark ? 0.28 : 0.18).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 10, dy: 0), xRadius: 6, yRadius: 6).fill()
    }
}

private final class ProjectCell: NSTableCellView {
    private let label = NSTextField(labelWithString: "")
    private let add = NSButton()
    private var onAdd: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .tertiaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New workspace")
        add.isBordered = false
        add.contentTintColor = .tertiaryLabelColor
        add.toolTip = "New workspace"
        add.target = self
        add.action = #selector(tapped)
        for v in [label, add] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            label.trailingAnchor.constraint(lessThanOrEqualTo: add.leadingAnchor, constant: -4),
            add.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            add.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            add.widthAnchor.constraint(equalToConstant: 18),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ name: String, onAdd: @escaping () -> Void) {
        label.stringValue = name
        self.onAdd = onAdd
    }

    @objc private func tapped() { onAdd?() }
}

private final class WorkspaceCell: NSTableCellView {
    private let dot = NSView()
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "")
    private var status = Status.stopped

    override init(frame: NSRect) {
        super.init(frame: frame)
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        name.font = .systemFont(ofSize: 13, weight: .medium)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        hint.setContentHuggingPriority(.required, for: .horizontal)
        hint.setContentCompressionResistancePriority(.required, for: .horizontal)
        for v in [name, detail] {
            v.lineBreakMode = .byTruncatingTail
            v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for v in [dot, name, detail, hint] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            dot.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            name.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 8),
            name.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            name.trailingAnchor.constraint(lessThanOrEqualTo: hint.leadingAnchor, constant: -6),
            detail.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            detail.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            hint.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            hint.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(name: String, detail: String, status: Status, index: Int) {
        self.name.stringValue = name
        self.detail.stringValue = status.label ?? detail
        self.status = status
        hint.stringValue = index <= 9 ? "⌘\(index)" : ""
        setAccessibilityLabel([name, status.label].compactMap { $0 }.joined(separator: ", "))
        needsDisplay = true
        paint()
    }

    override func viewDidChangeEffectiveAppearance() { paint() }

    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dot.layer?.backgroundColor = status.color?.cgColor
            dot.layer?.borderColor = NSColor.secondaryLabelColor.cgColor
            dot.layer?.borderWidth = status.color == nil ? 1 : 0
            detail.textColor = status == .waiting ? .systemOrange : .secondaryLabelColor
        }
    }
}
