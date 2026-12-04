import SwiftUI
import Testing
@testable import MacTerm

@Suite(.serialized) struct TabInteractionTests {
    @Test @MainActor func dragPreviewsWithoutSwitchingAndEscapeCancels() async throws {
        NSApplication.shared.setActivationPolicy(.accessory); NSApp.finishLaunching(); NSApp.activate(ignoringOtherApps: true)
        let work = Workspace(), tabs = (1...4).map { Session($0) }
        work.sessions = tabs; work.choose(tabs[2])
        let window = NSWindow(contentRect: NSRect(x: 60, y: 80, width: 980, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: MainPage(work: work))
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { work.closeAll(); window.orderOut(nil) }
        func hits(_ v: NSView) -> [TabPointer.Hit] {
            if let hit = v as? TabPointer.Hit { return [hit] }
            return v.subviews.flatMap(hits)
        }
        try await Task.sleep(for: .milliseconds(100))
        let cells = hits(host).sorted { $0.convert($0.bounds, to: nil).midX < $1.convert($1.bounds, to: nil).midX }
        try #require(cells.count == 4)
        let points = cells.map { $0.convert(NSPoint(x: 20, y: 10), to: nil) }
        func mouse(_ type: NSEvent.EventType, _ point: NSPoint) throws {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        }
        for cancel in [true, false] {
            try mouse(.leftMouseDown, points[0]); try mouse(.leftMouseDragged, points[2])
            try await Task.sleep(for: .milliseconds(160))
            #expect(work.sessions.map(\.id) == tabs.map(\.id))
            if cancel {
                NSApp.sendEvent(try #require(NSEvent.keyEvent(with: .keyDown, location: points[2], modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
            }
            try mouse(.leftMouseUp, points[2])
            #expect(work.current === tabs[2])
            #expect(work.sessions.map(\.number) == (cancel ? [1,2,3,4] : [2,3,1,4]))
        }
    }

    @Test @MainActor func outputLightsOnceUntilVisibleInAnyPane() async throws {
        let work = Workspace(), writer = Session(1), other = Session(2)
        work.sessions = [writer, other]; work.choose(writer)
        defer { work.closeAll() }
        var changes = [Bool]()
        let observer = writer.outputBadge.$unread.dropFirst().sink { changes.append($0) }
        defer { observer.cancel() }
        work.choose(other)
        writer.start()
        func emit(_ n: Int) async throws {
            let marker = "batch:" + String(n)
            writer.send(Data(" printf 'batch:%d' \(n)\r".utf8), broadcast: false)
            for _ in 0..<150 {
                if writer.screen.view.visibleRowsText(0..<writer.screen.rows).contains(where: { $0.contains(marker) }) { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("PTY did not output \(marker)")
        }
        try await emit(1); try await emit(2)
        #expect(changes == [true])
        try #require(work.setPanes([other.id, writer.id]))
        try await emit(3)
        #expect(work.current === other && changes == [true, false])
        work.cancelSplit()
        try await emit(4)
        #expect(changes == [true, false, true])
        work.choose(writer)
        #expect(!writer.outputBadge.unread)
    }

    @Test @MainActor func tabWidthsUseAvailableSpaceBeforeScrolling() async throws {
        let work = Workspace(), address = "sunhaoyou@10.61.2.126:2222"
        let tabs = (1...12).map { i in i == 1 ? Session(i, address, endpoint: Endpoint(address)) : Session(i) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 710, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: TerminalPanes(work: work, chrome: .clear))
        window.contentView = host; window.orderFront(nil)
        defer { work.closeAll(); window.orderOut(nil) }
        var natural: CGFloat = 0
        for count in [1, 2, 7, 12] {
            work.sessions = Array(tabs.prefix(count)); work.choose(tabs[0])
            try await Task.sleep(for: .milliseconds(120))
            let hit = try #require(tabHit(host, id: tabs[0].id))
            let scroll = try #require(hit.enclosingScrollView), doc = try #require(scroll.documentView)
            let width = hit.bounds.width + TabPointer.closeWidth
            let center = hit.convert(hit.bounds, to: scroll.contentView).midY
            #expect(abs(center - scroll.contentView.bounds.midY) <= 1)
            if count == 1 { natural = width; #expect(width > 160) }
            if count == 2 { #expect(width == natural) }
            if count == 7 { #expect(width < natural && width > ceil(natural / 2)) }
            if count == 12 { #expect(width == ceil(natural / 2)) }
            #expect((doc.bounds.width > scroll.contentSize.width + 1) == (count == 12))
        }
    }

    @Test @MainActor func tabHintWaitsOneSecondAndCancelsOnExit() async throws {
        let host = "engineer@build.example:2222"
        let bookmark = Bookmark(name: "完整的测试环境书签名称", address: host)
        let session = Session(7, host, endpoint: Endpoint(host), bookmark: bookmark)
        let work = Workspace(); work.sessions = [session]; work.choose(session)
        let window = NSWindow(contentRect: NSRect(x: 80, y: 200, width: 710, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSHostingView(rootView: TerminalPanes(work: work, chrome: .clear))
        window.contentView = root; window.makeKeyAndOrderFront(nil)
        defer { work.closeAll(); window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(100))
        let hit = try #require(tabHit(root, id: session.id)), original = try #require(hit.input)
        let event = try #require(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, trackingNumber: 0, userData: nil))
        #expect(original.hint() == "#7 · 完整的测试环境书签名称\nSSH · " + host)
        // Sample below the strip, away from the cursor: prove the tooltip isn't clipped by its scroller.
        func pixels() throws -> Data {
            let rect = NSRect(x: 24, y: root.isFlipped ? 38 : root.bounds.height - 56, width: 110, height: 18)
            let rep = try #require(root.bitmapImageRepForCachingDisplay(in: rect))
            root.cacheDisplay(in: rect, to: rep)
            return try #require(rep.representation(using: .png, properties: [:]))
        }
        let originalPixels = try pixels()
        hit.mouseEntered(with: event)
        try await Task.sleep(for: .milliseconds(350))
        hit.mouseExited(with: event)
        hit.mouseEntered(with: event)
        try await Task.sleep(for: .milliseconds(800))
        #expect(try pixels() == originalPixels)
        try await Task.sleep(for: .milliseconds(350))
        #expect(try pixels() != originalPixels)
        hit.mouseExited(with: event)
        try await Task.sleep(for: .milliseconds(80))
        #expect(try pixels() == originalPixels)
    }

    @MainActor private func tabHit(_ view: NSView, id: UUID) -> TabPointer.Hit? {
        if let hit = view as? TabPointer.Hit, hit.input?.id == id { return hit }
        return view.subviews.lazy.compactMap { tabHit($0, id: id) }.first
    }

    @Test @MainActor func localTitleMatchesLaunchedShell() async throws {
        for name in ["bash", "zsh"] {
            let previous = ProcessInfo.processInfo.environment["SHELL"]
            setenv("SHELL", "/bin/" + name, 1)
            let tab = Session(1)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
            tab.start(); defer { tab.close() }
            #expect(tab.title == "local(" + name + ")")
            tab.send(Data(#" unset HISTFILE; printf 'shell=%s' "${ZSH_VERSION:+zsh}${BASH_VERSION:+bash}""#.utf8) + Data([13]), broadcast: false)
            func matched() -> Bool { tab.screen.view.visibleRowsText(0..<tab.screen.rows).contains { $0.contains("shell=" + name) } }
            for _ in 0..<100 where !matched() { try await Task.sleep(for: .milliseconds(20)) }
            #expect(matched())
        }
    }

    @Test @MainActor func shellHomeEndAndApplicationKeys() throws {
        let s = Session(1); s.start(); defer { s.close() }
        var keys = [Data]()
        s.broadcast = { if case let .bytes(data) = $0 { keys.append(data) } }
        func press(_ home: Bool) throws {
            let text = String(UnicodeScalar(home ? NSHomeFunctionKey : NSEndFunctionKey)!)
            s.screen.view.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.function], timestamp: 0, windowNumber: 0, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: home ? 115 : 119)))
        }
        try press(true); try press(false)
        #expect(keys == [Data([1]), Data([5])]); keys.removeAll()
        s.screen.receive(Data("\u{1b}[?1049h\u{1b}[?1h".utf8))
        try press(true); try press(false)
        #expect(keys == [Data("\u{1b}OH".utf8), Data("\u{1b}OF".utf8)])
    }

    // Opt in: runs a real, continuously writing local PTY, and separately measures idle tabs.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ELECTERM_TAB_BENCH"] != nil))
    @MainActor func switchAfterDwell() async throws {
        NSApplication.shared.setActivationPolicy(.accessory); NSApp.finishLaunching(); NSApp.activate(ignoringOtherApps: true)
        let work = Workspace(library: ConnectionLibrary(preferences: Preferences()))
        let previousShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let samples = (1...16).map { Session($0) }; samples[0].start()
        if let previousShell { setenv("SHELL", previousShell, 1) } else { unsetenv("SHELL") }
        work.sessions = samples; work.choose(samples[0])
        let window = NSWindow(contentRect: NSRect(x: 60,y: 80,width: 950,height: 530),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { work.closeAll(); window.orderOut(nil) }
        let host = NSHostingView(rootView: MainPage(work: work))
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        func tabScroll(_ v: NSView) -> NSScrollView? {
            if let s = v as? NSScrollView, s.horizontalScroller?.frame.height == 5 { return s }
            return v.subviews.lazy.compactMap(tabScroll).first
        }
        for busy in [false, true] {
            if busy { samples[0].send(Data("exec /usr/bin/yes 'busy output 123456789012345678901234567890'\r".utf8), broadcast: false) }
            for (i,delay) in [1500,1500,80,80].enumerated() {
                let expected = samples[i.isMultiple(of: 2) ? 1 : 0]
                let clock = ContinuousClock(), due = clock.now.advanced(by:.milliseconds(delay))
                try await clock.sleep(until:due)
                let doc = try #require(tabScroll(host)?.documentView)
                let hit = try #require(tabHit(doc, id: expected.id))
                let point = hit.convert(NSPoint(x: 16, y: hit.bounds.midY), to:nil)
                let clicked = clock.now
                for kind in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
                    window.sendEvent(try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil,eventNumber: i+1,clickCount: 1,pressure: 1)))
                }
                for _ in 0..<150 where window.firstResponder !== expected.screen.view { try await Task.sleep(for:.milliseconds(3)) }
                #expect(work.current === expected && window.firstResponder === expected.screen.view)
                let focused = clock.now
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                print("switch busy=\(busy) to=\(expected.number) dwell=\(delay) ms: focus \(clicked.duration(to:focused)), display pass \(clicked.duration(to:clock.now))")
            }
        }
    }
}
