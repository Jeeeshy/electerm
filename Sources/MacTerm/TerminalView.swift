import SwiftUI
import SwiftTerm

extension NSColor {
    convenience init(rgb: Int) {
        self.init(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                  blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

final class NativeTerminal: SwiftTerm.TerminalView {
    weak var session: Session?
    var typing = false

    override func mouseDown(with event: NSEvent) {
        if session?.isSelected == false { session?.activatePane?() }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if let session, !session.live {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option])
            if !event.isARepeat, modifiers.isEmpty, event.characters?.lowercased() == "r" { session.start() }
            return
        }
        typing = true
        defer { typing = false }
        // macOS reports Fn+Left/Right as the same function characters as Home/End.
        if event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           let key = event.charactersIgnoringModifiers?.utf16.first,
           key == UInt16(NSHomeFunctionKey) || key == UInt16(NSEndFunctionKey),
           let mode = terminalInputStateSnapshot(), !mode.isAlternateBuffer, !mode.applicationCursor,
           mode.keyboardEnhancementFlags.isEmpty {
            send([key == UInt16(NSHomeFunctionKey) ? 1 : 5]); return
        }
        super.keyDown(with: event)
    }

    override func paste(_ sender: Any) {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        session?.paste(text, broadcast: true)
    }

    // Parser replies must never pass through the keyboard broadcast delegate.
    nonisolated let replies = ReplyRoute()
    nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) {
        replies.write(Data(data))
    }
}

// SwiftTerm can reply under its parser lock. Do not call into the view from this path.
final class ReplyRoute: @unchecked Sendable {
    private let lock = NSLock()
    private weak var target: PseudoTerminal?
    func bind(_ terminal: PseudoTerminal?) { lock.withLock { target = terminal } }
    func write(_ data: Data) { lock.withLock { target }?.write(data) }
}

final class TerminalHost: NSView {
    private weak var requested: NativeTerminal?
    // Switch the responder in the existing pane during the click itself. SwiftUI's
    // next layout pass then sees an already attached view.
    func mount(_ view: NativeTerminal) {
        requested = view
        guard window != nil, view.superview !== self else { return }
        subviews.first?.removeFromSuperview()
        view.removeFromSuperview()
        if bounds.width > 20, bounds.height > 20 { view.frame = bounds }
        addSubview(view)
        view.needsDisplay = true
        needsLayout = true
        if view.session?.isSelected == true { window?.makeFirstResponder(view) }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let requested, window != nil { mount(requested) }
        if let view = subviews.first as? NativeTerminal, view.session?.isSelected == true { window?.makeFirstResponder(view) }
    }
    override func layout() {
        super.layout()
        guard bounds.width > 20, bounds.height > 20, let view = subviews.first, view.frame != bounds else { return }
        view.frame = bounds
    }
}

struct TerminalView: NSViewRepresentable {
    let session: Session

    func makeNSView(context: Context) -> TerminalHost { TerminalHost() }
    func updateNSView(_ host: TerminalHost, context: Context) {
        host.mount(session.screen.view)
    }
}
