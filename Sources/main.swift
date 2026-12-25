import AppKit
import Foundation

if let iconFlag = CommandLine.arguments.firstIndex(of: "--generate-iconset"),
   iconFlag + 1 < CommandLine.arguments.count {
    do {
        try AppIconGenerator.generateIconset(at: CommandLine.arguments[iconFlag + 1])
        exit(EXIT_SUCCESS)
    } catch {
        fputs("Failed to generate iconset: \(error)\n", stderr)
        exit(EXIT_FAILURE)
    }
}

if let atlasFlag = CommandLine.arguments.firstIndex(of: "--dump-atlas"),
   atlasFlag + 1 < CommandLine.arguments.count {
    do {
        let sheet = FlakeAtlas.makeSheet()
        try AppIconGenerator.renderAtlasPreview(sheet: sheet, to: CommandLine.arguments[atlasFlag + 1])
        exit(EXIT_SUCCESS)
    } catch {
        fputs("Failed to dump atlas: \(error)\n", stderr)
        exit(EXIT_FAILURE)
    }
}

if let dmgFlag = CommandLine.arguments.firstIndex(of: "--build-dmg"),
   dmgFlag + 2 < CommandLine.arguments.count {
    do {
        try DMGBuilder.buildStyledDMG(
            appBundlePath: CommandLine.arguments[dmgFlag + 1],
            outputDMGPath: CommandLine.arguments[dmgFlag + 2]
        )
        exit(EXIT_SUCCESS)
    } catch {
        fputs("Failed to build styled DMG: \(error)\n", stderr)
        exit(EXIT_FAILURE)
    }
}

if let prevFlag = CommandLine.arguments.firstIndex(of: "--render-previews"),
   prevFlag + 2 < CommandLine.arguments.count {
    do {
        let sheet = FlakeAtlas.makeSheet()
        try DMGBuilder.renderDMGWindowPreviewPNG(to: CommandLine.arguments[prevFlag + 1])
        try InstallerWindowController.renderPreviewPNG(to: CommandLine.arguments[prevFlag + 2], sheet: sheet)
        exit(EXIT_SUCCESS)
    } catch {
        fputs("Failed to render previews: \(error)\n", stderr)
        exit(EXIT_FAILURE)
    }
}

if CommandLine.arguments.contains("--self-test") {
    let result = SelfTest.run()
    print(result.report)
    exit(result.passed ? EXIT_SUCCESS : EXIT_FAILURE)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
withExtendedLifetime(delegate) {
    app.run()
}
