#if os(macOS)
import AppKit
import SwiftUI

/// This view hides the menu bar while its window is in full screen and key,
/// when `hidesMenuBar` is set, so the top edge of the screen belongs to the
/// remote Mac. It also reports when the window enters and leaves full screen.
///
/// macOS normally slides the menu bar down over a full-screen window when the
/// pointer reaches the top edge. That covers the remote Mac's own menu bar.
struct FullScreenTopEdge: NSViewRepresentable {
    let hidesMenuBar: Bool
    let onFullScreenChange: (Bool) -> Void

    func makeNSView(context: Context) -> FullScreenTopEdgeView {
        FullScreenTopEdgeView()
    }

    func updateNSView(_ view: FullScreenTopEdgeView, context: Context) {
        view.onFullScreenChange = onFullScreenChange
        view.hidesMenuBar = hidesMenuBar
    }
}

final class FullScreenTopEdgeView: NSView {
    var onFullScreenChange: ((Bool) -> Void)?
    var hidesMenuBar = false {
        didSet { if hidesMenuBar != oldValue { apply() } }
    }

    /// The presentation options macOS chose for the window's full screen,
    /// put back when the menu bar is wanted again.
    private var fullScreenOptions: NSApplication.PresentationOptions?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Notification Center drops these observations by itself when the
        // view goes away.
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        let names: [Notification.Name] = [
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
        ]
        for name in names {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowChanged(_:)), name: name, object: window)
        }
        onFullScreenChange?(window.styleMask.contains(.fullScreen))
        apply()
    }

    @objc private func windowChanged(_ notification: Notification) {
        switch notification.name {
        case NSWindow.didEnterFullScreenNotification:
            fullScreenOptions = NSApp.presentationOptions
            onFullScreenChange?(true)
        case NSWindow.didExitFullScreenNotification:
            fullScreenOptions = nil
            onFullScreenChange?(false)
        case NSWindow.didResignKeyNotification:
            restore()
            return
        default:
            break
        }
        apply()
    }

    private func apply() {
        guard let window, window.styleMask.contains(.fullScreen), window.isKeyWindow else { return }
        if hidesMenuBar {
            if fullScreenOptions == nil { fullScreenOptions = NSApp.presentationOptions }
            let hidden: NSApplication.PresentationOptions = [.fullScreen, .hideDock, .hideMenuBar]
            if NSApp.presentationOptions != hidden { NSApp.presentationOptions = hidden }
        } else {
            restore()
        }
    }

    private func restore() {
        guard let fullScreenOptions, NSApp.presentationOptions != fullScreenOptions,
              NSApp.presentationOptions.contains(.fullScreen) else { return }
        NSApp.presentationOptions = fullScreenOptions
    }
}
#endif
