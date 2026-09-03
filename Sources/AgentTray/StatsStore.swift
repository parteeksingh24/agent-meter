import Combine
import Foundation

@MainActor
final class StatsStore: ObservableObject {
    @Published private(set) var profiles: [AgentProfile] = []
    @Published private(set) var allProfiles: [AgentProfile] = []
    @Published private(set) var snapshots: [String: AgentSnapshot] = [:]
    @Published var selectedProfileID: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefresh: Date?
    @Published private(set) var serviceStatuses: [LLMServiceStatus] = []

    let settings: AppSettings
    private let catalog: ProfileCatalog
    private let cache: SnapshotCache
    private var refreshLoop: Task<Void, Never>?
    private var started = false

    init(
        settings: AppSettings,
        catalog: ProfileCatalog = ProfileCatalog(),
        cache: SnapshotCache = SnapshotCache()
    ) {
        self.settings = settings
        self.catalog = catalog
        self.cache = cache
        reloadProfiles()
    }

    deinit {
        refreshLoop?.cancel()
    }

    func start() async {
        guard !started else { return }
        started = true
        snapshots = await cache.load()
        await refresh()
        refreshLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let seconds = UInt64(max(self.settings.refreshMinutes, 1) * 60)
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                if !Task.isCancelled { await self.refresh() }
            }
        }
    }

    func reloadProfiles() {
        allProfiles = catalog.discover(settings: settings, includeDisabled: true)
        profiles = catalog.discover(settings: settings)
        if selectedProfileID == nil || !profiles.contains(where: { $0.id == selectedProfileID }) {
            selectedProfileID = profiles.first?.id
        }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        reloadProfiles()
        isRefreshing = true
        let requestedProfiles = profiles
        async let freshServiceStatuses = LLMServiceStatusProvider().fetchStatuses()

        let fresh = await withTaskGroup(of: AgentSnapshot.self, returning: [String: AgentSnapshot].self) { group in
            for profile in requestedProfiles {
                group.addTask {
                    switch profile.kind {
                    case .grok:
                        return await GrokStatsProvider().snapshot(for: profile)
                    case .codex:
                        return await CodexStatsProvider().snapshot(for: profile)
                    }
                }
            }

            var result: [String: AgentSnapshot] = [:]
            for await snapshot in group { result[snapshot.profileID] = snapshot }
            return result
        }

        for (id, snapshot) in fresh { snapshots[id] = snapshot }
        serviceStatuses = await freshServiceStatuses
        lastRefresh = Date()
        isRefreshing = false
        await cache.save(snapshots)
    }

    func snapshot(for profile: AgentProfile) -> AgentSnapshot? {
        snapshots[profile.id]
    }

    var serviceOutages: [LLMServiceStatus] {
        serviceStatuses.filter { $0.availability == .outage }
    }

    var hasServiceOutage: Bool {
        !serviceOutages.isEmpty
    }
}
