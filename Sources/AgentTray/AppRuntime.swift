import AgentTrayCore
import AppKit

extension UsageStore {
    static func production(bundleIdentifier: String? = Bundle.main.bundleIdentifier,
                           applicationSupport: URL = .applicationSupportDirectory,
                           sources: [any UsageSource] = ProviderSources.standard(),
                           accountEnvironment: [String: String] = ProcessInfo.processInfo.environment,
                           accountProviders: [MeterProvider] = MeterProvider.allCases,
                           export: UsageExportFile? = .standard()) throws -> UsageStore {
        let isDevelopment = bundleIdentifier == AgentMeterStorage.devBundleIdentifier
        let storage = AgentMeterStorage(applicationSupport: applicationSupport, isDevelopment: isDevelopment)
        try storage.migrateFromAgentTray()
        let database = try UsageDatabase(url: storage.databaseURL)
        return UsageStore(database: database, sources: sources,
                          accountPreferences: storage.accountsURL, accountEnvironment: accountEnvironment,
                          accountProviders: accountProviders, export: isDevelopment ? nil : export)
    }

    static func openURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    /// AppKit holds a quit until every running sign-in's CLI is stopped and reaped
    func replyToTermination(of app: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await stopSignIns()
            app.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
