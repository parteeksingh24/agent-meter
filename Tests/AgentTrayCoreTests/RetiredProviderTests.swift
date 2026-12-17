import Foundation
import GRDB
import Testing
@testable import AgentTrayCore

/// Cursor, Devin, Azure, and OpenCode were removed after their rows reached people's databases. Those rows stay on disk
/// as history, and the app must open around them
@Suite("Retired provider rows")
struct RetiredProviderTests {
    private let epoch = Date(timeIntervalSince1970: 1_790_000_000)

    @Test("A database holding Cursor and Azure rows opens, reads, and keeps collecting")
    func databaseWithRetiredRowsStillWorks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("usage.sqlite")
        let codex = ProviderConnection(id: "codex-account", provider: .codex, title: "Codex")
        let scope = UsageScope(id: "codex-scope", kind: .account, label: "Account")
        let key = MetricKey(provider: .codex, scopeID: scope.id, metric: "allowance.weekly")
        func weekly(_ percent: Double, at time: Date) throws -> MetricReading {
            MetricReading(key: key, label: "Weekly", value: .allowance(try Allowance(usedPercent: percent, windowMinutes: 10_080)), observedAt: time)
        }

        do {
            let database = try UsageDatabase(url: url)
            let binding = try await database.setActiveBinding(connection: codex, scopes: [scope])
            let attempt = try await database.beginAttempt(binding: binding, sourceID: "codex.account-usage.v1", now: epoch)
            try await database.apply(attempt, updates: [.reported(try weekly(20, at: epoch))], receivedAt: epoch)
        }
        try insertRetiredRows(at: url)

        let reopened = try UsageDatabase(url: url)
        let snapshots = try await reopened.snapshots()
        #expect(snapshots.map(\.connection.provider) == [.codex])
        #expect(snapshots.first?.metrics.first?.lastGood?.value == .allowance(try Allowance(usedPercent: 20, windowMinutes: 10_080)))

        let binding = try #require(try await reopened.activeBinding(connectionID: codex.id))
        let later = epoch.addingTimeInterval(300)
        let attempt = try await reopened.beginAttempt(binding: binding, sourceID: "codex.account-usage.v1", now: later)
        try await reopened.apply(attempt, updates: [.reported(try weekly(25, at: later))], receivedAt: later)
        #expect(try await reopened.snapshots().first?.metrics.first?.lastGood?.observedAt == later)
        #expect(await reopened.storageFailed == false)

        // History is kept, not migrated away
        let raw = try DatabaseQueue(path: url.path)
        let retained = try await raw.read { db in
            try String.fetchAll(db, sql: "SELECT provider FROM metric WHERE provider NOT IN ('claude', 'codex', 'grok') ORDER BY provider")
        }
        #expect(retained == ["azure", "cursor"])
    }

    @Test("Grok's retired billing source reads as absent, beside the local history Grok still collects")
    func retiredGrokBillingIsHidden() async throws {
        let database = try UsageDatabase()
        let billing = ProviderConnection(id: "grok-default", provider: .grok, title: "Grok")
        let local = ProviderConnection(id: "grok-local", provider: .grok, title: "Grok activity", subtitle: "This machine")
        let account = UsageScope(id: "grok-account", kind: .account, label: "Grok account")
        let machine = UsageScope(id: "grok-machine", kind: .machine, label: "This machine")
        let quota = MetricReading(key: MetricKey(provider: .grok, scopeID: account.id, metric: "subscription"), label: "Account allowance",
                                  value: .allowance(try Allowance(usedPercent: 72, windowMinutes: 10_080)), observedAt: epoch)
        let billingBinding = try await database.setActiveBinding(connection: billing, scopes: [account], sourceID: "grok.billing.v1", replacing: nil)
        let billingAttempt = try await database.beginAttempt(binding: billingBinding, sourceID: "grok.billing.v1", now: epoch)
        try await database.apply(billingAttempt, updates: [.reported(quota)], receivedAt: epoch)
        let localBinding = try await database.setActiveBinding(connection: local, scopes: [machine], sourceID: "grok.local.v1", replacing: nil)
        let localAttempt = try await database.beginAttempt(binding: localBinding, sourceID: "grok.local.v1", now: epoch)
        try await database.apply(localAttempt, updates: [], receivedAt: epoch)

        let snapshots = try await database.snapshots()
        #expect(snapshots.map(\.connection.id) == ["grok-local"])
        #expect(snapshots.flatMap(\.metrics).isEmpty)
    }

    /// Rows shaped as the removed sources wrote them: a Cursor account binding with its source and owner, an Azure
    /// resource binding, their current metrics, observations, and an Azure daily cost series
    private func insertRetiredRows(at url: URL) throws {
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            for (provider, connection, scope, source, metric, value) in [
                ("cursor", "cursor-account", "cursor-scope", "cursor.usage.v1", "allowance.included",
                 #"{"allowance":{"_0":{"usedPercent":125,"windowMinutes":43200}}}"#),
                ("azure", "azure-resource", "azure-scope", "azure.cost.v1", "actualCost",
                 #"{"money":{"_0":{"amount":31.4,"currency":"USD"},"role":"actualSpend"}}"#)
            ] {
                let binding = """
                    {"connection":{"id":"\(connection)","provider":"\(provider)","title":"\(provider)"},\
                    "generation":"\(UUID().uuidString)","scopes":[{"id":"\(scope)","kind":"account","label":"Account"}]}
                    """
                try db.execute(sql: "INSERT INTO binding VALUES (?, ?)", arguments: [connection, Data(binding.utf8)])
                try db.execute(sql: "INSERT INTO binding_source VALUES (?, ?)", arguments: [connection, source])
                try db.execute(sql: "INSERT INTO owner VALUES (?, ?, ?, ?)", arguments: [provider, scope, source, connection])
                let metricKey = #"{"metric":"\#(metric)","provider":"\#(provider)","scopeID":"\#(scope)"}"#
                let reading = #"{"key":\#(metricKey),"label":"\#(metric)","observedAt":0,"value":\#(value)}"#
                let state = #"{"attemptedAt":0,"key":\#(metricKey),"lastGood":\#(reading),"outcome":{"reported":{}},"sourceID":"\#(source)"}"#
                try db.execute(sql: "INSERT INTO metric VALUES (?, ?, ?, ?, ?, ?)",
                               arguments: [metricKey, provider, scope, source, 1, Data(state.utf8)])
                try db.execute(sql: "INSERT INTO observation VALUES (?, ?, ?, ?)",
                               arguments: [metricKey, 1, epoch.timeIntervalSince1970, Data(reading.utf8)])
                try db.execute(sql: "INSERT INTO source VALUES (?, ?, ?, ?, ?)",
                               arguments: [connection, source, UUID().uuidString, 1, Data(#"{"attemptedAt":0,"sourceID":"\#(source)"}"#.utf8)])
            }
            let series = #"{"dataset":"azure-cost","metric":{"actualCost":{"currency":"USD"}},"provider":"azure","scopeID":"azure-scope","timeZoneID":"UTC"}"#
            try db.execute(sql: "INSERT INTO series VALUES (?, ?, ?, ?, ?)",
                           arguments: [series, "azure", "azure-scope", "azure.cost.v1", Data("{}".utf8)])
            try db.execute(sql: "INSERT INTO daily VALUES (?, ?, ?, ?, ?)",
                           arguments: [series, epoch.timeIntervalSince1970, 1, 1, Data("{}".utf8)])
        }
    }
}
