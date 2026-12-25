import AppKit

/// Borderless, click-through desktop overlay. Cannot become key or main.
final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    convenience init(screen: NSScreen) {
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
        // Sit on the wallpaper, behind Finder icons and every normal app window.
        let desktopIcon = CGWindowLevelForKey(.desktopIconWindow)
        level = NSWindow.Level(rawValue: Int(desktopIcon) - 1)
        setFrame(screen.frame, display: false)
    }
}
