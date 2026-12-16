import AppKit

/// A field laid over a name to change it in place. Return or a click elsewhere
/// saves, Escape gives up.
final class NameEditor: NSTextField, NSTextFieldDelegate {
    private(set) static weak var current: NameEditor?
    /// Runs when one closes, so that typing goes back to the terminal.
    static var onClose: (() -> Void)?

    private let original: String
    private var done: ((String?) -> Void)?
    private var clicks: Any?

    /// `done` gets the new name, or nil if it stays. It runs once, in any case.
    static func open(
        _ name: String, in parent: NSView, frame: NSRect, font: NSFont, done: @escaping (String?) -> Void
    ) {
        current?.close(saving: true)
        let editor = NameEditor(name, done)
        editor.font = font
        editor.frame = frame
        editor.autoresizingMask = [.width]
        parent.addSubview(editor)
        current = editor
        editor.clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak editor] event in
            if let editor, event.window !== editor.window
                || !editor.bounds.contains(editor.convert(event.locationInWindow, from: nil))
            {
                editor.close(saving: true)
            }
            return event
        }
        parent.window?.makeFirstResponder(editor)
    }

    private init(_ name: String, _ done: @escaping (String?) -> Void) {
        original = name
        self.done = done
        super.init(frame: .zero)
        stringValue = name
        isBordered = false
        drawsBackground = true
        backgroundColor = .textBackgroundColor
        usesSingleLineMode = true
        cell?.isScrollable = true
        delegate = self
        setAccessibilityLabel("Name")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func close(saving: Bool) {
        guard let done = end() else { return }
        let text = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        removeFromSuperview()
        done(saving && !text.isEmpty && text != original ? text : nil)
        Self.onClose?()
    }

    private func end() -> ((String?) -> Void)? {
        defer { done = nil }
        if let clicks { NSEvent.removeMonitor(clicks) }
        clicks = nil
        if Self.current === self { Self.current = nil }
        return done
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(insertNewline), #selector(insertTab), #selector(insertBacktab): close(saving: true)
        case #selector(cancelOperation): close(saving: false)
        default: return false
        }
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) { close(saving: true) }

    /// What it names is gone.
    override func viewWillMove(toWindow new: NSWindow?) {
        if new == nil { end()?(nil) }
        super.viewWillMove(toWindow: new)
    }
}
