import AppKit

/// The Settings window. Every change applies at once.
final class SettingsWindowController: NSWindowController {
    private var cards: [ThemeCard] = []
    private let opensAgents = NSButton(checkboxWithTitle: "Open agents automatically", target: nil, action: nil)

    init() {
        let window = NSWindow(
            contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Settings"
        window.isReleasedWhenClosed = false
        super.init(window: window)

        opensAgents.target = self
        opensAgents.action = #selector(opensAgentsChanged)
        opensAgents.state = Settings.opensAgents ? .on : .off
        let note = NSTextField(
            wrappingLabelWithString:
                "Going to a workspace or a tab starts its agent and resumes its session. "
                + "An agent you closed stays closed until you open it or start mustr again.")
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 520

        func heading(_ text: String) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            return label
        }
        func row(dark: Bool) -> NSStackView {
            let row = Theme.all.filter { $0.isDark == dark }.map { theme in
                ThemeCard(theme) { [weak self] in self?.pick(theme) }
            }
            cards += row
            let stack = NSStackView(views: row)
            stack.spacing = 12
            return stack
        }
        let (dark, light) = (row(dark: true), row(dark: false))
        let themes = heading("Theme")
        let agents = heading("Agents")
        let stack = NSStackView(views: [themes, dark, light, agents, opensAgents, note])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(24, after: light)
        stack.setCustomSpacing(6, after: opensAgents)
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 24, right: 24)
        window.contentView = stack
        for row in [dark, light] {
            row.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -24).isActive = true
        }
        window.setContentSize(stack.fittingSize)
        window.center()
        pick(Settings.theme)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func pick(_ theme: Theme) {
        Settings.theme = theme
        cards.forEach { $0.isPicked = $0.theme == theme }
        window?.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
    }

    @objc private func opensAgentsChanged() { Settings.opensAgents = opensAgents.state == .on }
}

/// A small picture of the window in a theme, and its name.
final class ThemeCard: NSControl {
    let theme: Theme
    var isPicked = false { didSet { needsDisplay = true } }
    private let onPick: () -> Void
    private static let picture = NSSize(width: 122, height: 76)

    init(_ theme: Theme, onPick: @escaping () -> Void) {
        self.theme = theme
        self.onPick = onPick
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(theme.name)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.picture.width + 6, height: Self.picture.height + 26)
    }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill() }

    override func mouseDown(with event: NSEvent) { onPick() }
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " { onPick() } else { super.keyDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool {
        onPick()
        return true
    }
    override func accessibilityValue() -> Any? { isPicked }

    override func draw(_ dirtyRect: NSRect) {
        let frame = NSRect(origin: NSPoint(x: 3, y: 3), size: Self.picture)
        let shape = NSBezierPath(roundedRect: frame, xRadius: 6, yRadius: 6)
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        NSColor(theme.background).setFill()
        frame.fill()
        NSColor(theme.chrome).setFill()
        NSRect(x: frame.minX, y: frame.minY, width: 34, height: frame.height).fill()
        NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: 12).fill()
        NSColor(theme.background).setFill()
        NSRect(x: frame.minX + 34, y: frame.minY + 4, width: 30, height: 8).fill()
        NSColor(theme.accent).setFill()
        NSRect(x: frame.minX + 34, y: frame.minY + 4, width: 30, height: 1.5).fill()
        // Lines of "text": foreground, then green, yellow, blue and magenta.
        let lines: [[(UInt32, CGFloat)]] = [
            [(theme.palette[2], 12), (theme.foreground, 38)],
            [(theme.foreground, 24), (theme.palette[3], 20)],
            [(theme.palette[4], 30), (theme.palette[5], 16)],
            [(theme.palette[1], 10), (theme.foreground, 28)],
        ]
        for (i, line) in lines.enumerated() {
            var x = frame.minX + 42
            for (color, width) in line {
                NSColor(color).setFill()
                NSRect(x: x, y: frame.minY + 22 + CGFloat(i) * 11, width: width, height: 3).fill()
                x += width + 4
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        (isPicked ? NSColor.controlAccentColor : .separatorColor).setStroke()
        shape.lineWidth = isPicked ? 3 : 1
        shape.stroke()

        let style = NSMutableParagraphStyle()
        style.alignment = .center
        (theme.name as NSString).draw(
            in: NSRect(x: 0, y: frame.maxY + 6, width: bounds.width, height: 16),
            withAttributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: isPicked ? .semibold : .regular),
                .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
            ])
    }
}
