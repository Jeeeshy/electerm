import SwiftUI
import UniformTypeIdentifiers

struct FilePane: View {
    @ObservedObject private var preferences = Preferences.shared
    @ObservedObject var session: Session
    var requestKeepaliveChange: () -> Void
    @ViewState private var draft = ""
    @AppSetting("showHiddenFiles") private var hidden = false
    @AppSetting("fileSizeColumn") private var sizes = false
    @AppSetting("fileDateColumn") private var dates = false
    @ViewState private var prompt: FilePrompt?
    @ViewState private var input = ""
    @ViewState private var selection: RemoteFile?
    @ViewState private var selectionListing: UUID?
    private var selected: RemoteFile? {
        guard selectionListing == session.entries.id, let selection, hidden || !selection.name.hasPrefix(".") else { return nil }
        return selection
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Text(verbatim: session.endpoint?.target ?? "").font(.caption.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle).help(session.endpoint?.target ?? "")
                Spacer(minLength: 0)
                fileTool("link", "SFTP 跟随终端目录", active: session.follow,
                         hint: session.probeUnavailable && session.follow ? "服务器未报告目录，也无法识别当前 shell" : nil) {
                    session.setFollow(!session.follow)
                }
                fileTool(session.keepalivePending ? "clock" : "waveform.path.ecg", "SSH 保活",
                         active: session.live ? session.loginKeepalive : session.keepalive,
                         hint: session.keepalivePending ? "待重连应用；点击撤销更改" : nil) {
                    if session.keepalivePending { session.keepalive.toggle(); session.message = "已撤销此标签的保活更改" }
                    else if session.live { requestKeepaliveChange() } else { session.keepalive.toggle() }
                }
            }.frame(height: 28)
            HStack(spacing: 4) {
                Image(systemName: "folder").foregroundStyle(.secondary)
                TextField("远程路径", text: $draft).textFieldStyle(.plain)
                    .onSubmit { session.refresh(draft) }.help("输入远程目录路径，按回车打开")
                if session.loadingDirectory { ProgressView().controlSize(.mini).accessibilityLabel("读取目录") }
            }.padding(.horizontal, 6).frame(height: 24)
                .background(.background, in: RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.separator.opacity(0.65)) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 3) { navigation; Spacer(minLength: 3); fileActions }
                VStack(alignment: .leading, spacing: 2) { navigation; fileActions }
            }.padding(.vertical, 2)
            Divider()
            TransferCard(status: session.transferStatus, cancel: session.cancelTransfer)
            FileRows(session: session, parent: session.path, connection: session.connectionID,
                     files: session.entries.includingHidden(hidden), hidden: hidden, sizes: sizes, dates: dates, ready: ready,
                     selected: selected?.name, select: { file in selection = file; selectionListing = session.entries.id },
                     ask: ask, download: download)
                .equatable()
                .contextMenu {
                    Button("新建文件…") { ask(.file) }.disabled(!ready)
                    Button("新建文件夹…") { ask(.folder) }.disabled(!ready)
                }
        }.font(.system(size: 12)).padding(.horizontal, 5)
        .onAppear { draft = session.path }.onChange(of: session.path) { _, path in draft = path }
        .sheet(item: $prompt) { item in
            VStack(alignment: .leading, spacing: 12) {
                Text(item.action.title).font(.headline)
                Text(verbatim: item.name.map { (item.parent as NSString).appendingPathComponent($0) } ?? item.parent)
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                if item.action.deletes {
                    Text("此操作不可撤销。目录必须为空；符号链接仅移除链接本身。").foregroundStyle(.secondary)
                } else { TextField("名称", text: $input).textFieldStyle(.roundedBorder) }
                HStack {
                    Spacer()
                    Button("取消") { prompt = nil }.keyboardShortcut(.cancelAction)
                    Button(item.action.deletes ? "删除" : "确定", role: item.action.deletes ? .destructive : nil) {
                        session.edit(item.action.operation(input), parent: item.parent, name: item.name ?? input, connection: item.connection)
                        prompt = nil
                    }.keyboardShortcut(item.action.deletes ? nil : .defaultAction)
                        .disabled(session.working || item.connection != session.connectionID || (!item.action.deletes && !SFTP.validName(input)))
                }.buttonStyle(.bordered)
            }.padding(18).frame(width: 360)
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard ready, urls.count == 1, let url = urls.first, url.isFileURL,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
            session.transfer(url.lastPathComponent, url, upload: true, parent: session.path, connection: session.connectionID)
            return true
        }
    }
    private var navigation: some View {
        HStack(spacing: 1) {
            fileTool("arrow.up", "上一级目录") { session.refresh(session.child("..")) }
            fileTool("house", "远程主目录") { session.refresh(".") }
            fileTool("arrow.clockwise", "刷新当前目录") { session.refresh(session.path) }
            fileTool(hidden ? "eye" : "eye.slash", "显示隐藏文件", active: hidden) { hidden.toggle() }
        }.fixedSize()
    }
    private var fileActions: some View {
        HStack(spacing: 1) {
            Menu {
                Button("新建文件…") { ask(.file) }
                Button("新建文件夹…") { ask(.folder) }
            } label: { Image(systemName: "plus").frame(width: 21, height: 21) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .disabled(!ready).accessibilityLabel("新建").sidebarHint("新建文件或文件夹")
            fileTool("tray.and.arrow.up", "上传文件", enabled: ready) { upload() }
            fileTool("tray.and.arrow.down", "下载选中的文件或文件夹", hint: selected == nil ? "请先选择项目" : nil, enabled: ready && selected != nil) {
                if let selected { download(selected, parent: session.path, connection: session.connectionID) }
            }
        }.fixedSize()
    }
    private func fileTool(_ image: String, _ title: String, active: Bool? = nil, hint: String? = nil,
                          enabled: Bool = true, action: @escaping () -> Void) -> some View {
        let state = active.map { $0 ? "已开启" : "已关闭" }
        return Button(action: action) {
            Image(systemName: image).font(.system(size: 12, weight: .medium))
                .frame(width: 21, height: 21)
                .background(active == true ? Color.primary.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!enabled).accessibilityLabel(title).accessibilityValue(state ?? "")
            .sidebarHint([title, state, hint].compactMap { $0 }.joined(separator: " · "))
    }
    private var ready: Bool { session.live && session.path.hasPrefix("/") && !session.working }
    private func ask(_ action: FileAction, _ file: RemoteFile? = nil, parent: String? = nil, connection: UUID? = nil) {
        input = action == .rename ? file?.name ?? "" : ""
        prompt = FilePrompt(action: action, parent: parent ?? session.path, connection: connection ?? session.connectionID, name: file?.name)
    }
    private func upload() {
        let parent = session.path, connection = session.connectionID, panel = NSOpenPanel()
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            session.transfer(url.lastPathComponent, url, upload: true, parent: parent, connection: connection)
        }
    }
    private func download(_ file: RemoteFile, parent: String, connection: UUID) {
        if file.directory {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
            panel.prompt = "下载到此处"
            panel.message = "选择存放“\(file.name)”的位置。同名目录不会被覆盖；符号链接和特殊文件将跳过。"
            if panel.runModal() == .OK, let parentURL = panel.url {
                session.transfer(file.name, parentURL.appendingPathComponent(file.name), upload: false,
                                 parent: parent, connection: connection, directory: true)
            }
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.name
        if panel.runModal() == .OK, let url = panel.url {
            session.transfer(file.name, url, upload: false, parent: parent, connection: connection)
        }
    }
}

private enum FileAction: Equatable {
    case file, folder, rename, remove(Bool)
    var deletes: Bool { if case .remove = self { return true }; return false }
    var title: String {
        switch self { case .file: return "新建文件"; case .folder: return "新建文件夹"; case .rename: return "重命名"; case .remove: return "删除远端项目" }
    }
    func operation(_ input: String) -> SFTP.Edit {
        switch self { case .file: return .file; case .folder: return .folder; case .rename: return .rename(input); case .remove(let dir): return .remove(directory: dir) }
    }
}
private struct FilePrompt: Identifiable {
    let id = UUID(), action: FileAction, parent: String, connection: UUID, name: String?
}

private struct FileRows: View, Equatable {
    let session: Session, parent: String, connection: UUID
    let files: FileListing, hidden: Bool, sizes: Bool, dates: Bool, ready: Bool
    let selected: String?, select: (RemoteFile?) -> Void
    let ask: (FileAction, RemoteFile?, String?, UUID?) -> Void, download: (RemoteFile, String, UUID) -> Void
    static func == (a: Self, b: Self) -> Bool {
        a.files.id == b.files.id && a.parent == b.parent && a.connection == b.connection &&
        a.selected == b.selected && a.hidden == b.hidden && a.sizes == b.sizes && a.dates == b.dates && a.ready == b.ready
    }
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                row("..", "arrow.turn.up.left", nil)
                    .onTapGesture(count: 2) { session.refresh(session.child("..")) }
                    .simultaneousGesture(TapGesture().onEnded { select(nil) })
                ForEach(files) { file in
                    let entry = row(file.name, file.directory ? "folder" : file.link ? "link" : "doc", file)
                        .onTapGesture(count: 2) {
                            if file.directory { session.refresh((parent as NSString).appendingPathComponent(file.name)) }
                            else if ready { download(file, parent, connection) }
                        }.simultaneousGesture(TapGesture().onEnded { select(file) })
                        .contextMenu {
                            Button(file.directory ? "下载文件夹…" : "下载…") { download(file, parent, connection) }.disabled(!ready)
                            Button("重命名…") { ask(.rename, file, parent, connection) }.disabled(!ready)
                            Button("删除…", role: .destructive) { ask(.remove(file.directory), file, parent, connection) }.disabled(!ready)
                        }
                    // Give the lazy stack one stable row per file, including when drag support differs.
                    VStack(spacing: 0) {
                        if file.directory { entry } else { entry.onDrag { session.fileProvider(file.name, parent: parent, connection: connection) } }
                    }
                }
            }.background(FileScrollStyle())
        }
    }
    private func row(_ name: String, _ image: String, _ file: RemoteFile?) -> some View {
        HStack(spacing: 4) {
            Image(systemName: image).frame(width: 15).foregroundStyle(file?.directory == true ? Color.accentColor : .secondary)
            Text(verbatim: name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if sizes, let size = file?.size, file?.directory == false {
                Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file))
                    .foregroundStyle(.secondary).font(.caption2)
            }
            if dates, let date = file?.modified {
                Text(date.formatted(.dateTime.year().month().day())).foregroundStyle(.secondary).font(.caption2)
            }
        }.padding(.horizontal, 4).frame(maxWidth: .infinity, alignment: .leading).frame(height: 23)
            .background(selected == name ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 5)).contentShape(Rectangle())
    }
}

// Keep SwiftUI's lazy file list and native scrolling; only replace its scroller.
private struct FileScrollStyle: NSViewRepresentable {
    final class Anchor: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, let scroll = enclosingScrollView, !(scroll.verticalScroller is ThinScroller) else { return }
            scroll.scrollerStyle = .legacy
            scroll.verticalScroller = ThinScroller(frame: NSRect(x: 0, y: 0, width: 5, height: 100))
            scroll.autohidesScrollers = true
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}
}

struct StatusLine: View {
    @ObservedObject private var preferences = Preferences.shared
    @ObservedObject var session: Session
    @AppSetting("monitorInterval") private var interval = 3
    @AppSetting("monitorCPU") private var showCPU = true
    @AppSetting("monitorMemory") private var showMemory = true
    @ViewState private var details = false
    @AppSetting("monitorDisk") private var showDisk = false
    @AppSetting("monitorUsers") private var showUsers = false
    @AppSetting("monitorUptime") private var showUptime = false
    @ViewState private var summary = ServerSummary()
    @ViewState private var detailError = ""
    @ViewState private var loading = false
    @ViewState private var revision = 0
    private var statusFields: DetailFields {
        var fields = DetailFields()
        if showDisk { fields.insert(.disk) }
        if showUsers { fields.insert(.users) }
        if showUptime { fields.insert(.uptime) }
        return fields
    }
    private var wanted: DetailFields { details ? .all : statusFields }
    private var needsCPU: Bool { showCPU || details }
    private var needsMemory: Bool { showMemory || details }
    private var metrics: some View {
        HStack(spacing: 7) {
            if session.endpoint != nil {
                icon("gauge.with.dots.needle.50percent", "远程监控") { session.monitor.toggle() }
                    .foregroundStyle(session.monitor ? Color.accentColor : .secondary)
                if session.monitor {
                    if showCPU { Divider(); Text("CPU " + session.cpuLabel).help("整机 CPU，100% 减去空闲及等待 I/O 的时间占比") }
                    if showMemory { Divider(); Text("内存 " + session.memory) }
                    if showDisk { Divider(); Text("硬盘 " + summary.diskBar).help(summary.diskTable) }
                    if showUsers { Divider(); Text("用户 " + summary.users) }
                    if showUptime { Divider(); Text("运行 " + summary.uptime) }
                    Divider()
                    icon("info.circle", "服务器详情") { details = true }
                        .popover(isPresented: $details) {
                            MonitorDetails(session: session, summary: summary, error: detailError, loading: loading) { revision += 1 }
                        }
                }
            }
            if !session.message.isEmpty {
                if session.endpoint != nil { Divider() }
                Text(session.message).help(session.message)
            }
        }.fixedSize(horizontal: true, vertical: false).monospacedDigit()
    }
    var body: some View {
        HStack(spacing: 7) {
            ViewThatFits(in: .horizontal) {
                metrics
                StatusPages { metrics }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if session.endpoint != nil || !session.message.isEmpty { Divider() }
            Text("UTF-8").fixedSize()
        }.padding(.horizontal, 8).font(.system(size: 11)).task(id: "\(session.id)-\(session.authenticated)-\(session.monitor)-\(interval)-\(needsCPU)-\(needsMemory)") {
            guard session.authenticated, session.monitor, needsCPU || needsMemory else { return }
            session.resetSample()
            while !Task.isCancelled {
                session.sample(cpuEnabled: needsCPU, memoryEnabled: needsMemory)
                do { try await Task.sleep(nanoseconds: UInt64(max(2, min(60, interval))) * 1_000_000_000) } catch { return }
            }
        }.task(id: "\(session.connectionID)-\(session.authenticated)-\(session.monitor)-\(wanted.rawValue)-\(details)-\(statusFields.rawValue)-\(revision)") {
            guard session.monitor, session.authenticated, !wanted.isEmpty else {
                summary = ServerSummary(); detailError = ""; loading = false; return
            }
            repeat {
                loading = true; detailError = ""
                do {
                    let result = try await session.monitorDetails(wanted)
                    guard !Task.isCancelled else { return }
                    summary = result
                } catch {
                    guard !Task.isCancelled else { return }
                    detailError = error.localizedDescription; summary = ServerSummary()
                }
                loading = false
                if statusFields.isEmpty { return }
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            } while !Task.isCancelled
        }
    }
}

// Only instantiated on overflow. Geometry follows native scrolling as well as the buttons.
private struct StatusPages<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @ViewState private var edges = Edges()
    @StateObject private var anchor = AnchorView()
    @Namespace private var viewport
    private struct Edges: Equatable { var left = false, right = false }
    private final class AnchorView: NSView, ObservableObject {
        func page(_ direction: CGFloat) {
            guard let scroll = enclosingScrollView, let doc = scroll.documentView else { return }
            let clip = scroll.contentView, width = clip.bounds.width
            let x = min(max(0, doc.bounds.width - width), max(0, clip.bounds.minX + direction * width))
            clip.scroll(to: CGPoint(x: x, y: clip.bounds.minY))
            scroll.reflectScrolledClipView(clip)
        }
    }
    private struct Anchor: NSViewRepresentable {
        let view: AnchorView
        func makeNSView(context: Context) -> AnchorView { view }
        func updateNSView(_ view: AnchorView, context: Context) {}
    }
    var body: some View {
        HStack(spacing: 3) {
            icon("chevron.left", "向左滚动") { anchor.page(-1) }.disabled(!edges.left)
            GeometryReader { bounds in
                ScrollView(.horizontal) {
                    content().background(Anchor(view: anchor))
                        .onGeometryChange(for: Edges.self) {
                            let rect = $0.frame(in: .named(viewport))
                            return Edges(left: rect.minX < -1, right: rect.maxX > bounds.size.width + 1)
                        } action: { edges = $0 }
                }.scrollIndicators(.hidden).coordinateSpace(name: viewport)
            }
            icon("chevron.right", "向右滚动") { anchor.page(1) }.disabled(!edges.right)
        }
    }
}
