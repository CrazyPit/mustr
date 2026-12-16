import AppKit

/// Two rows above the terminal: where you are, and the workspace's agents.
final class Header: NSView {
    static let titleHeight: CGFloat = 28
    static let tabsHeight: CGFloat = 30

    let tabs = TabBar()
    /// Room for the window buttons when there is no sidebar to hold them.
    var leadingInset: CGFloat = 0 { didSet { leading.constant = 12 + leadingInset } }

    private let path = NSTextField(labelWithString: "")
    private let branch = NSTextField(labelWithString: "")
    private var leading: NSLayoutConstraint!

    init() {
        super.init(frame: .zero)
        path.lineBreakMode = .byTruncatingMiddle
        path.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        branch.font = .systemFont(ofSize: 11)
        branch.textColor = .secondaryLabelColor
        branch.lineBreakMode = .byTruncatingTail
        branch.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        for v in [path, branch, tabs] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        leading = path.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12)
        NSLayoutConstraint.activate([
            leading,
            path.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.titleHeight / 2),
            path.trailingAnchor.constraint(lessThanOrEqualTo: branch.leadingAnchor, constant: -12),
            branch.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            branch.firstBaselineAnchor.constraint(equalTo: path.firstBaselineAnchor),
            tabs.topAnchor.constraint(equalTo: topAnchor, constant: Self.titleHeight),
            tabs.leadingAnchor.constraint(equalTo: leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: trailingAnchor),
            tabs.heightAnchor.constraint(equalToConstant: Self.tabsHeight),
            tabs.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The last part stands out; a nil `kind` means there is no agent yet.
    func show(path parts: [String], kind: String?) {
        let text = NSMutableAttributedString()
        for (i, part) in parts.enumerated() {
            let last = i == parts.count - 1
            text.append(
                NSAttributedString(
                    string: part,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 13, weight: last ? .semibold : .regular),
                        .foregroundColor: last ? NSColor.labelColor : .secondaryLabelColor,
                    ]))
            let tail = last ? kind.map { " (\($0))" } ?? "" : "  ›  "
            text.append(
                NSAttributedString(
                    string: tail,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 13),
                        .foregroundColor: last ? NSColor.secondaryLabelColor : .tertiaryLabelColor,
                    ]))
        }
        if path.attributedStringValue != text { path.attributedStringValue = text }
    }

    func show(branch text: String) { branch.stringValue = text }
    var pathText: String { path.stringValue }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(Settings.theme.chrome).setFill()
        bounds.fill()
    }
}

struct Tab: Equatable {
    let id: String
    let name: String
    let kind: String
    let status: Status
}

/// The agents of a workspace. Drag to arrange; there is no close button, so a
/// stray click can't stop an agent.
final class TabBar: NSView {
    var onSelect: ((_ id: String) -> Void)?
    /// All ids, in their new order.
    var onArrange: ((_ ids: [String]) -> Void)?
    var onAdd: ((_ kind: String) -> Void)?
    var onRename: ((_ id: String, _ name: String) -> Void)?
    var menuFor: ((_ id: String) -> [NSMenuItem])?

    private let scroll = NSScrollView()
    private let strip = NSView()
    private let buttons = NSStackView()
    private var views: [TabView] = []
    private var dragged: TabView?
    /// Arrived during a drag, and shown after it.
    private var waiting: (tabs: [Tab], selected: String?)?

    init() {
        super.init(frame: .zero)
        scroll.documentView = strip
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.automaticallyAdjustsContentInsets = false
        for kind in agentKinds {
            let button = NSButton(title: "", target: self, action: #selector(add))
            button.identifier = .init(kind)
            button.isBordered = false
            button.font = .systemFont(ofSize: 12)
            button.contentTintColor = .secondaryLabelColor
            button.toolTip = "New \(kind.capitalized) agent in this workspace"
            button.setAccessibilityLabel("New \(kind.capitalized) agent")
            button.refusesFirstResponder = true
            buttons.addArrangedSubview(button)
        }
        buttons.spacing = 14
        addSubview(scroll)
        addSubview(buttons)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    func show(_ tabs: [Tab], selected: String?) {
        guard dragged == nil else {
            waiting = (tabs, selected)
            return
        }
        var old = Dictionary(uniqueKeysWithValues: views.map { ($0.tab.id, $0) })
        let arrived = selected != views.first(where: \.isSelected)?.tab.id
        views = tabs.map { tab in
            let view = old.removeValue(forKey: tab.id) ?? TabView(tab, in: self)
            view.show(tab, selected: tab.id == selected)
            if view.superview == nil { strip.addSubview(view) }
            return view
        }
        old.values.forEach { $0.removeFromSuperview() }
        arrange()
        if arrived, let view = views.first(where: \.isSelected) { view.scrollToVisible(view.bounds) }
    }

    override func layout() {
        super.layout()
        let wide = bounds.width > 520
        for case let button as NSButton in buttons.arrangedSubviews {
            let kind = button.identifier!.rawValue
            button.title = wide ? "+ " + kind.capitalized : ""
            button.image = wide ? nil : TabView.icon(kind)
            button.imagePosition = wide ? .noImage : .imageOnly
        }
        let size = buttons.fittingSize
        buttons.frame = NSRect(
            x: bounds.width - size.width - 12, y: (bounds.height - size.height) / 2,
            width: size.width, height: size.height)
        scroll.frame = NSRect(x: 0, y: 0, width: max(0, buttons.frame.minX - 12), height: bounds.height)
        arrange()
    }

    /// Puts every tab but the dragged one in its place.
    private func arrange(animated: Bool = false) {
        let share = scroll.bounds.width / CGFloat(max(1, views.count))
        var x: CGFloat = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.15 : 0
            for view in views {
                let width = min(view.naturalWidth, max(90, share)).rounded()
                let frame = NSRect(x: x, y: 0, width: width, height: bounds.height)
                if view !== dragged, view.frame != frame {
                    if animated { view.animator().frame = frame } else { view.frame = frame }
                }
                x += width
            }
        }
        strip.frame = NSRect(x: 0, y: 0, width: max(x, scroll.bounds.width), height: bounds.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }

    @objc private func add(_ sender: NSButton) { onAdd?(sender.identifier!.rawValue) }

    /// Lets the user change the name right in the tab.
    func rename(_ id: String) {
        guard let view = views.first(where: { $0.tab.id == id }) else { return }
        view.scrollToVisible(view.bounds)
        view.rename { [weak self] in self?.onRename?(id, $0) }
    }

    // MARK: Dragging, reported by the tabs

    fileprivate func drag(_ view: TabView, to x: CGFloat) {
        if dragged == nil {
            dragged = view
            strip.addSubview(view)  // above the others
        }
        let end = views.reduce(0) { $0 + $1.frame.width }
        view.frame.origin.x = min(max(0, x), max(0, end - view.frame.width))
        view.scrollToVisible(view.bounds)

        // With the others closed up, it belongs after each one whose middle its
        // left edge has passed.
        var others = views.filter { $0 !== view }
        var left: CGFloat = 0
        var index = 0
        for other in others {
            if view.frame.minX > left + other.frame.width / 2 { index += 1 }
            left += other.frame.width
        }
        others.insert(view, at: index)
        if others != views {
            views = others
            arrange(animated: true)
        }
    }

    fileprivate func drop(from old: [String]) {
        guard dragged != nil else { return }
        dragged = nil
        arrange(animated: true)
        let new = views.map(\.tab.id)
        if let (tabs, selected) = waiting {
            waiting = nil
            // Agents may have come or gone meanwhile; keep the order just made.
            let place = { (t: Tab) in new.firstIndex(of: t.id) ?? Int.max }
            let order = tabs.enumerated().sorted { (place($0.1), $0.0) < (place($1.1), $1.0) }
            show(order.map(\.1), selected: selected)
        }
        if new != old { onArrange?(new) }
    }

    fileprivate var order: [String] { views.map(\.tab.id) }

    #if DEBUG
        func debugTab(_ name: String) -> NSView? { views.first { $0.tab.name == name } }
        func debugButton(_ kind: String) -> NSButton? {
            buttons.arrangedSubviews.first { $0.identifier?.rawValue == kind } as? NSButton
        }
        var debugNames: String {
            views.map { ($0.isSelected ? "*" : "") + $0.tab.name + "=\($0.tab.status)" }.joined(separator: " ")
        }
    #endif
}

private final class TabView: NSView {
    private(set) var tab: Tab
    private(set) var isSelected = false
    private unowned let bar: TabBar
    /// Where the mouse went down, and the order then.
    private var grab: (offset: CGFloat, start: CGFloat, order: [String])?
    private var dragging = false

    init(_ tab: Tab, in bar: TabBar) {
        self.tab = tab
        self.bar = bar
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ new: Tab, selected: Bool) {
        tab = new
        isSelected = selected
        let state = tab.status.label ?? (tab.status == .stopped ? "Closed" : "Open")
        toolTip = tab.kind.capitalized + " · " + state
        setAccessibilityLabel([tab.name, tab.kind, state].joined(separator: ", "))
        needsDisplay = true
    }

    static func icon(_ kind: String) -> NSImage? {
        let name: String
        switch kind {
        case "claude": name = "asterisk"
        case "codex": name = "chevron.left.forwardslash.chevron.right"
        default: name = "cursorarrow"
        }
        return NSImage(systemSymbolName: name, accessibilityDescription: kind)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
    }

    private var label: NSAttributedString {
        let color: NSColor =
            isSelected ? .labelColor : tab.status == .stopped ? .tertiaryLabelColor : .secondaryLabelColor
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return NSAttributedString(
            string: tab.name,
            attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: color, .paragraphStyle: style])
    }

    /// Icon, name, and always room for the dot, so a status change moves nothing.
    var naturalWidth: CGFloat { min(240, max(90, label.size().width + 64)) }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let theme = Settings.theme
        NSColor(isSelected ? theme.background : theme.chrome).setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill()
        if isSelected {
            NSColor(theme.accent).setFill()
            NSRect(x: 0, y: 0, width: bounds.width, height: 2).fill()
        } else {
            NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
            NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
        }
        if let icon = Self.icon(tab.kind) {
            let tint: NSColor = isSelected ? .labelColor : .secondaryLabelColor
            let image = icon.withSymbolConfiguration(.init(paletteColors: [tint])) ?? icon
            let size = image.size
            image.draw(
                in: NSRect(
                    x: 18 - size.width / 2, y: (bounds.height - size.height) / 2, width: size.width,
                    height: size.height),
                from: .zero, operation: .sourceOver, fraction: tab.status == .stopped ? 0.5 : 1,
                respectFlipped: true, hints: nil)
        }
        let text = label
        let height = text.size().height
        text.draw(in: NSRect(x: 32, y: (bounds.height - height) / 2, width: bounds.width - 56, height: height))
        if tab.status.label != nil, let color = tab.status.color {
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.width - 19, y: bounds.midY - 3.5, width: 7, height: 7)).fill()
        }
    }

    func rename(_ done: @escaping (String) -> Void) {
        let font = NSFont.systemFont(ofSize: 12)
        NameEditor.open(
            tab.name, in: self, frame: NSRect(x: 29, y: (bounds.height - 18) / 2, width: bounds.width - 36, height: 18),
            font: font
        ) { if let name = $0 { done(name) } }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { return bar.rename(tab.id) }
        let x = superview!.convert(event.locationInWindow, from: nil).x
        grab = (x - frame.minX, x, bar.order)
        dragging = false
        bar.onSelect?(tab.id)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let grab, let superview else { return }
        let x = superview.convert(event.locationInWindow, from: nil).x
        // A click with a shaky hand is still a click.
        if !dragging, abs(x - grab.start) < 5 { return }
        dragging = true
        bar.drag(self, to: x - grab.offset)
    }

    override func mouseUp(with event: NSEvent) {
        if dragging, let grab { bar.drop(from: grab.order) }
        grab = nil
        dragging = false
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        bar.menuFor?(tab.id).forEach(menu.addItem)
        return menu
    }

    override func accessibilityPerformPress() -> Bool {
        bar.onSelect?(tab.id)
        return true
    }
    override func accessibilityValue() -> Any? { isSelected }
}
