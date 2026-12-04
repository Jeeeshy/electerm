import Foundation
import Darwin
import TerminalPTY

// OpenSSH PROTOCOL.mux v4. The existing login PTY still handles passwords,
// keyboard input, backpressure and window changes. Only lifecycle uses this socket.
final class MuxShell {
    private enum Phase { case hello, opening, shell(UInt32) }
    private var phase = Phase.hello
    private var buffer = Data()
    private var exitReceived = false
    private let source: DispatchSourceRead
    private let socket: Int32
    private let terminal: PseudoTerminal
    private let opened: () -> Void
    private let ended: (Bool, String?) -> Void

    init(path: String, terminal: PseudoTerminal, opened: @escaping () -> Void,
         ended: @escaping (Bool, String?) -> Void) throws {
        let fd = term_mux_connect(path, terminal.pid)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        self.socket = fd; self.terminal = terminal; self.opened = opened; self.ended = ended
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setCancelHandler { Darwin.close(fd) }
        source.setEventHandler { [weak self] in self?.readable() }
        source.resume()
        do { try send(Self.words([1, 4])) } catch { source.cancel(); throw error }
    }
    deinit { source.cancel() }

    private static func words(_ words: [UInt32]) -> Data {
        var result = Data()
        for word in words { withUnsafeBytes(of: word.bigEndian) { result.append(contentsOf: $0) } }
        return result
    }
    private func send(_ packet: Data) throws {
        let frame = Self.words([UInt32(packet.count)]) + packet
        guard frame.withUnsafeBytes({ Darwin.write(socket, $0.baseAddress, $0.count) }) == frame.count
        else { throw TerminalError("无法向本地 SSH 主进程提交会话请求") }
    }
    private func readable() {
        guard !source.isCancelled else { return }
        var bytes = [UInt8](repeating: 0, count: 2048)
        let count = Darwin.read(socket, &bytes, bytes.count)
        if count < 0 && [EAGAIN, EINTR].contains(errno) { return }
        if count <= 0 { source.cancel(); ended(exitReceived, nil); return }
        buffer.append(contentsOf: bytes.prefix(count))
        do {
            while buffer.count >= 4 {
                let length = Int(buffer.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) })
                guard (4...32768).contains(length) else { throw TerminalError("SSH 控制消息长度无效") }
                guard buffer.count >= length + 4 else { return }
                let packet = Data(buffer.dropFirst(4).prefix(length))
                buffer.removeFirst(4 + length)
                try handle(packet)
            }
        } catch { source.cancel(); ended(false, error.localizedDescription) }
    }
    private func handle(_ packet: Data) throws {
        func word(_ offset: Int) -> UInt32? {
            guard offset + 4 <= packet.count else { return nil }
            return packet.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        switch (phase, word(0)) {
        case (.hello, 1) where word(4) == 4:
            // The master applies its own forwarding and SendEnv policy.
            var request = Self.words([0x10000002, 0, 0, 1, 1, 1, 0, 126])
            func field(_ value: String) {
                let data = Data(value.utf8); request.append(Self.words([UInt32(data.count)])); request.append(data)
            }
            field("xterm-256color"); field("")
            let env = ProcessInfo.processInfo.environment
            field("LANG=" + (env["LANG"] ?? "en_US.UTF-8"))
            for (key, value) in env where key.hasPrefix("LC_") { field(key + "=" + value) }
            try send(request)
            try terminal.shareStdio(with: socket)
            phase = .opening
        case (.opening, 0x80000006) where word(4) == 0:
            guard let id = word(8) else { throw TerminalError("SSH 会话编号缺失") }
            try terminal.enterRawMode()
            phase = .shell(id)
            opened()
        case let (.shell(id), 0x80000004) where word(4) == id && word(8) != nil:
            // Wait for control EOF; OpenSSH may still be draining terminal output.
            exitReceived = true
        case (.shell, 0x80000008): throw TerminalError("服务器拒绝分配交互终端")
        default: throw TerminalError("系统 SSH 拒绝了交互会话或返回了不支持的控制消息")
        }
    }
}
