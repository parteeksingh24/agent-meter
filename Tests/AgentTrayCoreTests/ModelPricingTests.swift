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
            "gpt-image-1": {"input": 5},
            "gpt-5.1": {"input": 1.25, "output": 10, "cache_read": 0.125}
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
        #expect(pricing.rates(provider: "openai", model: "GPT-5.1-Codex-Max")?.output == 10)
        #expect(pricing.rates(provider: "openai", model: "gpt-5.2-codex") == nil)
    }

    @Test("Each category bills at its own rate, in USD per million tokens")
    func costArithmetic() throws {
        let tokens = try #require(TokenBreakdown(input: 1_000_000, output: 500_000, cacheRead: 2_000_000, cacheWrite: 100_000))
        let rates = try #require(pricing.rates(provider: "anthropic", model: "claude-sonnet-4-5"))
        // 3 + 7.5 + 0.6 + 0.375
        #expect(rates.cost(tokens) == Decimal(string: "11.475"))
    }

    @Test("A cache rate the source omits bills at the input rate, never free")
    func missingCacheRate() throws {
        let tokens = try #require(TokenBreakdown(input: 0, output: 0, cacheRead: 1_000_000, cacheWrite: 1_000_000))
        let rates = try #require(pricing.rates(provider: "openai", model: "gpt-5"))
        // 0.125 for reads, then 1.25 for writes at the input rate
        #expect(rates.cost(tokens) == Decimal(string: "1.375"))
    }

    @Test("A 1-hour cache write bills at twice the input rate, a 5-minute one at the listed write rate")
    func hourCacheWrite() throws {
        let tokens = try #require(TokenBreakdown(input: 0, output: 0, cacheWrite: 1_000_000, cacheWriteHour: 1_000_000))
        let rates = try #require(pricing.rates(provider: "anthropic", model: "claude-sonnet-4-5"))
        // 3.75 for the 5-minute write, then 6 for the 1-hour write
        #expect(rates.cost(tokens) == Decimal(string: "9.75"))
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
        #expect(loaded.rates(provider: "openai", model: "gpt-5-codex") != nil)
        #expect(!ModelPricing.load(bundle: nil).isAvailable)
        #expect(ModelPricing.load(bundle: nil).rates(provider: "anthropic", model: "claude-opus-5-5") == nil)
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
