import Darwin
import Foundation

public struct ProcessResult: Sendable {
    public let standardOutput: Data
    public let standardError: Data
    public let exitCode: Int32
    public let timedOut: Bool

    public init(standardOutput: Data, standardError: Data, exitCode: Int32, timedOut: Bool) {
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.exitCode = exitCode
        self.timedOut = timedOut
    }
}

public struct ProcessExchangeStep: Sendable {
    public let input: [Data]
    public let finished: Bool

    public init(input: [Data] = [], finished: Bool = false) {
        self.input = input
        self.finished = finished
    }
}

/// Bytes for a running exchange's stdin from outside its line handler, such as a code you paste. The pump takes what
/// was sent on its next turn, within about 10 ms. Bytes sent once stdin has closed go nowhere
public final class ProcessInput: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []

    public init() {}

    public func send(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        chunks.append(data)
    }

    func take() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        let taken = chunks
        chunks = []
        return taken
    }
}

public enum ProcessRunnerError: LocalizedError, Sendable, Equatable {
    public enum Stream: String, Sendable {
        case standardOutput
        case standardError
    }

    case couldNotLaunch(String)
    case timedOut
    case invalidConfiguration
    case outputLimitExceeded(stream: Stream, limit: Int)
    case inputLimitExceeded(limit: Int)
    case pipeIOFailed(code: Int32)

    public var errorDescription: String? {
        switch self {
        case .couldNotLaunch: "The agent process could not be launched."
        case .timedOut: "The agent did not respond in time."
        case .invalidConfiguration: "The agent process configuration is invalid."
        case .outputLimitExceeded(let stream, let limit):
            "The agent's \(stream.rawValue) exceeded the \(limit)-byte output limit."
        case .inputLimitExceeded(let limit):
            "The agent's pending input exceeded the \(limit)-byte input limit."
        case .pipeIOFailed(let code): "The agent process pipe failed (code \(code))."
        }
    }
}

public enum ProcessRunner {
    public typealias ExchangeHandler = @Sendable (Data) -> ProcessExchangeStep
    public typealias LineHandler = @Sendable (Data) -> Void
    public static let defaultOutputLimitBytes = 16 * 1_024 * 1_024

    public static func run(
        executable: URL,
        arguments: [String],
        standardInput: Data? = nil,
        environment: [String: String],
        inputCloseDelay: TimeInterval = 0,
        timeout: TimeInterval = 6,
        outputLimitBytes: Int = defaultOutputLimitBytes
    ) async throws -> ProcessResult {
        try await execute(configuration: Configuration(
            executable: executable, arguments: arguments, input: standardInput,
            environment: environment, inputCloseDelay: inputCloseDelay,
            timeout: timeout, outputLimitBytes: outputLimitBytes, mailbox: nil, closesInput: true, onLine: nil, onErrorLine: nil
        ))
    }

    /// Delivers complete LF-delimited stdout lines without LF on the utility worker.
    /// The handler must return promptly; JSON decoding and response matching belong to the caller.
    /// Input bytes are written verbatim, so callers supply their own line delimiters.
    /// A finished step flushes its pending input, then terminates and reaps the direct child.
    /// Flushing means bytes were accepted by the pipe, not acknowledged by the child.
    /// Stdin otherwise stays open until exit, timeout, or cancellation. Raw output is retained.
    /// `onErrorLine` gets stderr's complete lines the same way, until the process stops; it answers nothing.
    /// `input` writes bytes sent from outside the handler, under the same input limit, while stdin is open.
    /// `closesInput` closes stdin once `initialInput` is written, for a child that must see the end of its input
    public static func exchange(
        executable: URL,
        arguments: [String],
        initialInput: Data? = nil,
        environment: [String: String],
        timeout: TimeInterval = 6,
        outputLimitBytes: Int = defaultOutputLimitBytes,
        input: ProcessInput? = nil,
        closesInput: Bool = false,
        onErrorLine: LineHandler? = nil,
        onLine: @escaping ExchangeHandler
    ) async throws -> ProcessResult {
        try await execute(configuration: Configuration(
            executable: executable, arguments: arguments, input: initialInput,
            environment: environment, inputCloseDelay: 0,
            timeout: timeout, outputLimitBytes: outputLimitBytes, mailbox: input, closesInput: closesInput,
            onLine: onLine, onErrorLine: onErrorLine
        ))
    }

    private struct Configuration: Sendable {
        let executable: URL
        let arguments: [String]
        let input: Data?
        let environment: [String: String]
        let inputCloseDelay: TimeInterval
        let timeout: TimeInterval
        let outputLimitBytes: Int
        let mailbox: ProcessInput?
        /// Stdin closes once the pending input is written and `inputCloseDelay` has passed
        let closesInput: Bool
        let onLine: ExchangeHandler?
        let onErrorLine: LineHandler?
    }

    private static func execute(configuration: Configuration) async throws -> ProcessResult {
        try Task.checkCancellation()
        guard configuration.timeout.isFinite, configuration.timeout >= 0,
              configuration.inputCloseDelay.isFinite, configuration.inputCloseDelay >= 0,
              configuration.outputLimitBytes > 0 else {
            throw ProcessRunnerError.invalidConfiguration
        }
        let cancellation = CancellationFlag()
        do {
            let result: ProcessResult = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    // Run each blocking poll() pump on its own thread instead of DispatchQueue.global(),
                    // so concurrent subprocesses cannot exhaust libdispatch's shared 64-thread pool.
                    let thread = Thread {
                        do {
                            let result = try Pump(configuration: configuration, cancellation: cancellation).run()
                            continuation.resume(returning: result)
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                    thread.qualityOfService = .utility
                    thread.name = "AgentTrayCore.ProcessRunner"
                    thread.start()
                }
            } onCancel: {
                cancellation.cancel()
            }
            try Task.checkCancellation()
            return result
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            defer { lock.unlock() }
            cancelled = true
        }
    }

    private final class Pump {
        private let configuration: Configuration
        private let cancellation: CancellationFlag
        private let process = Process()
        private let outputPipe = Pipe()
        private let errorPipe = Pipe()
        private let inputPipe = Pipe()
        private var stdout = Data()
        private var stderr = Data()
        private var pendingInput: Data
        private var inputOffset = 0
        private var lineStart = 0
        private var errorLineStart = 0
        private var inputOpen = true
        private var outputOpen = true
        private var errorOpen = true
        private var exchangeFinished = false
        private var inputDrainedAt: TimeInterval?
        private var stopStartedAt: TimeInterval?
        private var sentKill = false
        private var timedOut = false
        private var failure: Error?

        init(configuration: Configuration, cancellation: CancellationFlag) {
            self.configuration = configuration
            self.cancellation = cancellation
            pendingInput = configuration.input ?? Data()
        }

        func run() throws -> ProcessResult {
            defer {
                for pipe in [inputPipe, outputPipe, errorPipe] {
                    try? pipe.fileHandleForReading.close()
                    try? pipe.fileHandleForWriting.close()
                }
            }
            if cancellation.isCancelled { throw CancellationError() }
            process.executableURL = configuration.executable
            process.arguments = configuration.arguments
            // Always set: a nil environment would hand the child everything the app inherited
            process.environment = configuration.environment
            process.standardInput = inputPipe
            process.standardOutput = outputPipe
            process.standardError = errorPipe

            try makeNonblocking(inputPipe.fileHandleForWriting.fileDescriptor)
            try makeNonblocking(outputPipe.fileHandleForReading.fileDescriptor)
            try makeNonblocking(errorPipe.fileHandleForReading.fileDescriptor)
            guard fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw ProcessRunnerError.pipeIOFailed(code: errno)
            }
            let startedAt = now
            do {
                try process.run()
            } catch {
                if cancellation.isCancelled { throw CancellationError() }
                throw ProcessRunnerError.couldNotLaunch("The agent process could not be launched.")
            }
            try? inputPipe.fileHandleForReading.close()
            try? outputPipe.fileHandleForWriting.close()
            try? errorPipe.fileHandleForWriting.close()

            while true {
                let running = process.isRunning
                let currentTime = now
                if cancellation.isCancelled {
                    failure = CancellationError()
                    stop(at: currentTime)
                } else if running && currentTime - startedAt >= configuration.timeout && stopStartedAt == nil {
                    timedOut = true
                    stop(at: currentTime)
                }

                do {
                    try drain(stream: .standardOutput)
                    try drain(stream: .standardError)
                    if stopStartedAt == nil && running {
                        if let sent = configuration.mailbox?.take(), inputOpen { try enqueue(sent) }
                        try writeInput()
                        if inputOffset == pendingInput.count {
                            if inputDrainedAt == nil { inputDrainedAt = currentTime }
                            if exchangeFinished {
                                stop(at: currentTime)
                            } else if configuration.closesInput,
                                      currentTime - (inputDrainedAt ?? currentTime) >= configuration.inputCloseDelay {
                                closeInput()
                            }
                        }
                    }
                } catch {
                    if failure == nil { failure = error }
                    stop(at: currentTime)
                }

                // The direct child owns completion; inherited descendant descriptors do not
                if !process.isRunning {
                    drainAfterExit()
                    break
                }
                if let stopStartedAt, currentTime - stopStartedAt >= 0.15, !sentKill {
                    _ = Darwin.kill(process.processIdentifier, SIGKILL)
                    sentKill = true
                }
                do {
                    try waitForIO()
                } catch {
                    if failure == nil { failure = error }
                    stop(at: now)
                }
            }
            process.waitUntilExit()
            if cancellation.isCancelled { throw CancellationError() }
            if let failure { throw failure }
            return ProcessResult(
                standardOutput: stdout, standardError: stderr,
                exitCode: process.terminationStatus, timedOut: timedOut
            )
        }

        private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

        private func makeNonblocking(_ descriptor: Int32) throws {
            let flags = fcntl(descriptor, F_GETFL)
            guard flags != -1, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) != -1 else {
                throw ProcessRunnerError.pipeIOFailed(code: errno)
            }
        }

        private func closeInput() {
            guard inputOpen else { return }
            inputOpen = false
            try? inputPipe.fileHandleForWriting.close()
        }

        private func stop(at time: TimeInterval) {
            guard stopStartedAt == nil else { return }
            stopStartedAt = time
            closeInput()
            if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGTERM) }
        }

        private func writeInput() throws {
            guard inputOpen, inputOffset < pendingInput.count else { return }
            let count = pendingInput.withUnsafeBytes { bytes in
                Darwin.write(inputPipe.fileHandleForWriting.fileDescriptor,
                             bytes.baseAddress!.advanced(by: inputOffset),
                             min(16_384, pendingInput.count - inputOffset))
            }
            if count > 0 {
                inputOffset += count
                if inputOffset == pendingInput.count {
                    pendingInput = Data()
                    inputOffset = 0
                }
            } else if count < 0 {
                if errno == EPIPE {
                    closeInput()
                    pendingInput = Data()
                    inputOffset = 0
                } else if errno != EAGAIN && errno != EINTR {
                    throw ProcessRunnerError.pipeIOFailed(code: errno)
                }
            }
        }

        private func drain(stream: ProcessRunnerError.Stream) throws {
            let isOutput = stream == .standardOutput
            guard isOutput ? outputOpen : errorOpen else { return }
            let handle = isOutput ? outputPipe.fileHandleForReading : errorPipe.fileHandleForReading
            var buffer = [UInt8](repeating: 0, count: 16_384)
            // Bound each turn so a noisy stream cannot starve stdin, stderr, or cancellation
            for _ in 0..<16 {
                if cancellation.isCancelled { return }
                let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
                if count == 0 {
                    if isOutput { outputOpen = false } else { errorOpen = false }
                    try? handle.close()
                    return
                }
                if count < 0 {
                    if errno == EAGAIN { return }
                    if errno == EINTR { continue }
                    throw ProcessRunnerError.pipeIOFailed(code: errno)
                }
                let existingCount = isOutput ? stdout.count : stderr.count
                guard count <= configuration.outputLimitBytes - existingCount else {
                    throw ProcessRunnerError.outputLimitExceeded(stream: stream, limit: configuration.outputLimitBytes)
                }
                if isOutput {
                    stdout.append(contentsOf: buffer.prefix(count))
                    if let handler = configuration.onLine, !exchangeFinished, stopStartedAt == nil {
                        for offset in 0..<count where buffer[offset] == 10 {
                            let end = existingCount + offset
                            let step = handler(Data(stdout[lineStart..<end]))
                            lineStart = end + 1
                            try enqueue(step.input)
                            exchangeFinished = step.finished
                            if exchangeFinished { break }
                        }
                    }
                } else {
                    stderr.append(contentsOf: buffer.prefix(count))
                    if let handler = configuration.onErrorLine, stopStartedAt == nil {
                        for offset in 0..<count where buffer[offset] == 10 {
                            let end = existingCount + offset
                            handler(Data(stderr[errorLineStart..<end]))
                            errorLineStart = end + 1
                        }
                    }
                }
            }
        }

        private func enqueue(_ chunks: [Data]) throws {
            for chunk in chunks where !chunk.isEmpty {
                guard inputOpen else { throw ProcessRunnerError.pipeIOFailed(code: EPIPE) }
                let pendingCount = pendingInput.count - inputOffset
                guard chunk.count <= ProcessRunner.defaultOutputLimitBytes - pendingCount else {
                    throw ProcessRunnerError.inputLimitExceeded(limit: ProcessRunner.defaultOutputLimitBytes)
                }
                if inputOffset > 0 {
                    pendingInput = Data(pendingInput[inputOffset...])
                    inputOffset = 0
                }
                pendingInput.append(chunk)
                inputDrainedAt = nil
            }
        }

        private func drainAfterExit() {
            // Drain buffered bytes, with a finite turn budget even if a descendant keeps writing
            for _ in 0..<64 {
                let previousCount = stdout.count + stderr.count
                do {
                    try drain(stream: .standardOutput)
                    try drain(stream: .standardError)
                } catch {
                    if failure == nil { failure = error }
                    return
                }
                if stdout.count + stderr.count == previousCount { return }
                if cancellation.isCancelled { return }
            }
        }

        private func waitForIO() throws {
            var descriptors: [pollfd] = []
            if outputOpen { descriptors.append(pollfd(fd: outputPipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)) }
            if errorOpen { descriptors.append(pollfd(fd: errorPipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)) }
            if inputOpen && inputOffset < pendingInput.count {
                descriptors.append(pollfd(fd: inputPipe.fileHandleForWriting.fileDescriptor, events: Int16(POLLOUT), revents: 0))
            }
            let count = descriptors.withUnsafeMutableBufferPointer { Darwin.poll($0.baseAddress, nfds_t($0.count), 10) }
            if count == -1 && errno != EINTR && errno != EAGAIN {
                throw ProcessRunnerError.pipeIOFailed(code: errno)
            }
        }
    }
}
