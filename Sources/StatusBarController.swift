import AppKit

final class StatusBarController: NSObject {
    private let item: NSStatusItem
    private let pauseItem: NSMenuItem
    var onTogglePause: (() -> Void)?
    var onQuit: (() -> Void)?

    override init() {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        pauseItem = NSMenuItem(title: "Pause", action: #selector(togglePause), keyEquivalent: "")
        super.init()

        if let button = item.button {
            button.image = SnowflakeIcon.statusImage()
            button.image?.isTemplate = true
            button.toolTip = "Snowfall"
        }

        pauseItem.target = self
        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "")
        quitItem.target = self

        let menu = NSMenu()
        menu.addItem(pauseItem)
        menu.addItem(quitItem)
        item.menu = menu
    }

    func setPaused(_ paused: Bool) {
        pauseItem.title = paused ? "Resume" : "Pause"
        item.button?.appearsDisabled = paused
    }

    @objc private func togglePause() {
        onTogglePause?()
    }

    @objc private func quit() {
        onQuit?()
    }
}
