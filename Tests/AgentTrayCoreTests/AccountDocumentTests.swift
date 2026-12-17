import Foundation
import Testing
@testable import AgentTrayCore

private struct DocumentFixture {
    let root: URL
    let work: AccountHome
    let selected: AccountID
    var directory: URL { root.appendingPathComponent("support") }
    var accounts: URL { directory.appendingPathComponent("accounts.json") }
    var codex: URL { directory.appendingPathComponent("codex-instances.json") }
    var workID: AccountID { AccountID(provider: .codex, home: work) }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        work = try AccountHome(url: root.appendingPathComponent(".codex-2"))
        selected = AccountID(provider: .codex, home: try AccountHome(url: root.appendingPathComponent(".codex")))
        for folder in [root.appendingPathComponent(".codex"), work.url, directory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func catalog() throws -> AccountCatalog {
        try AccountCatalog(sampler: UsageSampler(database: try UsageDatabase(), sources: []), preferencesURL: accounts,
                           environment: ["HOME": root.path], executable: URL(fileURLWithPath: "/usr/bin/true"), timeZoneID: "UTC", providers: [.codex])
    }

    /// The Codex file an earlier build wrote: a second home named Work, listed first, with the main home hidden
    func writeEarlierCodexFile() throws -> Data {
        let data = Data("""
        {"instances":{"\(selected.rawValue)":{"enabled":false},"\(workID.rawValue)":{"displayName":"Work","enabled":true}},
         "knownProfiles":[],"order":["\(workID.rawValue)","\(selected.rawValue)"],"registrations":["\(work.url.path)"],"version":1}
        """.utf8)
        try data.write(to: codex)
        return data
    }
}

@Suite("Account document")
struct AccountDocumentTests {
    @Test("The first launch fills accounts.json from the Codex file, and later changes never touch that file")
    func seedsFromCodexFile() async throws {
        let fixture = try DocumentFixture(); defer { fixture.remove() }
        let earlier = try fixture.writeEarlierCodexFile()
        let catalog = try fixture.catalog()
        try await catalog.start()
        let rows = await catalog.codex(in: [])
        #expect(rows.map(\.id) == [fixture.workID, fixture.selected])
        #expect(rows.map(\.displayName) == ["Work", "Codex"])
        #expect(rows.map(\.enabled) == [true, false])
        #expect(FileManager.default.fileExists(atPath: fixture.accounts.path))
        #expect(try AccountDocument.read(fixture.accounts)[.codex].registrations == [fixture.work])

        try await catalog.setDisplayName("Client", for: fixture.workID)
        try await catalog.setEnabled(true, for: fixture.selected)
        #expect(try Data(contentsOf: fixture.codex) == earlier)
        #expect(try AccountDocument.read(fixture.accounts)[.codex].instances[fixture.workID.rawValue]?.displayName == "Client")
    }

    @Test("Once accounts.json exists, an edit to the Codex file, such as from an earlier build, is not read")
    func readsOnlyAccountsAfterSeeding() async throws {
        let fixture = try DocumentFixture(); defer { fixture.remove() }
        _ = try fixture.writeEarlierCodexFile()
        try await fixture.catalog().start()
        try Data(#"{"instances":{},"knownProfiles":[],"order":[],"registrations":[],"version":1}"#.utf8).write(to: fixture.codex)
        let reopened = try fixture.catalog()
        try await reopened.start()
        #expect(await reopened.codex(in: []).map(\.displayName) == ["Work", "Codex"])
    }

    @Test("Without either file, the catalog starts empty and writes accounts.json at its first change")
    func startsEmpty() async throws {
        let fixture = try DocumentFixture(); defer { fixture.remove() }
        let catalog = try fixture.catalog()
        try await catalog.start()
        #expect(await catalog.codex(in: []).map(\.id) == [fixture.selected])
        #expect(!FileManager.default.fileExists(atPath: fixture.accounts.path))
        try await catalog.setDisplayName("Personal", for: fixture.selected)
        #expect(try AccountDocument.read(fixture.accounts)[.codex].instances[fixture.selected.rawValue]?.displayName == "Personal")
        #expect(!FileManager.default.fileExists(atPath: fixture.codex.path))
    }

    @Test("An unreadable Codex file stops the catalog without writing accounts.json",
          arguments: [#"{broken"#, #"{"version":2}"#])
    func unreadableCodexFile(_ contents: String) throws {
        let fixture = try DocumentFixture(); defer { fixture.remove() }
        try Data(contents.utf8).write(to: fixture.codex)
        #expect(throws: (any Error).self) { try fixture.catalog() }
        #expect(!FileManager.default.fileExists(atPath: fixture.accounts.path))
        #expect(try Data(contentsOf: fixture.codex) == Data(contents.utf8))
    }

    @Test("A tool this build doesn't list keeps its section when the document is written")
    func keepsUnknownTools() async throws {
        let fixture = try DocumentFixture(); defer { fixture.remove() }
        let later = AccountDocument.ProviderSection(registrations: [try AccountHome(path: "/later/tool")])
        try AccountDocument(providers: ["later-tool": later]).write(fixture.accounts)
        let catalog = try fixture.catalog()
        try await catalog.start()
        try await catalog.setDisplayName("Personal", for: fixture.selected)
        #expect(try AccountDocument.read(fixture.accounts).providers["later-tool"] == later)
    }

    @Test("Writing accounts.json publishes a 0600 file atomically without altering an existing parent directory")
    func writesPrivateAtomicFile() throws {
        let fixture = try DocumentFixture(); defer { fixture.remove() }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.directory.path)
        try AccountDocument().write(fixture.accounts)
        let fileMode = (try FileManager.default.attributesOfItem(atPath: fixture.accounts.path)[.posixPermissions] as? NSNumber)?.intValue
        let dirMode = (try FileManager.default.attributesOfItem(atPath: fixture.directory.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(fileMode == 0o600)
        #expect(dirMode == 0o755)
        let contents = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
        #expect(contents == ["accounts.json"])
    }
}
