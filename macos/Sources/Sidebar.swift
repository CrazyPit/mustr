import AppKit

/// What an agent is up to, most urgent first. A dot stands for the most urgent one.
enum Status: Int, Comparable {
    case waiting, finished, working, open, stopped

    static func < (a: Status, b: Status) -> Bool { a.rawValue < b.rawValue }

    /// It asks for something, or has an answer nobody has seen.
    var needsUser: Bool { self == .waiting || self == .finished }

    var color: NSColor { needsUser ? .systemOrange : self == .working ? .systemBlue : .secondaryLabelColor }

    /// Nothing if there is nothing to know.
    var label: String? {
        switch self {
        case .waiting: return "waiting"
        case .finished: return "done"
        case .working: return "working"
        case .open, .stopped: return nil
        }
    }

    /// Such as "1 waiting, 2 done".
    static func summary(_ states: [Status]) -> String {
        [.waiting, .finished, .working].compactMap { (kind: Status) in
            let count = states.filter { $0 == kind }.count
            return count == 0 ? nil : "\(count) \(kind.label!)"
        }.joined(separator: ", ")
    }
}

enum SidebarRow: Equatable {
    /// `states` are those of the agents folded away under the header.
    case project(slug: String, name: String, folded: Bool, states: [Status])
    /// `only`: it is shown as its project, which has no header then.
    /// `states` are those of its agents that have something to tell.
    case workspace(id: String, name: String, about: String?, states: [Status], index: Int, only: Bool)
    /// Parts a project without a header from the one above.
    case gap(before: String)

    var id: String {
        switch self {
        case .project(let slug, _, _, _): return "project/" + slug
        case .workspace(let id, _, _, _, _, _): return id
        case .gap(let id): return "gap/" + id
        }
    }

    var isGap: Bool { if case .gap = self { return true } else { return false } }

    /// Whether a project begins here.
    var isProject: Bool {
        switch self {
        case .project: return true
        case .workspace(_, _, _, _, _, let only): return only
        case .gap: return false
        }
    }
}

/// The list of projects and workspaces. A plain table over value rows: a status
/// change redraws one row and lays out nothing else.
final class Sidebar: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    var onSelect: ((String) -> Void)?
    var onNewWorkspace: ((_ project: String) -> Void)?
    /// Hides or shows a project's workspaces.
    var onFold: ((_ project: String) -> Void)?
    var onRename: ((SidebarRow, _ name: String) -> Void)?
    /// Rows that can change places with each other, in their new order.
    var onArrange: (([SidebarRow]) -> Void)?
    /// Fills the context menu for a row id.
    var menuFor: ((SidebarRow) -> [NSMenuItem])?

    private let table = NSTableView()
    private var rows: [SidebarRow] = []
    private var updating = false
    /// A name is being changed; what arrives meanwhile is shown after that.
    private var renaming = false
    private var waiting: (rows: [SidebarRow], selected: String?)?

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
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        table.registerForDraggedTypes([Self.dragged])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        table.draggingDestinationFeedbackStyle = .regular
        table.menu = NSMenu()
        table.menu!.delegate = self
        table.menu!.autoenablesItems = false

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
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

    func show(_ content: [SidebarRow], selected: String?) {
        guard !renaming else {
            waiting = (content, selected)
            return
        }
        updating = true
        defer { updating = false }
        var new: [SidebarRow] = []
        for row in content {
            // Projects without a header line up closely among themselves.
            if case .workspace(let id, _, _, _, _, true) = row, let last = new.last,
                { if case .workspace(_, _, _, _, _, true) = last { return false } else { return true } }()
            {
                new.append(.gap(before: id))
            }
            new.append(row)
        }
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
        switch rows[row] {
        case .project: return 30
        case .workspace: return 42
        case .gap: return 14
        }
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
        case .project(let slug, let name, let folded, let states):
            let view = cell(ProjectCell.self)
            view.show(name, folded: folded, states: states)
            view.onAdd = { [weak self] in self?.onNewWorkspace?(slug) }
            view.onFold = { [weak self] in self?.onFold?(slug) }
            return view
        case .gap: return nil
        case .workspace(_, let name, let about, let states, let index, _):
            let view = cell(WorkspaceCell.self)
            view.show(name: name, about: about, states: states, index: index)
            return view
        }
    }

    // MARK: Renaming

    @objc private func doubleClicked() {
        if rows.indices.contains(table.clickedRow) { rename(rows[table.clickedRow].id) }
    }

    /// Lets the user change the name right in the row.
    func rename(_ id: String) {
        guard let index = rows.firstIndex(where: { $0.id == id }), !rows[index].isGap else { return }
        NameEditor.current?.close(saving: true)
        table.scrollRowToVisible(index)
        table.layoutSubtreeIfNeeded()
        guard let cell = table.view(atColumn: 0, row: index, makeIfNecessary: true) as? NamedCell else { return }
        let row = rows[index]
        renaming = true
        // Above the table, which would take the clicks for itself.
        let label = view.convert(cell.label.bounds, from: cell.label)
        let end = view.convert(cell.bounds, from: cell).maxX
        NameEditor.open(
            cell.label.stringValue, in: view,
            frame: NSRect(x: label.minX - 2, y: label.midY - 10, width: end - label.minX, height: 20),
            font: cell.label.font!
        ) { [weak self] name in
            guard let self else { return }
            self.renaming = false
            if let (rows, selected) = self.waiting {
                self.waiting = nil
                self.show(rows, selected: selected)
            }
            if let name { self.onRename?(row, name) }
        }
    }

    /// The name moved away from under its editor.
    @objc private func scrolled() { if renaming { NameEditor.current?.close(saving: true) } }

    // MARK: Dragging

    private static let dragged = NSPasteboard.PasteboardType("dev.mustr.sidebar-row")

    /// Where a row may go: each slot is the index of the row that would follow it.
    /// Projects change places with their workspaces, and a workspace stays in its
    /// project.
    private func slots(for row: Int) -> [Int] {
        let projects = rows.indices.filter { rows[$0].isProject }.map(start) + [rows.count]
        if rows[row].isProject { return projects }
        let first = rows[..<row].lastIndex { $0.isProject }! + 1
        return Array(first...projects.first { $0 > row }!)
    }

    /// Where the row begins, with the gap above it.
    private func start(of row: Int) -> Int { row > 0 && rows[row - 1].isGap ? row - 1 : row }

    func tableView(_ t: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard !rows[row].isGap, slots(for: row).count > 2 else { return nil }  // nowhere to go
        let item = NSPasteboardItem()
        item.setString(rows[row].id, forType: Self.dragged)
        return item
    }

    private func draggedRow(_ info: NSDraggingInfo) -> Int? {
        guard info.draggingSource as? NSTableView === table,
            let id = info.draggingPasteboard.string(forType: Self.dragged)
        else { return nil }
        return rows.firstIndex { $0.id == id }
    }

    func tableView(
        _ t: NSTableView, validateDrop info: NSDraggingInfo, proposedRow: Int,
        proposedDropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard let row = draggedRow(info) else { return [] }
        // Wherever the mouse is, the nearest slot takes it.
        let y = t.convert(info.draggingLocation, from: nil).y
        let distance = { (slot: Int) -> CGFloat in
            abs(y - (slot < self.rows.count ? t.rect(ofRow: slot).minY : t.rect(ofRow: slot - 1).maxY))
        }
        let slot = slots(for: row).min { distance($0) < distance($1) }!
        t.setDropRow(slot, dropOperation: .above)
        return .move
    }

    func tableView(
        _ t: NSTableView, acceptDrop info: NSDraggingInfo, row slot: Int, dropOperation: NSTableView.DropOperation
    ) -> Bool {
        guard let row = draggedRow(info) else { return false }
        let slots = slots(for: row)
        // What lies between two slots moves as one: a project takes its workspaces along.
        guard let from = slots.firstIndex(of: start(of: row)), var to = slots.firstIndex(of: slot) else { return false }
        var parts = zip(slots, slots.dropFirst()).map { rows[$0..<$1].filter { !$0.isGap } }
        let part = parts.remove(at: from)
        if to > from { to -= 1 }
        guard to != from else { return false }
        parts.insert(part, at: to)
        let selected = rows.indices.contains(t.selectedRow) ? rows[t.selectedRow].id : nil
        let all = rows[..<slots[0]] + parts.flatMap { $0 } + rows[slots.last!...]
        show(all.filter { !$0.isGap }, selected: selected)
        onArrange?(parts.map { $0[0] })
        return true
    }

    #if DEBUG
        var debugRows: [SidebarRow] { rows }
        var debugTable: NSTableView { table }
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

private class NamedCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")
}

private final class ProjectCell: NamedCell {
    private let fold = NSButton()
    private let dot = NSView()
    private let add = NSButton()
    private var status = Status.stopped
    var onAdd: (() -> Void)?
    var onFold: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .tertiaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New workspace")
        add.isBordered = false
        add.contentTintColor = .tertiaryLabelColor
        add.toolTip = "New workspace"
        add.target = self
        add.action = #selector(tapped)
        fold.isBordered = false
        fold.contentTintColor = .tertiaryLabelColor
        fold.target = self
        fold.action = #selector(foldTapped)
        fold.refusesFirstResponder = true
        add.refusesFirstResponder = true
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        for v in [fold, label, dot, add] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            // In line with the dots and the names of the workspaces.
            fold.centerXAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            fold.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            fold.widthAnchor.constraint(equalToConstant: 18),
            fold.heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            dot.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 6),
            dot.trailingAnchor.constraint(lessThanOrEqualTo: add.leadingAnchor, constant: -4),
            dot.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            add.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            add.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            add.widthAnchor.constraint(equalToConstant: 18),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ name: String, folded: Bool, states: [Status]) {
        label.stringValue = name
        status = states.min() ?? .stopped
        let hint = folded ? "Show workspaces" : "Hide workspaces"
        fold.image = NSImage(
            systemSymbolName: folded ? "chevron.right" : "chevron.down", accessibilityDescription: hint)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        fold.toolTip = hint
        dot.toolTip = Status.summary(states)
        paint()
    }

    override func viewDidChangeEffectiveAppearance() { paint() }

    private func paint() {
        // Only what there is to know about: running quietly is not.
        dot.isHidden = status.label == nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dot.layer?.backgroundColor = status.color.cgColor
        }
    }

    @objc private func tapped() { onAdd?() }
    @objc private func foldTapped() { onFold?() }

    /// The label would keep the table from dragging the row by its name.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit is NSButton || hit == nil ? hit : self
    }
}

private final class WorkspaceCell: NamedCell {
    private let dot = NSView()
    private var name: NSTextField { label }
    private let detail = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "")
    private var status = Status.stopped
    /// The name moves to the middle when there is no line under it.
    private lazy var alone = name.centerYAnchor.constraint(equalTo: centerYAnchor)
    private lazy var above = name.topAnchor.constraint(equalTo: topAnchor, constant: 5)

    override init(frame: NSRect) {
        super.init(frame: frame)
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        name.font = .systemFont(ofSize: 13, weight: .medium)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.allowsDefaultTighteningForTruncation = true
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
            above,
            name.trailingAnchor.constraint(lessThanOrEqualTo: hint.leadingAnchor, constant: -6),
            detail.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            detail.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            hint.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            hint.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(name: String, about: String?, states: [Status], index: Int) {
        let summary = Status.summary(states)
        self.name.stringValue = name
        detail.stringValue = summary
        toolTip = about
        status = states.min() ?? .stopped
        above.isActive = false
        alone.isActive = summary.isEmpty
        above.isActive = !summary.isEmpty
        hint.stringValue = index <= 9 ? "⌘\(index)" : ""
        setAccessibilityLabel(summary.isEmpty ? name : name + ", " + summary)
        needsDisplay = true
        paint()
    }

    override func viewDidChangeEffectiveAppearance() { paint() }

    /// The labels would keep the table from dragging the row by its name.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dot.layer?.backgroundColor = status.color.cgColor
        }
    }
}
