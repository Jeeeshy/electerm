import Foundation
import Testing
@testable import MacTerm

// Opt in with a private localhost SSH fixture with bookmark.json, known_hosts,
// a POSIX shell, and a throttled SFTP file named payload at its root.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["ELECTERM_LOGOUT_FIXTURE"] != nil))
@MainActor struct LogoutTests {
    @Test func logoutOwnsTransferAndDrainsTerminal() async throws {
        signal(SIGPIPE, SIG_IGN) // Same pipe policy as the application.
        let fixture = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["ELECTERM_LOGOUT_FIXTURE"]))
        let bookmark = try JSONDecoder().decode(Bookmark.self, from: Data(contentsOf: fixture.appendingPathComponent("bookmark.json")))
        let endpoint = try #require(Endpoint(bookmark.address))
        try #require(endpoint.host == "127.0.0.1")
        try AppData.prepare(at: fixture)
        let tabs = (1...10).map { Session($0, bookmark.address, endpoint: endpoint, bookmark: bookmark) }
        let temp = fixture.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { tabs.forEach { $0.close() }; try? FileManager.default.removeItem(at: temp) }
        func wait(_ source: SourceLocation = #_sourceLocation, _ check: () -> Bool) async throws {
            for _ in 0..<400 {
                if check() { return }; try await Task.sleep(for: .milliseconds(10))
            }
            try #require(check(), sourceLocation: source)
        }
        func sshChildren() throws -> Int {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-axo","ppid=,comm="]
            p.standardOutput = out; try p.run()
            let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
            return String(decoding: data, as: UTF8.self).split(separator: "\n").filter {
                let fields = $0.split(whereSeparator: \.isWhitespace)
                return fields.first == Substring(String(getpid())) && fields.last?.split(separator: "/").last == "ssh"
            }.count
        }
        if let password = ProcessInfo.processInfo.environment["ELECTERM_LOGOUT_TEST_PASSWORD"], let port = endpoint.port {
            let address = "pwuser@127.0.0.1:\(port)"
            let login = Session(11, address, endpoint: Endpoint(address))
            defer { login.close() }
            login.start()
            try await wait { login.screen.view.visibleRowsText(0..<login.screen.rows).joined().localizedCaseInsensitiveContains("password:") }
            login.send(Data((password + "\r").utf8), broadcast: false)
            try await wait { login.authenticated }
            login.send(Data("printf 'PW_%s\\n' OK\r".utf8), broadcast: false)
            try await wait { login.screen.find("PW_OK") }
            login.send(Data([4]), broadcast: false)
            try await wait { !login.live }
        }
        for tab in tabs {
            tab.setFollow(false); tab.setFilesVisible(true); tab.start()
            try await wait { tab.authenticated && !tab.loadingDirectory && tab.path == "/" }
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(try sshChildren() == 10)
        let s = tabs[0]
        func text() -> String { s.screen.view.visibleRowsText(0..<s.screen.rows).joined(separator: "\n") }
        func type(_ command: String) { s.send(Data(command.utf8), broadcast: false) }
        s.resize(111, 35)
        type("stty size\r"); try await wait { text().contains("35 111") }
        type("cat; printf 'CAT_%s\\n' DONE\r")
        type("\u{4}"); try await wait { text().contains("CAT_DONE") && s.authenticated }
        let dest = temp.appendingPathComponent("payload"), original = Data("original".utf8)
        try original.write(to: dest)
        s.transfer("payload", dest, upload: false, parent: "/", connection: s.connectionID)
        try await wait { (s.transferStatus.snapshot?.bytes ?? 0) > 0 && s.working }
        type("trap 'printf \"FINAL_%s\\n\" MARK' EXIT\r")
        let started = ContinuousClock.now
        type("\u{4}")
        try await wait { !s.live }
        print("Logout during download:", started.duration(to: .now))
        #expect(text().contains("FINAL_MARK") && text().contains("按 R 重新连接"))
        #expect(s.transferStatus.snapshot.map { if case .failed(let why) = $0.phase { return why.contains("注销") }; return false } == true)
        try await wait { (try? FileManager.default.contentsOfDirectory(atPath: temp.path)) == ["payload"] }
        #expect(try Data(contentsOf: dest) == original)
        s.start(); try await wait { s.authenticated && !s.loadingDirectory && s.path == "/" }
        let uploadName = UUID().uuidString, source = temp.appendingPathComponent(uploadName)
        try Data().write(to: source)
        let file = try FileHandle(forWritingTo: source); try file.truncate(atOffset: 16 * 1024 * 1024); try file.close()
        s.transfer(uploadName, source, upload: true, parent: "/", connection: s.connectionID)
        try await wait { (s.transferStatus.snapshot?.total ?? 0) > 0 && s.working }
        type("exit\r"); try await wait { !s.live }
        #expect(s.transferStatus.snapshot.map { if case .failed(let why) = $0.phase { return why.contains("不完整") }; return false } == true)
        s.start(); try await wait { s.authenticated && !s.loadingDirectory && s.path == "/" }
        s.edit(.remove(directory: false), parent: "/", name: uploadName, connection: s.connectionID)
        try await wait { !s.working && !s.loadingDirectory }
        type("exit\r"); try await wait { !s.live }
        var fdCounts = [Int](), rss = [Int]()
        for _ in 0..<10 {
            s.start(); try await wait { s.authenticated && !s.loadingDirectory && s.path == "/" }
            type("exit\r"); try await wait { !s.live }
            fdCounts.append((0..<min(getdtablesize(), 2048)).filter { fcntl($0, F_GETFD) >= 0 }.count)
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-o","rss=","-p",String(getpid())]
            p.standardOutput = pipe; try p.run()
            let value = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
            if let n = Int(String(decoding: value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) { rss.append(n) }
        }
        print("Logout cycles: open descriptors", fdCounts, "test runner RSS (KiB)", rss)
        #expect(fdCounts.last! <= fdCounts[2] + 2)
        #expect(tabs.dropFirst().allSatisfy { $0.live && $0.authenticated })
        for other in tabs.dropFirst() { other.send(Data([4]), broadcast: false) }
        try await wait { tabs.allSatisfy { !$0.live } }
        try await wait { (try? sshChildren()) == 0 }
        #expect(try FileManager.default.contentsOfDirectory(atPath: AppData.temporary.path).isEmpty)
    }
}
