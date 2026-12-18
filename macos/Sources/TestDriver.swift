#if DEBUG
    import AppKit
    import Carbon.HIToolbox

    /// Drives the app from a script, one command per line, for end-to-end tests.
    /// Debug builds only. MUSTR_APP_SCRIPT names the script; output goes to stdout.
    enum TestDriver {
        static func start(_ main: MainWindowController) {
            setvbuf(stdout, nil, _IOLBF, 0)
            // MUSTR_APP_FOLLOW names a file to take commands from as they are added
            // to it, for driving the app by hand.
            if let path = ProcessInfo.processInfo.environment["MUSTR_APP_FOLLOW"] {
                Task { @MainActor in
                    var done = 0
                    while true {
                        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
                        // A line without its newline is still being written.
                        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
                        for line in lines.dropFirst(done) where !line.isEmpty && !line.hasPrefix("#") {
                            await run(String(line), main)
                            print("ok: \(line)")
                        }
                        done = lines.count
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                }
                return
            }
            guard let path = ProcessInfo.processInfo.environment["MUSTR_APP_SCRIPT"],
                let script = try? String(contentsOfFile: path, encoding: .utf8)
            else { return }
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
            case "tab": if let tab = main.debugHeader.tabs.debugTab(arg) { await drag(tab, by: 0) }
            case "drag":  // drag <agent> <points to the right>
                let p = arg.split(separator: " ").map(String.init)
                if let tab = main.debugHeader.tabs.debugTab(p[0]) { await drag(tab, by: Double(p[1])!) }
            case "add":  // add <kind>: clicks the button
                if let button = main.debugHeader.tabs.debugButton(arg) { await drag(button, by: 0) }
            case "header": print("header: \(main.debugHeader.pathText) | \(main.debugHeader.tabs.debugNames)")
            case "tabmenu":  // tabmenu <agent> [<item>]
                let p = arg.split(separator: " ", maxSplits: 1).map(String.init)
                let items = main.debugTabMenu(p[0])
                if p.count == 1 {
                    print("menu:", items.map { $0.isSeparatorItem ? "—" : $0.title + ($0.isEnabled ? "" : " (off)") })
                } else if let item = items.first(where: { $0.title == p[1] }) {
                    NSApp.sendAction(item.action!, to: item.target, from: item)
                }
            case "rows":
                print("rows:", main.debugRows.map { row -> String in
                    switch row {
                    case .project(_, let name, let folded, let states):
                        return "[\(name)]" + (folded ? " folded \(Status.summary(states))" : "")
                    case .workspace(_, let name, let about, let states, let index, _):
                        return ["\(index) \(name)", about.map { "(\($0))" }, states.isEmpty ? nil : Status.summary(states)]
                            .compactMap { $0 }.joined(separator: " ")
                    case .gap: return "—"
                    }
                })
            case "rowmenu":  // rowmenu <project header or workspace name> [<item>]
                let p = arg.split(separator: " ", maxSplits: 1).map(String.init)
                guard let row = index(p[0], main) else { return print("no row \(p[0])") }
                let items = main.debugRowMenu(main.debugRows[row])
                if p.count == 1 {
                    print("menu:", items.map {
                        $0.isSeparatorItem
                            ? "—" : $0.title + ($0.state == .on ? " ✓" : "") + ($0.isEnabled ? "" : " (off)")
                    })
                } else if let item = items.first(where: { $0.title == p[1] }), item.isEnabled {
                    NSApp.sendAction(item.action!, to: item.target, from: item)
                }
            case "move":  // move <row> <row>|end [<file>]: drops the first above the second
                let p = arg.split(separator: " ").map(String.init)
                let table = main.debugSidebar.debugTable
                let from = index(p[0], main)!
                let to = p[1] == "end" ? main.debugRows.count : index(p[1], main)!
                let y = to < table.numberOfRows ? table.rect(ofRow: to).minY : table.rect(ofRow: to - 1).maxY
                guard let item = main.debugSidebar.tableView(table, pasteboardWriterForRow: from) else {
                    return print("\(p[0]) cannot be dragged")
                }
                let info = FakeDrag(item, over: table, at: NSPoint(x: 60, y: y + 3))
                _ = table.draggingEntered(info)
                let operation = table.draggingUpdated(info)
                if p.count > 2 {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    shot(p[2], main.window!)
                }
                let done = operation == .move && table.prepareForDragOperation(info) && table.performDragOperation(info)
                if table.responds(to: #selector(NSDraggingDestination.concludeDragOperation)) {
                    table.concludeDragOperation(info)
                }
                print("move \(arg): \(done)")
            case "grab":  // grab <row>: whether it can be pulled with the mouse at any point
                let table = main.debugSidebar.debugTable
                let row = index(arg, main)!
                let rect = table.rect(ofRow: row).insetBy(dx: 12, dy: 2)
                let stuck = stride(from: rect.minX, to: rect.maxX, by: 4).flatMap { x in
                    stride(from: rect.minY, to: rect.maxY, by: 4).map { NSPoint(x: x, y: $0) }
                }.filter { !table.canDragRows(with: [row], at: $0) }
                print("grab \(arg): \(stuck.isEmpty ? "everywhere" : "not at \(stuck)")")
            case "double":  // double <row>: double-clicks its name
                let table = main.debugSidebar.debugTable
                let rect = table.rect(ofRow: index(arg, main)!)
                await doubleClick(table, at: NSPoint(x: 50, y: rect.maxY - 14))
                printEditor()
            case "doubletab":
                if let tab = main.debugHeader.tabs.debugTab(arg) {
                    await doubleClick(tab, at: NSPoint(x: tab.bounds.midX, y: tab.bounds.midY))
                }
                printEditor()
            case "fold":  // fold <project>: clicks its arrow
                let table = main.debugSidebar.debugTable
                let cell = table.view(atColumn: 0, row: index(arg, main)!, makeIfNecessary: true)!
                cell.subviews.compactMap { $0 as? NSButton }.first { $0.toolTip?.contains("workspaces") == true }?
                    .performClick(nil)
            case "editor": printEditor()
            case "name":  // name <text>: types it over the old name
                (main.window?.firstResponder as? NSTextView)?.insertText(
                    arg, replacementRange: NSRange(location: NSNotFound, length: 0))
            case "key":  // key return|escape, for whoever has the keyboard
                let code = arg == "return" ? kVK_Return : kVK_Escape
                key(arg == "return" ? "\r" : "\u{1b}", code: UInt16(code), [], main)
                try? await Task.sleep(nanoseconds: 500_000_000)
                print("after \(arg): editing=\(NameEditor.current != nil), terminal has keyboard=\(main.window?.firstResponder is TerminalView)")
            case "valid":  // valid <action>: whether the main menu offers it
                let item = NSMenuItem(title: "", action: NSSelectorFromString(arg + ":"), keyEquivalent: "")
                print("\(arg):", main.validateMenuItem(item))
            case "answer":  // answer <text>: fills in the sheet's field and confirms
                guard let sheet = main.window?.attachedSheet else { return print("no sheet") }
                (sheet.firstResponder as? NSTextView)?.string = arg
                sheet.makeFirstResponder(nil)
                // Buttons do not react while the screen is locked.
                main.window!.endSheet(sheet, returnCode: .alertFirstButtonReturn)
                try? await Task.sleep(nanoseconds: 700_000_000)
                if let left = main.window?.attachedSheet {
                    print("still a sheet:", labels(in: left.contentView!))
                }
            case "theme": Settings.theme = Theme.all.first { $0.id == arg }!
            case "autoopen": Settings.opensAgents = arg == "on"
            case "settings":  // settings <file>: opens the window and photographs it
                NSApp.sendAction(#selector(AppDelegate.showSettings(_:)), to: NSApp.delegate, from: nil)
                try? await Task.sleep(nanoseconds: 700_000_000)
                if let w = NSApp.windows.first(where: { $0.title == "Settings" }) { shot(arg, w) }
            case "sidebar": main.split.toggleSidebar(nil)
            case "windows": print("windows:", NSApp.windows.filter(\.isVisible).map(\.title))
            case "resize":
                let p = arg.split(separator: " ").map { Double($0)! }
                main.window!.setContentSize(NSSize(width: p[0], height: p[1]))
            case "ctrl":  // ctrl <characters in the active layout> <key code>
                let p = arg.split(separator: " ").map(String.init)
                key(p[0], code: UInt16(p[1])!, .control, main)
            case "chord":  // chord <mods> <key code> <characters, hex> [<same without modifiers>]
                let p = arg.split(separator: " ").map(String.init)
                func text(_ hex: String) -> String {
                    String(String.UnicodeScalarView(hex.split(separator: ",").map { UnicodeScalar(UInt32($0, radix: 16)!)! }))
                }
                var mods: NSEvent.ModifierFlags = []
                for name in p[0].split(separator: "+") {
                    switch name {
                    case "alt": mods.insert(.option)
                    case "cmd": mods.insert(.command)
                    case "ctrl": mods.insert(.control)
                    case "shift": mods.insert(.shift)
                    default: break
                    }
                }
                if [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_ForwardDelete]
                    .contains(Int(p[1])!) { mods.insert([.function, .numericPad]) }
                // Through the run loop, as a real key.
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    NSApp.postEvent(
                        NSEvent.keyEvent(
                            with: type, location: .zero, modifierFlags: mods,
                            timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: main.window!.windowNumber, context: nil, characters: text(p[2]),
                            charactersIgnoringModifiers: text(p.count > 3 ? p[3] : p[2]), isARepeat: false,
                            keyCode: UInt16(p[1])!)!, atStart: false)
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            case "record":  // record <folder> <frames a second>, or record stop
                recording?.cancel()
                recording = nil
                if arg != "stop" {
                    let p = arg.split(separator: " ").map(String.init)
                    let gap = UInt64(1e9 / (Double(p.count > 1 ? p[1] : "2") ?? 2))
                    try? FileManager.default.createDirectory(atPath: p[0], withIntermediateDirectories: true)
                    recording = Task { @MainActor in
                        var frame = 0
                        while !Task.isCancelled {
                            shot(p[0] + String(format: "/%05d.png", frame), main.window!, quiet: true)
                            frame += 1
                            try? await Task.sleep(nanoseconds: gap)
                        }
                    }
                }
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

        @MainActor
        private static func printEditor() {
            let editor = NameEditor.current
            print("editor: \(editor?.stringValue ?? "none"), has keyboard=\(editor?.currentEditor() != nil)")
        }

        @MainActor
        private static func doubleClick(_ view: NSView, at point: NSPoint) async {
            let window = view.window!
            let at = view.convert(point, to: nil)
            for count in 1...2 {
                let events = [NSEvent.EventType.leftMouseDown, .leftMouseUp].map {
                    NSEvent.mouseEvent(
                        with: $0, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count,
                        pressure: $0 == .leftMouseUp ? 0 : 1)!
                }
                // The table waits for the release in a loop of its own.
                NSApp.postEvent(events[1], atStart: false)
                view.mouseDown(with: events[0])
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }

        @MainActor
        private static func index(_ name: String, _ main: MainWindowController) -> Int? {
            main.debugRows.firstIndex {
                switch $0 {
                case .project(_, let shown, _, _): return "[\(shown)]" == name
                case .workspace(_, let shown, _, _, _, _): return shown == name
                case .gap: return false
                }
            }
        }

        /// Real mouse events, through the window's own dispatch.
        @MainActor
        private static func drag(_ view: NSView, by dx: Double) async {
            let window = view.window!
            var target: NSView?
            let from = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            func post(_ type: NSEvent.EventType, _ x: Double) async {
                let event = NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: from.x + x, y: from.y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
                if window.isKeyWindow || view is NSButton {
                    NSApp.postEvent(event, atStart: false)
                } else {
                    // The first click on an inactive window only activates it, and on a
                    // locked screen that never happens. So deliver to whatever is there.
                    if type == .leftMouseDown {
                        target = window.contentView!.superview!.hitTest(event.locationInWindow)
                        if target !== view { print("click lands on", target as Any) }
                    }
                    switch type {
                    case .leftMouseDown: target?.mouseDown(with: event)
                    case .leftMouseDragged: target?.mouseDragged(with: event)
                    default: target?.mouseUp(with: event)
                    }
                }
                if type != .leftMouseDown { try? await Task.sleep(nanoseconds: 20_000_000) }
            }
            await post(.leftMouseDown, 0)
            if dx != 0 { for i in 1...10 { await post(.leftMouseDragged, dx * Double(i) / 10) } }
            await post(.leftMouseUp, dx)
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        private static func labels(in view: NSView) -> [String] {
            view.subviews.flatMap { labels(in: $0) } + [(view as? NSTextField)?.stringValue].compactMap { $0 }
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

        private static var recording: Task<Void, Never>?

        private static func shot(_ path: String, _ window: NSWindow, quiet: Bool = false) {
            guard
                let image = CGWindowListCreateImage(
                    .null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming])
            else { return print("shot failed") }
            var bitmap = NSBitmapImageRep(cgImage: image)
            let locked = CGSessionCopyCurrentDictionary() as? [String: Any]
            if locked?["CGSSessionScreenIsLocked"] as? Bool == true {
                // Nothing is on screen; draw the views instead, all but the terminal.
                let frame = window.contentView!.superview!
                bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)!
                frame.cacheDisplay(in: frame.bounds, to: bitmap)
            }
            let data = bitmap.representation(using: .png, properties: [:])
            try? data?.write(to: URL(fileURLWithPath: path))
            if !quiet { print("shot \(path)") }
        }
    }

    /// A drag over a table from the table itself. A real one needs a real mouse.
    private final class FakeDrag: NSObject, NSDraggingInfo {
        let draggingPasteboard = NSPasteboard.withUniqueName()
        let draggingSource: Any?
        let draggingLocation: NSPoint
        let draggingDestinationWindow: NSWindow?

        init(_ item: NSPasteboardWriting, over table: NSTableView, at point: NSPoint) {
            draggingPasteboard.writeObjects([item])
            draggingSource = table
            draggingLocation = table.convert(point, to: nil)
            draggingDestinationWindow = table.window
        }

        let draggingSourceOperationMask: NSDragOperation = .move
        var draggedImageLocation: NSPoint { draggingLocation }
        let draggedImage: NSImage? = nil
        let draggingSequenceNumber = 1
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        let springLoadingHighlight: NSSpringLoadingHighlight = .none
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        func enumerateDraggingItems(
            options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any],
            using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
    }
#endif
