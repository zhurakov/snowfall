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
