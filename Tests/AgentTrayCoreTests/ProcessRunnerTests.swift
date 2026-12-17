import AgentTrayCore
import Darwin
import Foundation
import Testing

@Suite("Process runner")
struct ProcessRunnerTests {
    private let perl = URL(fileURLWithPath: "/usr/bin/perl")
    private let bash = URL(fileURLWithPath: "/bin/bash")
    private let environment = ["LC_ALL": "C", "LANG": "C"]

    @Test("Drains both output streams while writing input larger than pipe capacity")
    func concurrentInputAndOutput() async throws {
        let byteCount = 512 * 1_024
        let script = #"""
        binmode STDIN; binmode STDOUT; binmode STDERR;
        print STDOUT 'O' x 524288;
        print STDERR 'E' x 524288;
        my $input = do { local $/; <STDIN> };
        die 'input mismatch' unless $input eq ('I' x 524288);
        print STDOUT "\ninput=524288\n";
        """#
        let result = try await ProcessRunner.run(
            executable: perl, arguments: ["-e", script],
            standardInput: Data(repeating: 73, count: byteCount),
            environment: environment, inputCloseDelay: 0.05, timeout: 5
        )
        var expectedOutput = Data(repeating: 79, count: byteCount)
        expectedOutput.append(Data("\ninput=524288\n".utf8))
        #expect(result.standardOutput == expectedOutput)
        #expect(result.standardError == Data(repeating: 69, count: byteCount))
        #expect(result.exitCode == 0)
        #expect(!result.timedOut)
    }

    @Test("Kills and reaps a SIGTERM-resistant child at the deadline")
    func resistantTimeout() async throws {
        let start = ContinuousClock.now
        let result = try await ProcessRunner.run(
            executable: perl,
            arguments: ["-e", #"$SIG{TERM} = 'IGNORE'; $| = 1; print "$$\n"; while (1) { select undef, undef, undef, 0.1; }"#],
            standardInput: Data(repeating: 65, count: 1_024 * 1_024),
            environment: environment, timeout: 0.4
        )
        let pid = try #require(Int32(String(decoding: result.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(result.timedOut)
        #expect(result.exitCode == SIGKILL)
        #expect(ContinuousClock.now - start < .seconds(5))
        expectExited(pid)
    }

    @Test("Cancellation reaps the direct child even after both output streams close")
    func cancellationAfterEOF() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appendingPathComponent("child.pid")
        let script = #"""
        $SIG{TERM} = 'IGNORE';
        close STDOUT; close STDERR;
        open my $file, '>', $ARGV[0] or die;
        print $file "$$"; close $file;
        while (1) { select undef, undef, undef, 0.1; }
        """#
        let task = Task {
            try await ProcessRunner.run(
                executable: perl, arguments: ["-e", script, pidFile.path],
                environment: environment, timeout: 10
            )
        }
        defer { task.cancel() }
        let pid = try await waitForPID(at: pidFile)
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(5))
        expectExited(pid)
    }

    @Test("A task cancelled before invocation does not launch its child")
    func alreadyCancelled() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("launched")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ProcessRunner.run(
                executable: perl,
                arguments: ["-e", #"open my $f, '>', $ARGV[0] or die; print $f 'launched';"#, marker.path],
                environment: environment
            )
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("Returns when the direct child exits despite inherited output descriptors")
    func inheritedDescriptors() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let descendantFile = directory.appendingPathComponent("descendant.pid")
        let script = #"""
        $| = 1;
        my $child = fork(); die unless defined $child;
        if ($child == 0) { sleep 10; exit 0; }
        open my $file, '>', $ARGV[0] or die;
        print $file $child; close $file;
        print STDOUT "done\n";
        print STDERR "diagnostic\n";
        exit 0;
        """#
        let start = ContinuousClock.now
        let result = try await ProcessRunner.run(
            executable: perl, arguments: ["-e", script, descendantFile.path],
            environment: environment, timeout: 3
        )
        let pid = try #require(Int32(String(contentsOf: descendantFile, encoding: .utf8)))
        defer { _ = Darwin.kill(pid, SIGKILL) }
        #expect(result.standardOutput == Data("done\n".utf8))
        #expect(result.standardError == Data("diagnostic\n".utf8))
        #expect(result.exitCode == 0)
        #expect(!result.timedOut)
        // Bounded by the 10 s descendant, not a fast machine: the updater runs tests at background priority
        #expect(ContinuousClock.now - start < .seconds(3))
        #expect(Darwin.kill(pid, 0) == 0)
    }

    @Test("Rejects excessive output with a bounded error", arguments: [ProcessRunnerError.Stream.standardOutput, .standardError])
    func outputLimit(stream: ProcessRunnerError.Stream) async throws {
        let target = stream == .standardOutput ? "STDOUT" : "STDERR"
        let script = "$SIG{TERM} = 'IGNORE'; print \(target) 'private-data' x 100000; sleep 10;"
        let start = ContinuousClock.now
        do {
            _ = try await ProcessRunner.run(
                executable: perl, arguments: ["-e", script],
                environment: environment, timeout: 10, outputLimitBytes: 32 * 1_024
            )
            Issue.record("Expected output overflow")
        } catch let error as ProcessRunnerError {
            #expect(error == .outputLimitExceeded(stream: stream, limit: 32 * 1_024))
            #expect(!error.localizedDescription.contains("private-data"))
        }
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test("A child closing stdin does not signal SIGPIPE in the parent")
    func closedInput() async throws {
        let result = try await ProcessRunner.run(
            executable: perl, arguments: ["-e", #"close STDIN; print 'closed'; select undef, undef, undef, 0.1;"#],
            standardInput: Data(repeating: 65, count: 1_024 * 1_024),
            environment: environment, timeout: 2
        )
        #expect(result.exitCode == 0)
        #expect(result.standardOutput == Data("closed".utf8))
        #expect(!result.timedOut)
    }

    @Test("Exchanges matched JSON lines sequentially and finishes without waiting for EOF")
    func sequentialExchange() async throws {
        let script = #"""
        $| = 1; $SIG{TERM} = 'IGNORE';
        my $initialize = <STDIN>; die unless $initialize =~ /"id":1/;
        print "{\"id\":99,\"result\":\"unrelated\"}\n";
        print "{\"id\":";
        select undef, undef, undef, 0.02;
        print "1,\"result\":\"initialized\"}\n";
        my $notification = <STDIN>; die unless $notification =~ /initialized/;
        my $quota = <STDIN>; die unless $quota =~ /"id":2/;
        print "{\"id\":2,\"result\":\"quota\"}\n";
        my $history = <STDIN>; die unless $history =~ /"id":3/;
        print "{\"id\":3,\"result\":\"history\"}\n";
        while (1) { select undef, undef, undef, 0.1; }
        """#
        let start = ContinuousClock.now
        let result = try await ProcessRunner.exchange(
            executable: perl, arguments: ["-e", script],
            initialInput: Data("{\"id\":1,\"method\":\"initialize\"}\n".utf8),
            environment: environment, timeout: 10
        ) { line in
            guard let reply = try? JSONDecoder().decode(Reply.self, from: line) else {
                return ProcessExchangeStep()
            }
            switch reply.id {
            case 1:
                return ProcessExchangeStep(input: [
                    Data("{\"method\":\"initialized\"}\n".utf8),
                    Data("{\"id\":2,\"method\":\"quota\"}\n".utf8)
                ])
            case 2:
                return ProcessExchangeStep(input: [Data("{\"id\":3,\"method\":\"history\"}\n".utf8)])
            case 3:
                return ProcessExchangeStep(finished: true)
            default:
                return ProcessExchangeStep()
            }
        }
        let replies = try result.standardOutput.split(separator: 10).map { try JSONDecoder().decode(Reply.self, from: Data($0)) }
        #expect(replies.map(\.id) == [99, 1, 2, 3])
        #expect(replies.map(\.result) == ["unrelated", "initialized", "quota", "history"])
        #expect(result.standardError.isEmpty)
        #expect(!result.timedOut)
        #expect(result.exitCode == SIGKILL)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test("Delivers stderr's complete lines to their own handler, split across writes, and keeps the raw bytes")
    func errorLines() async throws {
        let script = #"""
        $| = 1; select STDERR; $| = 1;
        print STDERR "first\nsec";
        select undef, undef, undef, 0.02;
        print STDERR "ond\n\npartial";
        print STDOUT "out\n";
        """#
        let lines = LineLog()
        let result = try await ProcessRunner.exchange(
            executable: perl, arguments: ["-e", script], environment: environment, timeout: 5,
            onErrorLine: { lines.append($0) }
        ) { _ in ProcessExchangeStep() }
        #expect(lines.strings == ["first", "second", ""])
        #expect(result.standardError == Data("first\nsecond\n\npartial".utf8))
        #expect(result.standardOutput == Data("out\n".utf8))
        #expect(result.exitCode == 0)
    }

    @Test("Reports launch failure without subprocess output")
    func launchFailure() async throws {
        await #expect(throws: ProcessRunnerError.self) {
            try await ProcessRunner.run(executable: URL(fileURLWithPath: "/nonexistent/agent-tray-test"), arguments: [], environment: environment)
        }
    }

    @Test("A finished exchange flushes its final writes before shutting down")
    func flushesFinalExchangeInput() async throws {
        let script = #"""
        $| = 1; $SIG{TERM} = 'IGNORE';
        print "ready\n";
        my $input = do { local $/; <STDIN> };
        open my $file, '>', $ARGV[0] or die;
        print $file length($input); close $file;
        """#
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let countFile = directory.appendingPathComponent("input.count")
        let byteCount = 512 * 1_024
        _ = try await ProcessRunner.exchange(
            executable: perl, arguments: ["-e", script, countFile.path],
            environment: environment, timeout: 3
        ) { line in
            if line == Data("ready".utf8) {
                return ProcessExchangeStep(input: [Data(repeating: 65, count: byteCount)], finished: true)
            }
            return ProcessExchangeStep()
        }
        #expect(try String(contentsOf: countFile, encoding: .utf8) == String(byteCount))
    }

    @Test("Bounds queued exchange writes")
    func exchangeInputLimit() async throws {
        do {
            _ = try await ProcessRunner.exchange(
                executable: perl, arguments: ["-e", #"$| = 1; print "ready\n"; sleep 10;"#],
                environment: environment, timeout: 3
            ) { _ in
                ProcessExchangeStep(input: [Data(repeating: 65, count: ProcessRunner.defaultOutputLimitBytes + 1)])
            }
            Issue.record("Expected input overflow")
        } catch let error as ProcessRunnerError {
            #expect(error == .inputLimitExceeded(limit: ProcessRunner.defaultOutputLimitBytes))
        }
    }

    @Test("Writes bytes sent to a running exchange's input exactly once")
    func lateInput() async throws {
        let mailbox = ProcessInput()
        let sender = Task {
            try await Task.sleep(for: .seconds(1))
            mailbox.send(Data("fixture-code#fixture-state\n".utf8))
        }
        let result = try await ProcessRunner.exchange(
            executable: bash,
            arguments: ["-c", #"read -r line; printf 'got:%s\n' "$line"; read -r -t 1 again; printf 'again:%s\n' "$again""#],
            environment: environment, timeout: 10, input: mailbox
        ) { _ in ProcessExchangeStep() }
        try await sender.value
        #expect(String(decoding: result.standardOutput, as: UTF8.self) == "got:fixture-code#fixture-state\nagain:\n")
        #expect(result.exitCode == 0)
        #expect(!result.timedOut)
    }

    @Test("Writes bytes sent before launch on the exchange's first turn")
    func earlyInput() async throws {
        let mailbox = ProcessInput()
        mailbox.send(Data("early\n".utf8))
        let result = try await ProcessRunner.exchange(
            executable: bash, arguments: ["-c", #"read -r line; printf 'got:%s\n' "$line""#],
            environment: environment, timeout: 5, input: mailbox
        ) { _ in ProcessExchangeStep() }
        #expect(String(decoding: result.standardOutput, as: UTF8.self) == "got:early\n")
        #expect(result.exitCode == 0)
    }

    @Test("Preserves nonzero exit status and the supplied environment")
    func nonzeroExitAndEnvironment() async throws {
        var childEnvironment = environment
        childEnvironment["AGENT_TRAY_TEST_VALUE"] = "test-value"
        let result = try await ProcessRunner.run(
            executable: perl, arguments: ["-e", #"print $ENV{AGENT_TRAY_TEST_VALUE}; print STDERR 'failure'; exit 23;"#],
            environment: childEnvironment
        )
        #expect(result.standardOutput == Data("test-value".utf8))
        #expect(result.standardError == Data("failure".utf8))
        #expect(result.exitCode == 23)
        #expect(!result.timedOut)
    }

    private struct Reply: Decodable {
        let id: Int
        let result: String
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("process-runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func waitForPID(at file: URL) async throws -> Int32 {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if let text = try? String(contentsOf: file, encoding: .utf8), let pid = Int32(text) { return pid }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw PIDError.notReady
    }

    private enum PIDError: Error { case notReady }

    private func expectExited(_ pid: Int32, sourceLocation: SourceLocation = #_sourceLocation) {
        let status = Darwin.kill(pid, 0)
        let error = errno
        #expect(status == -1, sourceLocation: sourceLocation)
        #expect(error == ESRCH, sourceLocation: sourceLocation)
    }
}

/// Lines a handler received on the runner's worker, read after the run returns
private final class LineLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [Data] = []
    func append(_ line: Data) { lock.lock(); lines.append(line); lock.unlock() }
    var strings: [String] { lock.lock(); defer { lock.unlock() }; return lines.map { String(decoding: $0, as: UTF8.self) } }
}
