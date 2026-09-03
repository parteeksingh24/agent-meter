import AppKit
import SwiftUI

@main
struct AgentTrayApp: App {
    @StateObject private var settings: AppSettings
    @StateObject private var store: StatsStore

    init() {
        let settings = AppSettings()
        _settings = StateObject(wrappedValue: settings)
        _store = StateObject(wrappedValue: StatsStore(settings: settings))
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra {
            AgentPanelView(store: store)
        } label: {
            Image(nsImage: store.hasServiceOutage ? TrayIcon.warningImage : TrayIcon.image)
                .renderingMode(store.hasServiceOutage ? .original : .template)
                .resizable()
                .scaledToFit()
                .frame(width: 20, height: 20)
                .accessibilityLabel("Agent Tray")
                .accessibilityValue(store.hasServiceOutage ? "Service outage" : "Services operational")
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(store: store, settings: settings)
        }
    }
}

enum TrayIcon {
    static let image: NSImage = {
        guard let url = Bundle.module.url(forResource: "bot", withExtension: "png"),
              let image = NSImage(contentsOf: url)
        else { return NSImage(systemSymbolName: "cpu", accessibilityDescription: "Agent Tray")! }
        image.size = NSSize(width: 20, height: 20)
        image.isTemplate = true
        image.accessibilityDescription = "Agent Tray"
        return image
    }()

    static let warningImage: NSImage = {
        let size = NSSize(width: 20, height: 20)
        let result = NSImage(size: size)
        result.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: size))
        NSColor.systemYellow.setFill()
        NSRect(origin: .zero, size: size).fill(using: .sourceAtop)
        result.unlockFocus()
        result.isTemplate = false
        result.accessibilityDescription = "Agent Tray, service outage"
        return result
    }()
}
