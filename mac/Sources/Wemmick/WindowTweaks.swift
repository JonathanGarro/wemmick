import AppKit

// a small appkit adjustment swiftui has no setting for, as in screenbook and daybook: no line between
// the sidebar and the pane beside it, so the window's one background shows all around the sidebar's panel
@MainActor
enum WindowTweaks {
    private static var installed = false
    private static weak var sidebarEdge: NSView?

    // safe to call more than once. only the first call does anything
    static func install() {
        guard !installed else { return }
        installed = true
        // the edge can be rebuilt whenever the split view lays out, so check after every window update.
        // once found and hidden, the check is a single comparison
        NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: nil, queue: .main) { note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                if let edge = sidebarEdge, edge.window != nil, edge.subviews.allSatisfy({ $0.alphaValue == 0 }) { return }
                guard let root = window?.contentView?.superview else { return }
                hideSidebarEdge(in: root)
            }
        }
    }

    // the divider still resizes the sidebar when dragged
    private static func hideSidebarEdge(in view: NSView) {
        if String(describing: type(of: view)) == "NSVibrantSplitDividerView" {
            for sub in view.subviews { sub.alphaValue = 0 }
            sidebarEdge = view
            return
        }
        for sub in view.subviews { hideSidebarEdge(in: sub) }
    }
}
