import AppKit
import GhosttyKit

/// The one libghostty app instance. All of libghostty's embedding API is used
/// from this file and TerminalView.swift only: it is unstable, so a version bump
/// should not reach further.
final class GhosttyRuntime {
    static let shared = GhosttyRuntime()

    private(set) var app: ghostty_app_t!
    private var config: ghostty_config_t!
    private(set) var problems: [String] = []

    /// Used where the user's own Ghostty config says nothing.
    private static let defaults = """
        font-size = 13
        window-padding-x = 12
        window-padding-y = 8
        cursor-style-blink = false
        """

    private var tickLock = os_unfair_lock()
    private var tickPending = false

    private init() {
        ghostty_init(0, nil)
        config = Self.configuration(Settings.theme)
        for i in 0..<ghostty_config_diagnostics_count(config) {
            problems.append(String(cString: ghostty_config_get_diagnostic(config, i).message))
        }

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
        ghostty_app_set_color_scheme(app, Self.scheme(Settings.theme))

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

    /// Recolours every open terminal.
    func apply(_ theme: Theme) {
        let old = config
        config = Self.configuration(theme)
        ghostty_app_update_config(app, config)
        ghostty_app_set_color_scheme(app, Self.scheme(theme))
        ghostty_config_free(old)
    }

    static func scheme(_ theme: Theme) -> ghostty_color_scheme_e {
        theme.isDark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT
    }

    /// The user's Ghostty config with the theme's colours on top.
    private static func configuration(_ theme: Theme) -> ghostty_config_t {
        let config = ghostty_config_new()!
        func load(_ text: String, _ name: String) {
            ghostty_config_load_string(config, text, UInt(text.utf8.count), name)
        }
        load(defaults, "mustr-defaults")
        ghostty_config_load_default_files(config)
        ghostty_config_load_recursive_files(config)
        load(theme.terminalConfig, "mustr-theme")
        ghostty_config_finalize(config)
        return config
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
}
