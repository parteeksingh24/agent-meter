import AgentTrayCore
import AppKit
import Charts
import SwiftUI

/// One provider, on the tabs it reports, in the fixed order Limits, Tokens, Cost.
/// A single tab hides the bar. Freshness lives in the footer.
struct DetailView: View {
    /// Paper's fixed order. A provider shows the tabs it reports, never reordered; one tab hides the bar
    enum Tab: String, CaseIterable, Hashable {
        case limits, tokens, cost
        var title: String {
            switch self {
            case .limits: "Limits"
            case .tokens: "Tokens"
            case .cost: "Cost"
            }
        }
    }

    struct Shape: Equatable {
        let tabs: [Tab]
        let opens: Tab
    }

    let row: RowID
    /// How the featured block opened this screen. Nil from a row, and once a chip chooses another account or resource
    @State var opening: FeaturedReading.Opening?
    @ObservedObject var store: UsageStore
    @ObservedObject var preferences: Preferences
    /// A Codex detail's Accounts row opens the accounts screen with this screen's opening and chosen tab, so it can
    /// return here as it was
    let openAccounts: (FeaturedReading.Opening?, Tab?) -> Void
    let back: () -> Void
    /// Specimens and the probe can select a tab. Nil uses `shape.opens`, so the first paint matches the shape.
    @State var tab: Tab?
    /// The limit window on screen, kept here so it outlasts a visit to Tokens or Cost
    @State private var limitWindow: MetricKey?

    var body: some View {
        VStack(spacing: 0) {
            content
            if let accounts = store.accounts[row.provider] {
                LinkRow(title: "Accounts", detail: accounts.detailSummary,
                        hint: "Shows, renames, and orders \(row.provider.displayName) accounts") { openAccounts(opening, tab) }
            }
        }
    }

    private var content: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let now = context.date
            let focus = DetailFocus(ProviderModel.build(row, store: store, now: now),
                                    saved: preferences.scopeSelection[row.provider.rawValue], opening: opening)
            let model = focus.model
            VStack(alignment: .leading, spacing: 0) {
                DetailNav(model: model, preferences: preferences, chips: focus.chips,
                          serviceStatus: ServiceDisruptions(store: store).status(for: row.provider), back: back) {
                    opening = focus.choose($0, preferences: preferences)
                }
                if focus.notReporting {
                    PinNotReporting(model: model, store: store)
                        .padding(.horizontal, Theme.Spacing.m)
                } else if let shape = Self.shape(model) {
                    let shown = Self.shownTab(chosen: tab, shape: shape)
                    if shape.tabs.count > 1 {
                        UnderlineTabs(selection: Binding(get: { shown }, set: { tab = $0 }),
                                      tabs: shape.tabs.map { .init(value: $0, title: $0.title) },
                                      accessibilityLabel: Text("\(model.name) views"))
                            .padding(.horizontal, Theme.Spacing.m)
                            .padding(.top, Theme.Spacing.xxs)
                    }
                    tabBody(shown, model: model, opensOn: focus.opensOn, now: now, underTabs: shape.tabs.count > 1)
                        .padding(.horizontal, Theme.Spacing.m)
                } else {
                    UnavailableState(model: model, store: store)
                }
            }
            .padding(.bottom, Theme.Spacing.m)
            // Limits can be off screen when its windows go, as on a sign-out, so the window is dropped here
            .onChange(of: model.limits.picker.map(\.id)) { _, offered in
                if let shown = limitWindow, !offered.contains(shown) { limitWindow = nil }
            }
        }
        .onReceive(ProbeDriver.steps) { if case .tab(let next) = $0 { tab = next } }
    }

    /// Nil means the provider cannot report yet. An account that needs the user opens Limits, which says what to do.
    /// Otherwise the provider follows its headline: an allowance opens Limits, money opens Cost, and anything else
    /// opens Tokens. A missing preferred tab opens the first.
    static func shape(_ model: ProviderModel) -> Shape? {
        guard model.isCapable else { return nil }
        var tabs: [Tab] = []
        // Limits stays while its account source is failing, so the tab explains the missing limits
        if !model.windows.isEmpty || !model.allowances.isEmpty || model.limitsRecovery != nil { tabs.append(.limits) }
        if model.series.contains(where: { Self.isTokenTab($0.key.metric) }) { tabs.append(.tokens) }
        if Self.reportsCost(model) { tabs.append(.cost) }
        guard let first = tabs.first else { return nil }
        let fromHeadline: Tab = switch model.headline {
        case .allowance: .limits
        case .value(let item): if case .money = item.reading.value { .cost } else { .tokens }
        case nil: .tokens
        }
        // A sign-in to fix, or a CLI that wasn't found or is too old, opens on the limits that explain it
        let preferred: Tab = if model.limitsRecovery?.needsUser == true || model.limitsRecovery == .notInstalled
            || model.limitsRecovery == .outdated { .limits }
            else { fromHeadline }
        return Shape(tabs: tabs, opens: tabs.contains(preferred) ? preferred : first)
    }

    /// The tab on screen. A choice the provider still reports wins. Otherwise the shape's opening tab.
    static func shownTab(chosen: Tab?, shape: Shape) -> Tab {
        if let chosen, shape.tabs.contains(chosen) { return chosen }
        return shape.opens
    }

    private static func isTokenTab(_ metric: SeriesMetric) -> Bool {
        switch metric {
        case .tokens, .inputTokens, .outputTokens, .requests: true
        default: false
        }
    }

    /// A cost series, or money the provider billed. An estimate series counts. An estimate value does not:
    /// it never takes a slot a bill could occupy.
    private static func reportsCost(_ model: ProviderModel) -> Bool {
        if model.series.contains(where: {
            if case .actualCost = $0.key.metric { true } else if case .estimatedCost = $0.key.metric { true } else { false }
        }) { return true }
        return model.values.contains { $0.role == .actualSpend }
    }

    @ViewBuilder
    private func tabBody(_ tab: Tab, model: ProviderModel, opensOn: MetricKey?, now: Date, underTabs: Bool) -> some View {
        switch tab {
        case .limits:
            limitsTab(model, opensOn: opensOn, now: now, underTabs: underTabs)
        case .tokens:
            tokensTab(model, now: now, underTabs: underTabs)
        case .cost:
            costTab(model, now: now, underTabs: underTabs)
        }
    }

    @ViewBuilder
    private func limitsTab(_ model: ProviderModel, opensOn: MetricKey?, now: Date, underTabs: Bool) -> some View {
        let rest = model.values.filter { !$0.isCycleSpend }, limits = model.limits
        VStack(alignment: .leading, spacing: 0) {
            if let failure = model.limitsRecovery {
                AccountRecovery(model: model, failure: failure, store: store)
            }
            if !model.windows.isEmpty || !limits.pools.isEmpty {
                LimitsView(model: model, store: store, now: now, underTabs: underTabs, values: rest, opensOn: opensOn,
                           window: $limitWindow)
            }
            if !limits.included.isEmpty {
                LimitSection(title: "Included usage", rows: limits.included, now: now)
                    .padding(.bottom, Theme.Spacing.xxs)
                    .padding(.top, model.windows.isEmpty ? 10 : Theme.Spacing.l)
            }
        }
    }

    @ViewBuilder
    private func tokensTab(_ model: ProviderModel, now: Date, underTabs: Bool) -> some View {
        ActivityView(model: model, unit: .tokens, store: store, now: now, underTabs: underTabs)
            .id(ActivityView.Unit.tokens)
    }

    private func costTab(_ model: ProviderModel, now: Date, underTabs: Bool) -> some View {
        ActivityView(model: model, unit: .cost, store: store, now: now, underTabs: underTabs)
            .id(ActivityView.Unit.cost)
    }
}

// MARK: - Nav bar

/// One row: back, the mark, the name with the vendor's disruption pill, favorite, and the provider's usage page, centered
/// on the 28 pt buttons. The account's plan, then resource chips, hang below the name. The pill opens the vendor's status
/// page, and the name truncates before it does
struct DetailNav: View {
    let model: ProviderModel
    @ObservedObject var preferences: Preferences
    let chips: DetailFocus.ScopeChoices?
    let serviceStatus: ProviderServiceStatus?
    let back: () -> Void
    let choose: (String) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.xs) {
            IconButton(icon: .back, label: "Back", action: back)
            ProviderMark(provider: model.provider)
                .modifier(PokeBounce())
                .frame(width: Theme.Layout.markSlot, height: Theme.Layout.iconButton)
            // The 28 pt name row already leaves 4 pt under the 20 pt name, the gap the plan and chips keep between them,
            // so they follow the row directly
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xs) {
                    AccountName(model: model)
                        .lineLimit(1)
                        .help(model.fullName)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Self.headerLabel(model))
                        .accessibilityAddTraits(.isHeader)
                    if let serviceStatus {
                        ServiceStatusButton(name: model.name, status: serviceStatus)
                    }
                }
                .frame(minHeight: Theme.Layout.iconButton)
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    if let plan = model.planName {
                        // The header's label reads it after the name
                        Text(plan)
                            .themeText(.caption)
                            .foregroundStyle(Theme.Colors.neutral7)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .accessibilityHidden(true)
                    }
                    if let chips {
                        ScopeChips(selected: chips.selected, choices: chips.choices, missing: chips.missing, choose: choose)
                    }
                }
            }
            Spacer(minLength: 0)
            FavoriteButton(row: model.row, preferences: preferences)
            if let page = model.usagePage {
                IconButton(icon: .openPage, label: "Open \(model.name) usage page") {
                    NSWorkspace.shared.open(page)
                }
            }
        }
        .padding(.leading, Theme.Spacing.xs)
        .padding(.trailing, 10)
        .padding(.top, 10)
        .padding(.bottom, chips == nil ? 0 : Theme.Spacing.xxs)
    }

    /// "Codex Personal, ChatGPT Pro 200 plan": the name, then the plan hanging under it
    static func headerLabel(_ model: ProviderModel) -> String {
        [model.fullName, model.planName.map { "\($0) plan" }].compactMap { $0 }.joined(separator: ", ")
    }
}

// MARK: - Unavailable

/// What stops a provider from reporting, in the state block every failure shares, with the step that fixes it.
/// Refresh stays in the footer; the provider's own CLI owns sign-in
struct UnavailableState: View {
    enum Shown: Equatable {
        case loading
        /// A failed read, in the block Limits draws it in, with its step
        case recovery(SourceFailure)
        case empty
    }

    let model: ProviderModel
    @ObservedObject var store: UsageStore

    // A failure reads as it does on Limits, so its step shows whether or not there are tabs
    static func shown(_ model: ProviderModel) -> Shown {
        if case .failed(let failure) = model.phase { return .recovery(failure) }
        return model.phase == .loading ? .loading : .empty
    }

    var body: some View {
        Group {
            switch Self.shown(model) {
            case .recovery(let failure):
                AccountRecovery(model: model, failure: failure, store: store)
            case .loading:
                // It starts where the block does, so a failed read's heading lands at the skeleton's top
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    SkeletonBar(width: 140, height: 40)
                    SkeletonBar(width: 220)
                        .padding(.top, Theme.Spacing.xs)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, Theme.Layout.stateBlockTop)
            case .empty:
                StateBlock(title: Self.title(model), detail: Self.detail(model), isError: model.failure?.needsUser == true)
            }
        }
        .padding(.horizontal, Theme.Spacing.m)
    }

    static func title(_ model: ProviderModel) -> String {
        switch model.phase {
        case .noSource: "No usage source"
        case .unsupported: "Nothing to read yet"
        default: "No readings yet"
        }
    }

    static func detail(_ model: ProviderModel) -> Prose {
        switch model.phase {
        case .noSource: "This build doesn't collect \(model.name) usage."
        case .unsupported: "\(model.name) reports no limits for this account right now."
        default: "They appear after the next refresh."
        }
    }
}

extension SourceFailure {
    /// What this failure needs from you, naming the CLI that owns the sign-in. A transient failure on a source that
    /// isn't `retrying` on its own waits for the user. A missing or outdated CLI's step is the block's action, so its
    /// sentence says only what the limits need
    func advice(for provider: MeterProvider, retrying: Bool = true) -> Prose {
        let cli = "the \(provider.displayName) CLI"
        let next: Prose = retrying ? "Agent Meter retries on its own." : "Refresh to try again."
        return switch self {
        case .signedOut: "Sign in with \(cli), then refresh."
        // Where it looked answers someone who has the Antigravity desktop app but not its CLI
        case .notInstalled: "Limits come from \(code: provider.executable), \(cli). Agent Meter didn’t find it on your shell’s PATH or in the usual install folders."
        // Only Antigravity's CLI can predate its usage command, so this names Antigravity's version
        case .outdated: "Limits need Antigravity CLI \(code: AntigravityUsageSource.minimumVersion) or later."
        case .permissionDenied: "The signed-in account can't read usage. Check its access with \(cli)."
        case .timedOut, .unavailable: next
        case .invalidResponse: "The provider changed its answer. " + next
        }
    }
}

// MARK: - Account recovery

/// Why the account's readings are missing and the one step that brings them back, while local history keeps updating.
/// Each provider's own CLI signs in: Agent Meter runs a browser sign-in, and hands Terminal sign-ins to you. A finished
/// sign-in still reads as checking until the account's next collection confirms it
struct AccountRecovery: View {
    struct Copy: Equatable {
        enum Action: Equatable {
            case signIn(title: String, caption: String)
            case cancel
            /// The sign-in page the CLI printed, offered beside Copy link and Cancel
            case openPage(URL)
            /// Cancel, and "Sign in with a code instead", which reveals the page and a field for the code it ends at
            case code(page: URL, status: UsageStore.CodeStatus)
            /// A command you run yourself in `terminal`, in a chip beside an outline Copy
            case command(String, terminal: TerminalApp)
            /// The vendor's page that says how to install its CLI
            case installGuide(URL)
        }

        let title: String
        /// Nil when nothing is left to say that the title and the action don't
        let detail: Prose?
        let isError: Bool
        let action: Action?

        /// What VoiceOver says when the block changes to this. An error's reason is in its first sentence, as a failed
        /// sign-in goes from waiting back to "Signed out", so it follows the title
        var announcement: String {
            guard isError, let plain = detail?.plain else { return title }
            let first = plain.range(of: ". ").map { String(plain[..<$0.lowerBound]) + "." } ?? plain
            return "\(title). \(first)"
        }
    }

    let model: ProviderModel
    let failure: SourceFailure
    @ObservedObject var store: UsageStore

    var body: some View {
        let copy = Self.copy(model, failure: failure, store: store)
        StateBlock(title: copy.title, detail: copy.detail, isError: copy.isError, action: copy.action.map(actionRow))
            // A code's progress keeps the title and says itself in the caption under the field
            .onChange(of: copy.title) { AccessibilityNotification.Announcement(copy.announcement).post() }
    }

    /// The words and the step for `model`'s block, from the store's sign-in for its row and the terminal you use
    static func copy(_ model: ProviderModel, failure: SourceFailure, store: UsageStore) -> Copy {
        // Local history counts only where its tabs show it
        copy(provider: model.provider, failure: failure, signIn: store.signIns[model.row], method: store.signInMethod(model.row),
             hasLocalHistory: model.isCapable && model.series.contains { $0.scope.kind == .machine },
             terminal: store.terminal, namesCommand: store.readsDefaultLogin(model.row), retrying: model.readsOnItsOwn,
             cancelling: store.cancellingSignIns.contains(model.row))
    }

    @ViewBuilder
    private func actionRow(_ action: Copy.Action) -> some View {
        switch action {
        case .signIn(let title, let caption):
            let heldBack = store.signInHeldBack(model.row)
            HStack(spacing: Theme.Spacing.s) {
                Button(title) { store.signIn(model.row) }
                    .buttonStyle(.themePrimary)
                    .disabled(heldBack)
                    .signInHint(Self.hint, heldBackBy: heldBack ? model.provider : nil)
                Text(heldBack ? "Another \(model.provider.displayName) sign-in is waiting" : caption)
                    .themeText(.caption)
                    .foregroundStyle(Theme.Colors.neutral7)
                    .accessibilityHidden(true)
            }
        case .cancel:
            Self.cancel(model.row, store: store)
                .buttonStyle(Self.compactOutline)
                .disabled(store.cancellingSignIns.contains(model.row))
        case .openPage(let page):
            SignInPageActions(row: model.row, provider: model.provider, page: page, store: store)
        case .code(let page, let status):
            CodeSignIn(row: model.row, provider: model.provider, page: page, status: status, store: store)
        case .command(let command, let terminal):
            CommandRow(command: command, terminal: terminal)
        case .installGuide(let page):
            HStack(spacing: Theme.Spacing.s) {
                Button("Install guide") { store.openInstallGuide(page) }
                    .buttonStyle(Self.compactOutline)
                    .accessibilityHint("Opens the install guide in your browser")
                // Unlike the other captions, VoiceOver reads this one, since the hint doesn't name the host
                Text(Self.opens(page))
                    .themeText(.caption)
                    .foregroundStyle(Theme.Colors.neutral7)
            }
        }
    }

    /// The install guide's caption, from its own address so the two never drift: "Opens code.claude.com"
    static func opens(_ page: URL) -> String { "Opens \(page.host() ?? "")" }

    static func cancel(_ row: RowID, store: UsageStore) -> some View {
        Button("Cancel") { store.cancelSignIn(row) }
            .accessibilityLabel("Cancel sign-in")
    }

    /// A lone outline button, Cancel or Install guide, as Paper's Reconnect is drawn
    static let compactOutline = ThemeButtonStyle.themeOutline(vertical: Theme.Spacing.xxs, horizontal: 10, edge: .outside)

    /// The sign-in button's VoiceOver hint. Its label already names what you sign in to
    static let hint = "Opens your browser"

    /// Why an exclusive tool's sign-in is held back, as its tooltip. The VoiceOver hint drops the period
    static func heldBack(_ provider: MeterProvider) -> String {
        "Another \(provider.displayName) sign-in is waiting. Finish or cancel it first."
    }

    /// The words for one state. Each names the provider's own CLI, and the command to run in `terminal` when the app's
    /// sign-in can't finish. Only a row that reads the default login names it: run bare in a shell, the command signs
    /// in to the login the shell finds, which for another account is the wrong one
    static func copy(provider: MeterProvider, failure: SourceFailure, signIn: UsageStore.SignIn?, method: SignInMethod?,
                     hasLocalHistory: Bool, terminal app: TerminalApp = .terminal, namesCommand: Bool = true,
                     retrying: Bool = true, cancelling: Bool = false) -> Copy {
        let history: Prose? = hasLocalHistory ? "Token history on this Mac keeps updating." : nil
        guard let method, failure == .signedOut || signIn?.isWaiting == true || signIn == .checking else {
            // The sentence says whether it retries, so the heading only names the failure
            return Copy(title: failure.status(retrying: false), detail: Self.joined(failure.advice(for: provider, retrying: retrying), history),
                        isError: failure.needsUser, action: Self.cliStep(failure, provider: provider, terminal: app))
        }
        let name = provider.displayName
        let command = method.command.terminal
        let tool = provider.signInName
        if case .waiting(let page, let code) = signIn {
            // The page, the link, and the code field go, and Cancel stays, disabled by the view
            if cancelling { return Copy(title: "Cancelling…", detail: "You can close the sign-in tab.", isError: false, action: .cancel) }
            let action: Copy.Action = if case .code = method.command.page { page.map { .code(page: $0, status: code) } ?? .cancel }
                else { page.map { .openPage($0) } ?? .cancel }
            return Copy(title: "Waiting for sign-in…", detail: "Finish in your browser.", isError: false, action: action)
        }
        if signIn == .checking {
            return Copy(title: "Checking your \(tool) account…",
                        detail: "Sign-in finished. \(provider.signInReadings.capitalizingFirst) appear once the account answers.",
                        isError: false, action: nil)
        }
        // Past the two returns above, the failure is .signedOut
        let start = Copy.Action.signIn(title: "Sign in to \(tool)", caption: "Opens your browser")
        let retry = Copy.Action.signIn(title: "Try again", caption: "Opens your browser")
        let fromTerminal: Prose = namesCommand ? " To sign in from \(app.displayName), run \(code: command), then refresh." : ""
        let (detail, action): (Prose?, Copy.Action?) = switch signIn {
        case .failed(.failed): ("\(name) couldn’t finish signing in." + fromTerminal, retry)
        case .failed(.codeDidNotWork): ("That code didn’t work. Each sign-in gives a new code.", retry)
        case .failed(.timedOut): ("Sign-in timed out before the browser finished." + fromTerminal, retry)
        case .failed(.stillSignedOut):
            ("\(name) finished, but still reports no sign-in."
                + (namesCommand && provider == .claude ? " To check from \(app.displayName), run \(code: "claude auth status")." : fromTerminal),
             retry)
        case .failed(.otherLogin):
            ("\(name) is signed in here with a login that can’t read limits, such as a company sign-in. Agent Meter keeps it instead of signing you out."
                + (namesCommand ? " To use your own \(name) account, run \(code: command) in \(app.displayName), then refresh." : ""),
             nil)
        case .failed(.notInstalled): ("\(name) wasn’t found. Install it first.", retry)
        // Only Antigravity's CLI can predate its login command
        case .failed(.needsUpdate):
            ("Signing in here needs Antigravity CLI \(code: AntigravityUsageSource.signInMinimumVersion) or later. "
                + "Run \(code: AntigravityUsageSource.updateCommand) in \(app.displayName) first.",
             retry)
        case .cancelled: ("Sign-in was cancelled." + fromTerminal, start)
        // A sentence only for a fact the title and the button don't give, so with neither there is none
        case .waiting, .checking, nil: (Self.joined(provider.signInAccount.map { "\(name) signs in with your \($0) account." }, history), start)
        }
        return Copy(title: failure.status(retrying: false), detail: detail, isError: true, action: action)
    }

    private static func joined(_ first: Prose?, _ second: Prose?) -> Prose? {
        guard let first, let second else { return first ?? second }
        return first + " " + second
    }

    /// A missing CLI's install guide, or the command that updates an outdated one. Only Antigravity's CLI can predate
    /// its usage command, so an outdated CLI is Antigravity's
    private static func cliStep(_ failure: SourceFailure, provider: MeterProvider, terminal: TerminalApp) -> Copy.Action? {
        switch failure {
        case .notInstalled: .installGuide(provider.installGuide)
        case .outdated: .command(AntigravityUsageSource.updateCommand, terminal: terminal)
        default: nil
        }
    }
}

/// A command to run yourself: the command in a chip, an outline Copy, and where to run it. The caption drops under the
/// row when the row doesn't fit
struct CommandRow: View {
    let command: String
    let terminal: TerminalApp

    var body: some View {
        let caption = Text(Self.caption(terminal))
            .themeText(.caption)
            .foregroundStyle(Theme.Colors.neutral7)
            .accessibilityHidden(true)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.xs) {
                controls
                // Paper puts the caption 12 pt from Copy, as a sign-in caption sits from its button
                caption.padding(.leading, Theme.Spacing.xxs)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                controls
                caption
            }
        }
    }

    private var controls: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Text("\(code: command)" as Prose, style: .dataCaption)
                .themeText(.dataCaption)
                .foregroundStyle(Theme.Colors.neutral10)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, Theme.Layout.controlInset)
                .padding(.vertical, Theme.Spacing.xs)
                .themeSurface(.code)
            CopyButton(title: "Copy", copying: command, label: Self.label(command), announcement: "Command copied")
                .buttonStyle(SignInPageActions.outline)
                .accessibilityHint(Self.hint(terminal))
        }
    }

    static func caption(_ terminal: TerminalApp) -> String { "Run in \(terminal.displayName), then refresh" }
    static func label(_ command: String) -> String { "Copy \(command)" }
    static func hint(_ terminal: TerminalApp) -> String { "Run it in \(terminal.displayName), then refresh" }
}

extension View {
    /// A sign-in control's VoiceOver hint, or, while another of the provider's sign-ins holds it back, why, with a tooltip
    /// saying the same. `.help` also sets the hint, so a control that isn't held back gets no tooltip rather than an
    /// empty one
    @ViewBuilder
    func signInHint(_ hint: String, heldBackBy provider: MeterProvider?) -> some View {
        if let provider {
            let reason = AccountRecovery.heldBack(provider)
            help(reason)
                .accessibilityHint(String(reason.dropLast()))
        } else {
            accessibilityHint(hint)
        }
    }
}

/// Copies text, a sign-in link or a command, and reads "Copied" for two seconds, in the width of its longer label, so
/// what sits beside it never moves. A link underlines both labels and holds them to its leading edge
struct CopyButton: View {
    enum Look { case button, link }

    let title: String
    let copying: String
    /// Nil when the caller sets the VoiceOver label itself
    var label: String?
    let announcement: String
    var look = Look.button
    @State private var copied = false

    var body: some View {
        let button = Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(copying, forType: .string)
            copied = true
            AccessibilityNotification.Announcement(announcement).post()
        } label: {
            ZStack(alignment: look == .link ? .leading : .center) {
                face(Text(title)).opacity(copied ? 0 : 1)
                face(Text("Copied")).opacity(copied ? 1 : 0)
            }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
        if let label { button.accessibilityLabel(label) } else { button }
    }

    @ViewBuilder
    private func face(_ text: Text) -> some View {
        if look == .link { text.linkUnderline() } else { text }
    }
}

/// The printed sign-in page's row: a primary Open sign-in page, then outline Copy link and Cancel. Copy link is for
/// another browser or profile. Codex's page redirects to 127.0.0.1 on this Mac, so only Claude's manual page, which
/// ends at a code, can finish elsewhere
private struct SignInPageActions: View {
    let row: RowID
    let provider: MeterProvider
    let page: URL
    let store: UsageStore

    /// Beside the primary button, the outline buttons take its 32 pt height and inside edge
    static let outline = ThemeButtonStyle.themeOutline(vertical: Theme.Spacing.xs, horizontal: 10, edge: .inside)

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Button("Open sign-in page") { store.openSignInPage(row) }
                .buttonStyle(.themePrimary)
                .accessibilityLabel("Open \(provider.signInName) sign-in page")
                .accessibilityHint("Opens it in your browser")
            CopyButton(title: "Copy link", copying: page.absoluteString, label: "Copy sign-in link", announcement: "Sign-in link copied")
                .buttonStyle(Self.outline)
            AccountRecovery.cancel(row, store: store)
                .buttonStyle(Self.outline)
        }
    }
}

/// The line under a sign-in code's field, which says where the code stands
enum SignInCodeNote: Equatable {
    case idle, incomplete, checking, rejected

    /// `incomplete` when the last Submit sent nothing, because the draft isn't a whole code
    init(status: UsageStore.CodeStatus, incomplete: Bool) {
        if incomplete {
            self = .incomplete
            return
        }
        self = switch status {
        case .notSent: .idle
        case .sent: .checking
        case .rejected: .rejected
        }
    }

    var text: String {
        switch self {
        case .idle: "Sign in on the page, then paste the code it shows."
        case .incomplete: "That isn’t a full code. Copy the whole code from the page."
        case .checking: "Checking code…"
        case .rejected: "That code didn’t work. Copy the full code and try again."
        }
    }

    var isError: Bool { self == .incomplete || self == .rejected }
}

/// A sign-in whose printed page ends at a code you paste back. The CLI opens your browser itself, so this starts as
/// Cancel and a link. The link, or a code already sent, shows the page's row and a field for the code. The draft lives
/// only here, so it goes with this view when the sign-in stops waiting, and is never logged
private struct CodeSignIn: View {
    let row: RowID
    let provider: MeterProvider
    let page: URL
    let status: UsageStore.CodeStatus
    let store: UsageStore

    @Environment(\.accentChoice) private var accent
    @State private var usingCode = false
    @State private var draft = ""
    /// The last Submit sent nothing, because the draft isn't a whole code. Editing it clears this
    @State private var incomplete = false
    @FocusState private var focus: Part?
    @AccessibilityFocusState private var linkVoiceOverFocused: Bool

    private enum Part: Hashable {
        case link, field
    }

    private var note: SignInCodeNote { SignInCodeNote(status: status, incomplete: incomplete) }

    var body: some View {
        // A code under way never hides behind the link
        if usingCode || status != .notSent {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                SignInPageActions(row: row, provider: provider, page: page, store: store)
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    HStack(spacing: Theme.Spacing.xs) {
                        field
                        Button("Submit code", action: submit)
                            .buttonStyle(SignInPageActions.outline)
                            .disabled(status == .sent || draft.allSatisfy(\.isWhitespace))
                    }
                    Text(note.text)
                        .themeText(.caption)
                        .foregroundStyle(note.isError ? Theme.Colors.errorText : Theme.Colors.neutral7)
                        .lineLimit(1)
                }
            }
            .onChange(of: status) { _, status in
                guard status == .rejected else { return }
                AccessibilityNotification.Announcement(SignInCodeNote.rejected.text).post()
                // Back in the field with the turned-down code selected, so the next paste replaces it
                DispatchQueue.main.async {
                    focus = .field
                    DispatchQueue.main.async { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
                }
            }
        } else {
            HStack(spacing: Theme.Spacing.s) {
                AccountRecovery.cancel(row, store: store)
                    .buttonStyle(AccountRecovery.compactOutline)
                Button("Sign in with a code instead") {
                    usingCode = true
                    DispatchQueue.main.async { focus = .field }
                }
                .buttonStyle(.themeLink)
                .focused($focus, equals: .link)
                .accessibilityFocused($linkVoiceOverFocused)
                .accessibilityHint("Shows the sign-in page and a field for the code it gives you")
            }
        }
    }

    /// The `field` surface at the buttons' 32 pt height, with the accent ink edge while it holds focus
    private var field: some View {
        let editable = status != .sent
        let edge: ThemeColor? = if focus == .field { accent.ink } else if editable { nil } else { Theme.Colors.neutral4.transparent() }
        return TextField("Sign-in code", text: $draft, prompt: Text("Paste the code"))
            .textFieldStyle(.plain)
            .themeText(.caption)
            .foregroundStyle(editable ? Theme.Colors.neutral10 : Theme.Colors.neutral6)
            .frame(height: Theme.TextStep.xs.lineHeight)
            .padding(.horizontal, Theme.Layout.controlInset)
            .padding(.vertical, Theme.Spacing.xs)
            .themeSurface(.field, edge: edge, edgePlacement: .inside)
            .disabled(!editable)
            .focused($focus, equals: .field)
            .onSubmit(submit)
            // Escape folds back to the link only before a code goes. After that the entry stays, and Escape passes on to
            // the panel, which goes back. An exit command here would take Escape even when given no action
            .onKeyPress(.escape) {
                guard status == .notSent else { return .ignored }
                fold()
                return .handled
            }
            .onChange(of: draft) { incomplete = false }
            .accessibilityLabel("Sign-in code")
    }

    private func fold() {
        usingCode = false
        incomplete = false
        DispatchQueue.main.async {
            focus = .link
            linkVoiceOverFocused = true
        }
    }

    private func submit() {
        guard !draft.allSatisfy(\.isWhitespace) else { return }
        let sent = store.submitSignInCode(row, draft)
        incomplete = !sent
        AccessibilityNotification.Announcement(sent ? SignInCodeNote.checking.text : SignInCodeNote.incomplete.text).post()
    }
}

extension MeterProvider {
    /// What you sign in to: Claude, not its CLI, Claude Code
    var signInName: String { self == .claude ? "Claude" : displayName }

    /// The account the sign-in uses, where its name differs from the product's: Codex signs in with ChatGPT
    var signInAccount: String? {
        switch self {
        case .codex: "ChatGPT"
        case .antigravity: "Google"
        case .claude, .grok: nil
        }
    }

    /// What signing in brings back
    var signInReadings: String { "limits" }

    /// The vendor's page that shows its CLI's install command, each checked on Dec 11, 2026
    var installGuide: URL {
        switch self {
        case .claude: URL(string: "https://code.claude.com/docs/en/quickstart")!
        case .codex: URL(string: "https://learn.chatgpt.com/docs/codex/cli")!
        case .grok: URL(string: "https://docs.grok.com/build/overview")!
        case .antigravity: URL(string: "https://antigravity.google/docs/getting-started/?tab=cli")!
        }
    }
}

private extension String {
    var capitalizingFirst: String { prefix(1).uppercased() + dropFirst() }
}

/// Paper's state block under the tabs: a heading title over a body detail, with at most one action. The title takes
/// the error text color only when you must act
struct StateBlock<Action: View>: View {
    let title: String
    let detail: Prose?
    let isError: Bool
    var action: Action?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
            Text(title)
                .themeText(.heading)
                .foregroundStyle(isError ? Theme.Colors.errorText : Theme.Colors.neutral10)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(detail, style: .body)
                    .themeText(.body)
                    .foregroundStyle(Theme.Colors.neutral8)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // The stack's gap and this inset put the action 16 pt under the heading or the sentence alike
            if let action {
                action
                    .padding(.top, Theme.Spacing.s)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, Theme.Layout.stateBlockTop)
        .padding(.bottom, Theme.Spacing.xs)
    }
}

/// Copy whose code spans, a command or a version, draw in the data face. Only `\(code:)` marks a span, so an
/// interpolated name or path is always literal text
struct Prose: Equatable, ExpressibleByStringInterpolation {
    struct Span: Equatable {
        var text: String
        let isCode: Bool

        /// The text as drawn. A command's spaces don't break, so a line never ends inside `agy login`
        var drawn: String { isCode ? text.replacingOccurrences(of: " ", with: "\u{00A0}") : text }
    }

    private(set) var spans: [Span] = []

    var plain: String { spans.map(\.text).joined() }

    init(stringLiteral value: String) {
        append(value, isCode: false)
    }

    init(stringInterpolation: Interpolation) {
        spans = stringInterpolation.prose.spans
    }

    static func + (lhs: Prose, rhs: Prose) -> Prose {
        rhs.spans.reduce(into: lhs) { $0.append($1.text, isCode: $1.isCode) }
    }

    /// Joins a span to the last one of its kind, so equal copy compares equal however it was built
    private mutating func append(_ text: String, isCode: Bool) {
        guard !text.isEmpty else { return }
        if spans.last?.isCode == isCode { spans[spans.count - 1].text += text } else { spans.append(Span(text: text, isCode: isCode)) }
    }

    struct Interpolation: StringInterpolationProtocol {
        fileprivate var prose = Prose(stringLiteral: "")

        init(literalCapacity: Int, interpolationCount: Int) {}

        mutating func appendLiteral(_ literal: String) { prose.append(literal, isCode: false) }

        mutating func appendInterpolation(_ value: some CustomStringConvertible) { prose.append(value.description, isCode: false) }

        mutating func appendInterpolation(code: String) { prose.append(code, isCode: true) }

        mutating func appendInterpolation(_ value: Prose) { prose = prose + value }
    }
}

extension Text {
    /// Prose with its code spans in the data face at the surrounding style's size. Apply `style` with `.themeText` as
    /// usual, for the line height and the rest of the text
    init(_ prose: Prose, style: Theme.TextStyle) {
        // Geist Mono's common ligatures draw "--" in one cell over the space before it, so `grok login --oauth` would
        // read "login--oauth". A command shows every character it has
        let data = Theme.TextStyle(role: .data, step: style.step, weight: style.weight).nsFont
        let literal = data.fontDescriptor.addingAttributes([.featureSettings: [[
            NSFontDescriptor.FeatureKey.typeIdentifier: kLigaturesType, .selectorIdentifier: kCommonLigaturesOffSelector,
        ]]])
        let code = Font((NSFont(descriptor: literal, size: data.pointSize) ?? data) as CTFont)
        self = prose.spans.reduce(Text(verbatim: "")) { text, span in
            Text("\(text)\(span.isCode ? Text(verbatim: span.drawn).font(code) : Text(verbatim: span.drawn))")
        }
    }
}

extension StateBlock where Action == Never {
    init(title: String, detail: Prose?, isError: Bool) {
        self.init(title: title, detail: detail, isError: isError, action: nil)
    }
}

// MARK: - Values

extension ValueItem {
    /// A billing period longer than a day: "Cycle Sep 22 – Oct 21"
    var period: UsagePeriod? {
        switch reading.value {
        case .money(_, _, let period?), .count(_, _, let period?):
            period.end.timeIntervalSince(period.start) > 86_400 ? period : nil
        default: nil
        }
    }
}

extension ValueItem {
    /// Actual or estimated spend over a billing cycle
    var isCycleSpend: Bool {
        guard case .money(_, let role, _) = reading.value, role == .actualSpend || role == .estimatedSpend else { return false }
        return period != nil && !(period?.isMonthToDate ?? false)
    }
}
