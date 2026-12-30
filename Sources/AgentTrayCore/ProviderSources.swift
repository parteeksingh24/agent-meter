import Foundation

public enum ProviderSources {
    public static func standard(pricing: ModelPricingCatalog = .offline) -> [any UsageSource] {
        [MeterProvider.claude, .codex, .grok].flatMap { home($0, pricing: pricing) } + [AntigravityUsageSource()]
    }

    static func codex(executable: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment,
                      timeZoneID: String = TimeZone.current.identifier, pricing: ModelPricingCatalog = .offline) -> [any UsageSource] {
        home(.codex, executable: executable, environment: environment, timeZoneID: timeZoneID, pricing: pricing)
    }

    /// The account and local sources of the home `environment` selects for a tool that keeps accounts
    static func home(_ provider: MeterProvider, executable: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment,
                     timeZoneID: String = TimeZone.current.identifier, pricing: ModelPricingCatalog = .offline) -> [any UsageSource] {
        guard let built = AccountProvider.all[provider]?.defaultSources(environment: environment, executable: executable,
                                                                        timeZoneID: timeZoneID, pricing: pricing) else {
            return []
        }
        return [built.account, built.local]
    }
}
