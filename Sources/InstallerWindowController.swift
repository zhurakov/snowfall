import AppKit
import QuartzCore

/// Minimalist interactive live-Metal installer card:
/// Displays ONLY the Snowfall icon, "Snowfall" title, and "Install" button over live 60 fps interactive snow.
final class InstallerWindowController: NSObject {
    static let cardSize = NSSize(width: 400, height: 300)

    private var window: InstallerPanelWindow?
    private var snowCanvas: SnowCanvasView?
    private var installButton: SnowInstallPillButton?
    private var closeButton: SnowCloseDotButton?
    private var iconView: NSImageView?
    private var isInstalling = false

    /// Returns true when launched outside `/Applications` and `~/Applications` (e.g. from DMG, Downloads, Desktop, or AppTranslocation).
    static func needsInstallation(
        bundleURL: URL = Bundle.main.bundleURL,
        arguments: [String] = CommandLine.arguments,
        homeDirectory: String = NSHomeDirectory()
    ) -> Bool {
        if arguments.contains("--installer") {
            return true
        }
        if arguments.contains("--direct") || arguments.contains("--installed-relaunch") {
            return false
        }
        let path = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard path.hasSuffix(".app") else {
            return false
        }
        let userApps = (homeDirectory as NSString).appendingPathComponent("Applications") + "/"
        if path.hasPrefix("/Applications/") || path.hasPrefix(userApps) {
            return false
        }
        return true
    }

    func present(
        textures: [FlakeTexture],
        metalContext: MetalSnowContext?,
        windEpoch: CFTimeInterval
    ) {
        let screen = NSScreen.main ?? NSScreen.screens.first!
        let origin = NSPoint(
            x: round(screen.visibleFrame.midX - Self.cardSize.width * 0.5),
            y: round(screen.visibleFrame.midY - Self.cardSize.height * 0.5 + 16)
        )
        let frame = NSRect(origin: origin, size: Self.cardSize)

        let panel = InstallerPanelWindow(contentRect: frame, screen: screen)
        let root = InstallerCardBackdropView(frame: NSRect(origin: .zero, size: Self.cardSize))

        // Live 60 fps Metal snow with interactive cursor vortex wakes right inside the card.
        let canvas = SnowCanvasView(
            frame: root.bounds,
            screen: screen,
            textures: textures,
            metalContext: metalContext,
            seed: 0x51F10A7ECAFEBABE,
            windEpoch: windEpoch,
            particleCountOverride: 88,
            captureWallpaper: false
        )
        canvas.autoresizingMask = [.width, .height]
        root.addSubview(canvas)

        // Centered AppIcon (100x100 pt, crisp 2x Retina).
        let iconCG = AppIconGenerator.renderIcon(size: 512)
        let iconImage = NSImage(cgImage: iconCG, size: NSSize(width: 100, height: 100))
        let icon = NonInteractiveImageView(frame: NSRect(
            x: (Self.cardSize.width - 100) * 0.5,
            y: 162,
            width: 100,
            height: 100
        ))
        icon.image = iconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.wantsLayer = true
        root.addSubview(icon)

        // ONLY program name ("Snowfall") — zero subtitle or extra copy.
        let titleLabel = NonInteractiveTextField(labelWithString: "Snowfall")
        titleLabel.font = Self.roundedOrDisplayFont(size: 24, weight: .semibold)
        titleLabel.textColor = NSColor(srgbRed: 0.965, green: 0.982, blue: 1.0, alpha: 0.98)
        titleLabel.alignment = .center
        titleLabel.frame = NSRect(x: 40, y: 116, width: Self.cardSize.width - 80, height: 32)
        root.addSubview(titleLabel)

        // ONLY "Install" button (English).
        let buttonWidth: CGFloat = 164
        let buttonHeight: CGFloat = 42
        let button = SnowInstallPillButton(frame: NSRect(
            x: (Self.cardSize.width - buttonWidth) * 0.5,
            y: 42,
            width: buttonWidth,
            height: buttonHeight
        ))
        button.onClick = { [weak self] in
            self?.performInstall()
        }
        root.addSubview(button)

        // Minimalist top-left close dot (×) with zero text.
        let close = SnowCloseDotButton(frame: NSRect(x: 16, y: Self.cardSize.height - 36, width: 20, height: 20))
        close.onClick = {
            NSApp.terminate(nil)
        }
        root.addSubview(close)

        panel.contentView = root
        self.window = panel
        self.snowCanvas = canvas
        self.installButton = button
        self.closeButton = close
        self.iconView = icon

        NSApp.setActivationPolicy(.regular)
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        canvas.setPacing(.full60fps, animated: true)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1.0
        }
    }

    private static func roundedOrDisplayFont(size: CGFloat, weight: NSFont.Weight) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        if let desc = base.fontDescriptor.withDesign(.rounded),
           let rounded = NSFont(descriptor: desc, size: size) {
            return rounded
        }
        return base
    }

    private func performInstall() {
        guard !isInstalling else { return }
        isInstalling = true
        installButton?.setCompletedState()
        snowCanvas?.triggerSwirlBurst()

        let sourceURL = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let mountedVolume = Self.mountedDMGVolumePath(for: sourceURL)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let destinationURL = try Self.installBundle(from: sourceURL)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.46) {
                    self?.finishAndLaunchInstalledApp(at: destinationURL, unmountVolume: mountedVolume)
                }
            } catch {
                DispatchQueue.main.async {
                    self?.isInstalling = false
                    self?.installButton?.resetToIdle()
                }
            }
        }
    }

    static func mountedDMGVolumePath(for bundleURL: URL) -> String? {
        let path = bundleURL.standardizedFileURL.path
        guard path.hasPrefix("/Volumes/") else { return nil }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard components.count >= 2 else { return nil }
        return "/Volumes/" + String(components[1])
    }

    private static func installBundle(from sourceURL: URL) throws -> URL {
        let fm = FileManager.default
        let targetDir: URL
        if fm.isWritableFile(atPath: "/Applications") {
            targetDir = URL(fileURLWithPath: "/Applications", isDirectory: true)
        } else {
            let userApps = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Applications", isDirectory: true)
            try fm.createDirectory(at: userApps, withIntermediateDirectories: true)
            targetDir = userApps
        }

        let destURL = targetDir.appendingPathComponent("Snowfall.app", isDirectory: true)
        if sourceURL.standardizedFileURL == destURL.standardizedFileURL {
            return destURL
        }

        // Terminate any previously running installed instance before replacing the bundle.
        let bundleID = Bundle.main.bundleIdentifier ?? "com.nikitazhurakov.snowfall"
        let currentPID = ProcessInfo.processInfo.processIdentifier
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        where app.processIdentifier != currentPID {
            app.terminate()
        }

        let stagingURL = targetDir.appendingPathComponent(".Snowfall-stage-\(currentPID).app", isDirectory: true)
        try? fm.removeItem(at: stagingURL)
        try fm.copyItem(at: sourceURL, to: stagingURL)

        // Strip Gatekeeper quarantine xattr on the freshly installed bundle so subsequent launches are seamless.
        stripQuarantineRecursively(at: stagingURL)

        if fm.fileExists(atPath: destURL.path) {
            _ = try fm.replaceItemAt(destURL, withItemAt: stagingURL)
        } else {
            try fm.moveItem(at: stagingURL, to: destURL)
        }
        return destURL
    }

    private static func stripQuarantineRecursively(at rootURL: URL) {
        let fm = FileManager.default
        removexattr(rootURL.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        guard let enumerator = fm.enumerator(at: rootURL, includingPropertiesForKeys: nil) else { return }
        for case let fileURL as URL in enumerator {
            removexattr(fileURL.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        }
    }

    private func finishAndLaunchInstalledApp(at destURL: URL, unmountVolume: String?) {
        guard let panel = window else {
            launchAndExit(destURL: destURL, unmountVolume: unmountVolume)
            return
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            self?.snowCanvas?.setPacing(.paused, animated: false)
            self?.launchAndExit(destURL: destURL, unmountVolume: unmountVolume)
        })
    }

    private func launchAndExit(destURL: URL, unmountVolume: String?) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.arguments = ["--installed-relaunch"]

        NSWorkspace.shared.openApplication(at: destURL, configuration: config) { _, _ in
            if let vol = unmountVolume {
                Self.scheduleDMGDetach(volumePath: vol)
            }
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }
    }

    private static func scheduleDMGDetach(volumePath: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c",
            "sleep 1.2; /usr/bin/hdiutil detach \"$1\" -quiet >/dev/null 2>&1 || /usr/bin/hdiutil detach \"$1\" -force -quiet >/dev/null 2>&1",
            "sh",
            volumePath
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
    }

    /// Renders a pixel-accurate 2x Retina preview PNG of the minimalist interactive installer card.
    static func renderPreviewPNG(to outputPath: String, sheet: FlakeAtlasSheet) throws {
        let scale: CGFloat = 2.0
        let w = Int(cardSize.width * scale)
        let h = Int(cardSize.height * scale)
        let margin = 48
        let canvasW = w + margin * 2
        let canvasH = h + margin * 2
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: nil,
            width: canvasW,
            height: canvasH,
            bitsPerComponent: 8,
            bytesPerRow: canvasW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "InstallerPreview", code: 1)
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // Subtle ambient desktop wallpaper vignette behind the floating glass card so its rounded silhouette is clear.
        let wallGrad = CGGradient(
            colorSpace: cs,
            colorComponents: [
                0.075, 0.105, 0.175, 1.0,
                0.125, 0.180, 0.290, 1.0
            ],
            locations: [0.0, 1.0],
            count: 2
        )!
        ctx.drawLinearGradient(
            wallGrad,
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: CGFloat(canvasW), y: CGFloat(canvasH)),
            options: []
        )

        let cardRect = CGRect(x: CGFloat(margin), y: CGFloat(margin), width: CGFloat(w), height: CGFloat(h))
        let cornerR: CGFloat = 26 * scale
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)

        // Deep floating macOS window shadow.
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -18),
            blur: 40,
            color: CGColor(srgbRed: 0.0, green: 0.015, blue: 0.045, alpha: 0.62)
        )
        ctx.addPath(cardPath)
        ctx.setFillColor(CGColor(srgbRed: 0.04, green: 0.06, blue: 0.11, alpha: 1.0))
        ctx.fillPath()
        ctx.restoreGState()

        // Clip inside rounded card.
        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.clip()

        let cardGrad = CGGradient(
            colorSpace: cs,
            colorComponents: [
                0.032, 0.048, 0.088, 0.96,
                0.058, 0.090, 0.158, 0.96,
                0.086, 0.136, 0.232, 0.96
            ],
            locations: [0.0, 0.56, 1.0],
            count: 3
        )!
        ctx.drawLinearGradient(
            cardGrad,
            start: CGPoint(x: cardRect.midX, y: cardRect.minY),
            end: CGPoint(x: cardRect.midX, y: cardRect.maxY),
            options: []
        )

        let glowGrad = CGGradient(
            colorSpace: cs,
            colorComponents: [
                0.42, 0.70, 1.0, 0.19,
                0.20, 0.42, 0.78, 0.00
            ],
            locations: [0.0, 1.0],
            count: 2
        )!
        ctx.drawRadialGradient(
            glowGrad,
            startCenter: CGPoint(x: cardRect.midX, y: cardRect.minY + cardRect.height * 0.68),
            startRadius: 0,
            endCenter: CGPoint(x: cardRect.midX, y: cardRect.minY + cardRect.height * 0.68),
            endRadius: cardRect.width * 0.56,
            options: []
        )

        // Draw real snowflakes from SnowSimulation using actual FlakeAtlas tiles!
        let sim = SnowSimulation(
            width: cardSize.width,
            height: cardSize.height,
            textures: sheet.textures,
            seed: 0x51F10A7ECAFEBABE,
            particleCount: 88
        )
        for _ in 0..<18 {
            sim.step(dt: 1.0 / 60.0, syncedWindTime: 1.5)
        }
        let atlasImg = makeAtlasCGImage(sheet: sheet, colorSpace: cs)
        for p in sim.particles {
            let col = p.textureIndex % sheet.columns
            let row = p.textureIndex / sheet.columns
            let tileCrop = CGRect(
                x: CGFloat(col * sheet.tileSize),
                y: CGFloat(row * sheet.tileSize),
                width: CGFloat(sheet.tileSize),
                height: CGFloat(sheet.tileSize)
            )
            guard let sub = atlasImg.cropping(to: tileCrop) else { continue }
            let px = cardRect.minX + p.x * scale
            let py = cardRect.maxY - p.y * scale
            let sz = p.size * scale
            ctx.saveGState()
            ctx.translateBy(x: px, y: py)
            ctx.rotate(by: p.rotation)
            ctx.setAlpha(min(1.0, p.opacity * 1.15))
            ctx.draw(sub, in: CGRect(x: -sz * 0.5, y: -sz * 0.5, width: sz, height: sz))
            ctx.restoreGState()
        }

        // Close button dot (top-left).
        let closeRect = CGRect(
            x: cardRect.minX + 16 * scale,
            y: cardRect.maxY - 36 * scale,
            width: 20 * scale,
            height: 20 * scale
        )
        ctx.setFillColor(CGColor(srgbRed: 0.78, green: 0.86, blue: 1.0, alpha: 0.12))
        ctx.fillEllipse(in: closeRect)
        ctx.setStrokeColor(CGColor(srgbRed: 0.85, green: 0.92, blue: 1.0, alpha: 0.55))
        ctx.setLineWidth(1.5 * scale)
        ctx.setLineCap(.round)
        let d: CGFloat = 4.2 * scale
        ctx.move(to: CGPoint(x: closeRect.midX - d, y: closeRect.midY - d))
        ctx.addLine(to: CGPoint(x: closeRect.midX + d, y: closeRect.midY + d))
        ctx.move(to: CGPoint(x: closeRect.midX - d, y: closeRect.midY + d))
        ctx.addLine(to: CGPoint(x: closeRect.midX + d, y: closeRect.midY - d))
        ctx.strokePath()

        // AppIcon (100x100 pt).
        let iconCG = AppIconGenerator.renderIcon(size: 512)
        let iconRect = CGRect(
            x: cardRect.midX - 50 * scale,
            y: cardRect.minY + 162 * scale,
            width: 100 * scale,
            height: 100 * scale
        )
        ctx.draw(iconCG, in: iconRect)

        // ONLY "Snowfall" title.
        drawCenteredText(
            "Snowfall",
            in: ctx,
            centerX: cardRect.midX,
            baselineY: cardRect.minY + 123 * scale,
            font: roundedOrDisplayFont(size: 24 * scale, weight: .semibold),
            color: NSColor(srgbRed: 0.97, green: 0.985, blue: 1.0, alpha: 0.98)
        )

        // ONLY "Install" luminous pill button.
        let btnRect = CGRect(
            x: cardRect.midX - 82 * scale,
            y: cardRect.minY + 42 * scale,
            width: 164 * scale,
            height: 42 * scale
        )
        let btnPath = CGPath(roundedRect: btnRect, cornerWidth: 21 * scale, cornerHeight: 21 * scale, transform: nil)
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -4 * scale),
            blur: 18 * scale,
            color: CGColor(srgbRed: 0.45, green: 0.74, blue: 1.0, alpha: 0.34)
        )
        ctx.addPath(btnPath)
        ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.985, blue: 1.0, alpha: 1.0))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(btnPath)
        ctx.clip()
        let btnGrad = CGGradient(
            colorSpace: cs,
            colorComponents: [
                0.86, 0.93, 1.00, 1.0,
                0.99, 0.995, 1.00, 1.0
            ],
            locations: [0.0, 1.0],
            count: 2
        )!
        ctx.drawLinearGradient(
            btnGrad,
            start: CGPoint(x: btnRect.midX, y: btnRect.minY),
            end: CGPoint(x: btnRect.midX, y: btnRect.maxY),
            options: []
        )
        ctx.restoreGState()

        drawCenteredText(
            "Install",
            in: ctx,
            centerX: btnRect.midX,
            baselineY: btnRect.midY - 5.5 * scale,
            font: roundedOrDisplayFont(size: 15 * scale, weight: .semibold),
            color: NSColor(srgbRed: 0.045, green: 0.075, blue: 0.145, alpha: 0.96)
        )

        // Hairline glass specular border.
        let rimRect = cardRect.insetBy(dx: 0.75 * scale, dy: 0.75 * scale)
        let rimPath = CGPath(roundedRect: rimRect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)
        ctx.addPath(rimPath)
        ctx.setStrokeColor(CGColor(srgbRed: 0.82, green: 0.91, blue: 1.0, alpha: 0.24))
        ctx.setLineWidth(1.0 * scale)
        ctx.strokePath()

        ctx.restoreGState()

        guard let outImage = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(
                  URL(fileURLWithPath: outputPath) as CFURL,
                  "public.png" as CFString,
                  1,
                  nil
              ) else {
            throw NSError(domain: "InstallerPreview", code: 2)
        }
        CGImageDestinationAddImage(dest, outImage, nil)
        if !CGImageDestinationFinalize(dest) {
            throw NSError(domain: "InstallerPreview", code: 3)
        }
    }

    private static func makeAtlasCGImage(sheet: FlakeAtlasSheet, colorSpace: CGColorSpace) -> CGImage {
        let provider = CGDataProvider(data: Data(sheet.premultipliedPixels) as CFData)!
        return CGImage(
            width: sheet.width,
            height: sheet.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: sheet.width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )!
    }

    private static func drawCenteredText(
        _ text: String,
        in ctx: CGContext,
        centerX: CGFloat,
        baselineY: CGFloat,
        font: NSFont,
        color: NSColor
    ) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: centerX - width * 0.5, y: baselineY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

// MARK: - Custom Borderless Draggable Window & Minimalist Controls

private final class InstallerPanelWindow: NSWindow {
    init(contentRect: NSRect, screen: NSScreen) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        setFrameOrigin(contentRect.origin)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class InstallerCardBackdropView: NSVisualEffectView {
    private let tintLayer = CAGradientLayer()
    private let glowLayer = CAGradientLayer()
    private let rimLayer = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 26
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        tintLayer.colors = [
            NSColor(srgbRed: 0.082, green: 0.130, blue: 0.225, alpha: 0.86).cgColor,
            NSColor(srgbRed: 0.052, green: 0.082, blue: 0.148, alpha: 0.90).cgColor,
            NSColor(srgbRed: 0.028, green: 0.042, blue: 0.082, alpha: 0.93).cgColor
        ]
        tintLayer.locations = [0.0, 0.48, 1.0]
        tintLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        tintLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        layer?.addSublayer(tintLayer)

        glowLayer.type = .radial
        glowLayer.colors = [
            NSColor(srgbRed: 0.42, green: 0.72, blue: 1.0, alpha: 0.18).cgColor,
            NSColor(srgbRed: 0.20, green: 0.44, blue: 0.82, alpha: 0.0).cgColor
        ]
        glowLayer.startPoint = CGPoint(x: 0.5, y: 0.68)
        glowLayer.endPoint = CGPoint(x: 1.05, y: 0.10)
        layer?.addSublayer(glowLayer)

        rimLayer.fillColor = nil
        rimLayer.strokeColor = NSColor(srgbRed: 0.84, green: 0.93, blue: 1.0, alpha: 0.24).cgColor
        rimLayer.lineWidth = 1.0
        layer?.addSublayer(rimLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.frame = bounds
        glowLayer.frame = bounds
        let inset = bounds.insetBy(dx: 0.5, dy: 0.5)
        rimLayer.frame = bounds
        rimLayer.path = CGPath(roundedRect: inset, cornerWidth: 25.5, cornerHeight: 25.5, transform: nil)
        CATransaction.commit()
    }
}

private final class NonInteractiveImageView: NSImageView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class NonInteractiveTextField: NSTextField {
    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class SnowInstallPillButton: NSView {
    var onClick: (() -> Void)?

    private let pillLayer = CAGradientLayer()
    private let label = NSTextField(labelWithString: "Install")
    private var tracking: NSTrackingArea?
    private var hovered = false
    private var pressed = false
    private var completed = false

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor(srgbRed: 0.45, green: 0.74, blue: 1.0, alpha: 0.42).cgColor
        layer?.shadowOpacity = 1.0
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -3)

        pillLayer.cornerRadius = frameRect.height * 0.5
        pillLayer.cornerCurve = .continuous
        pillLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        pillLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        layer?.addSublayer(pillLayer)

        let base = NSFont.systemFont(ofSize: 15, weight: .semibold)
        if let desc = base.fontDescriptor.withDesign(.rounded),
           let rounded = NSFont(descriptor: desc, size: 15) {
            label.font = rounded
        } else {
            label.font = base
        }
        label.textColor = NSColor(srgbRed: 0.045, green: 0.075, blue: 0.145, alpha: 0.96)
        label.alignment = .center
        addSubview(label)
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.frame = bounds
        pillLayer.cornerRadius = bounds.height * 0.5
        CATransaction.commit()
        let labelHeight: CGFloat = 20
        label.frame = NSRect(
            x: 0,
            y: round((bounds.height - labelHeight) * 0.5) - 1,
            width: bounds.width,
            height: labelHeight
        )
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        pressed = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard !completed else { return }
        pressed = true
        refreshAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        guard !completed else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        refreshAppearance()
        if inside {
            onClick?()
        }
    }

    func setCompletedState() {
        completed = true
        label.stringValue = "✓"
        refreshAppearance()
    }

    func resetToIdle() {
        completed = false
        label.stringValue = "Install"
        refreshAppearance()
    }

    private func refreshAppearance() {
        if completed {
            pillLayer.colors = [
                NSColor(srgbRed: 0.84, green: 0.95, blue: 1.0, alpha: 1.0).cgColor,
                NSColor(srgbRed: 0.72, green: 0.89, blue: 1.0, alpha: 1.0).cgColor
            ]
        } else if pressed {
            pillLayer.colors = [
                NSColor(srgbRed: 0.84, green: 0.91, blue: 0.99, alpha: 1.0).cgColor,
                NSColor(srgbRed: 0.76, green: 0.86, blue: 0.98, alpha: 1.0).cgColor
            ]
        } else if hovered {
            pillLayer.colors = [
                NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0).cgColor,
                NSColor(srgbRed: 0.91, green: 0.96, blue: 1.0, alpha: 1.0).cgColor
            ]
        } else {
            pillLayer.colors = [
                NSColor(srgbRed: 0.99, green: 0.995, blue: 1.0, alpha: 1.0).cgColor,
                NSColor(srgbRed: 0.86, green: 0.93, blue: 1.0, alpha: 1.0).cgColor
            ]
        }
    }
}

private final class SnowCloseDotButton: NSView {
    var onClick: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var hovered = false

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(NSColor(
            srgbRed: 0.80,
            green: 0.88,
            blue: 1.0,
            alpha: hovered ? 0.24 : 0.11
        ).cgColor)
        ctx.fillEllipse(in: bounds)

        ctx.setStrokeColor(NSColor(
            srgbRed: 0.90,
            green: 0.95,
            blue: 1.0,
            alpha: hovered ? 0.92 : 0.52
        ).cgColor)
        ctx.setLineWidth(1.4)
        ctx.setLineCap(.round)
        let d: CGFloat = 4.0
        ctx.move(to: CGPoint(x: bounds.midX - d, y: bounds.midY - d))
        ctx.addLine(to: CGPoint(x: bounds.midX + d, y: bounds.midY + d))
        ctx.move(to: CGPoint(x: bounds.midX - d, y: bounds.midY + d))
        ctx.addLine(to: CGPoint(x: bounds.midX + d, y: bounds.midY - d))
        ctx.strokePath()
    }
}
