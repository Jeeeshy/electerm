import SwiftUI
import UniformTypeIdentifiers

enum TerminalInput { case bytes(Data), paste(String) }

@MainActor final class OutputBadge: ObservableObject {
    @Published var unread = false
}

@MainActor final class Session: ObservableObject, Identifiable {
    let id = UUID(), screen = Screen()
    let number: Int, address: String
    let bookmark: Bookmark?
    private var passwordChannel: PasswordChannel?
    let endpoint: Endpoint?
    let outputBadge = OutputBadge()
    private var paneVisible = true, visibilityEpoch: UInt = 0
    func setPaneVisible(_ visible: Bool) {
        guard visible != paneVisible else { return }
        paneVisible = visible; visibilityEpoch &+= 1
        if visible {
            terminal?.onNextOutput(nil)
            if outputBadge.unread { outputBadge.unread = false }
        } else { terminal?.onNextOutput(outputNotice()) }
    }
    private func outputNotice() -> PseudoTerminal.OutputNotice? {
        guard !paneVisible, !outputBadge.unread else { return nil }
        let epoch = visibilityEpoch, token = generation
        return { [weak self] in
            guard let self, self.visibilityEpoch == epoch, self.generation == token else { return }
            self.outputBadge.unread = true
        }
    }
    static func localShell() -> String {
        let path = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        return path.hasPrefix("/") ? path : "/bin/zsh"
    }
    static func localTitle(_ shell: String) -> String { "local(" + (shell as NSString).lastPathComponent + ")" }
    let title: String
    private let shellPath: String?
    private var filesVisible = false
    @Published private(set) var live = false
    @Published private(set) var follow = Preferences.shared.object(forKey: "defaultFollow") as? Bool ?? true
    @Published var keepalive = Preferences.shared.object(forKey: "keepalive") as? Bool ?? true
    private(set) var loginKeepalive = false
    var keepalivePending: Bool { live && keepalive != loginKeepalive }
    let keepaliveSeconds = Preferences.shared.object(forKey: "keepaliveSeconds") as? Int ?? 30
    @Published var wrap = Preferences.shared.object(forKey: "defaultWrap") as? Bool ?? true
    @Published var path = "."
    @Published private(set) var entries = FileListing()
    @Published var message = ""
    @Published var working = false
    @Published var monitor = false { didSet { if monitor != oldValue { resetSample() } } }
    @Published var memory = "—"
    var didConnect: (() -> Void)?
    weak var opener: Session?
    var localDidExit: (() -> Void)?
    var revealSFTP: (() -> Void)?
    private var revealAfterLogin = false
    private var loginStarted: TimeInterval?
    private var shell: MuxShell?
    private var loggedOut = false
    private var masterWatch: DispatchSourceFileSystemObject?
    var activatePane: (() -> Void)?
    var broadcast: ((TerminalInput) -> Void)?
    var isSelected: Bool { active }
    private var terminal: PseudoTerminal?, remote: Remote?
    private var generation: UUID { connectionID }
    private(set) var connectionID = UUID()
    let transferStatus = TransferStatus()
    private var transferControl: TransferControl?
    private var browser: DirectoryChannel?
    private var hasListing = false
    private var followingRequest = false
    private var readingDirectory = false
    var loadingDirectory: Bool { requestedDirectory != nil }
    @Published private var requestedDirectory: String?
    private var listing = UUID(), cwd: String?, shellPID: Int?, pending: DispatchWorkItem?
    @Published private(set) var authenticated = false
    private var active = true, probePending = false, probing = false
    private var outputChecks = 0
    private var lastOutput = TimeInterval.zero
    private var shellReported = false, attemptedPID = false, mayProbe = false
    @Published private(set) var probeUnavailable = false
    private var prevCPU: CPUTicks?, sampleEpoch = UUID(), sampling = false
    @Published private(set) var cpuLabel = "采样中"
    func resetSample() {
        sampleEpoch = UUID(); prevCPU = nil
        if cpuLabel != "采样中" { cpuLabel = "采样中" }
        if memory != "—" { memory = "—" }
    }
    init(_ number: Int, _ address: String = "", endpoint: Endpoint? = nil, bookmark: Bookmark? = nil) {
        let shellPath = endpoint == nil ? Self.localShell() : nil
        self.shellPath = shellPath
        self.title = bookmark?.name ?? shellPath.map(Self.localTitle) ?? address
        self.bookmark = bookmark
        self.number = number; self.address = address; self.endpoint = endpoint
        monitor = endpoint != nil && Preferences.shared.bool(forKey: "defaultMonitor")
        screen.view.session = self
        screen.directory = { [weak self] dir in
            guard let self, self.endpoint != nil else { return }
            let changed = self.cwd != dir
            self.cwd = dir; self.shellReported = true
            if self.probeUnavailable { self.probeUnavailable = false }
            self.probePending = false; self.outputChecks = 0
            self.listing = UUID()
            self.pending?.cancel(); self.pending = nil
            if changed && self.follow && self.active && self.filesVisible && (self.requestedDirectory ?? self.path) != dir {
                self.refresh(dir, following: true)
            }
        }
    }
    func start() {
        if live || terminal != nil || remote != nil { stop() }
        let token = generation
        loggedOut = false
        if !message.isEmpty { message = "" }
        cwd = nil; shellPID = nil; shellReported = false; attemptedPID = false; mayProbe = false; probeUnavailable = false
        if path != "." { path = "." }
        if !entries.includingHidden(true).isEmpty { entries = FileListing() }
        do {
            let cmd: String, args: [String]
            if let endpoint {
                revealAfterLogin = true
                loginStarted = ProcessInfo.processInfo.systemUptime
                message = "正在连接 SSH：" + endpoint.target
                let link = try Remote(endpoint)
                remote = link
                if let b = bookmark, b.portablePassword == true {
                    let target = (endpoint.user ?? NSUserName()) + "@" + endpoint.host
                    let secret = try PasswordVault.shared.read(b.account, password: PasswordVault.prompt)
                    passwordChannel = try PasswordChannel(directory: link.directory, target: target) { secret }
                }
                cmd = "/usr/bin/ssh"
                let prefs = Preferences.shared
                loginKeepalive = keepalive
                args = link.login(keepalive: keepalive, interval: keepaliveSeconds,
                                  timeout: prefs.integer(forKey: "connectTimeout"), bookmark: bookmark)
            } else {
                cmd = shellPath ?? "/bin/zsh"; args = ["-l"]
            }
            let sender = screen.view.feedSender
            var firstOutput = outputNotice()
            if endpoint == nil, paneVisible {
                firstOutput = { [weak self] in
                    guard let self, self.generation == token, self.paneVisible else { return }
                    self.screen.view.presentShellFrame()
                }
            }
            terminal = try PseudoTerminal(path: cmd, arguments: args, directory: remote?.directory.path ?? NSHomeDirectory(), environment: passwordChannel?.environment ?? [:], cols: screen.cols, rows: screen.rows,
                                          firstOutput: firstOutput, parse: { sender.feed(byteArray: Array($0)[...]) },
                                          output: endpoint == nil ? nil : { [weak self] _ in
                guard let self, self.generation == token else { return }
                self.screen.deliverDirectory()
                // SSH can publish its socket before the interactive session produces output.
                // Initial discovery also waits for SFTP's first listing; neither gates terminal I/O.
                if self.authenticated && !self.mayProbe {
                    self.mayProbe = true
                    if self.hasListing && !self.shellReported { self.probePending = true }
                }
                if self.outputChecks > 0 && self.active && self.follow && self.filesVisible {
                    self.lastOutput = ProcessInfo.processInfo.systemUptime
                    self.probePending = true
                }
                if self.probePending { self.scheduleProbe() }
            }, ended: { [weak self] in
                guard let self, self.generation == token else { return }
                if let localDidExit = self.localDidExit { localDidExit(); return }
                let logout = self.loggedOut
                self.stop()
                if logout, let host = self.endpoint?.host {
                    self.screen.receive(Data("\r\n与 \(host) 的连接已关闭。".utf8))
                }
                self.screen.ended(logout ? "已注销" : "连接已断开")
            })
            passwordChannel?.pid = terminal?.pid ?? 0
            screen.view.replies.bind(terminal)
            screen.setWrap(wrap)
            live = true
            if remote != nil { waitForMaster(token) } else { didConnect?() }
        } catch {
            stop(); message = error.localizedDescription; screen.ended("启动失败")
        }
    }
    private func waitForMaster(_ token: UUID) {
        guard token == generation, let remote else { return }
        let ready = { [weak self] in
            guard let self, self.generation == token, !self.authenticated else { return }
            guard let terminal = self.terminal, self.shell == nil else { return }
            self.masterWatch?.cancel(); self.masterWatch = nil
            do {
                self.shell = try MuxShell(path: remote.clientSocket, terminal: terminal, opened: { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.connected(using: DirectoryChannel { try SFTP(remote, control: $0) })
                }, ended: { [weak self] logout, error in
                    guard let self, self.generation == token else { return }
                    self.loggedOut = logout
                    if let error { self.screen.receive(Data(("\r\n" + error + "\r\n").utf8)) }
                    self.abortFileTransfer()
                    remote.closeChannels()
                    // Let PTY EOF deliver all final bytes before the reconnect prompt.
                    terminal.terminateMaster()
                })
            } catch {
                self.screen.receive(Data(("\r\nSSH: " + error.localizedDescription + "\r\n").utf8))
                terminal.terminateMaster()
            }
        }
        masterWatch = remote.observeMaster(ready)
        if masterWatch == nil {
            // Descriptor exhaustion must not leave a usable SSH session stuck waiting.
            if FileManager.default.fileExists(atPath: remote.socket) { ready() }
            else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.waitForMaster(token) } }
        }
    }
    func connected(using channel: DirectoryChannel) {
        masterWatch?.cancel(); masterWatch = nil
        passwordChannel = nil
        browser = channel; authenticated = true; didConnect?()
        if let loginStarted {
            message = String(format: "SSH 已连接 · %.2f 秒", ProcessInfo.processInfo.systemUptime - loginStarted)
        }
        resumePane()
        if revealAfterLogin && active { revealSFTP?() }
        revealAfterLogin = false
    }
    private func abortFileTransfer() {
        if transferControl != nil, var t = transferStatus.snapshot {
            t.phase = .failed((loggedOut ? "终端已注销，传输已中止" : "SSH 连接已断开") + t.partialWarning); transferStatus.snapshot = t
        }
        transferControl?.cancel(); transferControl = nil
    }
    func stop() {
        masterWatch?.cancel(); masterWatch = nil
        if endpoint != nil && loginStarted != nil { message = authenticated ? "SSH 已断开" : "SSH 连接未完成，请查看终端输出" }
        loginStarted = nil; revealAfterLogin = false
        passwordChannel = nil
        abortFileTransfer()
        connectionID = UUID(); listing = UUID(); readingDirectory = false; hasListing = false
        if !entries.includingHidden(true).isEmpty { entries = FileListing() }
        if requestedDirectory != nil { requestedDirectory = nil }
        if live { live = false }
        authenticated = false
        pending?.cancel(); pending = nil; probePending = false; probing = false; outputChecks = 0; lastOutput = 0
        resetSample(); sampling = false
        if working { working = false }
        screen.view.replies.bind(nil)
        shell = nil
        if remote != nil { terminal?.terminateMaster() }
        terminal?.stop(); terminal = nil; screen.discardDirectory(); remote?.dispose(); remote = nil
        browser = nil
    }
    func close() { stop(); screen.close() }
    func resize(_ w: Int, _ h: Int) {
        terminal?.resize(w, h)
    }
    func send(_ data: Data, broadcast enabled: Bool) {
        guard live else { return }
        terminal?.write(data)
        if enabled { broadcast?(.bytes(data)) }
        if authenticated && active && !shellReported && !probeUnavailable && follow && filesVisible && (data.contains(13) || data.contains(10)) {
            mayProbe = true
            outputChecks = 2; probePending = true; scheduleProbe()
        }
    }
    func paste(_ text: String, broadcast enabled: Bool) {
        guard live else { return }
        // Strip terminal controls, including pasted bracketed-paste delimiters.
        let clean = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
            .unicodeScalars.filter { $0 == "\r" || $0 == "\t" || ($0.value >= 32 && !(127...159).contains($0.value)) }
        let body = String(String.UnicodeScalarView(clean))
        let bracketed = screen.view.terminalInputStateSnapshot()?.bracketedPasteMode == true
        send(Data((bracketed ? "\u{1b}[200~\(body)\u{1b}[201~" : body).utf8), broadcast: false)
        if enabled { broadcast?(.paste(body)) }
    }
    func select(_ value: Bool) {
        guard active != value else { return }
        active = value; resetSample()
        if value { resumePane() }
        else { pending?.cancel(); pending = nil; probePending = false; outputChecks = 0; listing = UUID() }
    }
    func setFollow(_ enabled: Bool) {
        guard endpoint != nil else { return }
        follow = enabled
        if enabled {
            if authenticated { mayProbe = true; if probeUnavailable { attemptedPID = false; probeUnavailable = false } }
            resumePane()
        } else {
            pending?.cancel(); pending = nil; probePending = false; outputChecks = 0
            listing = UUID()
            if followingRequest && requestedDirectory != nil { requestedDirectory = nil }
        }
    }
    func setFilesVisible(_ visible: Bool) {
        revealAfterLogin = false
        let visible = visible && endpoint != nil
        guard filesVisible != visible else { return }
        filesVisible = visible
        if filesVisible { resumePane() }
        else {
            // Stop tracking the shell; allow the one outstanding listing to fill the cache.
            pending?.cancel(); pending = nil; probePending = false; outputChecks = 0; listing = UUID()
        }
    }
    func resumePane() {
        guard authenticated, active, filesVisible else { return }
        if follow, let cwd, cwd != (requestedDirectory ?? path) { refresh(cwd, following: true) }
        else if !hasListing && requestedDirectory == nil { refresh(path) }
        if follow && !shellReported && !probeUnavailable { probePending = true; scheduleProbe(immediate: true) }
    }
    private func scheduleProbe(immediate: Bool = false) {
        guard active, follow, authenticated, filesVisible, hasListing, mayProbe, !shellReported, !probeUnavailable,
              let remote, let browser, !probing, pending == nil else { return }
        let token = generation, previousList = listing
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token else { return }
            self.pending = nil
            guard self.active, self.follow, self.filesVisible else { return }
            if !immediate, self.outputChecks > 0, ProcessInfo.processInfo.systemUptime - self.lastOutput < 0.15 {
                self.scheduleProbe()
                return
            }
            self.probePending = false; self.probing = true
            self.outputChecks = max(0, self.outputChecks - 1)
            let knownPID = self.shellPID, discover = !self.attemptedPID
            self.attemptedPID = true
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let pid = knownPID ?? (discover ? remote.terminalPID() : nil)
                let next = pid.flatMap { pid in try? browser.withClient { try $0.resolve("/proc/\(pid)/cwd") } }
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    self.probing = false
                    guard !self.shellReported else { return }
                    self.shellPID = pid
                    if next == nil {
                        self.probeUnavailable = true; self.probePending = false
                        return
                    }
                    if let next, previousList == self.listing {
                        let changed = next != self.cwd
                        if changed { self.outputChecks = 0 }
                        self.cwd = next
                        if (immediate || changed) && self.active && self.follow && self.filesVisible && (self.requestedDirectory ?? self.path) != next { self.refresh(next, following: true) }
                    }
                    if self.probePending { self.scheduleProbe() }
                }
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (immediate ? 0 : 0.15), execute: work)
    }
    func refresh(_ next: String, following: Bool = false) {
        guard let browser, authenticated else { return }
        if requestedDirectory == next {
            // An explicit navigation owns the result even if a follow request asks for the same path.
            if !following { followingRequest = false }
            return
        }
        followingRequest = following
        requestedDirectory = next
        listing = UUID()
        guard !readingDirectory else { return }
        loadDirectory(next, browser)
    }
    private func loadDirectory(_ next: String, _ browser: DirectoryChannel) {
        let token = generation
        readingDirectory = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                let (dir, files) = try browser.withClient { try $0.list(next) }
                return (dir, FileListing(files))
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.readingDirectory = false
                guard let wanted = self.requestedDirectory else { return }
                if next != wanted { self.loadDirectory(wanted, browser); return }
                self.requestedDirectory = nil
                switch result {
                case let .success((dir, files)):
                    let initial = !self.hasListing
                    self.hasListing = true
                    if self.path != dir { self.path = dir }
                    self.entries = files
                    if initial && self.probePending { self.scheduleProbe() }
                    if !self.message.isEmpty { self.message = "" }
                case let .failure(err): self.message = err.localizedDescription
                }
            }
        }
    }
    func child(_ name: String) -> String { (path as NSString).appendingPathComponent(name) }
    func fileProvider(_ name: String, parent: String, connection: UUID) -> NSItemProvider {
        let item = NSItemProvider()
        item.suggestedName = name
        item.registerFileRepresentation(forTypeIdentifier: UTType.data.identifier, fileOptions: [], visibility: .all) { [weak self] callback in
            DispatchQueue.main.async {
                guard let self, self.generation == connection, !self.working, self.authenticated else {
                    callback(nil, false, TerminalError("连接不可用或传输正在进行")); return
                }
                let dir = AppData.temporary.appendingPathComponent("electerm-drag-" + UUID().uuidString)
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                           attributes: [.posixPermissions: 0o700])
                    let url = dir.appendingPathComponent(name)
                    self.transfer(name, url, upload: false, parent: parent, connection: connection) { result in
                        defer { try? FileManager.default.removeItem(at: dir) }
                        switch result {
                        case .success: callback(url, false, nil)
                        case let .failure(error): callback(nil, false, error)
                        }
                    }
                } catch {
                    self.transferStatus.snapshot = TransferSnapshot(name: name, upload: false, phase: .failed(error.localizedDescription))
                    callback(nil, false, error)
                }
            }
            return nil
        }
        return item
    }
    func edit(_ action: SFTP.Edit, parent: String, name: String, connection: UUID) {
        guard connection == generation, let browser, authenticated, !working else { return }
        working = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try browser.withClient { try $0.edit(action, parent: parent, name: name) } }
            DispatchQueue.main.async {
                guard let self, self.generation == connection else { return }
                self.working = false
                switch result {
                case .success: self.message = ""; self.changedDirectory(parent)
                case let .failure(error): self.message = error.localizedDescription
                }
            }
        }
    }
    private func changedDirectory(_ parent: String) {
        guard parent == path, requestedDirectory == nil || requestedDirectory == parent else { return }
        hasListing = false
        if active && filesVisible { refresh(parent) }
    }
    func cancelTransfer() { transferControl?.cancel() }
    func transfer(_ name: String, _ local: URL, upload: Bool, parent: String, connection: UUID, directory: Bool = false,
                  completed: ((Result<Void, Error>) -> Void)? = nil) {
        guard connection == generation, parent.hasPrefix("/"), SFTP.validName(name), let browser, authenticated, !working else {
            let error = TerminalError("目录或连接不可用，或已有文件操作正在进行")
            message = "\(upload ? "上传" : "下载") \(name) 失败：\(error.localizedDescription)"
            if transferControl == nil {
                transferStatus.snapshot = TransferSnapshot(name: name, upload: upload, phase: .failed(error.localizedDescription))
            }
            completed?(.failure(error)); return
        }
        let path = (parent as NSString).appendingPathComponent(name), control = TransferControl()
        let initial = TransferSnapshot(name: name, upload: upload)
        transferControl = control; working = true; transferStatus.snapshot = initial
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let start = ProcessInfo.processInfo.systemUptime
            var last = start, reported = false, previous: UInt64 = 0, state = initial
            let result = Result {
                let client = try browser.openTransfer(control)
                func report(_ bytes: UInt64, _ total: UInt64?) {
                    state.bytes = bytes; state.total = total
                    let now = ProcessInfo.processInfo.systemUptime
                    guard !reported || now - last >= 0.25 else { return }; reported = true
                    if bytes > previous { state.rate = Double(bytes - previous) / (now - last) }
                    previous = bytes; last = now
                    DispatchQueue.main.async { [weak self, state] in
                        if self?.transferControl === control { self?.transferStatus.snapshot = state }
                    }
                }
                if directory {
                    state.skipped = try client.downloadDirectory(remote: path, local: local, control: control) { file, base, n, size in
                        state.currentFile = file
                        state.fileFraction = size.flatMap { $0 > 0 ? min(1, Double(n) / Double($0)) : nil }
                        report(base + n, nil)
                    }
                } else { try client.transfer(remote: path, local: local, upload: upload, progress: report) }
            }
            switch result {
            case .success:
                state.phase = .finished
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                if elapsed > 0 { state.rate = Double(state.bytes) / elapsed }
            case let .failure(error):
                state.phase = control.isCancelled ? .cancelled(state.partialWarning) : .failed(error.localizedDescription)
            }
            completed?(result)
            DispatchQueue.main.async { [weak self, state] in
                guard let self, self.transferControl === control else { return }
                self.transferControl = nil; self.working = false; self.transferStatus.snapshot = state
                if case .success = result, upload { self.changedDirectory(parent) }
            }
        }
    }
    func sample(cpuEnabled: Bool = true, memoryEnabled: Bool = true) {
        guard monitor, active, authenticated, !sampling, cpuEnabled || memoryEnabled, let remote else { return }
        sampling = true
        let token = generation, epoch = sampleEpoch
        let command = (cpuEnabled ? "head -n 1 /proc/stat; " : "") +
            (memoryEnabled ? "awk '/^(MemTotal|MemAvailable):/{print $1,$2}' /proc/meminfo; " : "") + ":"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let lines = (try? remote.output(command, limit: 2048))?.split(separator: "\n") ?? []
            let ticks = lines.first.flatMap(CPUTicks.init)
            func kib(_ name: String) -> UInt64? {
                lines.first { $0.hasPrefix(name + ":") }?.split(whereSeparator: \.isWhitespace).last.flatMap { UInt64($0) }
            }
            let total = kib("MemTotal"), available = kib("MemAvailable")
            DispatchQueue.main.async {
                guard let self, token == self.generation else { return }
                self.sampling = false
                guard self.active, self.monitor, epoch == self.sampleEpoch else { return }
                if cpuEnabled {
                    let label: String
                    if let ticks, let old = self.prevCPU, let fraction = ticks.utilization(since: old) {
                        label = String(format: "%.1f%%", 100 * fraction)
                    } else { label = ticks == nil || self.prevCPU != nil ? "—" : "采样中" }
                    if self.cpuLabel != label { self.cpuLabel = label }
                    self.prevCPU = ticks
                }
                if memoryEnabled {
                    let label: String
                    if let total, let available, total > 0, available <= total {
                        label = "\(humanKiB(total - available)) / \(humanKiB(total))"
                    } else { label = "—" }
                    if self.memory != label { self.memory = label }
                }
            }
        }
    }
    func monitorDetails(_ fields: DetailFields) async throws -> ServerSummary {
        guard monitor, authenticated, let remote else { throw TerminalError("监控已关闭或 SSH 尚未就绪") }
        let token = generation
        let sections = try await Task.detached(priority: .utility) { try remote.monitorDetails(fields) }.value
        guard token == generation else { throw CancellationError() }
        return sections
    }
    deinit {
        masterWatch?.cancel()
        if remote != nil { terminal?.terminateMaster() }
        terminal?.stop(); remote?.dispose()
    }
}
