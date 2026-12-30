import Foundation

enum BoundedUsageHTTP {
    static func validate(_ url: URL, allowedHosts: Set<String>) throws {
        guard url.scheme == "https", let host = url.host, allowedHosts.contains(host),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else {
            throw SourceFailure.invalidResponse
        }
    }

    static func configuration(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        return configuration
    }

    enum ConditionalResponse: Equatable, Sendable {
        case notModified(etag: String?)
        case ok(data: Data, etag: String?)
    }

    static func fetch(_ request: URLRequest, allowedHosts: Set<String>, maximumResponseBytes: Int,
                      requestTimeout: TimeInterval, resourceTimeout: TimeInterval) async throws -> Data {
        var request = request
        request.timeoutInterval = requestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return try await fetch(request, allowedHosts: allowedHosts, maximumResponseBytes: maximumResponseBytes,
                               configuration: configuration(requestTimeout: requestTimeout, resourceTimeout: resourceTimeout))
    }

    static func fetchConditional(_ request: URLRequest, allowedHosts: Set<String>, maximumResponseBytes: Int,
                                 requestTimeout: TimeInterval, resourceTimeout: TimeInterval) async throws -> ConditionalResponse {
        var request = request
        request.timeoutInterval = requestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return try await fetchConditional(request, allowedHosts: allowedHosts, maximumResponseBytes: maximumResponseBytes,
                                          configuration: configuration(requestTimeout: requestTimeout, resourceTimeout: resourceTimeout))
    }

    static func fetch(_ request: URLRequest, allowedHosts: Set<String>, maximumResponseBytes: Int,
                      configuration: URLSessionConfiguration) async throws -> Data {
        let response = try await perform(request, allowedHosts: allowedHosts, maximumResponseBytes: maximumResponseBytes,
                                         allowNotModified: false, configuration: configuration)
        guard case .ok(let data, _) = response else { throw SourceFailure.invalidResponse }
        return data
    }

    static func fetchConditional(_ request: URLRequest, allowedHosts: Set<String>, maximumResponseBytes: Int,
                                 configuration: URLSessionConfiguration) async throws -> ConditionalResponse {
        try await perform(request, allowedHosts: allowedHosts, maximumResponseBytes: maximumResponseBytes,
                          allowNotModified: true, configuration: configuration)
    }

    private static func perform(_ request: URLRequest, allowedHosts: Set<String>, maximumResponseBytes: Int,
                                allowNotModified: Bool, configuration: URLSessionConfiguration) async throws -> ConditionalResponse {
        guard let url = request.url, maximumResponseBytes > 0 else { throw SourceFailure.invalidResponse }
        try validate(url, allowedHosts: allowedHosts)
        let receiver = BoundedUsageResponse(maximumResponseBytes: maximumResponseBytes, allowNotModified: allowNotModified)
        let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let response = try await withCheckedThrowingContinuation { continuation in
                receiver.start(request, session: session, continuation: continuation)
            }
            try Task.checkCancellation()
            return response
        } onCancel: {
            receiver.cancel()
        }
    }
}

// Cancellation races delegate callbacks, so all request state shares one lock
final class BoundedUsageResponse: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maximumResponseBytes: Int
    private let allowNotModified: Bool
    private let lock = NSLock()
    private var data = Data()
    private var etag: String?
    private var statusCode = 0
    private var continuation: CheckedContinuation<BoundedUsageHTTP.ConditionalResponse, Error>?
    private var task: URLSessionDataTask?
    private var cancelled = false

    init(maximumResponseBytes: Int, allowNotModified: Bool = false) {
        self.maximumResponseBytes = maximumResponseBytes
        self.allowNotModified = allowNotModified
    }

    func start(_ request: URLRequest, session: URLSession, continuation: CheckedContinuation<BoundedUsageHTTP.ConditionalResponse, Error>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        let task = session.dataTask(with: request)
        self.task = task
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<BoundedUsageHTTP.ConditionalResponse, Error>) {
        lock.lock()
        let continuation = self.continuation
        let task = self.task
        self.continuation = nil
        self.task = nil
        data = Data()
        lock.unlock()
        task?.cancel()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else {
            finish(.failure(SourceFailure.invalidResponse))
            completionHandler(.cancel)
            return
        }
        let failure: SourceFailure?
        switch response.statusCode {
        case 200..<300: failure = nil
        case 304 where allowNotModified: failure = nil
        case 401: failure = .signedOut
        case 403: failure = .permissionDenied
        case 300..<400: failure = .invalidResponse
        default: failure = .unavailable
        }
        if let failure {
            finish(.failure(failure))
            completionHandler(.cancel)
        } else if response.statusCode != 304, response.expectedContentLength > maximumResponseBytes {
            finish(.failure(SourceFailure.invalidResponse))
            completionHandler(.cancel)
        } else {
            lock.lock()
            statusCode = response.statusCode
            etag = response.value(forHTTPHeaderField: "ETag")
            lock.unlock()
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        guard continuation != nil else { lock.unlock(); return }
        guard chunk.count <= maximumResponseBytes - data.count else {
            lock.unlock()
            finish(.failure(SourceFailure.invalidResponse))
            return
        }
        data.append(chunk)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let result: Result<BoundedUsageHTTP.ConditionalResponse, Error>
        if let error {
            result = .failure(HTTPUsageSupport.failure(error))
        } else if statusCode == 304 {
            result = .success(.notModified(etag: etag))
        } else {
            result = .success(.ok(data: data, etag: etag))
        }
        lock.unlock()
        finish(result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        finish(.failure(SourceFailure.invalidResponse))
        completionHandler(nil)
    }
}

final class RejectUsageRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum HTTPUsageSupport {
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw SourceFailure.invalidResponse }
    }

    static func read(_ url: URL, limit: Int = 2 * 1_024 * 1_024) throws -> Data {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw SourceFailure.invalidResponse }
            return data
        } catch let error as SourceFailure { throw error }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { throw SourceFailure.signedOut }
        catch { throw SourceFailure.permissionDenied }
    }

    static func failure(_ error: Error) -> SourceFailure {
        if let failure = error as? SourceFailure { return failure }
        if let error = error as? URLError, error.code == .timedOut { return .timedOut }
        return .unavailable
    }

    static func day(_ date: Date) throws -> UsagePeriod {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = calendar.startOfDay(for: date)
        return try UsagePeriod(start: start, end: start.addingTimeInterval(86_400), timeZoneID: "UTC")
    }

    static func count(_ value: Int64?) throws -> Int64? {
        if let value, value < 0 { throw SourceFailure.invalidResponse }
        return value
    }

    static func sum(_ values: [Int64]) throws -> Int64 {
        try values.reduce(0) { total, value in
            guard value >= 0 else { throw SourceFailure.invalidResponse }
            let (sum, overflow) = total.addingReportingOverflow(value)
            guard !overflow else { throw SourceFailure.invalidResponse }
            return sum
        }
    }

    static func unavailable(provider: MeterProvider, scope: UsageScope, names: [String], error: Error) -> [MetricUpdate] {
        names.map { .unavailable(MetricKey(provider: provider, scopeID: scope.id, metric: $0), failure(error)) }
    }
}
