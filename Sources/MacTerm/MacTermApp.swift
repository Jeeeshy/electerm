import SwiftUI
import TerminalPTY

enum Pane { case bookmarks, files, hidden }

@MainActor final class Workspace: ObservableObject {
    @Published var sessions: [Session] = []
    @Published var selected: UUID?
    @Published private(set) var splitIDs: [UUID] = []
    // Each open tab belongs to one pane; switching tabs only changes that pane's visible ID.
    private var group: [UUID: UUID] = [:]
    func paneID(for session: Session) -> UUID? { group[session.id] }
    func tabs(in pane: UUID) -> [Session] {
        splitIDs.isEmpty ? sessions : sessions.filter { group[$0.id] == group[pane] }
    }
    var visibleSessions: [Session] {
        splitIDs.isEmpty ? [current].compactMap { $0 } : splitIDs.compactMap { id in sessions.first { $0.id == id } }
    }
    private func updateVisibility(from previous: [Session]) {
        let now = visibleSessions
        for tab in previous where !now.contains(where: { $0 === tab }) { tab.setPaneVisible(false) }
        for tab in now { tab.setPaneVisible(true) }
    }
    @Published private(set) var sidebar: Pane = .bookmarks
    func toggleSidebar(_ choice: Pane) {
        sidebar = sidebar == choice ? .hidden : choice
        current?.setFilesVisible(sidebar == .files)
    }
    @Published var sendToAll = false
    let library: ConnectionLibrary
    private var serial = 0
    var current: Session? { sessions.first { $0.id == selected } }
    init(library: ConnectionLibrary? = nil) { self.library = library ?? .shared }
    @discardableResult func add(_ address: String = "", bookmark: Bookmark? = nil) -> Session? {
        let endpoint = Endpoint(address)
        guard address.isEmpty || endpoint != nil else { return nil }
        serial += 1
        let s = Session(serial, address, endpoint: endpoint, bookmark: bookmark)
        let item = bookmark.map { RecentConnection.bookmark($0.id) } ?? (endpoint == nil ? .local : .address(address.trimmingCharacters(in: .whitespacesAndNewlines)))
        s.didConnect = { [weak library] in library?.record(item) }
        if endpoint == nil { s.localDidExit = { [weak self, weak s] in if let s { self?.close(s) } } }
        s.activatePane = { [weak self, weak s] in if let s { self?.choose(s) } }
        s.revealSFTP = { [weak self, weak s] in
            guard let self, let s, self.current === s, self.sidebar != .files else { return }
            self.toggleSidebar(.files)
        }
        s.broadcast = { [weak self, weak s] input in
            guard let self, self.sendToAll else { return }
            for other in self.sessions where other.id != s?.id && other.live {
                switch input {
                case let .bytes(bytes): other.send(bytes, broadcast: false)
                case let .paste(text): other.paste(text, broadcast: false)
                }
            }
        }
        if let pane = selected ?? splitIDs.first, let owner = group[pane] { group[s.id] = owner }
        s.opener = current
        sessions.append(s); choose(s); s.start()
        return s
    }
    func choose(_ s: Session) {
        guard sessions.contains(where: { $0 === s }), selected != s.id else { return }
        let before = visibleSessions
        var host = splitIDs.isEmpty ? current?.screen.view.superview as? TerminalHost : nil
        if !splitIDs.contains(s.id), let index = splitIDs.firstIndex(where: { group[$0] == group[s.id] }) {
            host = sessions.first { $0.id == splitIDs[index] }?.screen.view.superview as? TerminalHost
            splitIDs[index] = s.id
        }
        current?.select(false)
        s.setFilesVisible(sidebar == .files)
        selected = s.id; s.select(true)
        updateVisibility(from: before)
        let view = s.screen.view
        if let host { host.mount(view) } else { view.window?.makeFirstResponder(view) }
    }
    @discardableResult func moveTab(_ id: UUID, to target: UUID) -> Bool {
        guard group[id] == group[target], let from = sessions.firstIndex(where: { $0.id == id }),
              let to = sessions.firstIndex(where: { $0.id == target }) else { return false }
        if from != to { sessions.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to) }
        return true
    }
    func close(_ s: Session) {
        guard let index = sessions.firstIndex(where: { $0.id == s.id }) else { return }
        let before = visibleSessions
        defer { updateVisibility(from: before) }
        s.close()
        sessions.remove(at: index)
        let owner = group.removeValue(forKey: s.id)
        var next: UUID?
        if let slot = splitIDs.firstIndex(of: s.id) {
            if let sibling = s.opener.flatMap({ tab in sessions.contains(where: { $0 === tab }) && group[tab.id] == owner ? tab : nil })
                ?? sessions[..<index].last(where: { group[$0.id] == owner }) ?? sessions[index...].first(where: { group[$0.id] == owner }) {
                splitIDs[slot] = sibling.id; next = sibling.id
            } else { splitIDs.remove(at: slot); next = splitIDs.first }
            if splitIDs.count < 2 { cancelSplit() }
        }
        if sessions.isEmpty { selected = nil }
        else if selected == s.id {
            choose(sessions.first { $0.id == next } ?? sessions[min(index, sessions.count - 1)])
        }
    }
    func closeAll() {
        sessions.forEach { $0.close() }
        sessions.removeAll(); selected = nil; cancelSplit()
    }
    func cancelSplit() {
        let before = visibleSessions
        defer { updateVisibility(from: before) }
        group.removeAll()
        splitIDs = []
    }
    @discardableResult func setPanes(_ ids: [UUID]) -> Bool {
        guard (1...4).contains(ids.count), Set(ids).count == ids.count,
              ids.allSatisfy({ id in sessions.contains { $0.id == id } }),
              let first = sessions.first(where: { $0.id == ids[0] }) else { return false }
        let before = visibleSessions
        defer { updateVisibility(from: before) }
        if ids.count == 1 { cancelSplit() }
        else if ids != splitIDs {
            let old = group
            group = Dictionary(uniqueKeysWithValues: sessions.map { tab in
                let owner = ids.contains(tab.id) ? tab.id : ids.first { old[$0] != nil && old[$0] == old[tab.id] } ?? ids[0]
                return (tab.id, owner)
            })
            splitIDs = ids
        }
        if !ids.contains(where: { $0 == selected }) { choose(first) }
        return true
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ sender: NSApplication, shouldSaveSecureApplicationState coder: NSCoder) -> Bool { false }
    func application(_ sender: NSApplication, shouldRestoreSecureApplicationState coder: NSCoder) -> Bool { false }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true)
    }
}

private struct TerminalWindow: View {
    @StateObject private var work = Workspace()
    var body: some View {
        ZStack { MainPage(work: work) }
            .frame(minWidth: 620, minHeight: 340)
            .focusedSceneObject(work)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in work.closeAll() }
    }
}

private struct TerminalCommands: Commands {
    @FocusedObject private var work: Workspace?
    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("新建本地终端") { work?.add() }.keyboardShortcut("t").disabled(work == nil)
            Button("关闭当前标签") { if let work, let s = work.current { work.close(s) } }
                .keyboardShortcut("w", modifiers: [.command, .shift]).disabled(work?.current == nil)
        }
    }
}

@main struct MacTermApp: App {
    init() {
        signal(SIGPIPE, SIG_IGN)
        let env = ProcessInfo.processInfo.environment
        if CommandLine.arguments.count == 2, let socket = env["ELECTERM_ASKPASS_SOCKET"],
           let prompt = env["ELECTERM_ASKPASS_PROMPT"] {
            exit(term_askpass(socket, prompt, CommandLine.arguments[1]))
        }
        if CommandLine.arguments.contains("--verify-terminal") {
            let engine = Screen()
            engine.receive(Data("SWIFTTERM_READY".utf8))
            let ok = engine.view.visibleRowsText(0..<engine.rows).contains("SWIFTTERM_READY")
            engine.close()
            exit(ok ? EXIT_SUCCESS : EXIT_FAILURE)
        }
        do { try AppData.prepare() }
        catch {
            NSAlert(error: error).runModal(); exit(EXIT_FAILURE)
        }
    }
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        WindowGroup("electerm", id: "terminal") { TerminalWindow() }
            .defaultSize(WindowTitleTint.defaultContentSize)
            .commands { TerminalCommands() }
    }
}
