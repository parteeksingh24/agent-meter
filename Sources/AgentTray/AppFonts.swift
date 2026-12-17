import AgentTrayCore
import AppKit
import CoreText
import os

/// Registers the bundled Inter and Geist Mono files for this process so `Theme.FontRole` finds them
enum AppFonts {
    /// Safe to call any number of times. Only the first call registers
    static func register() {
        _ = registration
    }

    private static let logger = Logger(subsystem: AgentMeterStorage.bundleIdentifier, category: "fonts")

    // Not `Bundle.module`: its accessor looks beside the .app and at an absolute build path, never in
    // Contents/Resources, so a packaged copy would only resolve on the build machine.
    // `Bundle.main` finds Contents/Resources in the app and the executable's folder under `swift run`.
    private static let registration: Void = {
        guard let bundle = Bundle.main.url(forResource: "AgentTray_AgentTray", withExtension: "bundle").flatMap(Bundle.init(url:)),
              let urls = bundle.urls(forResourcesWithExtension: "ttf", subdirectory: "Fonts"), !urls.isEmpty
        else {
            logger.error("No bundled fonts found, so Inter and Geist Mono fall back to the system fonts")
            return
        }
        logger.info("Registering \(urls.count) font files from \(bundle.bundlePath, privacy: .public)")
        // The per-URL call is synchronous, so the family checks below and in `FontRole` see the result.
        // The batch API reports completion through a handler that can run after this returns
        for url in urls {
            var error: Unmanaged<CFError>?
            if !CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
                let reason = error?.takeRetainedValue().localizedDescription ?? "unknown error"
                logger.error("Font registration failed for \(url.lastPathComponent, privacy: .public): \(reason, privacy: .public)")
            }
        }
        for role in [Theme.FontRole.ui, .data] where NSFontManager.shared.availableMembers(ofFontFamily: role.family) == nil {
            logger.error("\(role.family, privacy: .public) is unavailable, so it falls back to the system font")
        }
    }()
}
