import AppKit

/// Colours of the whole window, terminal included.
struct Theme: Equatable {
    let id: String
    let name: String
    let isDark: Bool
    let background: UInt32
    let foreground: UInt32
    /// The sidebar, the header and the tabs that are not selected.
    let chrome: UInt32
    let accent: UInt32
    let selection: UInt32
    /// ANSI colours 0 to 15.
    let palette: [UInt32]

    /// Written last into the terminal's configuration, so it wins over the rest.
    var terminalConfig: String {
        func hex(_ c: UInt32) -> String { String(format: "#%06x", c) }
        return """
            background = \(hex(background))
            foreground = \(hex(foreground))
            cursor-color = \(hex(foreground))
            cursor-text = \(hex(background))
            selection-background = \(hex(selection))
            selection-foreground = \(hex(foreground))

            """ + palette.enumerated().map { "palette = \($0)=\(hex($1))\n" }.joined()
    }

    static let all: [Theme] = [
        Theme(
            id: "cmux-dark", name: "cmux", isDark: true, background: 0x1e1e1e, foreground: 0xffffff,
            chrome: 0x222322, accent: 0x3b93f7, selection: 0x3f638b,
            palette: [
                0x1a1a1a, 0xe0483e, 0x2fb344, 0xd6b40c, 0x3b8eea, 0xa95bd1, 0x479ec2, 0x98989d,
                0x5c5c5c, 0xff6259, 0x32d74b, 0xffd60a, 0x4aa3ff, 0xbf5af2, 0x76d6ff, 0xffffff,
            ]),
        Theme(
            id: "terminal-dark", name: "Terminal", isDark: true, background: 0x1e1e1e, foreground: 0xe9e9e9,
            chrome: 0x363736, accent: 0xb4b4b4, selection: 0x4b5a6b,
            palette: [
                0x000000, 0xd0453b, 0x3fb950, 0xc3b13a, 0x5d82f0, 0xc665c6, 0x3cb5bd, 0xbfbfbf,
                0x767676, 0xf2665c, 0x55d967, 0xe5df4e, 0x7ea2ff, 0xe583e5, 0x5fdfe6, 0xffffff,
            ]),
        Theme(
            id: "codex-dark", name: "Codex", isDark: true, background: 0x181818, foreground: 0xededed,
            chrome: 0x272929, accent: 0x4a83e8, selection: 0x2a4a7f,
            palette: [
                0x1f1f1f, 0xe5534b, 0x40b977, 0xe0a13c, 0x5b8def, 0xb07cf0, 0x4bb3c4, 0xb4b4b4,
                0x6b6b6b, 0xff7a70, 0x62d496, 0xf5bd62, 0x83abf7, 0xc79bff, 0x74d0de, 0xffffff,
            ]),
        Theme(
            id: "midnight", name: "Midnight", isDark: true, background: 0x15171c, foreground: 0xd6d9e0,
            chrome: 0x1c1f26, accent: 0x7aa2f7, selection: 0x2f3a55,
            palette: [
                0x1d2027, 0xe06c75, 0x98c379, 0xe5c07b, 0x7aa2f7, 0xc099ff, 0x56b6c2, 0xabb2bf,
                0x636b7b, 0xf08a92, 0xb1d694, 0xf0d197, 0x9dbbff, 0xd3b6ff, 0x7accd6, 0xffffff,
            ]),
        Theme(
            id: "cmux-light", name: "cmux Light", isDark: false, background: 0xffffff, foreground: 0x1c1c1e,
            chrome: 0xf0f0f1, accent: 0x1a7cf0, selection: 0xb3d4fb,
            palette: [
                0x1a1a1a, 0xbc3a2d, 0x2b8037, 0x8f6c00, 0x2160c4, 0x8440b0, 0x1f7694, 0x6e6e73,
                0x55555a, 0xd9402f, 0x2f9440, 0xa87f00, 0x2b74e4, 0x9f4ed6, 0x2589ad, 0x8e8e93,
            ]),
        Theme(
            id: "codex-light", name: "Codex Light", isDark: false, background: 0xfcfcfc, foreground: 0x0d0d0d,
            chrome: 0xeceeee, accent: 0x0169cc, selection: 0xc4dbf7,
            palette: [
                0x0d0d0d, 0xc4302b, 0x007a33, 0x8a5a00, 0x0169cc, 0x7a3fd1, 0x0b7285, 0x6b6b6b,
                0x525252, 0xe02e2a, 0x00913d, 0xa46c00, 0x1f7fe0, 0x924ff7, 0x15879c, 0x8f8f8f,
            ]),
        Theme(
            id: "paper", name: "Paper", isDark: false, background: 0xfaf9f5, foreground: 0x2f2d28,
            chrome: 0xefece3, accent: 0xc15f3c, selection: 0xf0d9c8,
            palette: [
                0x2f2d28, 0xb23b2e, 0x4c7a34, 0x946200, 0x3a68a8, 0x8a4f96, 0x2f7a78, 0x6f6b60,
                0x59564d, 0xcc4a3b, 0x5a8f3e, 0xad7600, 0x4a7dc4, 0xa262af, 0x3b918e, 0x918c7e,
            ]),
        Theme(
            id: "solarized-light", name: "Solarized Light", isDark: false, background: 0xfdf6e3,
            foreground: 0x536870, chrome: 0xeee8d5, accent: 0x268bd2, selection: 0xd9d2bd,
            palette: [
                0x073642, 0xdc322f, 0x6c7a00, 0x9a7400, 0x268bd2, 0xd33682, 0x1f8a82, 0x657b83,
                0x586e75, 0xcb4b16, 0x7a8a00, 0xb58900, 0x2f97e0, 0x6c71c4, 0x2aa198, 0x839496,
            ]),
    ]
}

extension NSColor {
    convenience init(_ hex: UInt32) {
        self.init(
            srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
}

/// What the user chose in the Settings window.
enum Settings {
    /// Posted after the theme changed.
    static let themeChanged = Notification.Name("mustr.themeChanged")

    private static let store = UserDefaults.standard

    static var theme: Theme {
        get {
            let id = store.string(forKey: "theme")
            return Theme.all.first { $0.id == id } ?? Theme.all[0]
        }
        set {
            guard newValue != theme else { return }
            store.set(newValue.id, forKey: "theme")
            GhosttyRuntime.shared.apply(newValue)
            NotificationCenter.default.post(name: themeChanged, object: nil)
        }
    }

    /// Start an agent as soon as its workspace or tab is shown.
    static var opensAgents: Bool {
        get { store.object(forKey: "opensAgents") as? Bool ?? true }
        set { store.set(newValue, forKey: "opensAgents") }
    }
}
