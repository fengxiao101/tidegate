// WindowSupport — the menu app's ordinary windows, and copying to the
// clipboard.
//
// GOTCHA: a menu bar app is not the active app, so a window it opens lands
// behind whatever is in front unless the app activates first.

import AppKit
import SwiftUI

/// One window, made on first use and kept when closed, so reopening it is
/// instant and keeps its size and place.
@MainActor
final class AppWindow {
    private var window: NSWindow?
    private let title: String
    private let size: NSSize
    private let style: NSWindow.StyleMask

    init(title: String, size: NSSize, style: NSWindow.StyleMask) {
        self.title = title
        self.size = size
        self.style = style
    }

    /// `replacingContent`: show `content` even if the window already
    /// exists. Without it an existing window keeps its view, which suits a
    /// view that observes its own model.
    func show(_ content: some View, replacingContent: Bool) {
        if let window {
            if replacingContent { window.contentView = NSHostingView(rootView: content) }
        } else {
            let created = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style,
                                   backing: .buffered, defer: false)
            created.title = title
            created.isReleasedWhenClosed = false
            created.contentView = NSHostingView(rootView: content)
            created.center()
            window = created
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

enum Clipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
