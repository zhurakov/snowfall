import AppKit

final class StatusBarController: NSObject {
    private let item: NSStatusItem
    private let pauseItem: NSMenuItem
    private var modeItems: [SnowLayerMode: NSMenuItem] = [:]

    var onSelectLayerMode: ((SnowLayerMode) -> Void)?
    var onTogglePause: (() -> Void)?
    var onQuit: (() -> Void)?

    init(initialMode: SnowLayerMode = .depth3D) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        pauseItem = NSMenuItem(title: "Pause", action: #selector(togglePause), keyEquivalent: "")
        super.init()

        if let button = item.button {
            button.image = SnowflakeIcon.statusImage()
            button.image?.isTemplate = true
            button.toolTip = "Snowfall"
        }

        let menu = NSMenu()

        for mode in SnowLayerMode.allCases {
            let modeItem = NSMenuItem(title: mode.menuTitle, action: #selector(selectMode(_:)), keyEquivalent: "")
            modeItem.target = self
            modeItem.representedObject = mode.rawValue
            modeItem.state = (mode == initialMode) ? .on : .off
            menu.addItem(modeItem)
            modeItems[mode] = modeItem
        }

        menu.addItem(.separator())

        pauseItem.target = self
        menu.addItem(pauseItem)

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
    }

    func setLayerMode(_ selected: SnowLayerMode) {
        for (mode, menuItem) in modeItems {
            menuItem.state = (mode == selected) ? .on : .off
        }
    }

    func setPaused(_ paused: Bool) {
        pauseItem.title = paused ? "Resume" : "Pause"
        item.button?.appearsDisabled = paused
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = SnowLayerMode(rawValue: raw) else { return }
        setLayerMode(mode)
        onSelectLayerMode?(mode)
    }

    @objc private func togglePause() {
        onTogglePause?()
    }

    @objc private func quit() {
        onQuit?()
    }
}
