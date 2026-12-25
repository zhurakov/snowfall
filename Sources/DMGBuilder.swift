import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pure-Swift custom styled macOS `.dmg` builder:
/// - Multi-representation 1x + 2x Retina dark obsidian winter `.background/background.tiff` (ZERO caption text!)
/// - `Snowfall` on the left -> glowing frost chevron `· · · ›` -> `Applications` on the right (English labels only)
/// - Native `Bud1` `.DS_Store` generator (chromeless 520x320 Finder window, exact HFS+ Alias v2 + Bookmark)
enum DMGBuilder {
    static let contentWidth = 520
    static let contentHeight = 320
    static let iconSize: Double = 112.0
    static let leftIconCenter = (x: UInt32(142), y: UInt32(148))
    static let rightIconCenter = (x: UInt32(378), y: UInt32(148))

    static func buildStyledDMG(appBundlePath: String, outputDMGPath: String) throws {
        let fm = FileManager.default
        let appURL = URL(fileURLWithPath: appBundlePath, isDirectory: true)
        guard fm.fileExists(atPath: appURL.path) else {
            throw NSError(domain: "DMGBuilder", code: 1, userInfo: [NSLocalizedDescriptionKey: "App bundle missing: \(appBundlePath)"])
        }

        let outURL = URL(fileURLWithPath: outputDMGPath)
        try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: outURL)

        let pid = ProcessInfo.processInfo.processIdentifier
        let tempDir = fm.temporaryDirectory.appendingPathComponent("snowfall-dmg-\(pid)", isDirectory: true)
        try? fm.removeItem(at: tempDir)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let rwDMG = tempDir.appendingPathComponent("Snowfall-rw.dmg")

        // If a stale `/Volumes/Snowfall` is mounted, skip touching user volumes unless safe; `-mountroot /Volumes` auto-assigns `/Volumes/Snowfall`.
        // 1. Create writable HFS+ disk image (HFS+ gives deterministic 32-bit CNIDs for Carbon Alias + Finder DS_Store).
        try runTool("/usr/bin/hdiutil", [
            "create",
            "-size", "28m",
            "-fs", "HFS+",
            "-volname", "Snowfall",
            "-ov",
            rwDMG.path
        ])

        // 2. Mount quietly inside `/Volumes` (`-nobrowse -noautoopen`) so Bookmark + Carbon Alias record `/Volumes/Snowfall` verbatim!
        let attachPlistXML = try runTool("/usr/bin/hdiutil", [
            "attach",
            rwDMG.path,
            "-readwrite",
            "-noverify",
            "-noautoopen",
            "-nobrowse",
            "-plist"
        ])
        let mountPoint = try parseMountPoint(fromAttachPlist: attachPlistXML)

        var mounted = true
        defer {
            if mounted {
                _ = try? runTool("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force", "-quiet"])
            }
        }

        // 3. Copy Snowfall.app (preserving clean xattr-free codesign!) & create "Applications" symlink.
        let stagedApp = mountPoint.appendingPathComponent("Snowfall.app", isDirectory: true)
        try fm.copyItem(at: appURL, to: stagedApp)

        let appsLink = mountPoint.appendingPathComponent("Applications")
        try fm.createSymbolicLink(atPath: appsLink.path, withDestinationPath: "/Applications")

        // 4. Write multi-DPI 1x + 2x Retina `.background/background.tiff` (ZERO text, sleek arrow only) & hide `.background`.
        let bgDir = mountPoint.appendingPathComponent(".background", isDirectory: true)
        try fm.createDirectory(at: bgDir, withIntermediateDirectories: true)
        let bgFile = bgDir.appendingPathComponent("background.tiff")
        try writeRetinaBackgroundTIFF(to: bgFile)
        _ = chflags(bgDir.path, UInt32(UF_HIDDEN))

        let fsevents = mountPoint.appendingPathComponent(".fseventsd")
        if fm.fileExists(atPath: fsevents.path) {
            _ = chflags(fsevents.path, UInt32(UF_HIDDEN))
        }

        // 5. Build native `.DS_Store` referencing the mounted HFS+ `.background/background.tiff` CNIDs & Bookmark.
        let dsStoreData = try makeVolumeDSStore(mountPoint: mountPoint, backgroundFile: bgFile)
        let dsStoreURL = mountPoint.appendingPathComponent(".DS_Store")
        try dsStoreData.write(to: dsStoreURL, options: .atomic)
        _ = chflags(dsStoreURL.path, UInt32(UF_HIDDEN))

        sync()

        // 6. Detach RW image and compress to compact UDZO `Snowfall.dmg`.
        try runTool("/usr/bin/hdiutil", ["detach", mountPoint.path, "-quiet"])
        mounted = false

        try runTool("/usr/bin/hdiutil", [
            "convert",
            rwDMG.path,
            "-format", "UDZO",
            "-imagekey", "zlib-level=9",
            "-ov",
            "-o", outURL.path
        ])
    }

    // MARK: - Retina Background Renderer (Zero Text — Pure Obsidian + Frost Chevron Arrow)

    static func writeRetinaBackgroundTIFF(to url: URL) throws {
        let img1x = renderBackground(scale: 1)
        let img2x = renderBackground(scale: 2)

        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.tiff.identifier as CFString,
            2,
            nil
        ) else {
            throw NSError(domain: "DMGBuilder", code: 2)
        }

        let props1x: [CFString: Any] = [
            kCGImagePropertyDPIWidth: 72.0,
            kCGImagePropertyDPIHeight: 72.0
        ]
        let props2x: [CFString: Any] = [
            kCGImagePropertyDPIWidth: 144.0,
            kCGImagePropertyDPIHeight: 144.0
        ]
        CGImageDestinationAddImage(dest, img1x, props1x as CFDictionary)
        CGImageDestinationAddImage(dest, img2x, props2x as CFDictionary)
        if !CGImageDestinationFinalize(dest) {
            throw NSError(domain: "DMGBuilder", code: 3)
        }
    }

    static func renderBackground(scale: Int) -> CGImage {
        let s = CGFloat(scale)
        let w = contentWidth * scale
        let h = contentHeight * scale
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // 1. Deep midnight-obsidian winter gradient matching Snowfall's AppIcon palette.
        let bgGrad = CGGradient(
            colorSpace: cs,
            colorComponents: [
                0.030, 0.045, 0.082, 1.0, // deep obsidian bottom
                0.052, 0.082, 0.145, 1.0, // midnight slate middle
                0.078, 0.125, 0.215, 1.0  // cool winter night top
            ],
            locations: [0.0, 0.55, 1.0],
            count: 3
        )!
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: CGFloat(w) * 0.5, y: 0),
            end: CGPoint(x: CGFloat(w) * 0.5, y: CGFloat(h)),
            options: []
        )

        // 2. Soft central frost-blue spotlight bridging left ("Snowfall") and right ("Applications") pedestals.
        let centerY = CGFloat(contentHeight - Int(leftIconCenter.y)) * s
        let spotGrad = CGGradient(
            colorSpace: cs,
            colorComponents: [
                0.38, 0.66, 1.00, 0.16,
                0.18, 0.38, 0.72, 0.05,
                0.08, 0.16, 0.34, 0.00
            ],
            locations: [0.0, 0.52, 1.0],
            count: 3
        )!
        ctx.drawRadialGradient(
            spotGrad,
            startCenter: CGPoint(x: CGFloat(w) * 0.5, y: centerY + 6 * s),
            startRadius: 0,
            endCenter: CGPoint(x: CGFloat(w) * 0.5, y: centerY + 6 * s),
            endRadius: 230 * s,
            options: []
        )

        // Subtle soft glass halos behind the two icon slots so dark squircle & blue Applications folder pop cleanly.
        for iconX in [CGFloat(leftIconCenter.x) * s, CGFloat(rightIconCenter.x) * s] {
            let haloGrad = CGGradient(
                colorSpace: cs,
                colorComponents: [
                    0.55, 0.80, 1.00, 0.11,
                    0.22, 0.45, 0.82, 0.00
                ],
                locations: [0.0, 1.0],
                count: 2
            )!
            ctx.drawRadialGradient(
                haloGrad,
                startCenter: CGPoint(x: iconX, y: centerY + 8 * s),
                startRadius: 0,
                endCenter: CGPoint(x: iconX, y: centerY + 8 * s),
                endRadius: 84 * s,
                options: []
            )
        }

        // 3. Delicate ambient snow dust (subtle bokeh & micro-flakes in the background, never distracting).
        var rng = RNG(seed: 0x20261225_510F)
        for i in 0..<46 {
            let fx = rng.range(CGFloat(18), CGFloat(contentWidth - 18)) * s
            let fy = rng.range(CGFloat(18), CGFloat(contentHeight - 18)) * s
            // Keep center arrow corridor clean.
            if abs(fx - CGFloat(w) * 0.5) < 54 * s && abs(fy - (centerY + 8 * s)) < 32 * s {
                continue
            }
            let r = (i % 6 == 0 ? rng.range(CGFloat(2.2), CGFloat(3.8)) : rng.range(CGFloat(0.9), CGFloat(2.0))) * s
            let alpha = rng.range(CGFloat(0.06), CGFloat(0.22))
            ctx.setFillColor(CGColor(srgbRed: 0.86, green: 0.94, blue: 1.0, alpha: alpha))
            ctx.fillEllipse(in: CGRect(x: fx - r, y: fy - r, width: r * 2, height: r * 2))
        }

        // 4. Sleek minimalist luminous frost arrow (`·  ·  ·  ›`) right between Snowfall and Applications — ZERO text!
        let arrowY = centerY + 8 * s
        let midX = CGFloat(w) * 0.5
        let dotOffsets: [(dx: CGFloat, radius: CGFloat, alpha: CGFloat)] = [
            (-30, 2.2, 0.34),
            (-16, 2.5, 0.56),
            ( -2, 2.8, 0.78)
        ]
        for dot in dotOffsets {
            let dx = midX + dot.dx * s
            let dr = dot.radius * s
            ctx.saveGState()
            ctx.setShadow(
                offset: .zero,
                blur: 6 * s,
                color: CGColor(srgbRed: 0.56, green: 0.84, blue: 1.0, alpha: dot.alpha * 0.7)
            )
            ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.97, blue: 1.0, alpha: dot.alpha))
            ctx.fillEllipse(in: CGRect(x: dx - dr, y: arrowY - dr, width: dr * 2, height: dr * 2))
            ctx.restoreGState()
        }

        // Crisp rounded chevron `›`
        let chevX = midX + 16 * s
        let chevArm: CGFloat = 9.5 * s
        let chevPath = CGMutablePath()
        chevPath.move(to: CGPoint(x: chevX - chevArm * 0.78, y: arrowY + chevArm))
        chevPath.addLine(to: CGPoint(x: chevX + chevArm * 0.32, y: arrowY))
        chevPath.addLine(to: CGPoint(x: chevX - chevArm * 0.78, y: arrowY - chevArm))

        ctx.saveGState()
        ctx.setShadow(
            offset: .zero,
            blur: 9 * s,
            color: CGColor(srgbRed: 0.52, green: 0.82, blue: 1.0, alpha: 0.65)
        )
        ctx.addPath(chevPath)
        ctx.setStrokeColor(CGColor(srgbRed: 0.96, green: 0.99, blue: 1.0, alpha: 0.95))
        ctx.setLineWidth(2.8 * s)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()

        return ctx.makeImage()!
    }

    /// Renders a realistic 2x Retina preview PNG of how the styled DMG window looks when opened in macOS Finder.
    static func renderDMGWindowPreviewPNG(to outputPath: String) throws {
        let scale = 2
        let s = CGFloat(scale)
        let titleBarH = 34 * scale
        let winW = contentWidth * scale
        let winH = contentHeight * scale + titleBarH
        let margin = 44 * scale
        let canvasW = winW + margin * 2
        let canvasH = winH + margin * 2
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
            throw NSError(domain: "DMGPreview", code: 1)
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // Subtle wallpaper backdrop behind Finder window.
        let wallGrad = CGGradient(
            colorSpace: cs,
            colorComponents: [
                0.075, 0.105, 0.175, 1.0,
                0.125, 0.180, 0.290, 1.0
            ],
            locations: [0.0, 1.0],
            count: 2
        )!
        ctx.drawLinearGradient(wallGrad, start: .zero, end: CGPoint(x: CGFloat(canvasW), y: CGFloat(canvasH)), options: [])

        let winRect = CGRect(x: CGFloat(margin), y: CGFloat(margin), width: CGFloat(winW), height: CGFloat(winH))
        let cornerR: CGFloat = 14 * s
        let winPath = CGPath(roundedRect: winRect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -18 * s * 0.5),
            blur: 36 * s * 0.5,
            color: CGColor(srgbRed: 0.0, green: 0.015, blue: 0.045, alpha: 0.62)
        )
        ctx.addPath(winPath)
        ctx.setFillColor(CGColor(srgbRed: 0.06, green: 0.08, blue: 0.13, alpha: 1.0))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(winPath)
        ctx.clip()

        // Draw our actual 2x DMG background inside the content area.
        let bgImg = renderBackground(scale: scale)
        let contentRect = CGRect(x: winRect.minX, y: winRect.minY, width: CGFloat(winW), height: CGFloat(contentHeight * scale))
        ctx.draw(bgImg, in: contentRect)

        // Dark macOS Finder titlebar ("Snowfall" + traffic lights, zero toolbar/statusbar clutter).
        let barRect = CGRect(x: winRect.minX, y: contentRect.maxY, width: CGFloat(winW), height: CGFloat(titleBarH))
        ctx.setFillColor(CGColor(srgbRed: 0.11, green: 0.14, blue: 0.21, alpha: 0.98))
        ctx.fill(barRect)
        ctx.setFillColor(CGColor(srgbRed: 0.78, green: 0.88, blue: 1.0, alpha: 0.10))
        ctx.fill(CGRect(x: barRect.minX, y: barRect.minY, width: barRect.width, height: 1 * s))

        let lights: [(x: CGFloat, r: CGFloat, g: CGFloat, b: CGFloat)] = [
            (18, 1.00, 0.37, 0.34),
            (38, 1.00, 0.74, 0.18),
            (58, 0.16, 0.78, 0.25)
        ]
        for l in lights {
            let lr: CGFloat = 6 * s
            ctx.setFillColor(CGColor(srgbRed: l.r, green: l.g, blue: l.b, alpha: 1.0))
            ctx.fillEllipse(in: CGRect(x: barRect.minX + l.x * s - lr, y: barRect.midY - lr, width: lr * 2, height: lr * 2))
        }

        drawLabel(
            "Snowfall",
            in: ctx,
            centerX: barRect.midX,
            baselineY: barRect.midY - 4.5 * s,
            font: NSFont.systemFont(ofSize: 13 * s, weight: .semibold),
            color: NSColor(srgbRed: 0.90, green: 0.94, blue: 1.0, alpha: 0.88)
        )

        // Left icon: Snowfall AppIcon + English Finder label "Snowfall"
        let iconPx = CGFloat(iconSize) * s
        let leftX = contentRect.minX + CGFloat(leftIconCenter.x) * s
        let iconCenterY = contentRect.maxY - CGFloat(leftIconCenter.y) * s + 8 * s
        let appIcon = AppIconGenerator.renderIcon(size: 512)
        ctx.draw(appIcon, in: CGRect(x: leftX - iconPx * 0.5, y: iconCenterY - iconPx * 0.5, width: iconPx, height: iconPx))

        drawLabel(
            "Snowfall",
            in: ctx,
            centerX: leftX,
            baselineY: iconCenterY - iconPx * 0.5 - 17 * s,
            font: NSFont.systemFont(ofSize: 13 * s, weight: .medium),
            color: NSColor(srgbRed: 0.95, green: 0.98, blue: 1.0, alpha: 0.96)
        )

        // Right icon: Genuine macOS `/Applications` folder icon + English Finder label "Applications"
        let rightX = contentRect.minX + CGFloat(rightIconCenter.x) * s
        let appsIcon = NSWorkspace.shared.icon(forFile: "/Applications")
        let appsIconRect = NSRect(x: rightX - iconPx * 0.5, y: iconCenterY - iconPx * 0.5, width: iconPx, height: iconPx)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        appsIcon.draw(in: appsIconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        drawLabel(
            "Applications",
            in: ctx,
            centerX: rightX,
            baselineY: iconCenterY - iconPx * 0.5 - 17 * s,
            font: NSFont.systemFont(ofSize: 13 * s, weight: .medium),
            color: NSColor(srgbRed: 0.95, green: 0.98, blue: 1.0, alpha: 0.96)
        )

        // Subtle outer Finder window border.
        let borderRect = winRect.insetBy(dx: 0.5 * s, dy: 0.5 * s)
        ctx.addPath(CGPath(roundedRect: borderRect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil))
        ctx.setStrokeColor(CGColor(srgbRed: 0.80, green: 0.90, blue: 1.0, alpha: 0.22))
        ctx.setLineWidth(1.0 * s)
        ctx.strokePath()

        ctx.restoreGState()

        guard let outImage = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(
                  URL(fileURLWithPath: outputPath) as CFURL,
                  UTType.png.identifier as CFString,
                  1,
                  nil
              ) else {
            throw NSError(domain: "DMGPreview", code: 2)
        }
        CGImageDestinationAddImage(dest, outImage, nil)
        if !CGImageDestinationFinalize(dest) {
            throw NSError(domain: "DMGPreview", code: 3)
        }
    }

    private static func drawLabel(
        _ text: String,
        in ctx: CGContext,
        centerX: CGFloat,
        baselineY: CGFloat,
        font: NSFont,
        color: NSColor
    ) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: centerX - w * 0.5, y: baselineY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // MARK: - Native macOS `.DS_Store` (`Bud1`) + Carbon Alias v2 Writer

    private struct DSRecord {
        let filename: String
        let code: String
        let typeTag: String
        let payload: Data
    }

    private static func makeVolumeDSStore(mountPoint: URL, backgroundFile: URL) throws -> Data {
        let bookmarkData = try backgroundFile.bookmarkData(
            options: [.minimalBookmark],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let aliasData = try makeCarbonAliasV2(mountPoint: mountPoint, backgroundFile: backgroundFile)

        // WindowBounds includes Finder's 28pt window title bar so the inner content area is 520x320.
        let bwspDict: [String: Any] = [
            "WindowBounds": "{{300, 240}, {\(contentWidth), \(contentHeight + 28)}}",
            "ShowToolbar": false,
            "ShowStatusBar": false,
            "ShowPathbar": false,
            "ShowTabView": false,
            "ShowSidebar": false,
            "ContainerShowSidebar": false,
            "SidebarWidth": 0
        ]
        let bwspPlist = try PropertyListSerialization.data(fromPropertyList: bwspDict, format: .binary, options: 0)

        let icvpDict: [String: Any] = [
            "viewOptionsVersion": 1,
            "arrangeBy": "none",
            "gridSpacing": 100.0,
            "gridOffsetX": 0.0,
            "gridOffsetY": 0.0,
            "iconSize": iconSize,
            "textSize": 13.0,
            "labelOnBottom": true,
            "showIconPreview": true,
            "showItemInfo": false,
            "scrollPositionX": 0.0,
            "scrollPositionY": 0.0,
            "backgroundType": 2,
            "backgroundColorRed": 0.045,
            "backgroundColorGreen": 0.068,
            "backgroundColorBlue": 0.125,
            "backgroundImageAlias": aliasData,
            "backgroundImageBookmark": bookmarkData
        ]
        let icvpPlist = try PropertyListSerialization.data(fromPropertyList: icvpDict, format: .binary, options: 0)

        let records: [DSRecord] = [
            DSRecord(filename: ".", code: "bwsp", typeTag: "blob", payload: makeBlobPayload(bwspPlist)),
            DSRecord(filename: ".", code: "icvp", typeTag: "blob", payload: makeBlobPayload(icvpPlist)),
            DSRecord(filename: ".", code: "vSrn", typeTag: "long", payload: uint32BE(1)),
            DSRecord(
                filename: "Applications",
                code: "Iloc",
                typeTag: "blob",
                payload: makeBlobPayload(makeIloc(x: rightIconCenter.x, y: rightIconCenter.y))
            ),
            DSRecord(
                filename: "Snowfall.app",
                code: "Iloc",
                typeTag: "blob",
                payload: makeBlobPayload(makeIloc(x: leftIconCenter.x, y: leftIconCenter.y))
            )
        ].sorted { lhs, rhs in
            let lLower = lhs.filename.lowercased()
            let rLower = rhs.filename.lowercased()
            if lLower != rLower { return lLower < rLower }
            return lhs.code < rhs.code
        }

        return serializeBud1(records: records)
    }

    private static func makeBlobPayload(_ bytes: Data) -> Data {
        var out = uint32BE(UInt32(bytes.count))
        out.append(bytes)
        return out
    }

    private static func makeIloc(x: UInt32, y: UInt32) -> Data {
        var d = Data()
        d.append(uint32BE(x))
        d.append(uint32BE(y))
        d.append(uint32BE(0xFFFF_FFFF))
        d.append(uint32BE(0xFFFF_0000))
        return d
    }

    /// Serializes a byte-exact `Bud1` `.DS_Store` with mathematically exact power-of-two buddy freelists.
    private static func serializeBud1(records: [DSRecord]) -> Data {
        var file = Data(count: 0x2804)

        // File header (36 bytes): 4-byte alignment prefix (1) + 32-byte Bud1 header at buddy offset 0x0000.
        file.replaceSubrange(0..<4, with: uint32BE(1))
        file.replaceSubrange(4..<8, with: Data("Bud1".utf8))
        file.replaceSubrange(8..<12, with: uint32BE(0x2000))  // allocator offset (relative to byte 4)
        file.replaceSubrange(12..<16, with: uint32BE(0x0800)) // allocator size (2048 bytes)
        file.replaceSubrange(16..<20, with: uint32BE(0x2000)) // allocator offset copy

        // Block 1 at buddy offset 0x0040 (size 32 = 2^5): DSDB B-tree superblock.
        var superblock = Data()
        superblock.append(uint32BE(2))                      // root node block ID = 2
        superblock.append(uint32BE(0))                      // tree height (0 = single leaf root)
        superblock.append(uint32BE(UInt32(records.count)))  // total record count
        superblock.append(uint32BE(1))                      // total node count
        superblock.append(uint32BE(0x1000))                 // B-tree page size (4096)
        file.replaceSubrange((4 + 0x0040)..<(4 + 0x0040 + superblock.count), with: superblock)

        // Block 2 at buddy offset 0x1000 (size 4096 = 2^12): single B-tree leaf node.
        var leaf = Data()
        leaf.append(uint32BE(0)) // P = 0 (leaf node)
        leaf.append(uint32BE(UInt32(records.count)))
        for rec in records {
            let utf16 = Array(rec.filename.utf16)
            leaf.append(uint32BE(UInt32(utf16.count)))
            for unit in utf16 {
                leaf.append(uint16BE(unit))
            }
            leaf.append(Data(rec.code.utf8.prefix(4)))
            leaf.append(Data(rec.typeTag.utf8.prefix(4)))
            leaf.append(rec.payload)
        }
        precondition(leaf.count <= 4096, "DS_Store leaf exceeded single 4KB page")
        file.replaceSubrange((4 + 0x1000)..<(4 + 0x1000 + leaf.count), with: leaf)

        // Block 0 at buddy offset 0x2000 (size 2048 = 2^11): Buddy allocator directory + TOC + exact freelists.
        var alloc = Data()
        alloc.append(uint32BE(3)) // 3 allocated blocks
        alloc.append(uint32BE(0)) // reserved = 0

        var blockAddrs = [UInt32](repeating: 0, count: 256)
        blockAddrs[0] = 0x2000 | 11 // block 0: allocator at 0x2000, size 2^11
        blockAddrs[1] = 0x0040 | 5  // block 1: DSDB superblock at 0x0040, size 2^5
        blockAddrs[2] = 0x1000 | 12 // block 2: leaf node at 0x1000, size 2^12
        for addr in blockAddrs {
            alloc.append(uint32BE(addr))
        }

        // TOC: 1 entry ("DSDB" -> block 1)
        alloc.append(uint32BE(1))
        alloc.append(UInt8(4))
        alloc.append(Data("DSDB".utf8))
        alloc.append(uint32BE(1))

        // Exact buddy allocator free-lists partitioning [0x0020, 0x80000000) minus {0x0040..0x0060, 0x1000..0x2800}:
        var freeBuckets = [[UInt32]](repeating: [], count: 32)
        freeBuckets[5] = [0x0020, 0x0060]
        freeBuckets[7] = [0x0080]
        freeBuckets[8] = [0x0100]
        freeBuckets[9] = [0x0200]
        freeBuckets[10] = [0x0400]
        freeBuckets[11] = [0x0800, 0x2800]
        freeBuckets[12] = [0x3000]
        freeBuckets[14] = [0x4000]
        for exp in 15...30 {
            freeBuckets[exp] = [UInt32(1) << exp]
        }
        for bucket in freeBuckets {
            alloc.append(uint32BE(UInt32(bucket.count)))
            for off in bucket {
                alloc.append(uint32BE(off))
            }
        }
        precondition(alloc.count <= 2048, "Allocator directory exceeded 2KB")
        file.replaceSubrange((4 + 0x2000)..<(4 + 0x2000 + alloc.count), with: alloc)
        return file
    }

    /// Builds a big-endian Carbon Alias v2 record pointing to `Snowfall:.background:background.tiff` on the mounted HFS+ image.
    private static func makeCarbonAliasV2(mountPoint: URL, backgroundFile: URL) throws -> Data {
        let bgDir = backgroundFile.deletingLastPathComponent()

        var dirStat = stat()
        guard lstat(bgDir.path, &dirStat) == 0 else {
            throw NSError(domain: "DMGBuilder", code: 10)
        }
        var fileStat = stat()
        guard lstat(backgroundFile.path, &fileStat) == 0 else {
            throw NSError(domain: "DMGBuilder", code: 11)
        }

        let volAttrs = try FileManager.default.attributesOfFileSystem(forPath: mountPoint.path)
        let volCreation = (try? mountPoint.resourceValues(forKeys: [.creationDateKey]).creationDate)
            ?? (volAttrs[.systemNumber] as? Date)
            ?? Date()
        let fileCreation = Date(timeIntervalSince1970: TimeInterval(fileStat.st_birthtimespec.tv_sec))

        let macEpochDelta: Int64 = 2_082_844_800 // 1904-01-01 -> 1970-01-01
        let volCrMac = UInt32(clamping: max(0, Int64(volCreation.timeIntervalSince1970) + macEpochDelta))
        let fileCrMac = UInt32(clamping: max(0, Int64(fileCreation.timeIntervalSince1970) + macEpochDelta))

        let volName = "Snowfall"
        let parentName = ".background"
        let fileName = backgroundFile.lastPathComponent
        let parentCNID = UInt32(truncatingIfNeeded: dirStat.st_ino)
        let fileCNID = UInt32(truncatingIfNeeded: fileStat.st_ino)

        var body = Data()
        body.append(uint16BE(0))          // kind: 0 = file
        body.append(pascalString(volName, fixedLength: 28))
        body.append(uint32BE(volCrMac))   // volume creation date (Mac epoch)
        body.append(Data("H+".utf8))      // HFS+ signature
        body.append(uint16BE(5))          // disk type: ejectable / disk image
        body.append(uint32BE(parentCNID)) // parent directory CNID (`.background`)
        body.append(pascalString(fileName, fixedLength: 64))
        body.append(uint32BE(fileCNID))   // target file CNID (`background.tiff`)
        body.append(uint32BE(fileCrMac))  // target creation date
        body.append(Data(count: 8))       // creator/type = 0
        body.append(int16BE(-1))          // nlvlFrom = -1
        body.append(int16BE(-1))          // nlvlTo = -1
        body.append(uint32BE(0x0000_0D02))// volAttributes
        body.append(uint16BE(0))          // volFSID
        body.append(Data(count: 10))      // reserved (brings fixed header after 6B prefix to 144B -> 150B total)

        // Extra tags:
        // Tag 0: parent directory name (`.background`)
        appendAliasTag(&body, tag: 0, payload: Data(parentName.utf8))
        // Tag 2: Carbon HFS path (`Snowfall:.background:background.tiff`)
        appendAliasTag(&body, tag: 2, payload: Data("\(volName):\(parentName):\(fileName)".utf8))
        // Tag 14: UTF-16BE filename
        appendAliasTag(&body, tag: 14, payload: utf16TagPayload(fileName))
        // Tag 15: UTF-16BE volume name
        appendAliasTag(&body, tag: 15, payload: utf16TagPayload(volName))
        // Tag 18: Volume-relative POSIX path (`/.background/background.tiff`)
        appendAliasTag(&body, tag: 18, payload: Data("/\(parentName)/\(fileName)".utf8))
        // Tag 19: Volume mount point (`/Volumes/Snowfall`)
        appendAliasTag(&body, tag: 19, payload: Data("/Volumes/\(volName)".utf8))
        // Tag -1: End of alias record
        body.append(int16BE(-1))
        body.append(uint16BE(0))

        var alias = Data()
        alias.append(uint32BE(0)) // userType = 0
        alias.append(uint16BE(UInt16(body.count + 6)))
        alias.append(uint16BE(2)) // version = 2
        // Wait: version is inside total length, so recompute exact record size:
        let totalLen = UInt16(6 + 2 + body.count)
        alias.removeAll(keepingCapacity: true)
        alias.append(uint32BE(0))
        alias.append(uint16BE(totalLen))
        alias.append(uint16BE(2))
        alias.append(body)
        return alias
    }

    private static func appendAliasTag(_ data: inout Data, tag: Int16, payload: Data) {
        data.append(int16BE(tag))
        data.append(uint16BE(UInt16(payload.count)))
        data.append(payload)
        if payload.count % 2 != 0 {
            data.append(0)
        }
    }

    private static func utf16TagPayload(_ str: String) -> Data {
        let units = Array(str.utf16)
        var d = uint16BE(UInt16(units.count))
        for u in units {
            d.append(uint16BE(u))
        }
        return d
    }

    private static func pascalString(_ str: String, fixedLength: Int) -> Data {
        let utf8 = Array(str.utf8.prefix(fixedLength - 1))
        var out = Data(count: fixedLength)
        out[0] = UInt8(utf8.count)
        for (i, b) in utf8.enumerated() {
            out[1 + i] = b
        }
        return out
    }

    private static func uint32BE(_ v: UInt32) -> Data {
        var be = v.bigEndian
        return Data(bytes: &be, count: 4)
    }

    private static func parseMountPoint(fromAttachPlist xml: String) throws -> URL {
        guard let data = xml.data(using: .utf8),
              let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else {
            throw NSError(domain: "DMGBuilder", code: 20, userInfo: [NSLocalizedDescriptionKey: "Invalid hdiutil attach plist"])
        }
        for entity in entities {
            if let mp = entity["mount-point"] as? String, !mp.isEmpty {
                return URL(fileURLWithPath: mp, isDirectory: true)
            }
        }
        throw NSError(domain: "DMGBuilder", code: 21, userInfo: [NSLocalizedDescriptionKey: "No mount-point in hdiutil attach output"])
    }

    private static func uint16BE(_ v: UInt16) -> Data {
        var be = v.bigEndian
        return Data(bytes: &be, count: 2)
    }

    private static func int16BE(_ v: Int16) -> Data {
        var be = v.bigEndian
        return Data(bytes: &be, count: 2)
    }

    @discardableResult
    private static func runTool(_ executable: String, _ arguments: [String]) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard proc.terminationStatus == 0 else {
            throw NSError(
                domain: "DMGBuilder",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "\(executable) failed (\(proc.terminationStatus)): \(err) \(out)"]
            )
        }
        return out
    }
}
