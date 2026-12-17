import Foundation

public struct ServiceStatusProvider: Sendable {
    static let allowedHosts: Set<String> = [
        "status.openai.com", "status.claude.com", "status.x.ai"
    ]
    static let responseByteLimit = 1024 * 1024
    private let fetch: @Sendable (URLRequest) async throws -> Data

    public init() { fetch = { try await Self.liveFetch($0) } }

    init(fetch: @escaping @Sendable (URLRequest) async throws -> Data) { self.fetch = fetch }

    static func liveFetch(_ request: URLRequest) async throws -> Data {
        try await BoundedUsageHTTP.fetch(request, allowedHosts: allowedHosts, maximumResponseBytes: responseByteLimit,
                                         requestTimeout: 12, resourceTimeout: 12)
    }

    public func status(for provider: MeterProvider, now: Date = Date()) async throws -> ProviderServiceStatus {
        guard let endpoint = Self.endpoint(for: provider) else { throw ServiceStatusFailure.unavailable }
        try BoundedUsageHTTP.validate(endpoint.feedURL, allowedHosts: Self.allowedHosts)
        var request = URLRequest(url: endpoint.feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("AgentMeter/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, application/rss+xml, application/xml", forHTTPHeaderField: "Accept")
        do {
            try Task.checkCancellation()
            let data = try await fetch(request)
            try Task.checkCancellation()
            guard data.count <= Self.responseByteLimit else { throw SourceFailure.invalidResponse }
            let (state, summary) = try Self.parse(data, format: endpoint.format)
            return ProviderServiceStatus(provider: provider, state: state, summary: summary, statusPageURL: endpoint.pageURL,
                                         checkedAt: now, attemptedAt: now, failure: nil)
        } catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            switch HTTPUsageSupport.failure(error) {
            case .timedOut: throw ServiceStatusFailure.timedOut
            case .invalidResponse: throw ServiceStatusFailure.invalidResponse
            default: throw ServiceStatusFailure.unavailable
            }
        }
    }

    enum Format { case statuspage, xaiRSS }
    struct Endpoint {
        let pageURL: URL
        let feedURL: URL
        let format: Format
    }

    /// The providers with a status feed, in provider order. Antigravity has no verified feed, so it is never checked
    public static let monitored = MeterProvider.allCases.filter { endpoint(for: $0) != nil }

    static func endpoint(for provider: MeterProvider) -> Endpoint? {
        let page: String
        let feed: String
        let format: Format
        switch provider {
        case .codex: (page, feed, format) = ("https://status.openai.com", "https://status.openai.com/api/v2/status.json", .statuspage)
        case .claude: (page, feed, format) = ("https://status.claude.com", "https://status.claude.com/api/v2/status.json", .statuspage)
        case .grok: (page, feed, format) = ("https://status.x.ai", "https://status.x.ai/feed.xml", .xaiRSS)
        case .antigravity: return nil
        }
        return Endpoint(pageURL: URL(string: page)!, feedURL: URL(string: feed)!, format: format)
    }

    private static func parse(_ data: Data, format: Format) throws -> (ServiceAvailability, String) {
        switch format {
        case .statuspage:
            let response = try HTTPUsageSupport.decode(StatuspageResponse.self, from: data)
            let state: ServiceAvailability
            switch response.status.indicator {
            case "none": state = .operational
            case "minor": state = .degraded
            case "major", "critical": state = .outage
            default: throw SourceFailure.invalidResponse
            }
            return (state, sanitize(response.status.description, fallback: summary(for: state)))
        case .xaiRSS:
            let feed = StatusRSSParser()
            let parser = XMLParser(data: data)
            parser.shouldResolveExternalEntities = false
            parser.delegate = feed
            guard let xml = String(data: data, encoding: .utf8),
                  !xml.localizedCaseInsensitiveContains("<!DOCTYPE"),
                  parser.parse(), feed.valid else { throw SourceFailure.invalidResponse }
            guard feed.title.lowercased().contains("xai") else { throw SourceFailure.invalidResponse }
            var state: ServiceAvailability = .operational
            var description = "All systems operational"
            for item in feed.items {
                let categories = Set(item.categories.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
                if categories.contains("resolved") {
                    guard !categories.contains("active") else { throw SourceFailure.invalidResponse }
                    continue
                }
                guard categories.contains("active") else { throw SourceFailure.invalidResponse }
                let severity: ServiceAvailability
                if !categories.isDisjoint(with: ["outage", "partial outage"]) { severity = .outage }
                else if !categories.isDisjoint(with: ["degraded", "disruption"]) { severity = .degraded }
                else { throw SourceFailure.invalidResponse }
                if state != .outage {
                    state = severity
                    description = sanitize(item.title, fallback: summary(for: severity))
                }
            }
            return (state, description)
        }
    }

    private static func summary(for state: ServiceAvailability) -> String {
        switch state {
        case .operational: "All systems operational"
        case .degraded: "Degraded service"
        case .outage: "Service outage"
        case .unknown: "Status unknown"
        }
    }

    private static func sanitize(_ value: String, fallback: String) -> String {
        let plain = value.replacingOccurrences(of: "<[^>]*>", with: " ", options: .regularExpression)
        let scalars = plain.unicodeScalars.filter { $0.properties.generalCategory != .control && $0.properties.generalCategory != .format }
        let result = String(String.UnicodeScalarView(scalars)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return result.isEmpty ? fallback : String(result.prefix(160))
    }
}

private struct StatuspageResponse: Decodable {
    struct Status: Decodable { let indicator: String; let description: String }
    let status: Status
}

private final class StatusRSSParser: NSObject, XMLParserDelegate {
    struct Item { var title = ""; var categories: [String] = [] }
    var title = ""
    var items: [Item] = []
    var valid: Bool { channelCount == 1 && !invalidStructure && path.isEmpty }
    private var channelCount = 0
    private var invalidStructure = false
    private var path: [String] = []
    private var item: Item?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
                attributes attributeDict: [String: String]) {
        path.append(elementName)
        text = ""
        if path == ["rss", "channel"] { channelCount += 1 }
        if elementName == "item", path != ["rss", "channel", "item"] { invalidStructure = true }
        if path == ["rss", "channel", "item"] { item = Item() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text += String(decoding: CDATABlock, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        switch path {
        case ["rss", "channel", "title"]: title = text.trimmingCharacters(in: .whitespacesAndNewlines)
        case ["rss", "channel", "item", "title"]: item?.title = text
        case ["rss", "channel", "item", "category"]: item?.categories.append(text)
        case ["rss", "channel", "item"]:
            if let item { items.append(item) }
            item = nil
        default: break
        }
        path.removeLast()
        text = ""
    }
}
