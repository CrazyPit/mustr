#if DEBUG
    import AppKit
    import Carbon.HIToolbox

    /// Drives the app from a script, one command per line, for end-to-end tests.
    /// Debug builds only. MUSTR_APP_SCRIPT names the script; output goes to stdout.
    enum TestDriver {
        static func start(_ main: MainWindowController) {
            guard let path = ProcessInfo.processInfo.environment["MUSTR_APP_SCRIPT"],
                let script = try? String(contentsOfFile: path, encoding: .utf8)
            else { return }
            setvbuf(stdout, nil, _IOLBF, 0)
            Task { @MainActor in
                for line in script.split(separator: "\n") where !line.hasPrefix("#") {
                    await run(String(line), main)
                }
            }
        }

        @MainActor
        private static func run(_ line: String, _ main: MainWindowController) async {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            let arg = parts.count > 1 ? parts[1] : ""
            switch parts[0] {
            case "wait": try? await Task.sleep(nanoseconds: UInt64((Double(arg) ?? 1) * 1e9))
            case "until":  // until <seconds> <text on the terminal>
                let p = arg.split(separator: " ", maxSplits: 1).map(String.init)
                let found = await poll(Double(p[0])!) { main.debugTerminal?.visibleText().contains(p[1]) == true }
                print("until '\(p[1])': \(found ? "ok" : "TIMEOUT")")
            case "status":  // status <seconds> <workspace=state>
                let p = arg.split(separator: " ", maxSplits: 1).map(String.init)
                let found = await poll(Double(p[0])!) {
                    main.debugStatus().split(separator: " ").contains(Substring(p[1]))
                }
                print("status '\(p[1])': \(found ? "ok" : "TIMEOUT") [\(main.debugStatus())]")
            case "select": main.debugSelect(arg)
            case "workspace":  // workspace <name>|<prompt>
                let p = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                main.newWorkspace(nil)
                try? await Task.sleep(nanoseconds: 500_000_000)
                main.debugSheet?.fill(name: p[0], prompt: p.count > 1 ? p[1] : "")
            case "press": main.debugSheet?.press()
            case "call": main.perform(NSSelectorFromString(arg + ":"), with: nil)
            case "type": arg.forEach { key(String($0), code: 0, [], main) }
            case "enter": key("\r", code: UInt16(kVK_Return), [], main)
            case "down": key(String(UnicodeScalar(NSDownArrowFunctionKey)!), code: UInt16(kVK_DownArrow), [], main)
            case "cmd":  // cmd <character> <key code>, through the whole event chain
                let p = arg.split(separator: " ").map(String.init)
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero,
                    modifierFlags: p[0] == p[0].lowercased() ? .command : [.command, .shift],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: main.window!.windowNumber,
                    context: nil, characters: p[0], charactersIgnoringModifiers: p[0], isARepeat: false,
                    keyCode: UInt16(p[1])!)!
                // Through the run loop, as a real key: a dialog then blocks only itself.
                NSApp.postEvent(event, atStart: false)
                try? await Task.sleep(nanoseconds: 500_000_000)
                print("after ⌘\(p[0]): \(main.window!.title), terminal=\(main.debugTerminal != nil), visible=\(main.window!.isVisible), sheet=\(main.window!.attachedSheet != nil)")
            case "modal":  // modal <button title>: clicks it in the app-modal dialog
                let buttons = NSApp.modalWindow.map { views(in: $0.contentView!) } ?? []
                print("dialog:", buttons.map { $0.title + ($0.keyEquivalent == "\r" ? " (default)" : "") })
                let title = arg
                // From a timer: terminating must not start inside this task.
                let timer = Timer(timeInterval: 0, repeats: false) { _ in
                    buttons.first { $0.title == title }?.performClick(nil)
                }
                RunLoop.main.add(timer, forMode: .common)
                try? await Task.sleep(nanoseconds: 700_000_000)
                print("after \(arg): hidden=\(NSApp.isHidden), agents=\(main.runningSessions)")
            case "logout":  // the quit request macOS sends when the session ends
                let quit = NSAppleEventDescriptor(
                    eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
                    targetDescriptor: .init(processIdentifier: getpid()),
                    returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
                if arg != "plain" {
                    quit.setAttribute(.init(enumCode: OSType(kAELogOut)), forKeyword: AEKeyword(kAEQuitReason))
                }
                let timer = Timer(timeInterval: 0, repeats: false) { _ in
                    _ = try? quit.sendEvent(options: .noReply, timeout: 1)
                }
                RunLoop.main.add(timer, forMode: .common)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                print("still here, dialog=\(NSApp.modalWindow != nil)")
            case "ctrl":  // ctrl <characters in the active layout> <key code>
                let p = arg.split(separator: " ").map(String.init)
                key(p[0], code: UInt16(p[1])!, .control, main)
            case "screen": print("--- screen\n\(main.debugTerminal?.visibleText() ?? "(no terminal)")\n---")
            case "shot": shot(arg, main.window!)
            case "sheetshot": if let sheet = main.window?.attachedSheet { shot(arg, sheet) }
            case "shell":
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/sh")
                p.arguments = ["-c", arg]
                try? p.run()
                p.waitUntilExit()
            case "echo": print(await latency(main))
            case "switch": print(await switching(main))
            case "quit": exit(0)
            default: print("unknown command: \(line)")
            }
        }

        private static func views(in view: NSView) -> [NSButton] {
            view.subviews.flatMap { views(in: $0) } + [view].compactMap { $0 as? NSButton }.filter { !$0.title.isEmpty }
        }

        @MainActor
        private static func poll(_ seconds: Double, _ test: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if test() { return true }
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
            return test()
        }

        @MainActor
        private static func key(
            _ text: String, code: UInt16, _ mods: NSEvent.ModifierFlags, _ main: MainWindowController
        ) {
            let window = main.window!
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: mods,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false,
                    keyCode: code)!
                window.firstResponder?.tryToPerform(
                    type == .keyDown ? #selector(NSResponder.keyDown(with:)) : #selector(NSResponder.keyUp(with:)),
                    with: event)
            }
        }

        /// Time from a key press to the echoed character in the terminal grid.
        @MainActor
        private static func latency(_ main: MainWindowController) async -> String {
            guard let view = main.debugTerminal else { return "echo: no terminal" }
            var samples: [Double] = []
            for i in 0..<60 {
                let before = view.visibleText()
                let start = CACurrentMediaTime()
                key(String(UnicodeScalar(97 + UInt8(i % 26))), code: 0, [], main)
                while view.visibleText() == before, CACurrentMediaTime() - start < 1 { await Task.yield() }
                samples.append((CACurrentMediaTime() - start) * 1000)
                try? await Task.sleep(nanoseconds: 15_000_000)
            }
            return "echo: " + summary(samples)
        }

        /// Main-thread time of a workspace switch, layout included.
        @MainActor
        private static func switching(_ main: MainWindowController) async -> String {
            var samples: [Double] = []
            for _ in 0..<60 {
                let start = CACurrentMediaTime()
                main.nextWorkspace(nil)
                main.window?.layoutIfNeeded()
                CATransaction.flush()
                samples.append((CACurrentMediaTime() - start) * 1000)
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return "switch: " + summary(samples)
        }

        private static func summary(_ samples: [Double]) -> String {
            let s = samples.sorted()
            return String(
                format: "n=%d median=%.2fms p95=%.2fms max=%.2fms", s.count, s[s.count / 2],
                s[Int(Double(s.count) * 0.95)], s.last!)
        }

        private static func shot(_ path: String, _ window: NSWindow) {
            guard
                let image = CGWindowListCreateImage(
                    .null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming])
            else { return print("shot failed") }
            let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
            try? data?.write(to: URL(fileURLWithPath: path))
            print("shot \(path)")
        }
    }
#endif
