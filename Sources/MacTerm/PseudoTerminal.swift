import Foundation
import Darwin
import os
import TerminalPTY

final class PseudoTerminal {
    private let io: DispatchIO
    let pid: pid_t
    private let fd: Int32
    private let queue = DispatchQueue(label: "terminal.pty")
    private var open = true

    private final class Child {
        let lock = NSLock()
        var reaped = false
    }
    private let child = Child()
    // stop() waits only for a bounded parser batch, never for a UI callback.
    private final class Parser {
        let lock = NSLock()
        var feed: (@Sendable (Data) -> Void)?
    }
    private let parser = Parser()
    // Tab switches never wait for a batch of terminal bytes to finish parsing.
    typealias OutputNotice = @MainActor @Sendable () -> Void
    private let nextOutput: OSAllocatedUnfairLock<OutputNotice?>
    func onNextOutput(_ callback: OutputNotice?) {
        nextOutput.withLock { $0 = callback }
    }

    init(path: String, arguments: [String], directory: String = NSHomeDirectory(), environment: [String: String] = [:], cols: Int, rows: Int,
         firstOutput: OutputNotice? = nil, parse: (@Sendable (Data) -> Void)? = nil, output: ((Data) -> Void)?, ended: @escaping () -> Void) throws {
        var env = ProcessInfo.processInfo.environment.merging(environment) { _, v in v }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        var argv = ([path] + arguments).map { strdup($0) } + [nil]
        var envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var master: Int32 = -1
        let pid = term_start(path, &argv, &envp, directory,
                             UInt16(clamping: max(1, cols)), UInt16(clamping: max(1, rows)), &master)
        guard pid > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        self.pid = pid
        fd = master
        let ownedFD = master
        io = DispatchIO(type: .stream, fileDescriptor: master, queue: queue) { _ in Darwin.close(ownedFD) }
        io.setLimit(lowWater: 1)
        io.setLimit(highWater: 32768)
        let nextOutput = OSAllocatedUnfairLock<OutputNotice?>(initialState: firstOutput)
        self.nextOutput = nextOutput
        let parser = self.parser
        parser.feed = parse
        io.read(offset: 0, length: Int.max, queue: queue) { done, bytes, _ in
            if let bytes, !bytes.isEmpty {
                let notify = nextOutput.withLock { callback in
                    guard let notify = callback else { return nil as OutputNotice? }
                    callback = nil
                    return notify
                }
                let data = Data(bytes)
                parser.lock.withLock { parser.feed?(data) }
                if let notify { DispatchQueue.main.async { notify() } }
                if let output { DispatchQueue.main.sync { output(data) } }
            }
            if done { DispatchQueue.main.async { ended() } }
        }
        // Outlive the tab until this child exits. PTY EOF still delivers its final output.
        let exitWatch = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        let child = self.child
        func reap(_ options: Int32) {
            child.lock.lock(); defer { child.lock.unlock() }
            guard !exitWatch.isCancelled else { return }
            var result: pid_t
            repeat { result = waitpid(pid, nil, options) } while result == -1 && errno == EINTR
            if result == pid || (result == -1 && errno == ECHILD) { child.reaped = true; exitWatch.cancel() }
        }
        exitWatch.setRegistrationHandler { reap(WNOHANG) } // Includes children that already exited.
        exitWatch.setEventHandler { reap(0) }
        exitWatch.resume()
    }
    func write(_ bytes: Data) {
        // DispatchIO is thread-safe; writes to a closed channel fail without reusing its fd.
        let data = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
        io.write(offset: 0, data: data, queue: queue) { _, _, _ in }
    }
    func resize(_ cols: Int, _ rows: Int) {
        if open { term_resize(fd, UInt16(clamping: max(1, cols)), UInt16(clamping: max(1, rows))) }
    }
    func shareStdio(with socket: Int32) throws {
        guard open, term_mux_stdio(socket, fd) == 0 else { throw TerminalError("无法将终端交给 SSH") }
    }
    func enterRawMode() throws {
        guard open, term_mux_raw(fd) == 0 else { throw TerminalError("无法切换 SSH 终端模式") }
    }
    func terminateMaster() {
        // Serialize with waitpid: a delayed callback must never signal a reused PID.
        child.lock.withLock { if !child.reaped { _ = kill(pid, SIGTERM) } }
    }
    func stop() {
        guard open else { return }
        open = false
        onNextOutput(nil)
        parser.lock.withLock { parser.feed = nil }
        io.close(flags: .stop)
    }
    deinit { stop() }
}
