import Foundation
import Testing
@testable import AgentTray
@testable import AgentTrayCore

/// A temporary `HOME` with a fixture `codex` whose app-server answers for whatever `CODEX_HOME` it runs in. Its login
/// is the Perl the test passes, with `login()` writing the file login a browser sign-in would and `$home` the home
struct EmptyCodexHome {
    let root: URL
    let home: URL
    let executable: URL
    let preferences: URL

    static let signsIn = "login(); exit 0;"
    /// Writes the login log a real attempt leaves, then waits for the browser until stopped
    static let waits = "mkdir \"$home/log\"; open my $log, '>', \"$home/log/codex-login.log\" or die; close $log; sleep 600; exit 0;"
    /// Does what `waits` does, printing first what Codex prints to stderr while its login server waits
    static let printsPageThenWaits = #"""
        mkdir "$home/log"; open my $log, '>', "$home/log/codex-login.log" or die; close $log;
        print STDERR "Starting local login server on http://localhost:1455.\nIf your browser did not open, navigate to this URL to authenticate:\n\nhttps://auth.openai.com/oauth/authorize?response_type=code&client_id=fixture\n\nOn a remote or headless machine? Use `codex login --device-auth` instead.\n";
        sleep 600; exit 0;
        """#
    static let signsInThenWaits = "login(); sleep 600; exit 0;"
    static let fails = "exit 1;"

    init(executable installed: URL? = nil, login: String = signsIn) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        home = root.appendingPathComponent("empty")
        preferences = root.appendingPathComponent("instances.json")
        executable = installed ?? root.appendingPathComponent("codex-fixture")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let defaultID = AccountID(provider: .codex, home: try AccountHome(url: root.appendingPathComponent(".codex")))
        try AccountDocument(providers: ["codex": .init(instances: [defaultID.rawValue: .init(enabled: false)])]).write(preferences)
        if installed == nil {
            let script = #"""
            #!/usr/bin/perl
            use strict; use warnings; use JSON::PP; use MIME::Base64;
            $| = 1;
            my $home = $ENV{CODEX_HOME} // "$ENV{HOME}/.codex";
            sub login {
                my $claims = {email => 'fixture@example.invalid', 'https://api.openai.com/auth' => {
                    chatgpt_account_id => 'workspace', chatgpt_user_id => 'user'}};
                my $token = 'fixture.' . encode_base64(encode_json($claims), '') . '.fixture';
                open my $auth, '>', "$home/auth.json" or die;
                print $auth encode_json({auth_mode => 'chatgpt', tokens => {
                    account_id => 'workspace', id_token => $token, access_token => $token}});
                close $auth;
                open my $target, '>', "$home/login-target" or die;
                print $target $home;
                close $target;
            }
            if ($ARGV[0] eq "login") { \#(login) }
            die 'unexpected command' unless $ARGV[0] eq 'app-server';
            while (my $line = <STDIN>) {
                my $request = decode_json($line);
                my $method = $request->{method};
                next if $method eq 'initialized';
                my $result;
                if ($method eq 'initialize') { $result = {codexHome => $home}; }
                elsif ($method eq 'config/read') {
                    $result = {config => {model_provider => undef, profile => undef,
                        cli_auth_credentials_store => 'file', chatgpt_base_url => 'https://chatgpt.com/backend-api/'},
                        origins => {}, layers => [
                            {name => {type => 'user', file => "$home/config.toml", profile => undef}, version => '1', config => {}},
                            {name => {type => 'system', file => '/etc/codex/config.toml'}, version => '1', config => {}}]};
                }
                elsif ($method eq 'account/read') {
                    $result = {account => {type => 'chatgpt', email => 'fixture@example.invalid', planType => 'plus'}};
                }
                elsif ($method eq 'account/rateLimits/read') {
                    $result = {rateLimits => {primary => {usedPercent => 25, windowDurationMins => 10080}, credits => undef}};
                }
                elsif ($method eq 'account/usage/read') { $result = {dailyUsageBuckets => []}; }
                else { die 'unexpected method'; }
                print encode_json({id => $request->{id}, result => $result}), "\n";
            }
            """#
            try Data(script.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    @MainActor func store(openURL: @escaping @MainActor (URL) -> Void = { _ in }) throws -> UsageStore {
        let environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        return UsageStore(database: try UsageDatabase(), sources: ProviderSources.codex(executable: executable, environment: environment),
                          accountPreferences: preferences, accountEnvironment: environment, accountExecutable: executable, accountProviders: [.codex], openURL: openURL)
    }

    @MainActor func register(in store: UsageStore) async throws -> RowID {
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("auth.json").path))
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("config.toml").path))
        store.startOffline()
        for _ in 0..<250 where store.accounts[.codex] == nil { try await Task.sleep(for: .milliseconds(20)) }
        _ = try #require(store.accounts[.codex])
        store.addHome(home, for: .codex)
        let row = RowID.account(.codex, AccountID(provider: .codex, home: try AccountHome(url: home)))
        // The default home already lists two sources, so wait for this home's own first read
        for _ in 0..<500 {
            let kind = ProviderModel.build(row, store: store).account?.instance.kind
            if !store.refreshing, let kind, kind != .unresolved(.notCollected) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        return row
    }
}

@Suite("Empty Codex home")
@MainActor
struct CodexEmptyHomeTests {
    @Test("A newly registered empty home shows Signed out and signs in through its own production source")
    func emptyHomeSignsIn() async throws {
        let fixture = try EmptyCodexHome(); defer { fixture.remove() }
        let store = try fixture.store()
        let row = try await fixture.register(in: store)
        let before = ProviderModel.build(row, store: store)
        #expect(before.phase == .failed(.signedOut))
        #expect(before.failure?.status == "Signed out")
        #expect(before.limitsRecovery == .signedOut)
        #expect(before.account?.instance.kind == .quota(.signedOut))
        #expect(store.canSignIn(row))
        #expect(before.series == [])

        store.signIn(row)
        // The fixture CLI and the read after it have taken over 5 seconds under the full parallel run
        for _ in 0..<1500 where store.signIns[row] != nil { try await Task.sleep(for: .milliseconds(20)) }
        await store.sampler.stop()
        let after = ProviderModel.build(row, store: store)
        #expect(try String(contentsOf: fixture.home.appendingPathComponent("login-target"), encoding: .utf8) == fixture.home.path)
        #expect(after.phase == .ready)
        #expect(after.failure == nil)
        #expect(after.allowances.map(\.percentLeft) == [75])
        #expect(after.account?.plan?.code == "plus")
    }

    @Test("The installed Codex reports an empty home as signed out through catalog and row construction",
          .enabled(if: ProcessInfo.processInfo.environment["AGENT_TRAY_EMPTY_HOME_CODEX"] != nil))
    func installedCodexEmptyHome() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AGENT_TRAY_EMPTY_HOME_CODEX"])
        let fixture = try EmptyCodexHome(executable: URL(fileURLWithPath: path)); defer { fixture.remove() }
        let source = CodexUsageSource(executable: fixture.executable, environment: ["HOME": fixture.root.path, "CODEX_HOME": fixture.home.path])
        do {
            _ = try await source.resolveIdentity()
            Issue.record("An empty home unexpectedly resolved an account")
        } catch {
            print("EMPTY HOME SOURCE ERROR: \(String(reflecting: error))")
            #expect(error as? SourceFailure == .signedOut)
        }
        let store = try fixture.store()
        let row = try await fixture.register(in: store)
        await store.sampler.stop()
        let model = ProviderModel.build(row, store: store)
        #expect(model.phase == .failed(.signedOut))
        #expect(model.failure?.status == "Signed out")
        #expect(model.account?.instance.kind == .quota(.signedOut))
        #expect(store.canSignIn(row))
    }
}
