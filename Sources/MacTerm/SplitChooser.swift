import SwiftUI

private let tabBarHeight: CGFloat = 32

struct SplitChooser: View {
    @ObservedObject var work: Workspace
    let dismiss: () -> Void
    @ViewState private var count: Int
    @ViewState private var ids: [UUID]

    init(work: Workspace, dismiss: @escaping () -> Void) {
        self.work = work; self.dismiss = dismiss
        let visible = work.visibleSessions.map(\.id)
        _count = ViewState(initialValue: visible.count)
        _ids = ViewState(initialValue: visible)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("窗格", selection: $count) {
                ForEach(1...min(4, max(1, work.sessions.count)), id: \.self) { Text("\($0)").tag($0) }
            }.pickerStyle(.segmented)
            Text("选择 \(count) 个标签 · 已选 \(ids.count)").foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(work.sessions) { tab in
                        Toggle("\(tab.number)  \(tab.title)", isOn: Binding(get: { ids.contains(tab.id) }, set: { on in
                            if on { ids.append(tab.id) } else { ids.removeAll { $0 == tab.id } }
                        })).toggleStyle(.checkbox).disabled(!ids.contains(tab.id) && ids.count >= count)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: min(190, CGFloat(work.sessions.count) * 24))
            HStack {
                Spacer()
                Button("取消", action: dismiss).keyboardShortcut(.cancelAction)
                Button("应用") { if work.setPanes(ids) { dismiss() } }
                    .disabled(count != ids.count).keyboardShortcut(.defaultAction)
            }.buttonStyle(.bordered)
        }.padding(12).frame(width: 288)
        .onChange(of: count) { _, n in ids = Array(ids.prefix(n)) }
        .onChange(of: work.sessions.map(\.id)) { _, open in
            ids.removeAll { !open.contains($0) }; count = min(count, open.count)
        }
    }
}

struct TerminalPanes: View {
    @ObservedObject var work: Workspace
    let chrome: Color
    private var sessions: [Session] { work.visibleSessions }

    var body: some View {
        let panes = sessions
        // An unsplit window keeps the same terminal host as tabs open and close.
        if work.splitIDs.isEmpty, let only = panes.first {
            terminal(only)
        } else {
            // Keep the same native containers when rearranging existing tabs.
            VSplitView {
                row(panes.prefix(2))
                if panes.count > 2 { row(panes.dropFirst(2)) }
            }
        }
    }
    private func row(_ panes: ArraySlice<Session>) -> some View {
        HSplitView {
            // A pane owns its scrollbar; changing its visible session must not replace it.
            ForEach(panes.map { (id: work.paneID(for: $0), session: $0) }, id: \.id) { terminal($0.session) }
        }
    }
    private func terminal(_ session: Session) -> some View {
        VStack(spacing: 0) {
            PaneTabBar(work: work, session: session)
                .frame(height: tabBarHeight).background(chrome).overlay(alignment: .bottom) { Divider() }.zIndex(1)
            TerminalView(session: session).frame(minWidth: 48, minHeight: 32)
        }
    }
}

private struct PaneTabBar: View {
    @ObservedObject var work: Workspace
    let session: Session
    @ViewState private var hint: (id: UUID, text: String, x: CGFloat)?
    var body: some View {
        GeometryReader { geo in
            TabStripScroll {
                PaneTabs(work: work, session: session, viewport: geo.size.width) { id, text, x in
                    if let text { hint = (id, text, x) }
                    else if hint?.id == id { hint = nil }
                }
            }
            .overlay(alignment: .topLeading) {
                if let hint {
                    let width = min(340, max(1, geo.size.width - 8))
                    Text(verbatim: hint.text).font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true).padding(6)
                        .background(.background, in: RoundedRectangle(cornerRadius: 5))
                        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.secondary.opacity(0.45)) }
                        .frame(width: width, alignment: .leading)
                        .offset(x: max(4, min(hint.x, geo.size.width - width - 4)), y: 33)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
    }
}

private struct BadgeDot: View {
    @ObservedObject var badge: OutputBadge
    var body: some View {
        if badge.unread {
            Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                .offset(x: 2, y: -2).accessibilityLabel("有新输出")
        }
    }
}

private struct PaneTabs: View {
    @ObservedObject var work: Workspace
    let session: Session
    let viewport: CGFloat
    let hover: (UUID, String?, CGFloat) -> Void
    private static let addID = UUID()
    private func actionHint(_ id: UUID, _ name: String) -> some View {
        SidebarHoverRegion { show, region in
            let clip = region.enclosingScrollView?.contentView
            hover(id, show ? name : nil, clip.map { region.convert(region.bounds, to: $0).minX - $0.bounds.minX } ?? 0)
        }
    }
    @ViewState private var drag: TabShift?
    var body: some View {
        let tabs = work.tabs(in: session.id)
        TabRow(viewport: viewport - 8) {
            ForEach(tabs) { tab in
                let visible = tab.id == session.id
                let focused = tab.id == work.selected
                let ink = focused ? Color(nsColor: .windowBackgroundColor) : Color.primary
                HStack(spacing: 4) {
                    Button { work.choose(tab) } label: {
                        HStack(spacing: 4) {
                            Text("\(tab.number)").font(.system(size: 10, weight: .medium)).monospacedDigit()
                                .padding(.horizontal, 4).frame(height: 15)
                                .foregroundStyle(visible ? ink : .secondary)
                                .background(ink.opacity(visible ? 0.17 : 0.07), in: RoundedRectangle(cornerRadius: 4))
                                .fixedSize().overlay(alignment: .topTrailing) { BadgeDot(badge: tab.outputBadge) }
                            Text(tab.title).fontWeight(.medium).foregroundStyle(ink).lineLimit(1).truncationMode(.tail)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.accessibilityAddTraits(visible ? .isSelected : [])
                    iconButton("xmark", "关闭标签") { work.close(tab) }.background(actionHint(tab.id, "关闭标签")).font(.system(size: 9)).foregroundStyle(visible ? ink : .secondary)
                }.padding(.horizontal, 6).frame(height: 23)
                .background(Color.primary.opacity(focused ? 0.90 : visible ? 0.23 : 0.065), in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(focused ? 0 : 0.28))
                        .allowsHitTesting(false)
                }
                .offset(x: drag?.offset(tab.id) ?? 0)
                .animation(drag?.id == tab.id ? nil : .easeOut(duration: 0.12), value: drag?.target)
                .overlay {
                    TabPointer(id: tab.id, hint: {
                        let label = "#\(tab.number) · \(tab.title)"
                        guard tab.endpoint != nil else { return label }
                        return tab.address == tab.title ? label + " · SSH" : label + "\nSSH · " + tab.address
                    }, hover: hover, select: { work.choose(tab) }, preview: { drag = $0 },
                               commit: { _ = work.moveTab(tab.id, to: $0) }).padding(.trailing, TabPointer.closeWidth)
                }.zIndex(drag?.id == tab.id ? 1 : 0)
            }
            Button { work.choose(session); work.add() } label: {
                Image(systemName: "plus").font(.system(size: 12, weight: .semibold))
                    .frame(width: 25, height: 22)
                    .background(.primary.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.30)) }
            }.background(actionHint(Self.addID, "新建本地终端")).accessibilityLabel("新建本地终端")
        }.padding(.horizontal, 4).fixedSize()
            .font(.system(size: 12)).buttonStyle(.plain)
    }
}

// Measure the actual rendered labels (including number and close button) once per layout change.
private struct TabRow: Layout {
    let viewport: CGFloat
    struct Cache {
        let widths: [CGFloat], minimums: [CGFloat], ideal: CGFloat, minimum: CGFloat
    }
    func makeCache(subviews: Subviews) -> Cache {
        let widths = subviews.map { ceil($0.sizeThatFits(.unspecified).width) }
        let minimums = widths.enumerated().map { i, w in
            i == widths.count - 1 ? w : min(w, max(80, ceil(w / 2)))
        }
        let gaps = CGFloat(max(0, widths.count - 1)) * 3
        return Cache(widths: widths, minimums: minimums,
                     ideal: widths.reduce(gaps, +), minimum: minimums.reduce(gaps, +))
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        // The AppKit document can keep its old height when the legacy scroller appears.
        // Reserve its lane in the row itself so both the tabs and + stay centered.
        CGSize(width: max(cache.minimum, min(viewport, cache.ideal)),
               height: tabBarHeight - (cache.minimum > viewport ? ThinScroller.thickness : 0))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let room = cache.ideal - cache.minimum
        let scale = room > 0 ? max(0, min(1, (bounds.width - cache.minimum) / room)) : 1
        var x = bounds.minX
        for (i, view) in subviews.enumerated() {
            let width = cache.minimums[i] + (cache.widths[i] - cache.minimums[i]) * scale
            view.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: .init(width: width, height: 23))
            x += width + 3
        }
    }
}

// Give the native draggable scroller its own five-point lane when tabs overflow.
private struct TabStripScroll<Content: View>: NSViewRepresentable {
    @ViewBuilder var content: () -> Content

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let clip = scroll.contentView
        scroll.drawsBackground = false
        scroll.scrollerStyle = .legacy
        scroll.horizontalScroller = ThinScroller(frame: NSRect(x: 0, y: 0, width: 100, height: 5))
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let host = NSHostingView(rootView: content())
        host.sizingOptions = [.intrinsicContentSize]
        host.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = host
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            host.topAnchor.constraint(equalTo: clip.topAnchor)
        ])
        return scroll
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height, width.isFinite, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? NSHostingView<Content>)?.rootView = content()
    }

}

final class ThinScroller: NSScroller {
    static let thickness: CGFloat = 5
    private var vertical: Bool { frame.height > frame.width }
    override class func scrollerWidth(for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style) -> CGFloat { thickness }
    override func rect(for part: NSScroller.Part) -> NSRect {
        let rect = super.rect(for: part)
        guard !rect.isEmpty else { return rect }
        return vertical ? NSRect(x: bounds.minX, y: rect.minY, width: bounds.width, height: rect.height)
                        : NSRect(x: rect.minX, y: bounds.minY, width: rect.width, height: bounds.height)
    }
    override func draw(_ dirtyRect: NSRect) {
        let knob = rect(for: .knob)
        guard !knob.isEmpty else { return }
        let thumb = vertical ? NSRect(x: bounds.midX - 1.5, y: knob.minY, width: 3, height: knob.height)
                             : NSRect(x: knob.minX, y: bounds.midY - 1.5, width: knob.width, height: 3)
        NSColor.secondaryLabelColor.setFill()
        NSBezierPath(roundedRect: thumb, xRadius: 1.5, yRadius: 1.5).fill()
    }
}
