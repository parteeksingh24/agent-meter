import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum LLMService: String, CaseIterable, Identifiable, Sendable {
    case xAI
    case openAI
    case azure

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .xAI: "xAI"
        case .openAI: "OpenAI"
        case .azure: "Azure"
        }
    }

    var statusPageURL: URL {
        switch self {
        case .xAI: URL(string: "https://status.x.ai")!
        case .openAI: URL(string: "https://status.openai.com")!
        case .azure: URL(string: "https://azure.status.microsoft/en-us/status")!
        }
    }

    fileprivate var statusFeedURL: URL {
        switch self {
        case .xAI: URL(string: "https://status.x.ai/feed.xml")!
        case .openAI: URL(string: "https://status.openai.com/api/v2/status.json")!
        case .azure: URL(string: "https://rssfeed.azure.status.microsoft/en-us/status/feed/")!
        }
    }
}

enum LLMServiceAvailability: Equatable, Sendable {
    case operational
    case outage
    case unknown
}

struct LLMServiceStatus: Identifiable, Equatable, Sendable {
    let service: LLMService
    let availability: LLMServiceAvailability

    var id: LLMService.ID { service.id }
}

struct LLMServiceStatusProvider: Sendable {
    func fetchStatuses() async -> [LLMServiceStatus] {
        await withTaskGroup(of: LLMServiceStatus.self) { group in
            for service in LLMService.allCases {
                group.addTask { await fetchStatus(for: service) }
            }

            var statuses: [LLMServiceStatus] = []
            for await status in group { statuses.append(status) }
            return statuses.sorted { lhs, rhs in
                guard let left = LLMService.allCases.firstIndex(of: lhs.service),
                      let right = LLMService.allCases.firstIndex(of: rhs.service)
                else { return lhs.service.rawValue < rhs.service.rawValue }
                return left < right
            }
        }
    }

    private func fetchStatus(for service: LLMService) async -> LLMServiceStatus {
        var request = URLRequest(
            url: service.statusFeedURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 12
        )
        request.setValue("AgentTray/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, application/xml, text/html", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode)
            else { return LLMServiceStatus(service: service, availability: .unknown) }

            let availability: LLMServiceAvailability
            switch service {
            case .xAI: availability = Self.parseXAIStatus(data)
            case .openAI: availability = Self.parseOpenAIStatus(data)
            case .azure: availability = Self.parseAzureStatus(data)
            }
            return LLMServiceStatus(service: service, availability: availability)
        } catch {
            return LLMServiceStatus(service: service, availability: .unknown)
        }
    }

    static func parseOpenAIStatus(_ data: Data) -> LLMServiceAvailability {
        struct Response: Decodable {
            struct Status: Decodable { let indicator: String }
            let status: Status
        }

        guard let response = try? JSONDecoder().decode(Response.self, from: data) else { return .unknown }
        return response.status.indicator.lowercased() == "none" ? .operational : .outage
    }

    static func parseXAIStatus(_ data: Data) -> LLMServiceAvailability {
        guard let feed = String(data: data, encoding: .utf8),
              feed.contains("<rss") || feed.contains("<feed")
        else { return .unknown }

        let entries = feed.lowercased()
            .components(separatedBy: "<item>")
            .dropFirst()
            .compactMap { $0.components(separatedBy: "</item>").first }
        let hasActiveOutage = entries.contains { entry in
            let active = entry.contains("<category>active</category>")
            let impaired = entry.contains("<category>outage</category>")
                || entry.contains("<category>degraded</category>")
                || entry.contains("<category>partial outage</category>")
            return active && impaired
        }
        return hasActiveOutage ? .outage : .operational
    }

    static func parseAzureStatus(_ data: Data) -> LLMServiceAvailability {
        guard let feed = String(data: data, encoding: .utf8),
              feed.localizedCaseInsensitiveContains("<title>Azure Status</title>"),
              feed.localizedCaseInsensitiveContains("<rss")
        else { return .unknown }
        return feed.localizedCaseInsensitiveContains("<item>") ? .outage : .operational
    }
}
