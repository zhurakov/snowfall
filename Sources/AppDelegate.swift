import AppKit
import QuartzCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let layerModeDefaultsKey = "SnowfallLayerMode"

    private var installer: InstallerWindowController?
    private var statusBar: StatusBarController?
    private var backWindows: [OverlayWindow] = []
    private var frontWindows: [OverlayWindow] = []
    private var screens: [NSScreen] = []
    private var canvases: [SnowCanvasView] = []
    private var textures: [FlakeTexture] = []
    private var metalContext: MetalSnowContext?
    private var exposureTimer: Timer?
    private var currentPollInterval: TimeInterval = 0
    private var pollTickCounter: UInt64 = 0
    private let windEpoch = CACurrentMediaTime()
    private var layerMode: SnowLayerMode = .depth3D
    private var userPaused = false
    private var asleep = false
    private var screensAsleep = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let sheet = FlakeAtlas.makeSheet()
        textures = sheet.textures
        metalContext = MetalSnowContext(sheet: sheet)

        // Present minimalist interactive installer card when opened from DMG / Downloads / outside Applications.
        if InstallerWindowController.needsInstallation() {
            let installerController = InstallerWindowController()
            installer = installerController
            installerController.present(
                textures: textures,
                metalContext: metalContext,
                windEpoch: windEpoch
            )
            return
        }

        NSApp.setActivationPolicy(.accessory)

        if let saved = UserDefaults.standard.string(forKey: Self.layerModeDefaultsKey),
           let parsed = SnowLayerMode(rawValue: saved) {
            layerMode = parsed
        }

        statusBar = StatusBarController(initialMode: layerMode)
        statusBar?.onSelectLayerMode = { [weak self] mode in
            self?.applyLayerMode(mode)
        }
        statusBar?.onTogglePause = { [weak self] in
            self?.toggleUserPause()
        }
        statusBar?.onQuit = {
            NSApp.terminate(nil)
        }

        rebuildOverlays()
        observeEnvironment()
        applyEnergyPolicy()
        applyRunningState(animatedUserTransition: false, checkWallpaper: true)

        DispatchQueue.main.async { [weak self] in
            self?.applyRunningState(animatedUserTransition: false, checkWallpaper: false)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    private func applyLayerMode(_ mode: SnowLayerMode) {
        guard layerMode != mode else { return }
        layerMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.layerModeDefaultsKey)
        statusBar?.setLayerMode(mode)
        syncWindowVisibilityForMode()
        canvases.forEach { $0.setLayerMode(mode, animated: true) }
        applyRunningState(animatedUserTransition: true, checkWallpaper: false)
    }

    private func syncWindowVisibilityForMode() {
        for index in screens.indices {
            if layerMode == .behindWindows {
                frontWindows[index].orderOut(nil)
            } else {
                frontWindows[index].orderFrontRegardless()
            }
            backWindows[index].orderFrontRegardless()
        }
    }

    private func observeEnvironment() {
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(
            self,
            selector: #selector(handleSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(handleWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(handleScreensSleep),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(handleScreensWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(handleSpaceChange),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(handleDesktopExposureHint),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(handleDesktopExposureHint),
            name: NSWorkspace.didHideApplicationNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(handleDesktopExposureHint),
            name: NSWorkspace.didUnhideApplicationNotification,
            object: nil
        )

        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handleScreenChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleOcclusion),
            name: NSWindow.didChangeOcclusionStateNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handlePowerOrThermalChange),
            name: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handlePowerOrThermalChange),
            name: ProcessInfo.thermalStateDidChangeNotification,
            object: nil
        )

        updatePollingTimer()
    }

    private func updatePollingTimer() {
        let shouldPoll = !userPaused && !asleep && !screensAsleep
        guard shouldPoll else {
            exposureTimer?.invalidate()
            exposureTimer = nil
            currentPollInterval = 0
            return
        }

        let anyPaused = canvases.contains { $0.pacing == .paused }
        let desiredInterval: TimeInterval = anyPaused ? 0.40 : 0.90
        guard abs(currentPollInterval - desiredInterval) > 0.01 || exposureTimer == nil else { return }

        exposureTimer?.invalidate()
        let timer = Timer(timeInterval: desiredInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.pollTickCounter &+= 1
            let checkWP = (self.pollTickCounter % 6 == 0)
            self.applyRunningState(animatedUserTransition: false, checkWallpaper: checkWP)
        }
        timer.tolerance = desiredInterval * 0.25
        RunLoop.main.add(timer, forMode: .common)
        exposureTimer = timer
        currentPollInterval = desiredInterval
    }

    private func rebuildOverlays() {
        canvases.forEach { $0.setPacing(.paused, animated: false) }
        backWindows.forEach { $0.orderOut(nil) }
        frontWindows.forEach { $0.orderOut(nil) }
        backWindows.removeAll()
        frontWindows.removeAll()
        screens.removeAll()
        canvases.removeAll()

        for (index, screen) in NSScreen.screens.enumerated() {
            let backWin = OverlayWindow(screen: screen, role: .behindWindows)
            let frontWin = OverlayWindow(screen: screen, role: .aboveWindows)

            let rect = NSRect(origin: .zero, size: screen.frame.size)
            let canvas = SnowCanvasView(
                frame: rect,
                screen: screen,
                textures: textures,
                metalContext: metalContext,
                seed: 0x51F10A7E &+ UInt64(index) &* 0x9E3779B97F4A7C15,
                windEpoch: windEpoch
            )
            let fgView = ForegroundSnowView(frame: rect)
            fgView.autoresizingMask = [.width, .height]
            frontWin.contentView = fgView

            canvas.attachForegroundView(fgView)
            canvas.setLayerMode(layerMode, animated: false)
            canvas.onRequestLiveWindowSync = { [weak self] in
                self?.applyRunningState(animatedUserTransition: false, checkWallpaper: false)
            }
            canvas.autoresizingMask = [.width, .height]
            backWin.contentView = canvas

            backWin.orderFrontRegardless()
            if layerMode != .behindWindows {
                frontWin.orderFrontRegardless()
            }

            backWindows.append(backWin)
            frontWindows.append(frontWin)
            screens.append(screen)
            canvases.append(canvas)
        }

        applyEnergyPolicy()
        applyRunningState(animatedUserTransition: false, checkWallpaper: true)
    }

    private func toggleUserPause() {
        userPaused.toggle()
        statusBar?.setPaused(userPaused)
        applyRunningState(animatedUserTransition: true, checkWallpaper: false)
        updatePollingTimer()
    }

    private func applyEnergyPolicy() {
        let info = ProcessInfo.processInfo
        let conserve = info.isLowPowerModeEnabled
            || info.thermalState == .serious
            || info.thermalState == .critical
        canvases.forEach { $0.setEnergyConservation(conserve) }
    }

    private func applyRunningState(animatedUserTransition: Bool, checkWallpaper: Bool) {
        let globallyBlocked = userPaused || asleep || screensAsleep
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0

        for index in screens.indices {
            let backWindow = backWindows[index]
            let frontWindow = frontWindows[index]
            let screen = screens[index]
            let canvas = canvases[index]
            canvas.updateWorldOrigin(backWindow.frame.origin)

            if checkWallpaper {
                canvas.refreshWallpaper(for: screen)
            }

            if globallyBlocked {
                canvas.setPacing(.paused, animated: animatedUserTransition)
                continue
            }

            let backVisible = backWindow.occlusionState.contains(.visible)
            let frontVisible = (layerMode != .behindWindows) && frontWindow.occlusionState.contains(.visible)
            if !backVisible && !frontVisible {
                canvas.setPacing(.paused, animated: false)
                continue
            }

            let snapshot = Self.queryDesktopSnapshot(
                aboveWindowID: CGWindowID(backWindow.windowNumber),
                screenFrameAppKit: screen.frame,
                primaryScreenHeight: primaryHeight
            )
            canvas.updateDesktopWindows(snapshot.localWindows)

            // Never shut off snow on an active desktop when a window is maximized:
            // - In `3D Depth` and `Above Windows`, foreground flakes remain visible across the screen at 60 fps.
            // - In `Behind Windows`, snow remains visible in the Menu Bar strip & around the Dock at 30 fps when mostly covered, 60 fps when open.
            let targetPacing: SnowRenderPacing
            switch layerMode {
            case .depth3D, .aboveWindows:
                targetPacing = .full60fps
            case .behindWindows:
                targetPacing = snapshot.exposedFraction < 0.20 ? .peripheral30fps : .full60fps
            }
            canvas.setPacing(targetPacing, animated: animatedUserTransition)
        }

        updatePollingTimer()
    }

    private struct DesktopSnapshot {
        var exposedFraction: Double
        var localWindows: [DesktopWindowInfo]
    }

    /// Samples uncovered wallpaper across the FULL `screen.frame` (including Menu Bar & Dock strips!)
    /// and collects open app windows for window-top snow crests.
    private static func queryDesktopSnapshot(
        aboveWindowID: CGWindowID,
        screenFrameAppKit sf: NSRect,
        primaryScreenHeight: CGFloat
    ) -> DesktopSnapshot {
        guard sf.width > 1, sf.height > 1, primaryScreenHeight > 0 else {
            return DesktopSnapshot(exposedFraction: 1.0, localWindows: [])
        }

        let screenCG = CGRect(
            x: sf.minX,
            y: primaryScreenHeight - sf.maxY,
            width: sf.width,
            height: sf.height
        )

        let options: CGWindowListOption = [.optionOnScreenAboveWindow, .excludeDesktopElements]
        guard let info = CGWindowListCopyWindowInfo(options, aboveWindowID) as? [[String: Any]],
              !info.isEmpty else {
            return DesktopSnapshot(exposedFraction: 1.0, localWindows: [])
        }

        let selfPID = Int(ProcessInfo.processInfo.processIdentifier)
        var screenBlockers: [CGRect] = []
        var localWindows: [DesktopWindowInfo] = []
        screenBlockers.reserveCapacity(min(info.count, 16))
        localWindows.reserveCapacity(min(info.count, 16))

        for entry in info {
            if let ownerPID = entry[kCGWindowOwnerPID as String] as? Int, ownerPID == selfPID {
                continue
            }
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                  let alpha = entry[kCGWindowAlpha as String] as? Double, alpha >= 0.92,
                  let dict = entry[kCGWindowBounds as String] as? NSDictionary else {
                continue
            }
            var rect = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(dict, &rect) else { continue }

            let clippedScreen = rect.intersection(screenCG)
            if !clippedScreen.isNull, clippedScreen.width > 24, clippedScreen.height > 24 {
                screenBlockers.append(clippedScreen)
            }

            if !clippedScreen.isNull, clippedScreen.width > 60, clippedScreen.height > 48,
               let winNum = entry[kCGWindowNumber as String] as? UInt32 {
                let localRect = CGRect(
                    x: rect.minX - screenCG.minX,
                    y: rect.minY - screenCG.minY,
                    width: rect.width,
                    height: rect.height
                )
                localWindows.append(DesktopWindowInfo(windowID: winNum, rect: localRect))
            }
        }

        let exposed = screenBlockers.isEmpty ? 1.0 : uncoveredFraction(in: screenCG, blockers: screenBlockers)
        return DesktopSnapshot(exposedFraction: exposed, localWindows: localWindows)
    }

    static func uncoveredFraction(in region: CGRect, blockers: [CGRect]) -> Double {
        guard region.width > 1, region.height > 1 else { return 0 }
        if blockers.isEmpty { return 1.0 }
        let cols = 24
        let rows = 16
        let stepX = region.width / CGFloat(cols)
        let stepY = region.height / CGFloat(rows)
        var uncovered = 0

        for ry in 0..<rows {
            let py = region.minY + (CGFloat(ry) + 0.5) * stepY
            for cx in 0..<cols {
                let px = region.minX + (CGFloat(cx) + 0.5) * stepX
                let pt = CGPoint(x: px, y: py)
                var covered = false
                for blocker in blockers where blocker.contains(pt) {
                    covered = true
                    break
                }
                if !covered {
                    uncovered += 1
                }
            }
        }
        return Double(uncovered) / Double(cols * rows)
    }

    @objc private func handleSleep() {
        asleep = true
        updatePollingTimer()
        applyRunningState(animatedUserTransition: false, checkWallpaper: false)
    }

    @objc private func handleWake() {
        asleep = false
        applyEnergyPolicy()
        applyRunningState(animatedUserTransition: false, checkWallpaper: true)
    }

    @objc private func handleScreensSleep() {
        screensAsleep = true
        updatePollingTimer()
        applyRunningState(animatedUserTransition: false, checkWallpaper: false)
    }

    @objc private func handleScreensWake() {
        screensAsleep = false
        applyRunningState(animatedUserTransition: false, checkWallpaper: true)
    }

    @objc private func handleScreenChange() {
        rebuildOverlays()
    }

    @objc private func handleSpaceChange() {
        applyRunningState(animatedUserTransition: false, checkWallpaper: true)
    }

    @objc private func handleOcclusion(_ notification: Notification) {
        applyRunningState(animatedUserTransition: false, checkWallpaper: false)
    }

    @objc private func handleDesktopExposureHint() {
        applyRunningState(animatedUserTransition: false, checkWallpaper: false)
    }

    @objc private func handlePowerOrThermalChange() {
        applyEnergyPolicy()
    }
}
