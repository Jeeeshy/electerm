import SwiftUI

// Keep the hit regions stationary. Only the badges move; the workspace order is
// committed once on mouse-up. All scratch geometry dies with the drag.
struct TabShift {
    let id: UUID, target: UUID, translation: CGFloat, gap: CGFloat
    let neighbours: Set<UUID>
    func offset(_ tab: UUID) -> CGFloat { tab == id ? translation : neighbours.contains(tab) ? gap : 0 }
}

struct TabPointer: NSViewRepresentable {
    static let closeWidth: CGFloat = 23 // 17pt close button + 6pt trailing padding
    let id: UUID, hint: () -> String, hover: (UUID, String?, CGFloat) -> Void, select: () -> Void, preview: (TabShift?) -> Void, commit: (UUID) -> Void
    func makeNSView(context: Context) -> Hit { Hit() }
    func updateNSView(_ view: Hit, context: Context) { view.input = self }
    static func dismantleNSView(_ view: Hit, coordinator: ()) { view.cancel() }

    final class Hit: NSView {
        var input: TabPointer?
        private var start: CGFloat?, regions: [(UUID, CGRect)] = [], target: UUID?
        private var shifted: Set<UUID> = []
        private var escape: Any?
        private var hoverTask: Task<Void, Never>?, showingHint = false
        override init(frame: NSRect) {
            super.init(frame: frame)
            clipsToBounds = true
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInActiveApp],
                                           owner: self, userInfo: nil))
        }
        required init?(coder: NSCoder) { nil }
        override func mouseEntered(with event: NSEvent) {
            guard NSEvent.pressedMouseButtons == 0 else { return }
            hideHint()
            hoverTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, let input, let clip = enclosingScrollView?.contentView, window != nil else { return }
                hoverTask = nil; showingHint = true
                input.hover(input.id, input.hint(), convert(bounds, to: clip).minX - clip.bounds.minX)
            }
        }
        override func mouseExited(with event: NSEvent) { hideHint() }
        private func hideHint() {
            hoverTask?.cancel(); hoverTask = nil
            if showingHint, let input { showingHint = false; input.hover(input.id, nil, 0) }
        }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var acceptsFirstResponder: Bool { false }
        override func mouseDown(with event: NSEvent) {
            cancel()
            start = enclosingScrollView?.documentView?.convert(event.locationInWindow, from: nil).x
        }
        override func mouseDragged(with event: NSEvent) {
            guard let start, let input, let doc = enclosingScrollView?.documentView else { return }
            var dx = doc.convert(event.locationInWindow, from: nil).x - start
            if regions.isEmpty {
                guard abs(dx) >= 4 else { return }
                func collect(_ v: NSView) {
                    if let hit = v as? Hit, let id = hit.input?.id {
                        var frame = hit.convert(hit.bounds, to: doc)
                        frame.size.width += TabPointer.closeWidth
                        regions.append((id, frame))
                    }
                    else { v.subviews.forEach(collect) }
                }
                collect(doc); regions.sort { $0.1.minX < $1.1.minX }
                NotificationCenter.default.addObserver(self, selector: #selector(cancel),
                    name: NSWindow.didResignKeyNotification, object: window)
                escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                    guard let self, e.window === window, e.keyCode == 53 else { return e }
                    cancel(); return nil
                }
            }
            if doc.autoscroll(with: event) { dx = doc.convert(event.locationInWindow, from: nil).x - start }
            guard let i = regions.firstIndex(where: { $0.0 == input.id }) else { return }
            let first = regions[0].1, last = regions[regions.count - 1].1, frame = regions[i].1
            let delta = min(last.maxX - frame.maxX, max(first.minX - frame.minX, dx))
            var j = i
            while j+1 < regions.count && frame.maxX + delta >= regions[j+1].1.midX { j += 1 }
            while delta < 0 && j > 0 && frame.minX + delta <= regions[j-1].1.midX { j -= 1 }
            let to = regions[j].0
            if target != to {
                let range = j > i ? (i+1)..<(j+1) : j..<i
                shifted = Set(regions[range].map(\.0))
                target = to
            }
            input.preview(TabShift(id: input.id, target: to, translation: delta,
                gap: (frame.width + 3) * (j > i ? -1 : 1), neighbours: shifted))
        }
        override func mouseUp(with event: NSEvent) {
            guard start != nil else { return }
            let destination = target
            cancel()
            if let destination { input?.commit(destination) }
            else if bounds.contains(convert(event.locationInWindow, from: nil)) { input?.select() }
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { cancel() }; super.viewWillMove(toWindow: newWindow)
        }
        @objc func cancel() {
            hideHint()
            if let escape {
                NSEvent.removeMonitor(escape); self.escape = nil
                NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            }
            if target != nil { input?.preview(nil) }
            start = nil; target = nil; regions = []; shifted = []
        }
    }
}
