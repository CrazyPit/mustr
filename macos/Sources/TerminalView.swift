import AppKit
import Carbon.HIToolbox
import GhosttyKit

/// What to run in a terminal.
struct TerminalCommand {
    let command: String
    let directory: String
    let environment: [String: String]
}

/// One terminal, rendered by libghostty with Metal. Keyboard and IME handling
/// follows Ghostty's own macOS app (MIT licensed).
final class TerminalView: NSView, NSTextInputClient {
    /// The process ended and the terminal can go.
    var onExit: (() -> Void)?
    /// The program asked for attention (OSC 9 / 777).
    var onNotification: ((_ title: String, _ body: String) -> Void)?

    var onTitle: ((String) -> Void)?

    private(set) var title = "" { didSet { if title != oldValue { onTitle?(title) } } }
    private var surface: ghostty_surface_t?
    private var cellSize = NSSize(width: 8, height: 16)
    private var cursor = NSCursor.iBeam
    private var exited = false

    // Keyboard state, see keyDown.
    private var markedText = ""
    private var keyText: [String]?
    private var lastCommandEvent: TimeInterval?

    static func from(_ info: UnsafeMutableRawPointer?) -> TerminalView {
        Unmanaged<TerminalView>.fromOpaque(info!).takeUnretainedValue()
    }

    init?(frame: NSRect, scale: CGFloat, run: TerminalCommand) {
        super.init(frame: frame)

        var config = ghostty_surface_config_new()
        config.platform_tag = GHOSTTY_PLATFORM_MACOS
        config.platform.macos.nsview = Unmanaged.passUnretained(self).toOpaque()
        config.userdata = Unmanaged.passUnretained(self).toOpaque()
        config.scale_factor = scale
        config.context = GHOSTTY_SURFACE_CONTEXT_WINDOW

        // libghostty copies every string before ghostty_surface_new returns.
        var strings: [UnsafeMutablePointer<CChar>] = []
        defer { strings.forEach { free($0) } }
        func c(_ s: String) -> UnsafePointer<CChar> {
            let copy = strdup(s)!
            strings.append(copy)
            return UnsafePointer(copy)
        }
        config.command = c(run.command)
        config.working_directory = c(run.directory)
        var env = run.environment.map { ghostty_env_var_s(key: c($0.key), value: c($0.value)) }
        surface = env.withUnsafeMutableBufferPointer { buffer in
            config.env_vars = buffer.baseAddress
            config.env_var_count = buffer.count
            return ghostty_surface_new(GhosttyRuntime.shared.app, &config)
        }
        guard surface != nil else { return nil }

        registerForDraggedTypes([.fileURL, .string])
        themeChanged()
        NotificationCenter.default.addObserver(
            self, selector: #selector(themeChanged), name: Settings.themeChanged, object: nil)
        updateTrackingAreas()
        resize()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    deinit { destroy() }

    /// Ends the process (SIGHUP to its group) and frees the terminal.
    func destroy() {
        guard let surface else { return }
        self.surface = nil
        ghostty_surface_free(surface)
    }

    // MARK: Geometry and visibility

    override var isOpaque: Bool { true }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        resize()
    }

    private func resize() {
        guard let surface, frame.width > 0, frame.height > 0 else { return }
        let px = convertToBacking(bounds.size)
        ghostty_surface_set_size(surface, UInt32(px.width), UInt32(px.height))
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let window, let surface else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = window.backingScaleFactor
        CATransaction.commit()
        ghostty_surface_set_content_scale(surface, window.backingScaleFactor, window.backingScaleFactor)
        resize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        let names = [
            NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification, NSWindow.didChangeScreenNotification,
        ]
        for name in names { center.removeObserver(self, name: name, object: nil) }
        if let window {
            for name in names {
                center.addObserver(self, selector: #selector(windowChanged), name: name, object: window)
            }
            viewDidChangeBackingProperties()
        }
        windowChanged()
    }

    /// The colours come with the configuration; this tells programs that asked to
    /// be told, so they can redraw in a matching scheme.
    @objc private func themeChanged() {
        guard let surface else { return }
        ghostty_surface_set_color_scheme(surface, GhosttyRuntime.scheme(Settings.theme))
    }

    /// A terminal that is not on screen keeps running but stops drawing.
    @objc private func windowChanged() {
        guard let surface else { return }
        ghostty_surface_set_occlusion(surface, window?.occlusionState.contains(.visible) ?? false)
        if let screen = window?.screen,
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32
        {
            ghostty_surface_set_display_id(surface, id)
        }
        updateFocus(window?.firstResponder === self)
    }

    private func updateFocus(_ firstResponder: Bool) {
        guard let surface else { return }
        ghostty_surface_set_focus(surface, firstResponder && window?.isKeyWindow == true)
    }

    /// Tells the program that the user is not here. It hears of changes only, so one
    /// that started in the background would think they are watching.
    func reportAbsence() {
        guard let surface, window?.firstResponder !== self || window?.isKeyWindow != true else { return }
        ghostty_surface_set_focus(surface, true)
        ghostty_surface_set_focus(surface, false)
    }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        updateFocus(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        updateFocus(false)
        return true
    }

    // MARK: Actions from libghostty

    func handle(_ action: ghostty_action_s) -> Bool {
        switch action.tag {
        case GHOSTTY_ACTION_SET_TITLE:
            title = String(cString: action.action.set_title.title)
        case GHOSTTY_ACTION_CELL_SIZE:
            let px = action.action.cell_size
            cellSize = convertFromBacking(NSSize(width: Int(px.width), height: Int(px.height)))
        case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
            closeRequested()
        case GHOSTTY_ACTION_DESKTOP_NOTIFICATION:
            let n = action.action.desktop_notification
            onNotification?(String(cString: n.title), String(cString: n.body))
        case GHOSTTY_ACTION_MOUSE_SHAPE:
            cursor = Self.cursor(for: action.action.mouse_shape)
            window?.invalidateCursorRects(for: self)
        case GHOSTTY_ACTION_MOUSE_VISIBILITY:
            NSCursor.setHiddenUntilMouseMoves(action.action.mouse_visibility == GHOSTTY_MOUSE_HIDDEN)
        case GHOSTTY_ACTION_OPEN_URL:
            let u = action.action.open_url
            let bytes = UnsafeRawBufferPointer(start: u.url, count: Int(u.len))
            open(String(decoding: bytes, as: UTF8.self))
        case GHOSTTY_ACTION_RING_BELL:
            NSSound.beep()
        default:
            return false
        }
        return true
    }

    func closeRequested() {
        guard !exited else { return }
        exited = true
        // Not from inside the callback: the handler frees this surface.
        DispatchQueue.main.async { [weak self] in self?.onExit?() }
    }

    /// Link text comes from program output, so it is not trusted: web links open,
    /// files are only revealed, never launched.
    private func open(_ link: String) {
        if let url = URL(string: link), let scheme = url.scheme?.lowercased(),
            ["http", "https", "mailto"].contains(scheme)
        {
            NSWorkspace.shared.open(url)
            return
        }
        let path = link.hasPrefix("file://") ? URL(string: link)?.path ?? link : link
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/"), FileManager.default.fileExists(atPath: expanded) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: expanded)])
        }
    }

    private static func cursor(for shape: ghostty_action_mouse_shape_e) -> NSCursor {
        switch shape {
        case GHOSTTY_MOUSE_SHAPE_TEXT: return .iBeam
        case GHOSTTY_MOUSE_SHAPE_POINTER: return .pointingHand
        case GHOSTTY_MOUSE_SHAPE_GRAB: return .openHand
        case GHOSTTY_MOUSE_SHAPE_GRABBING: return .closedHand
        case GHOSTTY_MOUSE_SHAPE_CROSSHAIR: return .crosshair
        case GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED: return .operationNotAllowed
        case GHOSTTY_MOUSE_SHAPE_EW_RESIZE, GHOSTTY_MOUSE_SHAPE_COL_RESIZE: return .resizeLeftRight
        case GHOSTTY_MOUSE_SHAPE_NS_RESIZE, GHOSTTY_MOUSE_SHAPE_ROW_RESIZE: return .resizeUpDown
        default: return .arrow
        }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }

    // MARK: Text in and out

    /// The visible screen as plain text.
    func visibleText() -> String {
        guard let surface else { return "" }
        let corner = { (c: ghostty_point_coord_e) in
            ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: c, x: 0, y: 0)
        }
        let all = ghostty_selection_s(
            top_left: corner(GHOSTTY_POINT_COORD_TOP_LEFT),
            bottom_right: corner(GHOSTTY_POINT_COORD_BOTTOM_RIGHT), rectangle: false)
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(surface, all, &text) else { return "" }
        defer { ghostty_surface_free_text(surface, &text) }
        return text.text.map { String(cString: $0) } ?? ""
    }

    @discardableResult
    private func perform(_ binding: String) -> Bool {
        guard let surface else { return false }
        return ghostty_surface_binding_action(surface, binding, UInt(binding.utf8.count))
    }

    @objc func copy(_ sender: Any?) { perform("copy_to_clipboard") }
    @objc override func selectAll(_ sender: Any?) { perform("select_all") }
    @objc func biggerText(_ sender: Any?) { perform("increase_font_size:1") }
    @objc func smallerText(_ sender: Any?) { perform("decrease_font_size:1") }
    @objc func actualSize(_ sender: Any?) { perform("reset_font_size") }
    @objc func clearScreen(_ sender: Any?) { perform("clear_screen") }

    @objc func paste(_ sender: Any?) {
        let board = NSPasteboard.general
        if Self.text(from: board) == nil, board.availableType(from: [.png, .tiff]) != nil {
            // Agents read images from the clipboard themselves, on ctrl+v.
            send(keyCode: UInt32(kVK_ANSI_V), mods: GHOSTTY_MODS_CTRL, codepoint: "v")
        } else {
            perform("paste_from_clipboard")
        }
    }

    private func send(keyCode: UInt32, mods: ghostty_input_mods_e, codepoint: Unicode.Scalar) {
        guard let surface else { return }
        var key = ghostty_input_key_s()
        key.keycode = keyCode
        key.mods = mods
        key.unshifted_codepoint = codepoint.value
        for action in [GHOSTTY_ACTION_PRESS, GHOSTTY_ACTION_RELEASE] {
            key.action = action
            _ = ghostty_surface_key(surface, key)
        }
    }

    /// Files paste as shell-escaped paths, everything else as text.
    private static func text(from board: NSPasteboard) -> String? {
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        if let files = files as? [URL], !files.isEmpty {
            return files.map { escape($0.path) }.joined(separator: " ")
        }
        return board.string(forType: .string)
    }

    private static func escape(_ path: String) -> String {
        var out = ""
        for ch in path {
            if #"\ ()[]{}<>"'`!#$&;|*?~"# .contains(ch) || ch == "\t" { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    func readClipboard(_ state: UnsafeMutableRawPointer?) -> Bool {
        guard let surface, let text = Self.text(from: .general) else { return false }
        ghostty_surface_complete_clipboard_request(surface, text, state, false)
        return true
    }

    func confirmClipboardRead(
        _ text: String, _ state: UnsafeMutableRawPointer?, _ request: ghostty_clipboard_request_e
    ) {
        let isPaste = request == GHOSTTY_CLIPBOARD_REQUEST_PASTE
        confirm(
            isPaste ? "Paste text that may run commands?" : "Let the program read your clipboard?",
            text, button: isPaste ? "Paste" : "Allow"
        ) { [weak self] ok in
            guard let surface = self?.surface else { return }
            ghostty_surface_complete_clipboard_request(surface, ok ? text : "", state, true)
        }
    }

    func writeClipboard(_ text: String, confirm needsConfirm: Bool) {
        let write = {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        guard needsConfirm else { return write() }
        confirm("Let the program change your clipboard?", text, button: "Allow") { if $0 { write() } }
    }

    private func confirm(_ title: String, _ text: String, button: String, then: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text.count > 400 ? text.prefix(400) + "…" : text
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        guard let window else { return then(false) }
        alert.beginSheetModal(for: window) { then($0 == .alertFirstButtonReturn) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let surface, let text = Self.text(from: sender.draggingPasteboard) else { return false }
        ghostty_surface_text(surface, text, UInt(text.utf8.count))
        window?.makeFirstResponder(self)
        return true
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .inVisibleRect, .activeAlways],
                owner: self))
    }

    private func moved(_ event: NSEvent) {
        guard let surface else { return }
        let p = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, p.x, bounds.height - p.y, mods(event.modifierFlags))
    }

    @discardableResult
    private func button(
        _ event: NSEvent, _ state: ghostty_input_mouse_state_e, _ button: ghostty_input_mouse_button_e
    ) -> Bool {
        guard let surface else { return false }
        return ghostty_surface_mouse_button(surface, state, button, mods(event.modifierFlags))
    }

    override func mouseEntered(with event: NSEvent) { moved(event) }
    override func mouseMoved(with event: NSEvent) { moved(event) }
    override func mouseDragged(with event: NSEvent) { moved(event) }
    override func rightMouseDragged(with event: NSEvent) { moved(event) }
    override func otherMouseDragged(with event: NSEvent) { moved(event) }

    override func mouseExited(with event: NSEvent) {
        guard let surface, NSEvent.pressedMouseButtons == 0 else { return }
        ghostty_surface_mouse_pos(surface, -1, -1, mods(event.modifierFlags))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        moved(event)
        button(event, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT)
    }

    override func mouseUp(with event: NSEvent) { button(event, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT) }

    override func rightMouseDown(with event: NSEvent) {
        if !button(event, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT) { super.rightMouseDown(with: event) }
    }

    override func rightMouseUp(with event: NSEvent) {
        if !button(event, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT) { super.rightMouseUp(with: event) }
    }

    override func otherMouseDown(with event: NSEvent) {
        button(event, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_MIDDLE)
    }

    override func otherMouseUp(with event: NSEvent) {
        button(event, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_MIDDLE)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Paste", action: #selector(paste(_:)), keyEquivalent: "")
        return menu
    }

    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        let precise = event.hasPreciseScrollingDeltas
        let speed: CGFloat = precise ? 2 : 1
        let momentum: ghostty_input_mouse_momentum_e
        switch event.momentumPhase {
        case .began: momentum = GHOSTTY_MOUSE_MOMENTUM_BEGAN
        case .stationary: momentum = GHOSTTY_MOUSE_MOMENTUM_STATIONARY
        case .changed: momentum = GHOSTTY_MOUSE_MOMENTUM_CHANGED
        case .ended: momentum = GHOSTTY_MOUSE_MOMENTUM_ENDED
        case .cancelled: momentum = GHOSTTY_MOUSE_MOMENTUM_CANCELLED
        case .mayBegin: momentum = GHOSTTY_MOUSE_MOMENTUM_MAY_BEGIN
        default: momentum = GHOSTTY_MOUSE_MOMENTUM_NONE
        }
        // Packed: bit 0 is precision, the next three are the momentum phase.
        let packed = (precise ? 1 : 0) | Int32(momentum.rawValue) << 1
        ghostty_surface_mouse_scroll(
            surface, event.scrollingDeltaX * speed, event.scrollingDeltaY * speed, packed)
    }

    // MARK: Keyboard

    private func mods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var m: UInt32 = 0
        if flags.contains(.shift) { m |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { m |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { m |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { m |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { m |= GHOSTTY_MODS_CAPS.rawValue }
        let raw = flags.rawValue
        if raw & UInt(NX_DEVICERSHIFTKEYMASK) != 0 { m |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCTLKEYMASK) != 0 { m |= GHOSTTY_MODS_CTRL_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERALTKEYMASK) != 0 { m |= GHOSTTY_MODS_ALT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCMDKEYMASK) != 0 { m |= GHOSTTY_MODS_SUPER_RIGHT.rawValue }
        return ghostty_input_mods_e(m)
    }

    private func keyEvent(
        _ event: NSEvent, _ action: ghostty_input_action_e, translation: NSEvent.ModifierFlags? = nil
    ) -> ghostty_input_key_s {
        var key = ghostty_input_key_s()
        key.action = action
        key.keycode = UInt32(event.keyCode)
        key.mods = mods(event.modifierFlags)
        // Control and command never take part in producing text.
        key.consumed_mods = mods((translation ?? event.modifierFlags).subtracting([.control, .command]))
        if event.type == .keyDown || event.type == .keyUp,
            let scalar = event.characters(byApplyingModifiers: [])?.unicodeScalars.first
        {
            key.unshifted_codepoint = scalar.value
        }
        return key
    }

    @discardableResult
    private func send(_ key: ghostty_input_key_s, text: String?) -> Bool {
        guard let surface else { return false }
        var key = key
        // libghostty encodes control characters itself.
        guard let text, let first = text.utf8.first, first >= 0x20 else {
            return ghostty_surface_key(surface, key)
        }
        return text.withCString {
            key.text = $0
            return ghostty_surface_key(surface, key)
        }
    }

    /// Text that did not come from a plain key press: IME, dictation, emoji.
    private func commit(_ text: String) {
        var key = ghostty_input_key_s()
        key.action = GHOSTTY_ACTION_PRESS
        send(key, text: text)
    }

    override func keyDown(with event: NSEvent) {
        guard let surface else { return super.keyDown(with: event) }

        // Options such as option-as-alt change which modifiers produce text.
        let wanted = ghostty_surface_key_translation_mods(surface, mods(event.modifierFlags)).rawValue
        var flags = event.modifierFlags
        for (flag, bit) in [
            (NSEvent.ModifierFlags.shift, GHOSTTY_MODS_SHIFT), (.control, GHOSTTY_MODS_CTRL),
            (.option, GHOSTTY_MODS_ALT), (.command, GHOSTTY_MODS_SUPER),
        ] {
            if wanted & bit.rawValue != 0 { flags.insert(flag) } else { flags.remove(flag) }
        }
        // Reuse the event when nothing changed: Korean input depends on it.
        let translated =
            flags == event.modifierFlags
            ? event
            : NSEvent.keyEvent(
                with: event.type, location: event.locationInWindow, modifierFlags: flags,
                timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                characters: event.characters(byApplyingModifiers: flags) ?? "",
                charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                isARepeat: event.isARepeat, keyCode: event.keyCode) ?? event

        // interpretKeyEvents runs the input method, which answers through
        // insertText and setMarkedText; collect instead of sending right away.
        keyText = []
        defer { keyText = nil }
        let wasComposing = !markedText.isEmpty
        let layout = wasComposing ? nil : Self.keyboardLayout()
        lastCommandEvent = nil
        interpretKeyEvents([translated])
        // The key switched the keyboard layout; it is not input.
        if !wasComposing, layout != Self.keyboardLayout() { return }
        syncPreedit(clear: wasComposing)

        // Where option is not alt (any layout but the US ones) it still makes no
        // text on keys such as backspace. Counted as used up there, it would be
        // dropped and option+backspace would delete one character, not a word.
        var used = flags
        if flags.contains(.option),
            event.characters(byApplyingModifiers: flags)
                == event.characters(byApplyingModifiers: flags.subtracting(.option))
        {
            used.remove(.option)
        }
        var key = keyEvent(
            event, event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS, translation: used)
        let committed = keyText ?? []
        if wasComposing, !committed.isEmpty {
            committed.filter { !Self.isControl($0) }.forEach(commit)
            return
        }
        if !committed.isEmpty {
            committed.forEach { send(key, text: $0) }
            return
        }
        // Still composing, or this key just cancelled it: not for the program.
        key.composing = wasComposing || !markedText.isEmpty
        if key.composing, Self.isControl(event.characters ?? "") { return }
        send(key, text: Self.characters(translated))
    }

    override func keyUp(with event: NSEvent) { send(keyEvent(event, GHOSTTY_ACTION_RELEASE), text: nil) }

    override func flagsChanged(with event: NSEvent) {
        let bit: ghostty_input_mods_e
        let device: Int32?
        switch Int(event.keyCode) {
        case kVK_CapsLock: (bit, device) = (GHOSTTY_MODS_CAPS, nil)
        case kVK_Shift: (bit, device) = (GHOSTTY_MODS_SHIFT, NX_DEVICELSHIFTKEYMASK)
        case kVK_RightShift: (bit, device) = (GHOSTTY_MODS_SHIFT, NX_DEVICERSHIFTKEYMASK)
        case kVK_Control: (bit, device) = (GHOSTTY_MODS_CTRL, NX_DEVICELCTLKEYMASK)
        case kVK_RightControl: (bit, device) = (GHOSTTY_MODS_CTRL, NX_DEVICERCTLKEYMASK)
        case kVK_Option: (bit, device) = (GHOSTTY_MODS_ALT, NX_DEVICELALTKEYMASK)
        case kVK_RightOption: (bit, device) = (GHOSTTY_MODS_ALT, NX_DEVICERALTKEYMASK)
        case kVK_Command: (bit, device) = (GHOSTTY_MODS_SUPER, NX_DEVICELCMDKEYMASK)
        case kVK_RightCommand: (bit, device) = (GHOSTTY_MODS_SUPER, NX_DEVICERCMDKEYMASK)
        default: return
        }
        guard !hasMarkedText() else { return }
        // Releasing one side while the other is held still counts as a release.
        let down =
            mods(event.modifierFlags).rawValue & bit.rawValue != 0
            && (device.map { event.modifierFlags.rawValue & UInt($0) != 0 } ?? true)
        send(keyEvent(event, down ? GHOSTTY_ACTION_PRESS : GHOSTTY_ACTION_RELEASE), text: nil)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self, let surface else { return false }
        // The app's own shortcuts win over Ghostty's default key bindings.
        if NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return true }

        var key = keyEvent(event, GHOSTTY_ACTION_PRESS)
        var flags = ghostty_binding_flags_e(0)
        let isBinding = (event.characters ?? "").withCString {
            key.text = $0
            return ghostty_surface_key_is_binding(surface, key, &flags)
        }
        if isBinding {
            keyDown(with: event)
            return true
        }

        let replacement: String
        switch event.charactersIgnoringModifiers {
        case "\r" where event.modifierFlags.contains(.control):
            replacement = "\r"
        case "/" where event.modifierFlags.intersection([.control, .shift, .command, .option]) == .control:
            replacement = "_"  // ctrl+/ would beep
        default:
            guard event.timestamp != 0, !event.modifierFlags.isDisjoint(with: [.command, .control]) else {
                return false
            }
            // AppKit offers the key to everyone else first. If nobody takes it,
            // doCommand sends it back and it arrives here a second time.
            guard lastCommandEvent == event.timestamp else {
                lastCommandEvent = event.timestamp
                return false
            }
            lastCommandEvent = nil
            replacement = event.characters ?? ""
        }
        if let event = NSEvent.keyEvent(
            with: .keyDown, location: event.locationInWindow, modifierFlags: event.modifierFlags,
            timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
            characters: replacement, charactersIgnoringModifiers: replacement,
            isARepeat: event.isARepeat, keyCode: event.keyCode)
        {
            keyDown(with: event)
        }
        return true
    }

    private static func characters(_ event: NSEvent) -> String? {
        guard let text = event.characters else { return nil }
        if text.count == 1, let scalar = text.unicodeScalars.first {
            if scalar.value < 0x20 {
                return event.characters(byApplyingModifiers: event.modifierFlags.subtracting(.control))
            }
            if (0xF700...0xF8FF).contains(scalar.value) { return nil }  // function keys
        }
        return text
    }

    private static func isControl(_ text: String) -> Bool {
        text.unicodeScalars.count == 1 && text.unicodeScalars.first!.value < 0x20
    }

    private static func keyboardLayout() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
            let id = TISGetInputSourceProperty(source, kTISPropertyInputSourceID)
        else { return nil }
        return Unmanaged<CFString>.fromOpaque(id).takeUnretainedValue() as String
    }

    // MARK: NSTextInputClient

    func hasMarkedText() -> Bool { !markedText.isEmpty }

    func markedRange() -> NSRange {
        markedText.isEmpty
            ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: markedText.utf16.count)
    }

    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { 0 }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?)
        -> NSAttributedString?
    { nil }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        markedText = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        if keyText == nil { syncPreedit(clear: true) }
    }

    func unmarkText() {
        guard !markedText.isEmpty else { return }
        markedText = ""
        syncPreedit(clear: true)
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        unmarkText()
        if keyText != nil { keyText!.append(text) } else if !text.isEmpty { commit(text) }
    }

    override func doCommand(by selector: Selector) {
        // See performKeyEquivalent. Also keeps unhandled commands from beeping.
        if let last = lastCommandEvent, let event = NSApp.currentEvent, event.timestamp == last {
            NSApp.sendEvent(event)
        }
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface, let window else { return .zero }
        var (x, y, w, h) = (0.0, 0.0, Double(cellSize.width), Double(cellSize.height))
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        let rect = NSRect(
            x: x, y: bounds.height - y, width: range.length == 0 ? 0 : w, height: max(h, cellSize.height))
        return window.convertToScreen(convert(rect, to: nil))
    }

    private func syncPreedit(clear: Bool) {
        guard let surface else { return }
        if !markedText.isEmpty {
            ghostty_surface_preedit(surface, markedText, UInt(markedText.utf8.count))
        } else if clear {
            ghostty_surface_preedit(surface, nil, 0)
        }
    }
}

extension TerminalView: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        // Without a selection ⌘C stays free for the program in the terminal.
        if item.action == #selector(copy(_:)) {
            return surface.map { ghostty_surface_has_selection($0) } ?? false
        }
        return true
    }
}
