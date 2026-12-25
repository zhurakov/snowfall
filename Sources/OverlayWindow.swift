import AppKit

enum OverlayPlaneRole {
    case behindWindows
    case aboveWindows
}

/// Borderless, click-through desktop/foreground overlay. Cannot become key or main.
final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    convenience init(screen: NSScreen, role: OverlayPlaneRole = .behindWindows) {
        self.init(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        canHide = false
        animationBehavior = .none
        collectionBehavior = [
            .canJoinAllSpaces,
            .stationary,
            .ignoresCycle,
            .fullScreenAuxiliary
        ]

        switch role {
        case .behindWindows:
            // Sit on the wallpaper, behind Finder icons, Dock, and every normal app window.
            let desktopIcon = CGWindowLevelForKey(.desktopIconWindow)
            level = NSWindow.Level(rawValue: Int(desktopIcon) - 1)
        case .aboveWindows:
            // Float gently in front of normal app windows (`ignoresMouseEvents = true` passes all clicks/scrolls through).
            level = .floating
        }
        setFrame(screen.frame, display: false)
    }
}
