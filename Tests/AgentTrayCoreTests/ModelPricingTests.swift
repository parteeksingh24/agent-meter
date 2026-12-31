import Foundation
import Testing
@testable import AgentTrayCore

@Suite("Model pricing")
struct ModelPricingTests {
    private let pricing: ModelPricing

    init() throws {
        let snapshot = """
        {"commit": "fixture", "fetched": "2026-10-08", "providers": {
          "anthropic": {
            "claude-sonnet-4-5": {"input": 3, "output": 15, "cache_read": 0.3, "cache_write": 3.75},
            "claude-opus-5-5": {"input": 4, "output": 20, "cache_read": 0.2, "cache_write": 5}
          },
          "openai": {
            "gpt-5": {"input": 1.25, "output": 10, "cache_read": 0.125},
            "gpt-5-mini": {"input": 0.25, "output": 2, "cache_read": 0.025},
            "gpt-image-1": {"input": 5},
            "gpt-5.1": {"input": 1.25, "output": 10, "cache_read": 0.125},
            "gpt-5.2": {"input": 1.75, "output": 14, "cache_read": 0.175}
          }
        }}
        """
        pricing = try ModelPricing(snapshot: Data(snapshot.utf8))
    }

    @Test("Ids match exactly after lowercasing, trimming, and dropping a bracketed variant")
    func normalizedLookup() {
        #expect(pricing.rates(provider: "anthropic", model: " Claude-Opus-5-5[1m] ")?.output == 20)
        #expect(pricing.rates(provider: "anthropic", model: "claude-sonnet-4-5")?.input == 3)
    }

    @Test("A dated, foreign-provider, half-priced, or unknown id stays unpriced")
    func unpriced() {
        #expect(pricing.rates(provider: "anthropic", model: "claude-sonnet-4-5")?.input == 3)
        #expect(pricing.rates(provider: "anthropic", model: "claude-sonnet-4-5-20990101") == nil)
        #expect(pricing.rates(provider: "openai", model: "claude-sonnet-4-5") == nil)
        #expect(pricing.rates(provider: "openai", model: "gpt-image-1") == nil)
        #expect(pricing.rates(provider: "anthropic", model: "<synthetic>") == nil)
        #expect(pricing.rates(provider: "opencode", model: "gpt-5") == nil)
    }

    @Test("A cited alias resolves to its listed model's rates")
    func alias() {
        #expect(pricing.rates(provider: "openai", model: "gpt-5-codex") == ModelRates(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite: 1.25))
        #expect(pricing.rates(provider: "openai", model: "gpt-5.1-codex") == ModelRates(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite: 1.25))
        #expect(pricing.rates(provider: "openai", model: "gpt-5.1-codex-mini") == ModelRates(input: 0.25, output: 2, cacheRead: 0.025, cacheWrite: 0.25))
        #expect(pricing.rates(provider: "openai", model: "GPT-5.1-Codex-Max")?.output == 10)
        #expect(pricing.rates(provider: "openai", model: "gpt-5.2-codex") == ModelRates(input: 1.75, output: 14, cacheRead: 0.175, cacheWrite: 1.75))
        #expect(pricing.rates(provider: "openai", model: "gpt-5.2-unlisted") == nil)
    }

    @Test("Each category bills at its own rate, in USD per million tokens")
    func costArithmetic() throws {
        let tokens = try #require(TokenBreakdown(input: 1_000_000, output: 500_000, cacheRead: 2_000_000, cacheWrite: 100_000))
        let rates = try #require(pricing.rates(provider: "anthropic", model: "claude-sonnet-4-5"))
        // 3 + 7.5 + 0.6 + 0.375
        #expect(rates.cost(tokens, perRequest: true) == Decimal(string: "11.475"))
    }

    @Test("A cache rate the source omits bills at the input rate, never free")
    func missingCacheRate() throws {
        let tokens = try #require(TokenBreakdown(input: 0, output: 0, cacheRead: 1_000_000, cacheWrite: 1_000_000))
        let rates = try #require(pricing.rates(provider: "openai", model: "gpt-5"))
        // 0.125 for reads, then 1.25 for writes at the input rate
        #expect(rates.cost(tokens, perRequest: true) == Decimal(string: "1.375"))
    }

    @Test("A 1-hour cache write bills at twice the input rate, a 5-minute one at the listed write rate")
    func hourCacheWrite() throws {
        let tokens = try #require(TokenBreakdown(input: 0, output: 0, cacheWrite: 1_000_000, cacheWriteHour: 1_000_000))
        let rates = try #require(pricing.rates(provider: "anthropic", model: "claude-sonnet-4-5"))
        // 3.75 for the 5-minute write, then 6 for the 1-hour write
        #expect(rates.cost(tokens, perRequest: true) == Decimal(string: "9.75"))
    }

    @Test("Negative or overflowing counts are rejected, and a merged total saturates")
    func invalidBreakdown() throws {
        #expect(TokenBreakdown(input: -1, output: 0) == nil)
        #expect(TokenBreakdown(input: .max, output: 1) == nil)
        #expect(TokenBreakdown(input: 2, output: 3, cacheRead: 5, cacheWrite: 7, cacheWriteHour: 11)?.total == 28)
        let input = try #require(TokenBreakdown(input: .max, output: 0))
        let output = try #require(TokenBreakdown(input: 0, output: .max))
        #expect(input.union(output).total == .max)
    }

    @Test("The snapshot loads from its resource bundle, and a missing bundle is unavailable")
    func bundledSnapshot() throws {
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).bundle")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        let snapshot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AgentTrayCore/Resources/model-pricing.json")
        try FileManager.default.copyItem(at: snapshot, to: bundle.appendingPathComponent("model-pricing.json"))
        let loaded = ModelPricing.load(bundle: bundle)
        #expect(loaded.isAvailable)
        #expect(loaded.rates(provider: "anthropic", model: "claude-opus-5-5") != nil)
        #expect(loaded.rates(provider: "anthropic", model: "claude-sonnet-4-5")?.input == 3)
        #expect(loaded.rates(provider: "anthropic", model: "claude-opus-5-6")?.input == 4)
        #expect(loaded.rates(provider: "anthropic", model: "claude-sonnet-5-6")?.input == 2)
        #expect(loaded.rates(provider: "anthropic", model: "claude-fable-5-2")?.input == 8)
        #expect(loaded.rates(provider: "openai", model: "gpt-6.3-astra")?.input == 8)
        #expect(loaded.rates(provider: "openai", model: "gpt-6.2-sol")?.input == 2)
        #expect(loaded.rates(provider: "openai", model: "gpt-6.1-terra")?.input == 1)
        #expect(loaded.rates(provider: "openai", model: "gpt-5.6")?.input == 5)
        #expect(loaded.rates(provider: "openai", model: "gpt-5")?.input == Decimal(string: "1.25"))
        #expect(loaded.rates(provider: "openai", model: "gpt-5-codex") != nil)
        #expect(loaded.rates(provider: "openai", model: "gpt-5.1-codex")?.input == Decimal(string: "1.25"))
        #expect(loaded.rates(provider: "openai", model: "gpt-5.1-codex-mini")?.input == Decimal(string: "0.25"))
        #expect(loaded.rates(provider: "openai", model: "gpt-5.2-codex")?.input == Decimal(string: "1.75"))
        #expect(loaded.rates(provider: "openai", model: "gpt-5.3-codex-spark") != nil)
        #expect(loaded.rates(provider: "openai", model: "o3") != nil)
        #expect(!ModelPricing.load(bundle: nil).isAvailable)
        #expect(ModelPricing.load(bundle: nil).rates(provider: "anthropic", model: "claude-opus-5-5") == nil)
    }

    @Test("Context-length tiers apply to single requests exceeding the threshold, not multi-response aggregates")
    func contextTiers() throws {
        let snapshot = """
        {"providers": {
          "openai": {
            "gpt-6.3-astra": {
              "input": 8, "output": 40, "cache_read": 0.4, "cache_write": 10,
              "tiers": [{"threshold": 272000, "input": 16, "output": 60, "cache_read": 0.8, "cache_write": 20}]
            }
          }
        }}
        """
        let tiered = try ModelPricing(snapshot: Data(snapshot.utf8))
        let rates = try #require(tiered.rates(provider: "openai", model: "gpt-6.3-astra"))
        let shortReq = try #require(TokenBreakdown(input: 100_000, output: 10_000, cacheRead: 172_000))
        // Exactly 272,000 prompt tokens stays on base rates: 0.8 + 0.4 + 0.0688 = 1.2688
        #expect(rates.cost(shortReq, perRequest: true) == Decimal(string: "1.2688"))
        let longReq = try #require(TokenBreakdown(input: 100_000, output: 10_000, cacheRead: 200_000))
        // 300,000 prompt tokens uses tier rates: 1.6 + 0.6 + 0.16 = 2.36
        #expect(rates.cost(longReq, perRequest: true) == Decimal(string: "2.36"))
        // Multi-response aggregate with the same counts stays on base rates: 0.8 + 0.4 + 0.08 = 1.28
        #expect(rates.cost(longReq, perRequest: false) == Decimal(string: "1.28"))
    }

    @Test("Live models.dev catalog validates, caches with ETag, handles 304, and invalidates on bundled update")
    func liveCatalogLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cacheURL = root.appendingPathComponent("model-pricing-cache.json")
        let bundled = try ModelPricing(snapshot: Data("""
        {"commit":"c1","fetched":"2026-10-08","providers":{
          "anthropic":{"claude-opus-5-5":{"input":4,"output":20},"claude-sonnet-5-5":{"input":2,"output":10},"claude-haiku-5-5":{"input":0.1,"output":0.5},"claude-fable-5-1":{"input":10,"output":50}},
          "openai":{"gpt-5.1":{"input":1.25,"output":10},"gpt-5.4":{"input":2.5,"output":15},"gpt-5.5":{"input":5,"output":30},"gpt-6-sol":{"input":2,"output":10}}
        }}
        """.utf8))
        let truncatedPayload = Data("""
        {
          "anthropic": {"models": {"claude-opus-5-6": {"cost": {"input": 4, "output": 20}}}},
          "openai": {"models": {"gpt-6.3-astra": {"cost": {"input": 8, "output": 40}}}}
        }
        """.utf8)
        let remotePayload = Data("""
        {
          "anthropic": {"models": {
            "claude-opus-5-6": {"cost": {"input": 4, "output": 20, "cache_read": 0.2, "cache_write": 5}},
            "claude-sonnet-5-6": {"cost": {"input": 2, "output": 10, "cache_read": 0.1, "cache_write": 2.5}}
          }},
          "openai": {"models": {
            "gpt-6.3-astra": {"cost": {"input": 8, "output": 40, "cache_read": 0.4, "cache_write": 10,
              "tiers": [{"tier": {"type": "context", "size": 272000}, "input": 16, "output": 60, "cache_read": 0.8, "cache_write": 20}]}},
            "gpt-6.2-sol": {"cost": {"input": 2, "output": 10, "cache_read": 0.1, "cache_write": 2.5}}
          }}
        }
        """.utf8)
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var storedRequests: [URLRequest] = []
            private var storedResponses: [BoundedUsageHTTP.ConditionalResponse]
            init(_ responses: [BoundedUsageHTTP.ConditionalResponse]) { storedResponses = responses }
            var requests: [URLRequest] { lock.withLock { storedRequests } }
            func next(_ request: URLRequest) -> BoundedUsageHTTP.ConditionalResponse {
                lock.withLock {
                    storedRequests.append(request)
                    return storedResponses.removeFirst()
                }
            }
        }
        let counter = Counter([
            .ok(data: truncatedPayload, etag: "\"bad\""),
            .ok(data: remotePayload, etag: "\"v1\""),
            .notModified(etag: "\"v1\""),
            .notModified(etag: "\"v1\""),
        ])
        let catalog = ModelPricingCatalog(bundled: bundled, cacheURL: cacheURL) { request in
            counter.next(request)
        }
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // Truncated 1-model payload is rejected against a 4-model baseline, preserving bundled rates
        #expect(await catalog.refreshIfNeeded(reason: .scheduled, now: t0) == false)
        #expect(catalog.current.rates(provider: "anthropic", model: "claude-opus-5-5")?.input == 4)
        // Cooldown blocks immediate retry
        #expect(await catalog.refreshIfNeeded(reason: .unpricedModel, unpricedModels: ["openai:gpt-6.3-astra"], now: t0.addingTimeInterval(60)) == false)
        #expect(counter.requests.count == 1)
        // After 15 min cooldown, valid payload merges over bundled rates and writes 0600 cache
        #expect(await catalog.refreshIfNeeded(reason: .unpricedModel, unpricedModels: ["openai:gpt-6.3-astra", "openai:gpt-unlisted"], now: t0.addingTimeInterval(900)) == true)
        #expect(catalog.current.rates(provider: "openai", model: "gpt-6.3-astra")?.contextTiers.first?.threshold == 272_000)
        #expect(catalog.current.rates(provider: "anthropic", model: "claude-opus-5-5")?.input == 4)
        let attrs = try FileManager.default.attributesOfItem(atPath: cacheURL.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        // Repeating the same already-checked unpriced model does not poll every 15 minutes
        #expect(await catalog.refreshIfNeeded(reason: .unpricedModel, unpricedModels: ["openai:gpt-unlisted"], now: t0.addingTimeInterval(2_400)) == false)
        #expect(counter.requests.count == 2)
        // A newly observed unpriced model triggers one check after the 15-minute cooldown
        #expect(await catalog.refreshIfNeeded(reason: .unpricedModel, unpricedModels: ["openai:gpt-brand-new"], now: t0.addingTimeInterval(2_400)) == false)
        #expect(counter.requests.count == 3)
        #expect(counter.requests.last?.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
        // After 24h TTL, conditional GET sends If-None-Match and 304 preserves rates without reporting change
        #expect(await catalog.refreshIfNeeded(reason: .scheduled, now: t0.addingTimeInterval(2_400 + 24 * 3600)) == false)
        #expect(counter.requests.count == 4)
        // Reopening with the same bundled commit loads the disk cache and honors its checkedAt cooldown
        let reopened = ModelPricingCatalog(bundled: bundled, cacheURL: cacheURL) { request in
            counter.next(request)
        }
        #expect(reopened.current.rates(provider: "anthropic", model: "claude-opus-5-6")?.input == 4)
        #expect(await reopened.refreshIfNeeded(reason: .unpricedModel, unpricedModels: ["openai:gpt-another"], now: t0.addingTimeInterval(2_400 + 24 * 3600 + 60)) == false)
        #expect(counter.requests.count == 4)
        // Shipping a newer bundled commit supersedes the older disk cache
        let newerBundled = try ModelPricing(snapshot: Data(#"{"commit":"c2","fetched":"2026-12-30","providers":{"anthropic":{"claude-opus-5-7":{"input":3,"output":15}},"openai":{"gpt-6.4":{"input":6,"output":30}}}}"#.utf8))
        let upgraded = ModelPricingCatalog(bundled: newerBundled, cacheURL: cacheURL, fetcher: nil)
        #expect(upgraded.current.rates(provider: "anthropic", model: "claude-opus-5-7")?.input == 3)
        #expect(upgraded.current.rates(provider: "anthropic", model: "claude-opus-5-6") == nil)
        #expect(!ModelPricing.isRealModel("<synthetic>"))
        #expect(ModelPricing.isRealModel("claude-opus-5-6"))
    }

    @Test("A valid empty snapshot is available but malformed JSON or schema is unavailable", arguments: [
        #"{"providers":{}}"#, "{invalid", #"{"providers":[]}"#, #"{"wrong":{}}"#,
    ])
    func snapshotAvailability(_ snapshot: String) throws {
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).bundle")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        try Data(snapshot.utf8).write(to: bundle.appendingPathComponent("model-pricing.json"))
        #expect(ModelPricing.load(bundle: bundle).isAvailable == (snapshot == #"{"providers":{}}"#))
    }
}
