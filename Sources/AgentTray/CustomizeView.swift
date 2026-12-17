import AgentTrayCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Appearance, accent, the menu-bar icon with its number and Service status switches, the featured limit,
/// favorites, additional accounts, Open at login, and Quit
struct CustomizeView: View {
    @ObservedObject var store: UsageStore
    @ObservedObject var preferences: Preferences
    @ObservedObject var openAtLogin: OpenAtLogin
    let showAccounts: () -> Void
    let back: () -> Void

    var body: some View {
        let reading = preferences.featuredReading(store: store)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                IconButton(icon: .back, label: "Back", action: back)
                Text("Customize")
                    .themeText(.title)
                    .foregroundStyle(Theme.Colors.neutral10)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
            }
            .padding(.leading, Theme.Spacing.xs)
            .padding(.trailing, Theme.Spacing.m)
            .padding(.top, 10)
            .padding(.bottom, Theme.Spacing.xxs)

            row("Appearance") {
                SegmentedControl(selection: $preferences.appearance,
                                 segments: AppearancePreference.allCases.map { .init(value: $0, title: $0.title) },
                                 accessibilityLabel: Text("Appearance"), verticalPadding: 3)
                    .frame(width: 200)
            }
            .padding(.vertical, Theme.Spacing.s)
            .padding(.horizontal, Theme.Spacing.m)
            row("Accent") {
                AccentPicker(selection: $preferences.accent)
            }
            // The selected ring draws outside its swatch, so the row adds room to keep about 12 pt clear of each hairline
            .padding(.vertical, 3)
            .section()
            VStack(alignment: .leading, spacing: 0) {
                Text("Menu bar icon")
                    .themeText(.body)
                    .foregroundStyle(Theme.Colors.neutral10)
                    .padding(.bottom, Theme.Spacing.xs)
                GlyphPicker(preferences: preferences, reading: reading)
                // Only a percent has a number to show
                let hasNumber = reading?.number != nil
                row("Number beside icon", isEnabled: hasNumber) {
                    Toggle("Number beside icon", isOn: $preferences.showsNumber)
                        .labelsHidden()
                        .toggleStyle(ThemeSwitchStyle())
                        .disabled(!hasNumber)
                }
                .padding(.top, Theme.Spacing.s)
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    row("Service status") {
                        Toggle("Service status", isOn: $preferences.showsServiceStatus)
                            .labelsHidden()
                            .toggleStyle(ThemeSwitchStyle())
                            .accessibilityHint("Colors the icon and marks a provider when its service is down")
                    }
                    Text("Colors the icon when a provider you use is down.")
                        .themeText(.caption)
                        .foregroundStyle(Theme.Colors.neutral7)
                }
                .padding(.top, Theme.Spacing.s)
            }
            .section()
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                row("Featured limit") {
                    // Room for "Automatic · Claude Code 5-hour" beside the label; longer titles still truncate
                    SelectField(selection: $preferences.featured,
                                options: Self.featuredOptions(preferences, rows: store.rows) { ProviderModel.build($0, store: store) },
                                accessibilityLabel: Text("Featured limit"), maxWidth: 260)
                }
                if let note = reading?.onDemandNote {
                    Text(note)
                        .themeText(.caption)
                        .foregroundStyle(Theme.Colors.neutral7)
                }
            }
            .section()
            FavoritesEditor(store: store, preferences: preferences)
                .section(bottom: 14)
            if !store.accounts.isEmpty {
                AdditionalAccounts(accounts: store.accounts, open: showAccounts)
                    .section(bottom: 14)
            }
            AppSection(openAtLogin: openAtLogin)
                .section(bottom: 14)
        }
    }

    /// "Automatic" with what it resolved to, "Automatic · Grok", then every reported allowance grouped under the
    /// provider: "Codex" over "5-hour left". Each Codex account heads its own group, "Codex Personal", as it has its own
    /// overview row. The scope is named when a row has several, and a pin that stopped reporting, or a value pinned
    /// before values left this list, stays listed in its provider's group
    static func featuredOptions(_ preferences: Preferences, rows: [RowID],
                                model build: (RowID) -> ProviderModel) -> [SelectField<FeaturedChoice>.Option] {
        let automatic = preferences.featuredReading(.automatic, rows: rows, model: build)
        var options: [SelectField<FeaturedChoice>.Option] = [
            .init(value: .automatic, title: "Automatic", detail: automatic?.title),
        ]
        for provider in MeterProvider.allCases {
            var group: [SelectField<FeaturedChoice>.Option] = []
            for row in rows where row.provider == provider {
                let model = build(row)
                let labels = Dictionary(model.scopes.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
                let named = Set(model.scopes.map(\.kind)).count < model.scopes.count
                func add(_ base: String, key: MetricKey) {
                    group.append(.init(value: .pinned(key), title: named ? "\(base) · \(labels[key.scopeID] ?? "")" : base,
                                       section: model.fullName))
                }
                for item in model.allowances {
                    add("\(item.trackedName) left", key: item.id)
                }
                for item in model.values where preferences.featured == .pinned(item.id) {
                    add(Self.unqualified(item.reading.label), key: item.id)
                }
            }
            if case .pinned(let pin) = preferences.featured, pin.provider == provider, !group.contains(where: { $0.value == .pinned(pin) }) {
                group.append(.init(value: .pinned(pin), title: "not reporting", section: provider.displayName))
            }
            options += group
        }
        return options
    }

    /// "Actual cost this month (partial, UTC)" reads "Actual cost this month". The detail screen keeps the qualifier
    private static func unqualified(_ label: String) -> String {
        label.replacingOccurrences(of: #"\s*\([^)]*\)$"#, with: "", options: .regularExpression)
    }

    /// A disabled control dims its label to Graphical's disabled `neutral-6`
    private func row<Control: View>(_ title: String, isEnabled: Bool = true, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            // The label keeps its width; a long control value truncates instead
            Text(title)
                .themeText(.body)
                .foregroundStyle(isEnabled ? Theme.Colors.neutral10 : Theme.Colors.neutral6)
                .fixedSize()
            Spacer(minLength: Theme.Spacing.s)
            control()
        }
    }
}

private extension View {
    /// One Customize row group: 12 × 16 padding under a `neutral-3` hairline
    func section(bottom: CGFloat = Theme.Spacing.s) -> some View {
        padding(.horizontal, Theme.Spacing.m)
            .padding(.top, Theme.Spacing.s)
            .padding(.bottom, bottom)
            .frame(maxWidth: .infinity, alignment: .leading)
            .themeDivider(.top)
    }
}

/// Four accent swatches as a radio group, with the current name beside them
private struct AccentPicker: View {
    @Binding var selection: AccentChoice

    var body: some View {
        HStack(spacing: 10) {
            Text(selection.title)
                .themeText(.caption)
                .foregroundStyle(Theme.Colors.neutral7)
                .padding(.trailing, 2)
            ForEach(AccentChoice.allCases) { choice in
                let isSelected = choice == selection
                Button { selection = choice } label: {
                    Circle()
                        .fill(choice.fill)
                        .overlay { Circle().strokeBorder(choice.fillEdge, lineWidth: Theme.Border.s) }
                        .frame(width: 20, height: 20)
                        // Selected: a 2 pt surface gap, then a 1.5 pt neutral ring, as Paper draws it
                        .overlay {
                            if isSelected {
                                Circle().inset(by: -1).stroke(Theme.Colors.neutral1, lineWidth: 2)
                                Circle().inset(by: -2.75).stroke(Theme.Colors.neutral10, lineWidth: 1.5)
                            }
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(choice.title)
                .accessibilityLabel(choice.title)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Accent")
    }
}

/// Meter, Arc, and Logo previews drawn from the featured limit, so the choice shows what the menu bar will show
private struct GlyphPicker: View {
    @ObservedObject var preferences: Preferences
    let reading: FeaturedReading?

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            ForEach(Preferences.Glyph.allCases) { glyph in
                let isSelected = glyph == preferences.glyph
                let shape = RoundedRectangle(cornerRadius: Theme.Radius.m, style: .continuous)
                Button { preferences.glyph = glyph } label: {
                    VStack(spacing: 6) {
                        HStack(spacing: Theme.Spacing.xxs) {
                            Image(nsImage: MenuBarGlyph.image(glyph, reading: reading))
                                .renderingMode(.template)
                            if let number = preferences.iconNumber(reading) {
                                Text(number)
                                    .themeText(.dataLabel)
                            }
                        }
                        .foregroundStyle(Theme.Colors.neutral10)
                        Text(glyph.title)
                            .themeText(.caption)
                            .foregroundStyle(isSelected ? Theme.Colors.neutral10 : Theme.Colors.neutral7)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 11)
                    .padding(.bottom, Theme.Spacing.xs)
                    .frame(height: 56, alignment: .top)
                    .background(Theme.Colors.neutral2, in: shape)
                    .overlay {
                        if isSelected {
                            shape.inset(by: -0.75).stroke(Theme.Colors.neutral10, lineWidth: 1.5)
                        } else {
                            shape.inset(by: -Theme.Border.s / 2).stroke(Theme.Colors.edge, lineWidth: Theme.Border.s)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(glyph.title)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Menu bar icon")
    }
}

/// The caption beside Favorites. A pin ignores the order until a reorder returns it to Automatic; the caption says
/// so and offers Automatic. With no favorites there is nothing to order
enum FavoritesHint: Equatable {
    case empty
    case automatic
    case pinned

    init(favorites: [RowID], featured: FeaturedChoice) {
        self = if favorites.isEmpty { .empty } else if featured == .automatic { .automatic } else { .pinned }
    }
}

/// Favorites in order; a row joins from the star on its detail screen, as in Paper. Drag a favorite to reorder;
/// the context menu, Option-Command-Up and Down, and VoiceOver move it too. Pointer moves slide the rows with the small
/// curve; keyboard, VoiceOver, and Reduce Motion moves land at once. A hidden Codex account's favorite waits, unlisted,
/// until it is shown again
private struct FavoritesEditor: View {
    @ObservedObject var store: UsageStore
    @ObservedObject var preferences: Preferences

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Counts pointer moves, so only the update that carries one animates
    @State private var slides = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xs) {
                Text("Favorites")
                    .themeText(.body)
                    .foregroundStyle(Theme.Colors.neutral10)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                switch FavoritesHint(favorites: preferences.favorites, featured: preferences.featured) {
                case .empty: caption("Star a provider to add it")
                case .automatic: caption("Automatic features the top favorite")
                case .pinned:
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xxs) {
                        caption("Featured limit is pinned")
                        caption("·").accessibilityHidden(true)
                        Button("Use Automatic") { preferences.featured = .automatic }
                            .buttonStyle(.themeLink)
                            .accessibilityLabel("Use Automatic featured limit")
                            .accessibilityHint("Features the top favorite")
                    }
                }
            }
            .padding(.bottom, 6)
            ForEach(preferences.favorites.filter(store.rows.contains), id: \.self) { row in
                FavoriteRow(model: ProviderModel.build(row, store: store), preferences: preferences, slides: $slides)
            }
        }
        .animation(Theme.Motion.small.animation(reduceMotion: reduceMotion), value: slides)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .themeText(.caption)
            .foregroundStyle(Theme.Colors.neutral7)
    }
}

/// Paper's favorite row: mark, name, star, then the drag handle. While dragged, the row under the pointer is lifted:
/// a little larger, with the menu shadow
private struct FavoriteRow: View {
    let model: ProviderModel
    @ObservedObject var preferences: Preferences
    @Binding var slides: Int

    @State private var width: CGFloat?

    var body: some View {
        row
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .keyboardReorder { preferences.moveFavorite(model.row, by: $0) }
            .accessibilityElement(children: .contain)
            .onDrag {
                NSItemProvider(object: model.row.storageKey as NSString)
            } preview: {
                row
                    .frame(width: width)
                    .themeSurface(.menu, fill: Theme.Colors.neutral2)
                    .scaleEffect(Theme.Motion.liftScale)
                    // Room for the shadow, which the drag image would otherwise clip
                    .padding(Theme.Spacing.l)
                    .padding(.bottom, Theme.Spacing.l)
            }
            // The decoded string arrives before the drop is answered, so a drop that names no provider is refused
            .dropDestination(for: String.self) { items, _ in
                guard let raw = items.first, let dragged = RowID(storageKey: raw) else { return false }
                slides += 1
                preferences.moveFavorite(dragged, before: model.row)
                return true
            }
            .contextMenu {
                Button("Move Up") { move(by: -1) }
                Button("Move Down") { move(by: 1) }
            }
    }

    /// A menu item chosen with the pointer slides; one chosen from the keyboard lands at once
    private func move(by offset: Int) {
        if NSApp.currentEvent?.type != .keyDown { slides += 1 }
        preferences.moveFavorite(model.row, by: offset)
    }

    private var row: some View {
        HStack(spacing: Theme.Layout.rowGap) {
            ProviderMark(provider: model.provider)
            AccountName(model: model, style: .body)
                .lineLimit(1)
            Spacer()
            IconButton(icon: .starFilled, label: "Remove \(model.fullName) from favorites", tint: Theme.Colors.neutral10) {
                preferences.toggleFavorite(model.row)
            }
            .padding(-7)
            DragHandle(name: model.fullName) { preferences.moveFavorite(model.row, by: $0) }
        }
        .padding(.horizontal, Theme.Spacing.xs)
        .padding(.vertical, 6)
        .background(Theme.Colors.neutral2, in: RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous))
    }
}

/// "Additional accounts", with a card in the Favorites row shape for each tool the screen lists rows for: mark, name,
/// how many accounts show, and a chevron. Every card opens the one accounts screen. When no tool has a row to list, one
/// card names no tool and reads "None"
private struct AdditionalAccounts: View {
    let accounts: [MeterProvider: ProviderAccounts]
    let open: () -> Void

    var body: some View {
        let listed = MeterProvider.allCases.compactMap { provider in
            accounts[provider].flatMap { $0.rows.isEmpty ? nil : (provider, $0.customizeCount) }
        }
        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
            Text("Additional accounts")
                .themeText(.body)
                .foregroundStyle(Theme.Colors.neutral10)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 6)
            if listed.isEmpty {
                AccountsCard(provider: nil, detail: "None", open: open)
            }
            ForEach(listed, id: \.0) { provider, count in
                AccountsCard(provider: provider, detail: count, open: open)
            }
        }
    }
}

private struct AccountsCard: View {
    /// Nil when the accounts screen has no row to list, so the card names no tool
    let provider: MeterProvider?
    let detail: String
    let open: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: open) {
            HStack(spacing: Theme.Layout.rowGap) {
                if let provider {
                    ProviderMark(provider: provider)
                    Text(provider.displayName)
                        .themeText(.body)
                        .foregroundStyle(Theme.Colors.neutral10)
                        .fixedSize()
                    Spacer(minLength: Theme.Spacing.s)
                }
                Text(detail)
                    .themeText(.caption)
                    .foregroundStyle(Theme.Colors.neutral7)
                    .lineLimit(1)
                if provider == nil { Spacer(minLength: Theme.Spacing.s) }
                PaperIconView(icon: .chevronRight, color: Theme.Colors.neutral7)
                    .frame(width: 14, height: 14)
            }
            // Without its mark the card keeps the mark's height, so nothing moves when a second account arrives
            .frame(minHeight: Theme.Layout.markSlot)
            .padding(.horizontal, Theme.Spacing.xs)
            .padding(.vertical, 6)
            // Hover steps the card up to the shared `neutral-3` hover fill
            .animation(Theme.Motion.small.animation(reduceMotion: reduceMotion)) {
                $0.background(isHovered ? Theme.Colors.neutral3 : Theme.Colors.neutral2,
                              in: RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(provider?.displayName ?? "Additional") accounts, \(detail)")
        .accessibilityHint(provider.map { "Shows, renames, and orders \($0.displayName) accounts" }
            ?? "Opens Additional accounts, where you can add one")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
    }
}

/// Open at login, then Quit. A menu-bar-only app has no Dock menu, so Customize is where Quit lives. macOS owns the
/// login item, so the switch rereads it each time Customize opens
private struct AppSection: View {
    @ObservedObject var openAtLogin: OpenAtLogin

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                HStack {
                    Text("Open at login")
                        .themeText(.body)
                        .foregroundStyle(Theme.Colors.neutral10)
                    Spacer(minLength: Theme.Spacing.s)
                    Toggle("Open at login", isOn: Binding(get: { openAtLogin.isOn }, set: { openAtLogin.set($0) }))
                        .labelsHidden()
                        .toggleStyle(ThemeSwitchStyle())
                }
                if openAtLogin.changeFailed {
                    Text("macOS didn't accept the change.")
                        .themeText(.caption)
                        .foregroundStyle(Theme.Colors.errorText)
                } else if openAtLogin.state == .needsApproval {
                    Button(action: openAtLogin.openLoginItems) {
                        HStack(spacing: 2) {
                            Text("Waiting for your approval in System Settings")
                            PaperIconView(icon: .chevronRight, color: Theme.Colors.neutral10)
                                .frame(width: 12, height: 12)
                        }
                    }
                    .buttonStyle(.themeLink)
                    .accessibilityLabel("Open at login is waiting for your approval in System Settings")
                    .accessibilityHint("Opens System Settings")
                }
            }
            HStack {
                Spacer()
                Button { NSApp.terminate(nil) } label: {
                    HStack(spacing: Theme.Spacing.xs) {
                        Text("Quit Agent Meter")
                        Text("⌘Q")
                            .themeText(.caption)
                            .foregroundStyle(Theme.Colors.neutral7)
                            .accessibilityHidden(true)
                    }
                }
                .buttonStyle(.themeSecondary)
            }
        }
        .onAppear { openAtLogin.refresh() }
    }
}
