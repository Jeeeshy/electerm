import AppKit
import SwiftUI
import Testing
@testable import MacTerm

@Suite(.serialized) struct SidebarTests {
    @Test @MainActor func sidebarHintRequiresContinuousHover() async throws {
        let region = SidebarHoverRegion.Region(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        let window = NSWindow(contentRect: region.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = region
        let event = try #require(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, trackingNumber: 0, userData: nil))
        let clock = ContinuousClock()
        var firstShown: ContinuousClock.Instant?, visible = false
        region.change = { show, _ in visible = show; if show && firstShown == nil { firstShown = clock.now } }
        region.mouseEntered(with: event)
        try await Task.sleep(for: .milliseconds(300))
        region.mouseExited(with: event)
        let reentry = clock.now
        region.mouseEntered(with: event)
        try await Task.sleep(for: .milliseconds(1150))
        let shown = try #require(firstShown)
        #expect(visible && shown >= reentry.advanced(by: .seconds(1)))
        region.mouseExited(with: event)
        #expect(!visible)
        firstShown = nil
        region.mouseEntered(with: event)
        window.contentView = nil
        try await Task.sleep(for: .milliseconds(1100))
        #expect(firstShown == nil)
    }

    @Test @MainActor func bookmarkSheetsShowOnlyTheChosenBookmark() async throws {
        @MainActor final class Selection: ObservableObject { @Published var panel: Panel? }
        struct Host: View {
            @ObservedObject var selection: Selection
            let work: Workspace
            var body: some View { Color.clear.connectionSheet($selection.panel, work: work) }
        }
        let work = Workspace(library: ConnectionLibrary(preferences: Preferences())), selection = Selection()
        let window = NSWindow(contentRect: NSRect(x: 80, y: 90, width: 840, height: 550),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(selection: selection, work: work))
        window.orderFront(nil)
        defer { selection.panel = nil; window.orderOut(nil) }
        let original = Bookmark(name: "测试集群", address: "engineer@build:2222",
                                identity: "/tmp/test-key", jump: "user@jump", portablePassword: true)
        let other = Bookmark(name: "发布机", address: "release")
        func fields(_ view: NSView) -> [NSTextField] {
            if let field = view as? NSTextField, field.isEditable { return [field] }
            return view.subviews.flatMap(fields)
        }
        for b in [original, other, nil] as [Bookmark?] {
            selection.panel = .bookmark(b)
            var input = [NSTextField]()
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(20))
                if let content = window.attachedSheet?.contentView { input = fields(content) }
                if input.count >= 4 { break }
            }
            let values = input.map(\.stringValue).filter { !$0.isEmpty }
            #expect(Set(values) == Set([b?.name, b?.address, b?.identity, b?.jump].compactMap { $0 }))
            #expect(input.contains { $0 is NSSecureTextField } == (b?.portablePassword == true))
            selection.panel = nil
            for _ in 0..<60 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(20)) }
        }
    }

    @Test @MainActor func commandFFocusesSearchFromTerminal() async throws {
        let work = Workspace(), session = try #require(work.add())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil); session.close() }
        window.contentView = NSHostingView(rootView: MainPage(work: work))
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(150))
        for _ in 0..<2 {
            window.makeFirstResponder(session.screen.view)
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
            #expect(window.performKeyEquivalent(with: key))
            func focused() -> Bool {
                ((window.firstResponder as? NSTextView)?.delegate as? NSTextField)?.placeholderString == "搜索终端历史"
            }
            for _ in 0..<30 where !focused() { try await Task.sleep(for: .milliseconds(20)) }
            #expect(focused())
        }
    }
    // A real hosting window and a real SFTP subsystem; only the first reply is delayed.
    @Test @MainActor func clickDuringSlowListing() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        signal(SIGPIPE, SIG_IGN)
        let work = Workspace(), ssh = Session(2, "fixture", endpoint: Endpoint("fixture"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("electerm-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let fileCount = 2048
        for index in 0..<fileCount {
            try Data().write(to: dir.appendingPathComponent("entry-\(index)"))
        }
        let window = NSWindow(contentRect: NSRect(x: 50, y: 80, width: 1120, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { work.sessions.forEach { $0.close() }; window.orderOut(nil); try? FileManager.default.removeItem(at: dir) }
        let host = NSHostingView(rootView: MainPage(work: work))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        work.sessions.append(ssh); work.choose(ssh)
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        work.toggleSidebar(.files)
        ssh.setFollow(true)
        ssh.screen.receive(Data("\u{1b}]7;file://localhost\(dir.path)\u{7}".utf8))
        let gate = DispatchGroup(); gate.enter()
        ssh.connected(using: DirectoryChannel { _ in
            _ = gate.wait(timeout: .now() + 5)
            return try SFTP(executable: "/usr/libexec/sftp-server", arguments: ["-d", dir.path])
        })
        #expect(ssh.loadingDirectory)
        func click(_ x: CGFloat, _ y: CGFloat) async throws {
            let location = CGPoint(x: x, y: host.bounds.height - y)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            let down = try event(.leftMouseDown), up = try event(.leftMouseUp)
            NSApp.sendEvent(down)
            NSApp.sendEvent(up)
            try await Task.sleep(for: .milliseconds(50))
        }
        // Capture the rendered control, not just its binding. No resize or forced re-layout.
        func pixels(_ x: CGFloat, _ top: CGFloat, _ width: CGFloat, _ height: CGFloat) throws -> Data {
            let rect = NSRect(x: x, y: host.isFlipped ? top : host.bounds.height - top - height,
                              width: width, height: height)
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: image)
            return try #require(image.representation(using: .png, properties: [:]))
        }
        // Hit-test and drag the actual native divider while SFTP is waiting.
        let prefs = Preferences.shared, previousWidth = prefs.object(forKey: "sidebarWidth")
        defer { prefs.set(previousWidth, forKey: "sidebarWidth") }
        let width = CGFloat(prefs.object(forKey: "sidebarWidth") as? Double ?? 224)
        let startX = min(host.bounds.width - 250, max(150, width)) + 4
        for (type, x) in [(NSEvent.EventType.leftMouseDown, startX), (.leftMouseDragged, startX + 60), (.leftMouseUp, startX + 60)] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 220),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(80))
        let expectedWidth = min(host.bounds.width - 250, startX - 4 + 60)
        let savedWidth = prefs.double(forKey: "sidebarWidth")
        #expect(abs(savedWidth - Double(expectedWidth)) < 0.01)
        #expect(host.hitTest(NSPoint(x: expectedWidth + 4, y: 220)) is SidebarGrip.Grip)
        let oldKeepalive = ssh.keepalive, defaultKeepalive = prefs.object(forKey: "keepalive") as? Bool
        try await click(expectedWidth - 15, 79)
        #expect(ssh.keepalive != oldKeepalive && (prefs.object(forKey: "keepalive") as? Bool) == defaultKeepalive)
        // Follow is immediately left of keepalive in the resized SFTP header.
        let followX: CGFloat = expectedWidth - 40, followY: CGFloat = 79
        let checked = try pixels(followX - 16, followY - 7, 32, 14)
        let quickHeader = try pixels(2, 39, 138, 23)
        let files = try pixels(30, 66, 140, 25)
        let start = ContinuousClock.now
        try await click(followX, followY)
        #expect(!ssh.follow && !ssh.loadingDirectory)
        #expect(try pixels(followX - 16, followY - 7, 32, 14) != checked)
        try await click(14, 79) // Bookmarks rail
        #expect(work.sidebar == .bookmarks && !ssh.loadingDirectory)
        #expect(try pixels(30, 66, 140, 25) != files)
        #expect(try pixels(2, 39, 138, 23) == quickHeader)
        #expect(start.duration(to: .now) < .seconds(2))
        ssh.screen.receive(Data("\u{1b}]7;file://host/somewhere\u{7}".utf8))
        gate.leave()
        try await Task.sleep(for: .milliseconds(150))
        #expect(work.sidebar == .bookmarks && ssh.path == "." && !ssh.loadingDirectory)
        try await click(14, 107)
        for _ in 0..<150 where ssh.loadingDirectory { try await Task.sleep(for: .milliseconds(20)) }
        #expect(ssh.entries.includingHidden(true).count == fileCount)
        func fileScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.verticalScroller is ThinScroller { return scroll }
            return view.subviews.lazy.compactMap(fileScroll).first
        }
        let scroll = try #require(fileScroll(host))
        #expect(scroll.verticalScroller?.frame.width == 5)
        let listing = ssh.entries.id
        let populated = try pixels(30, 66, 140, 25)
        try await click(14, 79)
        #expect(work.sidebar == .bookmarks)
        #expect(try pixels(30, 66, 140, 25) != populated)
        let reopen = ContinuousClock.now
        try await click(14, 107)
        #expect(work.sidebar == .files && !ssh.loadingDirectory && ssh.entries.id == listing)
        #expect(try pixels(30, 66, 140, 25) == populated)
        print("SFTP: re-open and capture, including a 50 ms UI settle: " + String(describing: reopen.duration(to: .now)))
        try await click(14, 107) // Collapse; rail buttons keep their original rows.
        #expect(work.sidebar == .hidden)
        try await click(14, 51) // Compact quick connect opens without expanding the sidebar.
        func quickEntryHasFocus() -> Bool {
            NSApp.windows.filter(\.isVisible).contains { window in
                let editor = window.firstResponder as? NSTextView
                return (editor?.delegate as? NSTextField)?.placeholderString == "快速连接"
            }
        }
        for _ in 0..<25 where !quickEntryHasFocus() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(quickEntryHasFocus())
        #expect(work.sidebar == .hidden)
    }

    @Test @MainActor func preferencesReachMountedAndBackgroundSessions() async throws {
        let prefs = Preferences.shared
        let keys = ["cursorStyle", "interfaceTheme", "fontSize", "defaultWrap", "defaultFollow", "defaultMonitor", "keepalive", "keepaliveSeconds"]
        let original = keys.map { prefs.object(forKey: $0) }
        defer { for (key, value) in zip(keys, original) { prefs.set(value, forKey: key) } }
        prefs.set("steadyBlock", forKey: keys[0]); prefs.set("dark", forKey: keys[1])
        prefs.set(13, forKey: keys[2]); prefs.set(true, forKey: keys[3]); prefs.set(true, forKey: keys[4])
        prefs.set(false, forKey: keys[5]); prefs.set(false, forKey: keys[6]); prefs.set(20, forKey: keys[7])
        let work = Workspace(), local = try #require(work.add())
        let ssh = Session(2, "fixture", endpoint: Endpoint("fixture"))
        work.sessions.append(ssh)
        let token = local.connectionID
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil); work.sessions.forEach { $0.close() } }
        window.contentView = NSHostingView(rootView: MainPage(work: work))
        window.orderFront(nil)
        try await Task.sleep(for: .milliseconds(120))
        #expect(window.titlebarAppearsTransparent && window.backgroundColor == NSColor(rgb: 0x151515))
        local.send(Data("printf '\nLIVE_TOKEN_421\n'\r".utf8), broadcast: false)
        func containsMarker() -> Bool {
            local.screen.view.visibleRowsText(0..<local.screen.rows).contains { $0.contains("LIVE_TOKEN_421") }
        }
        for _ in 0..<20 where !containsMarker() { try await Task.sleep(for: .milliseconds(25)) }
        #expect(containsMarker())
        prefs.set("steadyBar", forKey: keys[0]); prefs.set("light", forKey: keys[1])
        prefs.set(16, forKey: keys[2]); prefs.set(false, forKey: keys[3]); prefs.set(false, forKey: keys[4])
        prefs.set(true, forKey: keys[5])
        try await Task.sleep(for: .milliseconds(200))
        for tab in work.sessions {
            #expect(tab.screen.view.terminalStateSnapshot().cursorStyle.tagName == "steadyBar")
            #expect(tab.screen.view.nativeBackgroundColor == NSColor(rgb: 0xf8f9fa))
            #expect(tab.screen.view.font.pointSize == 16 && !tab.wrap)
        }
        #expect(window.backgroundColor == NSColor(rgb: 0xe3e7eb))
        // Sample the toolbar label itself. A correct background can still have white-on-white text.
        let host = try #require(window.contentView)
        func readableLightToolbar() throws -> Bool {
            let rect = NSRect(x: 26, y: host.isFlipped ? 7 : host.bounds.height - 29, width: 47, height: 22)
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: bitmap)
            var darkPixels = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       c.alphaComponent > 0.8, max(c.redComponent, c.greenComponent, c.blueComponent) < 0.5 { darkPixels += 1 }
                }
            }
            return darkPixels > 12
        }
        let panel = NSPanel(contentRect: NSRect(x: 10, y: 10, width: 80, height: 50), styleMask: [.titled],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.orderOut(nil) }
        for target in [window, panel, window] {
            target.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(80))
            #expect(try readableLightToolbar())
        }
        let prior = NSApp.appearance
        defer { NSApp.appearance = prior }
        prefs.set("system", forKey: keys[1])
        for dark in [true, false] {
            NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await Task.sleep(for: .milliseconds(150))
            #expect(window.backgroundColor == NSColor(rgb: dark ? 0x151515 : 0xe3e7eb))
            #expect(work.sessions.allSatisfy { $0.screen.view.nativeBackgroundColor == NSColor(rgb: dark ? 0x1e1e1e : 0xf8f9fa) })
        }
        prefs.set(true, forKey: keys[6]); prefs.set(60, forKey: keys[7])
        #expect(ssh.follow && ssh.monitor && !ssh.keepalive && ssh.keepaliveSeconds == 20)
        let fresh = Session(3, "fixture", endpoint: Endpoint("fixture"))
        defer { fresh.close() }
        #expect(!fresh.follow && fresh.keepalive && fresh.keepaliveSeconds == 60)
        fresh.setFollow(true); fresh.keepalive = false
        #expect(ssh.follow && !ssh.keepalive && prefs.bool(forKey: keys[6]) && !prefs.bool(forKey: keys[4]))
        #expect(local.live && local.connectionID == token && containsMarker())
    }

    @Test @MainActor func doubleClickAcrossTitlebarZoomsOnlyTheWindow() async throws {
        let work = Workspace()
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 880, height: 520),
                                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil); work.sessions.forEach { $0.close() } }
        let available = try #require(window.screen).visibleFrame
        window.setFrame(available, display: false)
        window.contentView = NSHostingView(rootView: MainPage(work: work))
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(100))
        let normal = window.frame
        #expect(normal.width < available.width && normal.height < available.height)
        for (index, x) in [CGFloat(140), window.frame.width - 45].enumerated() {
            let point = NSPoint(x: x, y: (window.contentLayoutRect.maxY + window.frame.height) / 2)
            func click(_ type: NSEvent.EventType) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 2, pressure: 1))
            }
            NSApp.sendEvent(try click(.leftMouseDown))
            try await Task.sleep(for: .milliseconds(350))
            if index == 0 {
                #expect(window.frame.width > normal.width && window.frame.height > normal.height)
                #expect(!window.styleMask.contains(.fullScreen))
            } else { #expect(window.frame == normal) }
        }
    }

    @Test @MainActor func switchingLateTabsPreservesStripPosition() async throws {
        let work = Workspace(), tabs = (1...24).map { Session($0) }
        work.sessions = tabs
        work.choose(tabs[0])
        let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 820, height: 460),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { work.closeAll(); window.orderOut(nil) }
        window.contentView = NSHostingView(rootView: MainPage(work: work))
        window.orderFront(nil)
        func strip(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.horizontalScroller?.frame.height == 5,
               scroll.documentVisibleRect.width < (scroll.documentView?.frame.width ?? 0) { return scroll }
            return view.subviews.lazy.compactMap(strip).first
        }
        for split in [false, true] {
            if split { #expect(work.setPanes([tabs[0].id, tabs[1].id])) }
            try await Task.sleep(for: .milliseconds(120))
            let host = try #require(window.contentView)
            let before = try #require(strip(host))
            let doc = try #require(before.documentView)
            doc.scroll(NSPoint(x: doc.bounds.maxX - before.contentView.bounds.width, y: 0))
            let offset = before.contentView.bounds.minX
            #expect(offset > 0)
            let target = split ? tabs[22] : tabs[23]
            work.choose(target)
            try await Task.sleep(for: .milliseconds(120))
            let after = try #require(strip(host))
            #expect(after === before)
            #expect(abs(after.contentView.bounds.minX - offset) < 1)
            #expect(target.screen.view.window === window)
        }
    }

    @Test @MainActor func statusArrowsPageInBothDirections() async throws {
        let session = Session(1)
        defer { session.close() }
        session.message = String(repeating: "long message ", count: 30)
        let window = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 440, height: 24),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: StatusLine(session: session))
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        func scrolling(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, let doc = scroll.documentView,
               doc.bounds.width > scroll.contentView.bounds.width + 50 { return scroll }
            return view.subviews.lazy.compactMap(scrolling).first
        }
        try await Task.sleep(for: .milliseconds(150))
        let scroll = try #require(scrolling(host))
        for direction in [1, -1] {
            let clip = scroll.contentView
            let point = clip.convert(CGPoint(x: direction == 1 ? clip.bounds.maxX + 11 : clip.bounds.minX - 11,
                                             y: clip.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
            }
            try await Task.sleep(for: .milliseconds(80))
            #expect(direction == 1 ? clip.bounds.minX > 50 : clip.bounds.minX < 1)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ELECTERM_MEASURE_SSH"] != nil))
    @MainActor func measureFirstInteractiveReply() async throws {
        let fixture = try #require(ProcessInfo.processInfo.environment["ELECTERM_SSH_FIXTURE"])
        let endpoint = try JSONDecoder().decode(Bookmark.self, from: Data(contentsOf: URL(fileURLWithPath: fixture + "/bookmark.json")))
        try AppData.prepare(at: URL(fileURLWithPath: fixture))
        let work = Workspace(library: ConnectionLibrary(preferences: Preferences()))
        defer { work.closeAll() }
        var times = [Bool: [Int]]()
        for follow in [false, true, true, false, false, true] {
            Preferences.shared.set(follow, forKey: "defaultFollow")
            let start = ProcessInfo.processInfo.systemUptime
            let s = try #require(work.add(endpoint.address, bookmark: endpoint))
            for _ in 0..<400 where !s.authenticated { try await Task.sleep(for: .milliseconds(20)) }
            try #require(s.authenticated && s.follow == follow)
            s.send(Data(" unset HISTFILE; printf 'ET_%s_READY\\n' BENCH\r".utf8), broadcast: false)
            func ready() -> Bool { s.screen.view.visibleRowsText(0..<s.screen.rows).contains { $0.contains("ET_BENCH_READY") } }
            for _ in 0..<400 where !ready() { try await Task.sleep(for: .milliseconds(10)) }
            try #require(ready())
            times[follow, default: []].append(Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
            work.close(s)
        }
        print("SSH first interactive reply (ms): follow off", times[false]!, "follow on", times[true]!)
    }

    @MainActor private func clickTabStrip(fromEnd dx: CGFloat, in window: NSWindow, root: NSView) throws {
        func strips(_ view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView, let doc = scroll.documentView,
               String(describing: type(of: doc)).contains("NSHostingView"), scroll.hasHorizontalScroller { return [scroll] }
            return view.subviews.flatMap(strips)
        }
        let strip = try #require(strips(root).first), doc = try #require(strip.documentView)
        let point = doc.convert(CGPoint(x: doc.bounds.maxX - dx, y: doc.bounds.midY), to: nil)
        try click(at: point, in: window)
    }

    @MainActor private func click(at point: NSPoint, in window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        }
    }

    @Test @MainActor func newLocalShowsPromptFromSingleSSH() async throws {
        NSApplication.shared.setActivationPolicy(.accessory); NSApp.finishLaunching()
        let work = Workspace(library: ConnectionLibrary(preferences: Preferences()))
        let ssh = Session(2, "SSH", endpoint: Endpoint("fixture"))
        work.sessions = [ssh]; work.choose(ssh); work.toggleSidebar(.files)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSHostingView(rootView: MainPage(work: work))
        window.contentView = root; window.makeKeyAndOrderFront(nil)
        defer { work.closeAll(); window.orderOut(nil) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = "LOCAL_READY>"
        try Data("unset HISTFILE\nPROMPT='\(marker) '\n".utf8).write(to: dir.appendingPathComponent(".zshrc"))
        func openLocal(toolbar: Bool) throws {
            let env = ProcessInfo.processInfo.environment
            setenv("ZDOTDIR", dir.path, 1); setenv("SHELL", "/bin/zsh", 1)
            defer {
                for key in ["ZDOTDIR", "SHELL"] {
                    if let old = env[key] { setenv(key, old, 1) } else { unsetenv(key) }
                }
            }
            if toolbar {
                try click(at: root.convert(NSPoint(x: 130, y: 18), to: nil), in: window)
            } else { try clickTabStrip(fromEnd: 17, in: window, root: root) }
        }
        try await Task.sleep(for: .milliseconds(150))
        let pane = try #require(ssh.screen.view.superview as? TerminalHost)
        for toolbar in [false, true] {
            try openLocal(toolbar: toolbar)
            let local = try #require(work.current)
            try #require(local !== ssh && local.endpoint == nil)
            let view = local.screen.view
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(25))
                if view.visibleRowsText(0..<local.screen.rows).contains(where: { $0.contains(marker) }) { break }
            }
            #expect(view.visibleRowsText(0..<local.screen.rows).contains { $0.contains(marker) })
            // Inspect composited pixels; asking the terminal to draw here would mask a missing frame.
            func promptPainted() -> Bool {
                let rect = view.convert(NSRect(x: 1, y: view.bounds.maxY - 23, width: 200, height: 22), to: root)
                guard let ctx = CGContext(data: nil, width: 200, height: 22, bitsPerComponent: 8, bytesPerRow: 800,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                      let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return false }
                ctx.translateBy(x: -rect.minX, y: -rect.minY)
                root.layer?.render(in: ctx)
                return (0..<180).filter { x in (0..<22).contains { y in
                    abs(Int(data[y * 800 + x * 4]) - Int(data[y * 800 + 199 * 4])) > 60
                } }.count > 32 // The caret alone is at most one cell wide.
            }
            for _ in 0..<20 where !promptPainted() { try await Task.sleep(for: .milliseconds(50)) }
            #expect(promptPainted())
            #expect(view.superview === pane && view.window === window)
            #expect(window.firstResponder === view)
            #expect(view.visibleRect.width > root.bounds.width / 2 && view.visibleRect.height > root.bounds.height / 2)
            work.close(local)
            try await Task.sleep(for: .milliseconds(100))
            #expect(work.current === ssh && ssh.screen.view.superview === pane)
        }
    }

    // With ELECTERM_SSH_FIXTURE this also checks live SSH PTYs and SFTP, using a
    // private sshd fixture. Otherwise exercise the same mouse path with session fixtures.
    @Test @MainActor func plusThenCloseKeepsThreeSSHConnections() async throws {
        let work = Workspace(library: ConnectionLibrary(preferences: Preferences()))
        let fixture = ProcessInfo.processInfo.environment["ELECTERM_SSH_FIXTURE"]
        defer { work.closeAll() }
        if let fixture { try AppData.prepare(at: URL(fileURLWithPath: fixture)) }
        var ssh = [Session]()
        for i in 1...3 {
            if let fixture {
                let b = try JSONDecoder().decode(Bookmark.self, from: Data(contentsOf: URL(fileURLWithPath: fixture + "/bookmark.json")))
                let s = try #require(work.add(b.address, bookmark: b))
                for _ in 0..<200 where !s.authenticated { try await Task.sleep(for: .milliseconds(25)) }
                try #require(s.authenticated)
                ssh.append(s)
            } else {
                let s = Session(i, "SSH\(i)", endpoint: Endpoint("fixture"))
                work.sessions.append(s); work.choose(s); ssh.append(s)
            }
        }
        let tokens = ssh.map(\.connectionID)
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1200, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); work.closeAll() }
        let host = NSHostingView(rootView: MainPage(work: work))
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        func clickFromEnd(_ dx: CGFloat) async throws {
            try await Task.sleep(for: .milliseconds(100))
            try clickTabStrip(fromEnd: dx, in: window, root: host)
            try await Task.sleep(for: .milliseconds(80))
        }
        for split in [false, true] {
            if split { try #require(work.setPanes([ssh[0].id, ssh[2].id])) }
            try await clickFromEnd(17) // plus at end of first pane's tab strip
            try #require(work.sessions.count == 4 && work.current?.endpoint == nil)
            try await clickFromEnd(49) // close on the new Local, immediately left of plus
            try #require(work.sessions.map(\.id) == ssh.map(\.id))
            #expect(work.current?.endpoint != nil && work.sessions.map(\.connectionID) == tokens)
            #expect(window.isVisible && host.window === window)
        }
        if fixture != nil {
            for (i, s) in ssh.enumerated() {
                work.choose(s)
                let marker = "ELECTERM_\(i)_OK"
                let directory = ["/tmp", "/", "/usr"][i]
                s.send(Data(" unset HISTFILE; cd \(directory); printf 'ELECTERM_%d_OK\\n' \(i)\r".utf8), broadcast: false)
                for _ in 0..<100 where !s.screen.view.visibleRowsText(0..<s.screen.rows).contains(where: { $0.contains(marker) }) {
                    try await Task.sleep(for: .milliseconds(25))
                }
                #expect(s.screen.view.visibleRowsText(0..<s.screen.rows).contains { $0.contains(marker) })
                if ProcessInfo.processInfo.environment["ELECTERM_CHECK_LINUX_FOLLOW"] != nil {
                    for _ in 0..<200 where s.path != directory { try await Task.sleep(for: .milliseconds(25)) }
                    #expect(s.path == directory)
                }
                s.refresh("/tmp")
                for _ in 0..<100 where s.loadingDirectory { try await Task.sleep(for: .milliseconds(25)) }
                #expect(s.live && s.authenticated && s.path.hasSuffix("/tmp"))
            }
        }
        window.close()
        #expect(work.sessions.isEmpty)
    }

    @Test @MainActor func rendersOnlyChosenTerminals() async throws {
        let work = Workspace(), local = try #require(work.add())
        let tabs = (2...5).map { Session($0) }
        let window = NSWindow(contentRect: NSRect(x: 80, y: 90, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { work.sessions.forEach { $0.close() }; window.orderOut(nil) }
        window.contentView = NSHostingView(rootView: MainPage(work: work))
        window.orderFront(nil)
        try await Task.sleep(for: .milliseconds(80))
        #expect(local.screen.view.window === window)
        work.sessions.append(contentsOf: tabs)
        let chosen = [tabs[3], tabs[0], tabs[2], local]
        let layouts = [chosen, Array(chosen.prefix(3)), Array(chosen.prefix(2)), [chosen[0]],
                       [local, tabs[0], tabs[2], tabs[3]], [tabs[2], tabs[3], local], [tabs[1]]]
        for visible in layouts {
            #expect(work.setPanes(visible.map(\.id)))
            try await Task.sleep(for: .milliseconds(100))
            for session in work.sessions {
                let view = session.screen.view
                #expect((view.window === window) == visible.contains { $0.id == session.id },
                        "tab \(session.number), layout \(visible.map(\.number))")
            }
            let frames = visible.map { $0.screen.view.convert($0.screen.view.bounds, to: nil) }
            #expect(frames.allSatisfy { $0.width >= 48 && $0.height >= 32 })
            for (i, frame) in frames.enumerated() {
                #expect(frames.dropFirst(i + 1).allSatisfy { !frame.intersects($0) })
            }
        }
        work.choose(local)
        for tab in tabs { work.close(tab) }
        try await Task.sleep(for: .milliseconds(80))
        #expect(work.sessions.count == 1 && local.screen.view.window === window)
    }
}
