import AgentTrayCore
import AppKit

extension UsageStore {
    static func production(bundleIdentifier: String? = Bundle.main.bundleIdentifier,
                           applicationSupport: URL = .applicationSupportDirectory,
                           sources: [any UsageSource]? = nil,
                           accountEnvironment: [String: String] = ProcessInfo.processInfo.environment,
                           accountProviders: [MeterProvider] = MeterProvider.allCases,
                           pricing: ModelPricingCatalog? = nil,
                           export: UsageExportFile? = .standard()) throws -> UsageStore {
        let isDevelopment = bundleIdentifier == AgentMeterStorage.devBundleIdentifier
        let storage = AgentMeterStorage(applicationSupport: applicationSupport, isDevelopment: isDevelopment)
        try storage.migrateFromAgentTray()
        let database = try UsageDatabase(url: storage.databaseURL)
        let catalog = pricing ?? ModelPricingCatalog.live(cacheURL: storage.modelPricingURL)
        let resolvedSources = sources ?? ProviderSources.standard(pricing: catalog)
        return UsageStore(database: database, sources: resolvedSources,
                          accountPreferences: storage.accountsURL, accountEnvironment: accountEnvironment,
                          accountProviders: accountProviders, pricing: catalog, export: isDevelopment ? nil : export)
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
