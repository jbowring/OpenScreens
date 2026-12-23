#if os(macOS)
import AppKit
import SwiftUI

extension View {
    /// Says whether the window this is in can be seen, now and each time that
    /// changes. One that is closed, minimised, covered or in another space
    /// cannot, and neither can those of an app that is hidden.
    func onWindowVisibilityChange(_ action: @escaping (_ canBeSeen: Bool) -> Void) -> some View {
        background(WindowVisibility(action: action))
    }
}

private struct WindowVisibility: NSViewRepresentable {
    let action: (Bool) -> Void

    func makeNSView(context: Context) -> WindowVisibilityReportingView {
        WindowVisibilityReportingView()
    }

    func updateNSView(_ view: WindowVisibilityReportingView, context: Context) {
        view.action = action
    }
}

final class WindowVisibilityReportingView: WindowVisibilityView {
    var action: ((Bool) -> Void)? {
        didSet { report() }
    }
    private var lastReported: Bool?

    override func windowVisibilityMayHaveChanged() {
        report()
    }

    private func report() {
        let isSeen = windowCanBeSeen
        guard let action, lastReported != isSeen else { return }
        lastReported = isSeen
        action(isSeen)
    }
}

/// A view that keeps an eye on whether the window it is in can be seen.
class WindowVisibilityView: NSView {
    /// Whether a window can be seen. Tests have windows that never are.
    var canBeSeen: (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }

    final var windowCanBeSeen: Bool {
        window.map(canBeSeen) ?? false
    }

    /// Called when the view has another window, or the system says that more
    /// or less of the one it has can be seen.
    func windowVisibilityMayHaveChanged() {}

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(occlusionStateDidChange),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        windowVisibilityMayHaveChanged()
    }

    @objc private func occlusionStateDidChange() {
        windowVisibilityMayHaveChanged()
    }
}
#endif
