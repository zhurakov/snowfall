import CoreGraphics
import Foundation
import Metal

struct SelfTestResult {
    var passed: Bool
    var report: String
}

enum SelfTest {
    static func run() -> SelfTestResult {
        var lines: [String] = []
        var failures: [String] = []

        func check(_ name: String, _ condition: Bool, _ detail: String) {
            if condition {
                lines.append("PASS  \(name): \(detail)")
            } else {
                lines.append("FAIL  \(name): \(detail)")
                failures.append(name)
            }
        }

        let sheet = FlakeAtlas.makeSheet(seed: 0x51F10A7E)
        let textures = sheet.textures
        let hashes = Set(textures.map(\.hash))
        let kinds = Set(textures.map(\.kind))
        let sharp = textures.filter { $0.kind != .bokeh }
        let coverages = sharp.map(\.coverage)
        let minCoverage = coverages.min() ?? 0
        let maxCoverage = coverages.max() ?? 0
        let dendrites = textures.filter { $0.kind == .dendrite }
        let bokeh = textures.filter { $0.kind == .bokeh }
        let bokehCoverage = bokeh.map(\.coverage).reduce(0, +) / Double(max(bokeh.count, 1))
        let dendriteCoverage = dendrites.map(\.coverage).reduce(0, +) / Double(max(dendrites.count, 1))
        let dendriteEdge = dendrites.map(\.edgeEnergy).reduce(0, +) / Double(max(dendrites.count, 1))
        let bokehEdge = bokeh.map(\.edgeEnergy).reduce(0, +) / Double(max(bokeh.count, 1))
        let maxBorderAlpha = textures.map(\.borderMaxAlpha).max() ?? 255

        check(
            "texture-count",
            textures.count == 64 && sheet.width == 1024 && sheet.height == 1024,
            "generated \(textures.count) reusable tiles in \(sheet.width)x\(sheet.height) atlas"
        )
        check(
            "texture-variation",
            hashes.count == textures.count,
            "\(hashes.count) unique pixel hashes out of \(textures.count)"
        )
        check(
            "texture-kinds",
            kinds.count == FlakeKind.allCases.count,
            "morphologies: \(kinds.map { String(describing: $0) }.sorted().joined(separator: ", "))"
        )
        check(
            "atlas-mip-border-safety",
            maxBorderAlpha == 0,
            "max border alpha = \(maxBorderAlpha) (clean >=6px transparent margin per tile)"
        )
        check(
            "texture-coverage-spread",
            maxCoverage - minCoverage > 0.05 && minCoverage > 0.02 && maxCoverage < 0.60,
            String(format: "sharp coverage range %.3f ... %.3f", minCoverage, maxCoverage)
        )
        check(
            "bokeh-optical-profile",
            bokehCoverage > 0.12 && bokehCoverage < 0.65 && bokehEdge < dendriteEdge * 0.12,
            String(
                format: "dendrite cov %.3f / edge %.1f vs bokeh cov %.3f / edge %.1f",
                dendriteCoverage,
                dendriteEdge,
                bokehCoverage,
                bokehEdge
            )
        )

        check(
            "gpu-instance-layout",
            MemoryLayout<SnowInstance>.stride == 32 && MemoryLayout<SnowInstance>.size == 32,
            "SnowInstance stride = \(MemoryLayout<SnowInstance>.stride) bytes"
        )

        let metalCtx = MetalSnowContext(sheet: sheet)
        check(
            "metal-sdr-edr-pipelines",
            metalCtx != nil && metalCtx?.fallbackIBLTexture.width == WallpaperLighting.mapWidth,
            metalCtx.map {
                "GPU '\($0.device.name)', SDR(.bgra8Unorm) + EDR(.rgba16Float) pipelines & 160x100 IBL ready"
            } ?? "Metal unavailable"
        )

        let sim = SnowSimulation(
            width: 1637,
            height: 1024,
            worldOrigin: CGPoint(x: 0, y: 0),
            textures: textures,
            seed: 0xA11CE
        )
        check(
            "particle-count",
            sim.particles.count >= 420,
            "simulating \(sim.particles.count) flakes across \(DepthBand.allCases.count) depth bands"
        )

        let bandCounts = Dictionary(grouping: sim.particles, by: \.band).mapValues(\.count)
        let occupiedBands = DepthBand.allCases.filter { (bandCounts[$0] ?? 0) > 0 }
        check(
            "depth-bands",
            occupiedBands.count == DepthBand.allCases.count,
            occupiedBands.map { "\($0)=\(bandCounts[$0] ?? 0)" }.joined(separator: ", ")
        )

        let speedsByBand = Dictionary(grouping: sim.particles, by: \.band).mapValues { particles in
            particles.map(\.fallSpeed).reduce(0, +) / CGFloat(max(particles.count, 1))
        }
        let mistSpeed = speedsByBand[.mist] ?? 0
        let farSpeed = speedsByBand[.far] ?? 0
        let midSpeed = speedsByBand[.mid] ?? 0
        let nearSpeed = speedsByBand[.near] ?? 0
        let foregroundSpeed = speedsByBand[.foreground] ?? 0
        check(
            "fall-speed-bands",
            mistSpeed + 6 < farSpeed && farSpeed + 20 < midSpeed && midSpeed + 20 < nearSpeed && nearSpeed + 20 < foregroundSpeed,
            String(
                format: "mean pt/s: mist %.1f, far %.1f, mid %.1f, near %.1f, foreground %.1f",
                mistSpeed,
                farSpeed,
                midSpeed,
                nearSpeed,
                foregroundSpeed
            )
        )

        let uniqueSpeeds = Set(sim.particles.map { Int(($0.fallSpeed * 10).rounded()) })
        check(
            "speed-variety",
            uniqueSpeeds.count > 60,
            "\(uniqueSpeeds.count) distinct terminal fall speeds"
        )

        let dt: CGFloat = 1.0 / 30.0
        let paths = sim.samplePaths(duration: 6.0, dt: dt)
        var downward = 0
        var drifted = 0
        var signatures = Set<String>()
        var horizontalTravel: [CGFloat] = []

        for (index, path) in paths.enumerated() {
            guard let first = path.first, let last = path.last, path.count > 8 else { continue }
            if last.y > first.y + 18 { downward += 1 }
            let dx = last.x - first.x
            horizontalTravel.append(abs(dx))
            if abs(dx) > 4 { drifted += 1 }

            let mid = path[path.count / 2]
            let signature = String(
                format: "%.1f:%.1f:%.1f:%.1f:%d",
                last.x - first.x,
                last.y - first.y,
                mid.x - first.x,
                mid.y,
                sim.particles[index].band.rawValue
            )
            signatures.insert(signature)
        }

        let meanHorizontal = horizontalTravel.reduce(0, +) / CGFloat(max(horizontalTravel.count, 1))
        check(
            "paths-fall-down",
            downward >= Int(Double(paths.count) * 0.98),
            "\(downward)/\(paths.count) paths advanced downward"
        )
        check(
            "paths-drift",
            drifted >= Int(Double(paths.count) * 0.72) && meanHorizontal > 8,
            String(format: "%d paths drifted; mean |dx| %.1f pt", drifted, meanHorizontal)
        )
        check(
            "paths-nonrepetitive",
            signatures.count >= Int(Double(paths.count) * 0.92),
            "\(signatures.count) distinct path signatures out of \(paths.count)"
        )

        // Coherent curl-eddy + gust wind: nearby points correlate, distant points vary.
        let field = WindField(time: 5.4)
        let a = field.sample(worldX: 240, worldY: 320, depth: 0.6)
        let b = field.sample(worldX: 252, worldY: 326, depth: 0.6)
        let c = field.sample(worldX: 1680, worldY: 320, depth: 0.6)
        let nearDelta = hypot(a.dx - b.dx, a.dy - b.dy)
        let farDelta = hypot(a.dx - c.dx, a.dy - c.dy)
        check(
            "coherent-gusts-and-eddies",
            nearDelta < 2.8 && farDelta > nearDelta * 2.0,
            String(format: "nearby wind delta %.2f pt/s, cross-screen delta %.2f pt/s", nearDelta, farDelta)
        )

        // Temporal C-infinity continuity across 200 seconds (no abrupt wind-direction snaps).
        var contField = WindField(time: 0)
        var prevSample = contField.sample(worldX: 500, worldY: 400, depth: 0.8)
        var maxStepJump: CGFloat = 0
        for stepIdx in 1...4000 {
            contField.setTime(CGFloat(stepIdx) * 0.05)
            let curSample = contField.sample(worldX: 500, worldY: 400, depth: 0.8)
            let jump = hypot(curSample.dx - prevSample.dx, curSample.dy - prevSample.dy)
            if jump > maxStepJump { maxStepJump = jump }
            prevSample = curSample
        }
        check(
            "wind-temporal-continuity",
            maxStepJump < 1.8,
            String(format: "max 50ms wind delta over 200s = %.3f pt/s", maxStepJump)
        )

        // Step live simulation and verify 3D tumble foreshortening + sparse crystal glints.
        let stepped = SnowSimulation(
            width: 1440,
            height: 900,
            textures: textures,
            seed: 0xBEE5,
            particleCount: 480
        )
        let startY = stepped.particles.map(\.y)
        var observedGlints = 0
        for _ in 0..<90 {
            stepped.step(dt: dt)
            observedGlints += stepped.particles.filter { $0.glint > 0.08 }.count
        }
        let moved = zip(startY, stepped.particles.map(\.y)).filter { abs($0.1 - $0.0) > 1 }.count
        let crystalTilts = stepped.particles.filter(\.isCrystalline).map(\.tiltScale)
        let minTilt = crystalTilts.min() ?? 1
        let maxTilt = crystalTilts.max() ?? 1
        let pelletTilts = stepped.particles.filter { textures[$0.textureIndex].kind == .pellet }.map(\.tiltScale)
        let pelletsRemainRound = pelletTilts.allSatisfy { abs($0 - 1.0) < 0.001 }
        let noBlurryBokehBlobs = stepped.particles.allSatisfy {
            textures[$0.textureIndex].kind != .bokeh && $0.size <= 23.0
        }

        check(
            "3d-tumble-and-glint",
            minTilt < 0.35 && maxTilt > 0.95 && pelletsRemainRound && noBlurryBokehBlobs && observedGlints > 0 && observedGlints < 90 * 42,
            String(
                format: "crystal tilt %.2f...%.2f, pellets round=%@, noGiantBlobs=%@, sparse glints=%d over 90 frames",
                minTilt,
                maxTilt,
                pelletsRemainRound ? "yes" : "no",
                noBlurryBokehBlobs ? "yes" : "FAIL",
                observedGlints
            )
        )
        check(
            "live-step",
            moved == stepped.particles.count,
            "\(moved)/\(stepped.particles.count) particles moved after 3 seconds"
        )

        let desk = CGRect(x: 0, y: 30, width: 1637, height: 994)
        let openExp = AppDelegate.uncoveredFraction(in: desk, blockers: [])
        let sideExp = AppDelegate.uncoveredFraction(in: desk, blockers: [CGRect(x: 100, y: 30, width: 1437, height: 994)])
        let maxExp = AppDelegate.uncoveredFraction(in: desk, blockers: [desk])
        check(
            "wallpaper-exposure-tiers",
            openExp == 1.0 && sideExp > 0.08 && sideExp < 0.20 && maxExp == 0.0,
            String(format: "open %.2f, side-margins %.2f, maximized %.2f", openExp, sideExp, maxExp)
        )

        // Wallpaper IBL lighting extraction: warm golden lamp in top-right directs light vector & warm color wrap.
        let iblTestImage = makeSyntheticLampWallpaper()
        if let iblTestImage {
            let iblMap = WallpaperLighting.buildMap(
                from: iblTestImage,
                screenSize: CGSize(width: 1600, height: 1000),
                stamp: "selftest-lamp"
            )
            // Lamp is around top-right (u=0.78, v=0.22)
            let lampIdx = (Int(0.22 * Double(iblMap.height)) * iblMap.width + Int(0.78 * Double(iblMap.width))) * 4
            let darkIdx = (Int(0.80 * Double(iblMap.height)) * iblMap.width + Int(0.18 * Double(iblMap.width))) * 4
            let lampR = iblMap.pixels[lampIdx]
            let lampB = iblMap.pixels[lampIdx + 2]
            let lampLum = iblMap.pixels[lampIdx + 3]
            let darkLum = iblMap.pixels[darkIdx + 3]
            check(
                "wallpaper-ibl-and-light-dir",
                iblMap.lightDir.x > 0.25 && iblMap.lightDir.y < -0.15 && lampR > lampB && lampLum > darkLum + 60,
                String(
                    format: "lightDir=(%.2f, %.2f), lampRGBA=(%d,_,%d,lum=%d) vs night lum=%d",
                    iblMap.lightDir.x,
                    iblMap.lightDir.y,
                    lampR,
                    lampB,
                    lampLum,
                    darkLum
                )
            )
        } else {
            check("wallpaper-ibl-and-light-dir", false, "failed to create synthetic CGImage")
        }

        // 2D Navier-Stokes fluid wake: cursor sweep injects jet, projection enforces low divergence, obstacles block flow, idle decays to sleep.
        let fluid = FluidField(width: 1600, height: 1000)
        fluid.setObstacles(windowRects: [CGRect(x: 900, y: 200, width: 400, height: 400)])
        fluid.splatJet(x: 420, y: 360, vx: 380, vy: -140, radius: 52, strength: 1.0)
        let preProjDiv = fluid.rmsDivergence
        fluid.step(dt: 1.0 / 60.0)
        let postProjDiv = fluid.rmsDivergence
        let activeSample = fluid.sample(x: 420, y: 360)
        let obstacleSample = fluid.sample(x: 1100, y: 400)
        for _ in 0..<420 {
            fluid.step(dt: 1.0 / 60.0)
        }
        let settledSample = fluid.sample(x: 420, y: 360)
        check(
            "navier-stokes-cursor-wake",
            hypot(activeSample.dx, activeSample.dy) > 25
                && postProjDiv < preProjDiv * 0.55
                && hypot(obstacleSample.dx, obstacleSample.dy) < 0.01
                && hypot(settledSample.dx, settledSample.dy) == 0,
            String(
                format: "wake %.1f pt/s, div %.2f->%.2f, obstacle %.3f, settled %.3f",
                hypot(activeSample.dx, activeSample.dy),
                preProjDiv,
                postProjDiv,
                hypot(obstacleSample.dx, obstacleSample.dy),
                hypot(settledSample.dx, settledSample.dy)
            )
        )

        // Window-top snow crest: zero pop-out while visible, rides on gentle slide, sheds into powder on brisk yank,
        // and ignores cursor motion inside window interiors!
        let ledgeSim = SnowSimulation(
            width: 1200,
            height: 800,
            textures: textures,
            seed: 0x771ED,
            particleCount: 620
        )
        let winInitial = [DesktopWindowInfo(windowID: 42, rect: CGRect(x: 200, y: 320, width: 700, height: 400))]
        ledgeSim.updateDesktopWindows(winInitial, dt: 1.0 / 60.0)

        // Verify zero pop-out: a 22pt flake at y=321 (top half still visible above y=320!) MUST NOT vanish early.
        let prematureSettle = ledgeSim.ledges.trySettleFlake(
            prevX: 500, prevY: 318, newX: 500, newY: 321, flakeSize: 22
        )

        for _ in 0..<260 {
            ledgeSim.step(dt: 1.0 / 30.0)
        }
        let accumulatedInitial = ledgeSim.ledges.totalAccumulatedVolume

        // Cursor moving rapidly INSIDE the window toolbar (`y = 336 > 320 + 1.5`) must NOT disturb air or brush snow!
        ledgeSim.injectCursorMotion(x: 500, y: 336, vx: 600, vy: 0)
        let afterInteriorCursor = ledgeSim.ledges.totalAccumulatedVolume
        let leakedWake = ledgeSim.fluid.sample(x: 500, y: 300)

        // Gentle window slide (3pt in 1/30s = 90 pt/s): snow crest rides along with the window!
        let winGentle = [DesktopWindowInfo(windowID: 42, rect: CGRect(x: 203, y: 320, width: 700, height: 400))]
        ledgeSim.updateDesktopWindows(winGentle, dt: 1.0 / 30.0)
        let accumulatedAfterGentle = ledgeSim.ledges.totalAccumulatedVolume

        // Brisk window yank/shake (44pt in 1/30s = 1320 pt/s): snow crest launches into swirling powder!
        let winYanked = [DesktopWindowInfo(windowID: 42, rect: CGRect(x: 247, y: 338, width: 700, height: 400))]
        ledgeSim.updateDesktopWindows(winYanked, dt: 1.0 / 30.0)
        let shedCountAfterYank = ledgeSim.shedParticles.count
        let accumulatedAfterYank = ledgeSim.ledges.totalAccumulatedVolume

        check(
            "window-ledge-zero-popout-and-inertia",
            !prematureSettle
                && accumulatedInitial > 8.0
                && afterInteriorCursor == accumulatedInitial
                && hypot(leakedWake.dx, leakedWake.dy) == 0
                && accumulatedAfterGentle > accumulatedInitial * 0.75
                && shedCountAfterYank >= 4
                && accumulatedAfterYank == 0,
            String(
                format: "noPopout=%@, vol %.1f -> gentle %.1f -> yank %.1f (%d shed), interiorLeak=%.2f",
                (!prematureSettle) ? "ok" : "FAIL",
                accumulatedInitial,
                accumulatedAfterGentle,
                accumulatedAfterYank,
                shedCountAfterYank,
                hypot(leakedWake.dx, leakedWake.dy)
            )
        )

        // Real GPU offscreen `.rgba16Float` EDR + Wallpaper IBL Rim-Scatter verification on Metal silicon!
        if let metalCtx, let iblTestImage {
            let iblMap = WallpaperLighting.buildMap(
                from: iblTestImage,
                screenSize: CGSize(width: 256, height: 256),
                stamp: "gpu-edr-verify"
            )
            let gpuMetrics = verifyMetalEDRAndIBL(context: metalCtx, iblMap: iblMap, textures: textures)
            check(
                "gpu-edr-hdr-and-rim-scatter",
                gpuMetrics.peakHDR > 1.18 && gpuMetrics.warmRimDelta > 0.015 && gpuMetrics.cornerLeak == 0,
                String(
                    format: "peakHDR=%.3f (>1.0 EDR!), warmRim(R-B)=+%.3f, quadBorderLeak=%.4f",
                    gpuMetrics.peakHDR,
                    gpuMetrics.warmRimDelta,
                    gpuMetrics.cornerLeak
                )
            )
        } else {
            check("gpu-edr-hdr-and-rim-scatter", false, "Metal context or synthetic IBL unavailable")
        }

        // Installer detection & DMG Retina background / DS_Store Bud1 verification:
        let needsFromDMG = InstallerWindowController.needsInstallation(
            bundleURL: URL(fileURLWithPath: "/Volumes/Snowfall/Snowfall.app"),
            arguments: ["Snowfall"],
            homeDirectory: "/Users/tester"
        )
        let needsFromDownloads = InstallerWindowController.needsInstallation(
            bundleURL: URL(fileURLWithPath: "/Users/tester/Downloads/Snowfall.app"),
            arguments: ["Snowfall"],
            homeDirectory: "/Users/tester"
        )
        let skipsFromApps = !InstallerWindowController.needsInstallation(
            bundleURL: URL(fileURLWithPath: "/Applications/Snowfall.app"),
            arguments: ["Snowfall"],
            homeDirectory: "/Users/tester"
        )
        let skipsFromUserApps = !InstallerWindowController.needsInstallation(
            bundleURL: URL(fileURLWithPath: "/Users/tester/Applications/Snowfall.app"),
            arguments: ["Snowfall"],
            homeDirectory: "/Users/tester"
        )
        let dmgVolDetected = InstallerWindowController.mountedDMGVolumePath(
            for: URL(fileURLWithPath: "/Volumes/Snowfall/Snowfall.app")
        ) == "/Volumes/Snowfall"

        let bg1x = DMGBuilder.renderBackground(scale: 1)
        let bg2x = DMGBuilder.renderBackground(scale: 2)
        check(
            "installer-routing-and-retina-dmg-bg",
            needsFromDMG && needsFromDownloads && skipsFromApps && skipsFromUserApps && dmgVolDetected
                && bg1x.width == 520 && bg1x.height == 320
                && bg2x.width == 1040 && bg2x.height == 640,
            "DMG/Downloads->Install UI, /Applications->Overlay, Retina TIFF 520x320@1x + 1040x640@2x"
        )

        // 3D Depth Sandwich split (`backgroundOnly` vs `foregroundOnly`) & full-screen Menu Bar / Dock margin visibility:
        let depthSim = SnowSimulation(width: 1637, height: 1024, textures: textures, seed: 0x3DDE97)
        var instBuf = [SnowInstance](repeating: SnowInstance(
            x: 0, y: 0, size: 0, rotation: 0, tiltScale: 1, motionStretch: 1, velAngle: 0, packedStyle: 0
        ), count: depthSim.maxInstanceCapacity)
        let bgCount = instBuf.withUnsafeMutableBufferPointer { buf in
            depthSim.fillInstances(
                into: buf.baseAddress!,
                maxBufferCapacity: buf.count,
                maxAirborneCount: depthSim.particles.count,
                planeFilter: .backgroundOnly
            )
        }
        let fgCount = instBuf.withUnsafeMutableBufferPointer { buf in
            depthSim.fillInstances(
                into: buf.baseAddress!,
                maxBufferCapacity: buf.count,
                maxAirborneCount: depthSim.particles.count,
                planeFilter: .foregroundOnly(opacityScale: 0.62)
            )
        }
        let fullScreenRegion = CGRect(x: 0, y: 0, width: 1637, height: 1024)
        let zoomedWindowWithMenuAndDock = [CGRect(x: 0, y: 37, width: 1637, height: 912)]
        let marginsExposed = AppDelegate.uncoveredFraction(in: fullScreenRegion, blockers: zoomedWindowWithMenuAndDock)
        check(
            "3d-depth-planes-and-margin-visibility",
            bgCount + fgCount == depthSim.particles.count
                && fgCount >= 24 && fgCount <= 56
                && marginsExposed > 0.05,
            String(
                format: "back=%d + front=%d == %d total, menu+dock exposed=%.1f%%",
                bgCount, fgCount, depthSim.particles.count, marginsExposed * 100.0
            )
        )

        // Verify `Above Windows` clears solid window obstacles so cursor wakes swirl right over open windows!
        depthSim.updateDesktopWindows(
            [DesktopWindowInfo(windowID: 77, rect: CGRect(x: 14, y: 47, width: 818, height: 994))],
            dt: 1.0 / 60.0
        )
        depthSim.layerMode = .behindWindows
        depthSim.injectCursorMotion(x: 400, y: 400, vx: 520, vy: -180)
        let behindWinWake = depthSim.fluid.sample(x: 400, y: 400)

        depthSim.layerMode = .aboveWindows
        depthSim.injectCursorMotion(x: 400, y: 400, vx: 520, vy: -180)
        let aboveWinWake = depthSim.fluid.sample(x: 400, y: 400)
        check(
            "above-windows-cursor-wake-over-window",
            hypot(behindWinWake.dx, behindWinWake.dy) == 0 && hypot(aboveWinWake.dx, aboveWinWake.dy) > 60.0,
            String(
                format: "behindWindows interior wake=%.1f pt/s vs aboveWindows interior wake=%.1f pt/s",
                hypot(behindWinWake.dx, behindWinWake.dy),
                hypot(aboveWinWake.dx, aboveWinWake.dy)
            )
        )

        // Verify maximized window flush against 30pt Menu Bar (`minY == 30.0`) accumulates snow crest!
        let maxWinSim = SnowSimulation(width: 1637, height: 1024, textures: textures, seed: 0x30CAFE)
        maxWinSim.updateDesktopWindows(
            [DesktopWindowInfo(windowID: 99, rect: CGRect(x: 0, y: 30, width: 1637, height: 994))],
            dt: 1.0 / 60.0
        )
        for _ in 0..<300 {
            maxWinSim.step(dt: 1.0 / 30.0)
        }
        check(
            "maximized-menubar-window-collects-snow",
            maxWinSim.ledges.totalAccumulatedVolume > 40.0,
            String(format: "y=30pt maximized window crest volume=%.1f", maxWinSim.ledges.totalAccumulatedVolume)
        )

        let passed = failures.isEmpty
        lines.append("")
        lines.append(passed ? "SELF-TEST PASSED" : "SELF-TEST FAILED: \(failures.joined(separator: ", "))")
        return SelfTestResult(passed: passed, report: lines.joined(separator: "\n"))
    }

    private static func makeSyntheticLampWallpaper() -> CGImage? {
        let w = 160
        let h = 100
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let dx = Double(x) - Double(w) * 0.78
                let dy = Double(y) - Double(h) * 0.22
                let d2 = (dx * dx + dy * dy) / (26.0 * 26.0)
                let glow = exp(-d2)
                let i = (y * w + x) * 4
                px[i] = UInt8(min(255.0, 22.0 + 230.0 * glow))
                px[i + 1] = UInt8(min(255.0, 30.0 + 185.0 * glow))
                px[i + 2] = UInt8(min(255.0, 58.0 + 75.0 * glow))
                px[i + 3] = 255
            }
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return px.withUnsafeMutableBytes { buf -> CGImage? in
            guard let ctx = CGContext(
                data: buf.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            return ctx.makeImage()
        }
    }

    private struct GPURenderMetrics {
        var peakHDR: Float
        var warmRimDelta: Float
        var cornerLeak: Float
    }

    /// Executes the live Metal EDR shader pipeline into an offscreen `.rgba16Float` texture and inspects Float16 pixels.
    private static func verifyMetalEDRAndIBL(
        context: MetalSnowContext,
        iblMap: WallpaperIBLMap,
        textures: [FlakeTexture]
    ) -> GPURenderMetrics {
        let tw = 256
        let th = 256
        let outDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: tw,
            height: th,
            mipmapped: false
        )
        outDesc.usage = [.renderTarget, .shaderRead]
        outDesc.storageMode = .shared

        guard let outTex = context.device.makeTexture(descriptor: outDesc),
              let iblTex = MetalSnowContext.makeIBLTexture(device: context.device, map: iblMap),
              let instBuf = context.device.makeBuffer(
                  length: 2 * MemoryLayout<SnowInstance>.stride,
                  options: .storageModeShared
              ),
              let cmd = context.commandQueue.makeCommandBuffer() else {
            return GPURenderMetrics(peakHDR: 0, warmRimDelta: 0, cornerLeak: 1)
        }

        let dendriteIdx = FlakeAtlas.indices(for: .dendrite, in: textures).first ?? 0
        let bokehIdx = FlakeAtlas.indices(for: .bokeh, in: textures).first ?? 56

        let ptr = instBuf.contents().bindMemory(to: SnowInstance.self, capacity: 2)
        // Instance 0: Glinting crystal at (64, 64) with full glint=255 -> must reach HDR > 1.18!
        let crystalStyle = UInt32(dendriteIdx & 0xFF) | (230 << 8) | (255 << 16) | (245 << 24)
        ptr[0] = SnowInstance(
            x: 64, y: 64, size: 48, rotation: 0, tiltScale: 1.0, motionStretch: 1.0, velAngle: 0,
            packedStyle: crystalStyle
        )
        // Instance 1: Bokeh disc over the warm golden lamp at top-right (200, 56) -> must acquire warm R > B!
        let bokehStyle = UInt32(bokehIdx & 0xFF) | (180 << 8) | (0 << 16) | (255 << 24)
        ptr[1] = SnowInstance(
            x: 200, y: 56, size: 64, rotation: 0, tiltScale: 1.0, motionStretch: 1.0, velAngle: 0,
            packedStyle: bokehStyle
        )

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = outTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        struct UniformsMirror {
            var invWidth2: Float
            var invHeight2: Float
            var invWidth: Float
            var invHeight: Float
            var lightDirX: Float
            var lightDirY: Float
            var edrHeadroom: Float
            var pad: Float
        }

        var u = UniformsMirror(
            invWidth2: 2.0 / Float(tw),
            invHeight2: 2.0 / Float(th),
            invWidth: 1.0 / Float(tw),
            invHeight: 1.0 / Float(th),
            lightDirX: Float(iblMap.lightDir.x),
            lightDirY: Float(iblMap.lightDir.y),
            edrHeadroom: 1.75,
            pad: 0
        )

        if let enc = cmd.makeRenderCommandEncoder(descriptor: pass) {
            enc.setRenderPipelineState(context.edrPipelineState)
            enc.setVertexBuffer(instBuf, offset: 0, index: 0)
            enc.setVertexBytes(&u, length: MemoryLayout<UniformsMirror>.stride, index: 1)
            enc.setFragmentBytes(&u, length: MemoryLayout<UniformsMirror>.stride, index: 1)
            enc.setFragmentTexture(context.atlasTexture, index: 0)
            enc.setFragmentTexture(iblTex, index: 1)
            enc.setFragmentSamplerState(context.samplerState, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 2)
            enc.endEncoding()
        }
        cmd.commit()
        cmd.waitUntilCompleted()

        var halfBits = [UInt16](repeating: 0, count: tw * th * 4)
        halfBits.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            outTex.getBytes(
                base,
                bytesPerRow: tw * 4 * MemoryLayout<UInt16>.stride,
                from: MTLRegionMake2D(0, 0, tw, th),
                mipmapLevel: 0
            )
        }

        var peakHDR: Float = 0
        for y in 40...88 {
            for x in 40...88 {
                let i = (y * tw + x) * 4
                let r = halfToFloat(halfBits[i])
                let g = halfToFloat(halfBits[i + 1])
                let b = halfToFloat(halfBits[i + 2])
                peakHDR = max(peakHDR, max(r, max(g, b)))
            }
        }

        let bokehCenter = (56 * tw + 200) * 4
        let warmDelta = halfToFloat(halfBits[bokehCenter]) - halfToFloat(halfBits[bokehCenter + 2])

        // Check quad corner of crystal (64 - 24 = 40, 64 - 24 = 40) -> must be 0.0000!
        let cornerIdx = (40 * tw + 40) * 4
        let cornerLeak = max(
            halfToFloat(halfBits[cornerIdx]),
            halfToFloat(halfBits[cornerIdx + 3])
        )

        return GPURenderMetrics(peakHDR: peakHDR, warmRimDelta: warmDelta, cornerLeak: cornerLeak)
    }

    private static func halfToFloat(_ h: UInt16) -> Float {
        let sign = UInt32(h & 0x8000) << 16
        let exp = UInt32(h >> 10) & 0x1F
        let mant = UInt32(h & 0x03FF)
        if exp == 0 {
            if mant == 0 { return Float(bitPattern: sign) }
            return (sign != 0 ? -1.0 : 1.0) * Float(mant) * pow(2.0, -24.0)
        } else if exp == 31 {
            return Float(bitPattern: sign | 0x7F800000 | (mant << 13))
        }
        let bits = sign | ((exp + 112) << 23) | (mant << 13)
        return Float(bitPattern: bits)
    }
}
