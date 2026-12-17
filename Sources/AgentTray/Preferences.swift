import AgentTrayCore
import AppKit
import Combine
import SwiftUI

/// User choices from Customize, kept in UserDefaults. History lives in the usage database, never here
@MainActor
final class Preferences: ObservableObject {
    enum Glyph: String, CaseIterable, Identifiable {
        case meter, arc, logo
        var id: Self { self }
        var title: String {
            switch self {
            case .meter: "Meter"
            case .arc: "Arc"
            case .logo: "Logo"
            }
        }
    }

    @Published var appearance: AppearancePreference { didSet { save(appearance.rawValue, .appearance); applyAppearance() } }
    @Published var accent: AccentChoice { didSet { save(accent.rawValue, .accent) } }
    @Published var glyph: Glyph { didSet { save(glyph.rawValue, .glyph) } }
    @Published var showsNumber: Bool { didSet { save(showsNumber, .showsNumber) } }
    /// Vendor status checks, the icon's outage ink, and the status words. On by default, since a warning you must opt
    /// into is missing when you need it
    @Published var showsServiceStatus: Bool { didSet { save(showsServiceStatus, .showsServiceStatus) } }
    /// What the icon and the overview feature. A pin's scope is part of its identity, so a removed or signed-out
    /// account or resource reads as "not reporting" instead of silently featuring another one
    @Published var featured: FeaturedChoice { didSet { save(featured.saved, .featured) } }
    /// Ordered; Automatic features the first capable favorite. A Codex account is its own favorite
    @Published private(set) var favorites: [RowID] { didSet { save(favorites.map(\.storageKey), .favorites) } }
    /// The chosen account or resource per provider, when a provider has several of one kind
    @Published private(set) var scopeSelection: [String: String] { didSet { save(scopeSelection, .scopeSelection) } }

    private let defaults: UserDefaults

    private enum Key: String {
        // Featured reading keeps the key Icon tracks saved under
        case appearance, accent, glyph, showsNumber, showsServiceStatus, featured = "tracked", favorites, scopeSelection, seededFavorite
        var name: String { "AgentTray." + rawValue }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appearance = defaults.string(forKey: Key.appearance.name).flatMap(AppearancePreference.init) ?? .default
        accent = defaults.string(forKey: Key.accent.name).flatMap(AccentChoice.init) ?? .default
        glyph = defaults.string(forKey: Key.glyph.name).flatMap(Glyph.init) ?? .meter
        showsNumber = defaults.object(forKey: Key.showsNumber.name) as? Bool ?? true
        showsServiceStatus = defaults.object(forKey: Key.showsServiceStatus.name) as? Bool ?? true
        featured = FeaturedChoice(saved: defaults.data(forKey: Key.featured.name))
        favorites = (defaults.stringArray(forKey: Key.favorites.name) ?? []).compactMap(RowID.init(storageKey:))
        scopeSelection = defaults.dictionary(forKey: Key.scopeSelection.name) as? [String: String] ?? [:]
    }

    func selectScope(_ scopeID: String, for provider: MeterProvider) {
        scopeSelection[provider.rawValue] = scopeID
    }

    func applyAppearance() {
        NSApp?.appearance = appearance.nsAppearance
    }

    func isFavorite(_ row: RowID) -> Bool {
        favorites.contains(row)
    }

    func toggleFavorite(_ row: RowID) {
        if let index = favorites.firstIndex(of: row) {
            favorites.remove(at: index)
        } else {
            favorites.append(row)
        }
    }

    /// A provider favorite saved before its tool had a row per account becomes the default account's, once the catalog
    /// lists one. Without a catalog it stays the provider row it names
    func adoptAccounts(from store: UsageStore) -> AnyCancellable {
        store.$accounts.receive(on: DispatchQueue.main).sink { [weak self] listed in
            MainActor.assumeIsolated {
                guard let self else { return }
                for (provider, accounts) in listed {
                    guard let index = self.favorites.firstIndex(of: .provider(provider)) else { continue }
                    if let row = accounts.defaultRow, !self.favorites.contains(row) {
                        self.favorites[index] = row
                    } else {
                        self.favorites.remove(at: index)
                    }
                }
            }
        }
    }

    /// Hands the switch to the store now and on every change. Subscribe before the store starts, so a launch with it
    /// off never checks
    func applyServiceStatus(to store: UsageStore) -> AnyCancellable {
        $showsServiceStatus.sink { [weak store] shows in
            MainActor.assumeIsolated { store?.showServiceStatus(shows) }
        }
    }

    /// Stars the provider whose lead allowance has the least left once, so the overview opens with a featured block.
    /// Sources publish one at a time, so it waits until a sampling cycle settles; earlier it would star the fastest
    /// provider
    func seedFavorite(after store: UsageStore) -> AnyCancellable {
        // `@Published` emits before the store holds the new value, so read it on the next main-queue turn
        store.$refreshing.combineLatest(store.$snapshots).receive(on: DispatchQueue.main).sink { [weak self, weak store] _ in
            MainActor.assumeIsolated {
                guard let self, let store, !store.refreshing else { return }
                self.seedFavorite(from: store.rows.map { ProviderModel.build($0, store: store) })
            }
        }
    }

    /// The flag is set on the first allowance even when favorites exist, so removing every favorite later never
    /// brings it back
    func seedFavorite(from models: [ProviderModel]) {
        guard !defaults.bool(forKey: Key.seededFavorite.name),
              let tightest = models.min(by: { ($0.leadAllowance?.percentLeft ?? .infinity) < ($1.leadAllowance?.percentLeft ?? .infinity) }),
              tightest.leadAllowance != nil
        else { return }
        save(true, .seededFavorite)
        if favorites.isEmpty { favorites.append(tightest.row) }
    }

    func moveFavorite(_ row: RowID, by offset: Int) {
        guard let index = favorites.firstIndex(of: row) else { return }
        let target = min(max(index + offset, 0), favorites.count - 1)
        guard target != index else { return }
        moveFavorite(from: index, to: target)
    }

    func moveFavorite(_ row: RowID, before other: RowID) {
        guard row != other, let from = favorites.firstIndex(of: row), let to = favorites.firstIndex(of: other) else { return }
        moveFavorite(from: from, to: to)
    }

    /// Reordering asks the order to lead, which a pin ignores, so every reorder returns to Automatic. Drag, the
    /// context menu, and VoiceOver all land here
    private func moveFavorite(from index: Int, to target: Int) {
        favorites.move(fromOffsets: IndexSet(integer: index), toOffset: target > index ? target + 1 : target)
        featured = .automatic
    }

    /// The row as its screens show it, narrowed to the account or resource chosen for the overview
    func model(_ row: RowID, store: UsageStore, now: Date = Date()) -> ProviderModel {
        ProviderModel.build(row, store: store, now: now).scoped(to: scopeSelection[row.provider.rawValue])
    }

    /// The one featured reading the menu-bar icon, the overview, and Customize draw
    func featuredReading(store: UsageStore, now: Date = Date()) -> FeaturedReading? {
        featuredReading(featured, rows: store.rows) { ProviderModel.build($0, store: store, now: now) }
    }

    /// `choice` resolved over the overview's `rows`. `model` returns every account or resource a row reports
    func featuredReading(_ choice: FeaturedChoice, rows: [RowID], model: (RowID) -> ProviderModel) -> FeaturedReading? {
        FeaturedReading.resolve(choice, favorites: favorites, rows: rows, scopeSelection: scopeSelection, model: model)
    }

    /// The number beside the menu-bar icon and its Customize previews: the featured percent, while Number beside icon
    /// is on
    func iconNumber(_ reading: FeaturedReading?) -> String? {
        showsNumber ? reading?.number : nil
    }

    private func save(_ value: Any?, _ key: Key) {
        defaults.set(value, forKey: key.name)
    }
}
