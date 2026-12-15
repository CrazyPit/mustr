import AppKit
import GhosttyKit

/// The one libghostty app instance. All of libghostty's embedding API is used
/// from this file and TerminalView.swift only: it is unstable, so a version bump
/// should not reach further.
final class GhosttyRuntime {
    static let shared = GhosttyRuntime()

    private(set) var app: ghostty_app_t!
    private(set) var background = NSColor(white: 0.1, alpha: 1)
    private(set) var foreground = NSColor(white: 0.9, alpha: 1)
    private(set) var problems: [String] = []

    /// Used where the user's own Ghostty config says nothing.
    private static let defaults = """
        font-size = 13
        window-padding-x = 12
        window-padding-y = 8
        background = #15171c
        foreground = #d6d9e0
        cursor-style-blink = false
        """

    private var tickLock = os_unfair_lock()
    private var tickPending = false

    private init() {
        ghostty_init(0, nil)
        let config = ghostty_config_new()!
        let defaults = Self.defaults
        ghostty_config_load_string(config, defaults, UInt(defaults.utf8.count), "mustr-defaults")
        ghostty_config_load_default_files(config)
        ghostty_config_load_recursive_files(config)
        ghostty_config_finalize(config)
        for i in 0..<ghostty_config_diagnostics_count(config) {
            problems.append(String(cString: ghostty_config_get_diagnostic(config, i).message))
        }
        background = Self.color(config, "background") ?? background
        foreground = Self.color(config, "foreground") ?? foreground

        var runtime = ghostty_runtime_config_s()
        runtime.userdata = Unmanaged.passUnretained(self).toOpaque()
        runtime.supports_selection_clipboard = false
        runtime.wakeup_cb = { info in
            Unmanaged<GhosttyRuntime>.fromOpaque(info!).takeUnretainedValue().wakeup()
        }
        runtime.action_cb = { _, target, action in
            guard target.tag == GHOSTTY_TARGET_SURFACE,
                let info = ghostty_surface_userdata(target.target.surface)
            else { return false }
            return Unmanaged<TerminalView>.fromOpaque(info).takeUnretainedValue().handle(action)
        }
        runtime.read_clipboard_cb = { info, _, state in
            TerminalView.from(info).readClipboard(state)
        }
        runtime.confirm_read_clipboard_cb = { info, text, state, request in
            TerminalView.from(info).confirmClipboardRead(String(cString: text!), state, request)
        }
        runtime.write_clipboard_cb = { info, _, items, count, confirm in
            let items = UnsafeBufferPointer(start: items, count: count)
            guard let text = items.first(where: { strcmp($0.mime, "text/plain") == 0 }) else { return }
            TerminalView.from(info).writeClipboard(String(cString: text.data), confirm: confirm)
        }
        runtime.close_surface_cb = { info, _ in
            TerminalView.from(info).closeRequested()
        }
        app = ghostty_app_new(&runtime, config)
        ghostty_app_set_color_scheme(
            app, background.isLight ? GHOSTTY_COLOR_SCHEME_LIGHT : GHOSTTY_COLOR_SCHEME_DARK)

        let center = NotificationCenter.default
        center.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [unowned self] _ in ghostty_app_set_focus(app, true) }
        center.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [unowned self] _ in ghostty_app_set_focus(app, false) }
        center.addObserver(
            forName: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil, queue: .main
        ) { [unowned self] _ in ghostty_app_keyboard_changed(app) }
    }

    /// Called from any thread, very often under heavy output. One queued tick is
    /// enough to drain everything, so the rest are dropped.
    private func wakeup() {
        os_unfair_lock_lock(&tickLock)
        let queue = !tickPending
        tickPending = true
        os_unfair_lock_unlock(&tickLock)
        guard queue else { return }
        DispatchQueue.main.async { [self] in
            os_unfair_lock_lock(&tickLock)
            tickPending = false
            os_unfair_lock_unlock(&tickLock)
            ghostty_app_tick(app)
        }
    }

    private static func color(_ config: ghostty_config_t, _ key: String) -> NSColor? {
        var c = ghostty_config_color_s()
        guard ghostty_config_get(config, &c, key, UInt(key.utf8.count)) else { return nil }
        return NSColor(
            srgbRed: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1)
    }
}

extension NSColor {
    var isLight: Bool {
        guard let c = usingColorSpace(.sRGB) else { return false }
        return 0.299 * c.redComponent + 0.587 * c.greenComponent + 0.114 * c.blueComponent > 0.5
    }
}
