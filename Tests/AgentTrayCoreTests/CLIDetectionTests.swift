import Foundation
import Testing
@testable import AgentTrayCore

/// Finding a CLI the way a GUI app must: launchd's PATH, the installers' folders, nvm, then the login shell's PATH
/// The fixture names no real CLI, so a copy installed on the test machine never answers for it
@Suite("CLI detection")
struct CLIDetectionTests {
    private func tempHome() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func script(_ url: URL, _ body: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    @Test("Volta, bun, and an older ~/.claude/local install are found though launchd's PATH has none of them",
          arguments: [".volta/bin", ".bun/bin", ".claude/local"])
    func installFolders(_ folder: String) throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let claude = home.appendingPathComponent(folder).appendingPathComponent("agent-tray-fixture-cli")
        try script(claude, "exit 0")
        let found = try CLIUsageSupport.executable("agent-tray-fixture-cli", explicit: nil, environment: ["HOME": home.path, "PATH": "/nonexistent"])
        #expect(found == claude)
    }

    @Test("An npm install under nvm is found for every CLI, newest Node first, not only for Codex")
    func nvmForEveryCLI() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let old = home.appendingPathComponent(".nvm/versions/node/v20.11.0/bin/agent-tray-fixture-cli")
        let new = home.appendingPathComponent(".nvm/versions/node/v24.18.0/bin/agent-tray-fixture-cli")
        try script(old, "exit 0")
        try script(new, "exit 0")
        let found = try CLIUsageSupport.executable("agent-tray-fixture-cli", explicit: nil, environment: ["HOME": home.path, "PATH": "/nonexistent"])
        #expect(found.standardizedFileURL.path == new.standardizedFileURL.path)
    }

    @Test("The login shell's PATH is read from between markers, whatever its startup files print around it")
    func readsShellPath() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let shell = home.appendingPathComponent("fake-shell")
        try script(shell, "echo 'Welcome back'; printf '__AGENT_TRAY_PATH__/custom/bin:/other/bin__AGENT_TRAY_PATH__'; echo 'bye'")
        #expect(LoginShellPath.probe(shell: shell, environment: [:], timeout: 5) == "/custom/bin:/other/bin")
    }

    @Test("The login shell and its startup files get only the environment a CLI gets, never a credential the app inherited")
    func shellCarriesNoCredentials() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let shell = home.appendingPathComponent("fake-shell")
        try script(shell, "printf '__AGENT_TRAY_PATH__%s|%s|%s__AGENT_TRAY_PATH__' \"${XAI_API_KEY-unset}\" \"${CLAUDE_CODE_OAUTH_TOKEN-unset}\" \"$LANG\"")
        let environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "LANG": "en_GB.UTF-8",
                           "XAI_API_KEY": "from-the-shell", "CLAUDE_CODE_OAUTH_TOKEN": "from-the-shell"]
        #expect(LoginShellPath.probe(shell: shell, environment: environment, timeout: 5) == "unset|unset|en_GB.UTF-8")
    }

    @Test("The login shell gets the app's ZDOTDIR, so zsh reads the startup files that set PATH")
    func shellKeepsZdotdir() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let shell = home.appendingPathComponent("fake-shell")
        try script(shell, "printf '__AGENT_TRAY_PATH__%s__AGENT_TRAY_PATH__' \"${ZDOTDIR-unset}\"")
        let zdotdir = home.appendingPathComponent("zsh").path
        #expect(LoginShellPath.probe(shell: shell, environment: ["HOME": home.path, "ZDOTDIR": zdotdir], timeout: 5) == zdotdir)
        #expect(LoginShellPath.probe(shell: shell, environment: ["HOME": home.path], timeout: 5) == "unset")
    }

    @Test("A login shell that hangs is abandoned at the timeout, so a read never waits on a slow startup file")
    func shellTimeout() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let shell = home.appendingPathComponent("slow-shell")
        try script(shell, "sleep 10")
        let started = Date()
        #expect(LoginShellPath.probe(shell: shell, environment: [:], timeout: 0.3) == nil)
        #expect(Date().timeIntervalSince(started) < 3)
    }

    @Test("Without a login shell in the environment, nothing is run and the CLI is not found")
    func noShellNoProbe() {
        #expect(LoginShellPath().path(environment: ["PATH": "/nonexistent"]) == nil)
        #expect(throws: SourceFailure.notInstalled) {
            try CLIUsageSupport.executable("agent-tray-missing-cli", explicit: nil, environment: ["HOME": "/nonexistent", "PATH": "/nonexistent"])
        }
    }
}
