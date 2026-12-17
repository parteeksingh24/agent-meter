import AgentTrayCore
import AppKit
import SwiftUI

/// The Additional accounts screen, opened from Customize or from a detail's Accounts row. Screen-level copy is generic;
/// each tool with accounts is a group, its mark and name over its rows, with its own "Add account…" in the header. A
/// tool with no additional account shows its header alone. With several homes, drag a row to reorder; the context menu,
/// Option-Command-Up and Down, and VoiceOver move it too. Pointer moves slide the rows as Favorites' do; keyboard,
/// VoiceOver, and Reduce Motion moves land at once.
/// "Add account…" lists its new row already waiting, dashed, with Cancel focused. "Use existing folder…" in the footer
/// registers a folder you pick for the tool you choose. Every list change lands at once
struct AccountsView: View {
    @ObservedObject var store: UsageStore
    @ObservedObject var preferences: Preferences
    let back: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The order a pointer move asked for. The catalog saves it before the list rereads, so the slide waits for the
    /// update that brings this order rather than the one that asked
    @State private var slidingTo: [AccountID]?
    /// Specimens can open a waiting row's code entry, as its "Sign in with a code instead" link does
    var codeEntry: AccountID? = nil
    @State private var anchor = MenuAnchor()
    @State private var footerAnchor = MenuAnchor()
    /// Keyboard and VoiceOver focus on a tool's "Add account…", which takes it when the row it added goes, or its list
    @FocusState private var addFocus: MeterProvider?
    @AccessibilityFocusState private var addVoiceOverFocus: MeterProvider?

    private var providers: [MeterProvider] { MeterProvider.allCases.filter { store.accounts[$0] != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                IconButton(icon: .back, label: "Back", action: back)
                Text("Additional accounts")
                    .themeText(.title)
                    .foregroundStyle(Theme.Colors.neutral10)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
            }
            .padding(.leading, Theme.Spacing.xs)
            .padding(.trailing, Theme.Spacing.m)
            .padding(.top, 10)
            .padding(.bottom, Theme.Spacing.xxs)

            VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                // Says what the screen and its switches are for, once and for every tool, as Login Items' section does
                Text("Track several accounts per tool. Switched-off accounts leave the panel and stop updating.")
                    .themeText(.caption)
                    .foregroundStyle(Theme.Colors.neutral7)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(providers, id: \.self) { provider in
                    group(provider)
                }
                if store.accountChangeFailed {
                    caption("That change didn't save. Try again.", error: true)
                }
            }
            .padding(.horizontal, Theme.Spacing.m)
            .padding(.top, Theme.Spacing.m)
            .padding(.bottom, Theme.Spacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .themeDivider(.top)

            footer
        }
        .background(MenuAnchorView(anchor: anchor).allowsHitTesting(false))
        // The rows that held focus are gone with a tool's list, so its "Add account…" takes it
        .onChange(of: Set(providers.filter { store.accounts[$0]?.rows.isEmpty == true })) { before, after in
            if let emptied = after.subtracting(before).first { focusAdd(emptied) }
        }
        // An add that ended without an account took its row, and the Cancel that held focus, with it. One that kept an
        // account another row shows leaves focus where any kept add does
        .onChange(of: store.adds) { before, after in
            for provider in providers where after[provider] != before[provider] {
                guard let add = after[provider] else { continue }
                if add.isDiscarded { focusAdd(provider) }
                if let notice = add.notice(for: provider) { AccessibilityNotification.Announcement(notice).post() }
            }
        }
    }

    /// One tool: its header with "Add account…", its rows, the pinned note when there is one, then why its last add
    /// added nothing or which row already shows the account it added, or why it can't add at all
    private func group(_ provider: MeterProvider) -> some View {
        let rows = store.accounts[provider]?.rows ?? []
        let order = rows.map(\.id)
        let pinned = pinnedAccount(rows, provider: provider)
        let block = store.addBlock(provider)
        return VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Layout.rowGap) {
                ProviderMark(provider: provider)
                Text(provider.displayName)
                    .themeText(.body)
                    .foregroundStyle(Theme.Colors.neutral10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                addButton(provider, block: block)
            }
            ForEach(rows) { row in
                AccountRow(account: row.account, store: store, isPinned: row.id == pinned?.id, position: row.position,
                           opensCodeEntry: codeEntry == row.id,
                           move: { move(row.id, in: provider, by: $0, slides: $1) }, drop: { drop($0, on: row.id, in: provider) })
            }
            if let pinned {
                // A hidden account stops collecting, and its pin would then feature nothing
                caption(pinned.pinnedNote, error: false)
            }
            if let add = store.adds[provider], let notice = add.notice(for: provider) {
                caption(notice, error: add.isDiscarded)
            } else if let guidance = block?.guidance(for: provider) {
                caption(guidance, error: false)
            }
        }
        .animation(order == slidingTo ? Theme.Motion.small.animation(reduceMotion: reduceMotion) : nil, value: order)
        .onChange(of: order) { slidingTo = nil }
    }

    /// The tool's "Add account…". The group names the tool, so the button doesn't; VoiceOver can reach it without
    /// passing the header, so its label does
    private func addButton(_ provider: MeterProvider, block: AccountAdd.Block?) -> some View {
        let name = provider.displayName
        let help = block?.reason(for: provider) ?? "Opens your browser to sign in to another \(name) account."
        return Button { store.addAccount(provider) } label: { AddAccountLabel() }
            .buttonStyle(.themeSecondaryGlyph)
            .disabled(block != nil)
            .accessibilityLabel("Add \(name) account")
            .help(help)
            .accessibilityHint(String(help.dropLast()))
            .focused($addFocus, equals: provider)
            .accessibilityFocused($addVoiceOverFocus, equals: provider)
    }

    private func caption(_ text: String, error: Bool) -> some View {
        Text(text)
            .themeText(.caption)
            .foregroundStyle(error ? Theme.Colors.errorText : Theme.Colors.neutral7)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// "Use existing folder…" asks which tool, then which folder, for a home you already keep, such as `~/.codex-work`
    private var footer: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Text("Already signed in somewhere else?")
                .themeText(.caption)
                .foregroundStyle(Theme.Colors.neutral7)
                .accessibilityHidden(true)
            Button(action: chooseTool) {
                HStack(spacing: Theme.Spacing.xxs) {
                    Text("Use existing folder…").linkUnderline()
                    PaperIconView(icon: .chevronDown, color: Theme.Colors.neutral7)
                        .frame(width: 10, height: 10)
                }
                .background(MenuAnchorView(anchor: footerAnchor))
            }
            .buttonStyle(.themeLinkMedium)
            .help("Add a folder a tool already signs in from, such as ~/.codex-work.")
            .accessibilityHint("Choose a tool, then a folder it already signs in from, such as ~/.codex-work")
        }
        .padding(.vertical, Theme.Spacing.s)
        .padding(.horizontal, Theme.Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .themeDivider(.top)
    }

    private func chooseTool() {
        let tools = providers
        MenuPanel.open(options: tools.map { MenuOption(title: "\($0.displayName)…") }, selected: nil,
                       label: Text("Use existing folder"), below: footerAnchor.view) { chooseHome(for: tools[$0]) }
    }

    private func focusAdd(_ provider: MeterProvider) {
        DispatchQueue.main.async {
            addFocus = provider
            addVoiceOverFocus = provider
        }
    }

    /// The account a featured pin names. Automatic follows whatever is shown instead
    private func pinnedAccount(_ rows: [ProviderAccounts.Row], provider: MeterProvider) -> ProviderAccount? {
        guard case .pinned(let key) = preferences.featured, key.provider == provider else { return nil }
        return rows.first { row in
            row.account.isShown && store.snapshots(for: .account(provider, row.id)).contains { $0.scopes.contains { $0.id == key.scopeID } }
        }?.account
    }

    private func move(_ id: AccountID, in provider: MeterProvider, by offset: Int, slides: Bool) {
        guard let ids = store.accounts[provider]?.order(moving: id, by: offset) else { return }
        if slides { slidingTo = ids }
        store.orderAccounts(ids, for: provider)
    }

    private func drop(_ dragged: AccountID, on target: AccountID, in provider: MeterProvider) -> Bool {
        guard let ids = store.accounts[provider]?.order(dropping: dragged, on: target) else { return false }
        slidingTo = ids
        store.orderAccounts(ids, for: provider)
        return true
    }

    /// A folder picker over hidden folders, since homes such as `~/.codex-work` usually are
    private func chooseHome(for provider: MeterProvider) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.prompt = "Add"
        panel.message = "Choose a \(provider.displayName) folder you already use. Agent Meter reads it as a separate account."
        NSApp.activate()
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            store.addHome(url, for: provider)
        }
    }
}

/// Paper's "+ Add account…": the plus glyph in the label's color, then the label
private struct AddAccountLabel: View {
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: Theme.Spacing.xxs) {
            PaperIconView(icon: .plus, color: isEnabled ? Theme.Colors.neutral10 : Theme.Colors.neutral6)
                .frame(width: 12, height: 12)
            Text("Add account…")
        }
    }
}

/// Paper's account row: name over plan and home, then the show switch, and the drag handle when there is more than one
/// row. The group header carries the mark, so the row doesn't repeat it. The caption ends with the sign-in a signed-out
/// shown home needs, then a Rename link that shows while the row is hovered or holds keyboard focus. Hidden, Rename keeps
/// its focus stop and lends its room to the home; VoiceOver finds Rename as an action on the name instead.
/// While its browser sign-in waits, Cancel takes the switch's place and the sign-in's links follow under the row. The
/// account "Add account…" just made has no fill yet, only a dashed outline, and once its sign-in finishes it checks who
/// signed in with no controls at all. A cancel uses that same layout at once, captioned "Cancelling…", until the row
/// leaves or the login turns out to have landed
private struct AccountRow: View {
    let account: ProviderAccount
    @ObservedObject var store: UsageStore
    /// Featured limit is pinned to this account, so hiding it is held back
    let isPinned: Bool
    /// Where the row sits among several. A lone row has none, so it neither drags nor offers moves
    let position: ProviderAccounts.Position?
    /// A waiting sign-in's code entry starts open, for specimens
    let opensCodeEntry: Bool
    /// Moves the row by an offset; the flag says whether the rows slide
    let move: (Int, Bool) -> Void
    let drop: (AccountID) -> Bool

    @Environment(\.accentChoice) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var renaming = false
    @State private var draft = ""
    @State private var width: CGFloat?
    @State private var isHovered = false
    /// The switch's value from a click until a published list carries that click's save. The saved value arrives after
    /// the catalog writes, outside the click's transaction, so the switch shows the click at once and slides with it
    @State private var pendingShown: Bool?
    @FocusState private var fieldFocused: Bool
    /// The part of the row holding keyboard focus, if any
    @FocusState private var focus: Part?
    @AccessibilityFocusState private var voiceOverFocus: Part?

    fileprivate enum Part: Hashable {
        case row, signIn, cancel, openPage, copyLink, rename, show
    }

    private var provider: MeterProvider { account.instance.provider }
    private var rowID: RowID { .account(provider, account.id) }
    private var signInState: UsageStore.SignIn? { store.signIns[rowID] }
    private var isWaiting: Bool { signInState?.isWaiting == true }
    /// The account "Add account…" just made, whose first sign-in is running
    private var isAdding: Bool { store.adds[provider] == .signingIn(account.id) }
    /// Cancel was pressed and this sign-in has not settled. It wins over waiting and over checking
    private var isCancelling: Bool { store.cancellingSignIns.contains(rowID) }
    /// The new account's sign-in finished, and the add is reading who signed in before it keeps the account
    private var isChecking: Bool { isAdding && !isWaiting && !isCancelling }
    /// Neither Rename nor the switch while a sign-in waits, a cancel has not settled, or a new account is checked
    private var isBusy: Bool { isWaiting || isChecking || isCancelling }

    var body: some View {
        row
            .background { card }
            .onHover { isHovered = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            // The list that carries this click's save, or its failure, takes over; a removed account has nothing to show
            .onReceive(store.$accounts.dropFirst()) { accounts in
                guard let pending = pendingShown else { return }
                let saved = accounts[provider]?.account(id: account.id)
                if saved?.settles(pending, failed: store.accountChangeFailed) ?? true { pendingShown = nil }
            }
            // "Add account…" lands on the account it made, at the Cancel of its waiting sign-in
            .onAppear {
                guard isAdding else { return }
                focusLater(.cancel)
            }
            .onChange(of: isCancelling) { _, cancelling in
                if cancelling {
                    AccessibilityNotification.Announcement("Cancelling sign-in").post()
                    // Cancel held focus. The row is the focus stop left once its controls go, as while checking
                    focusLater(.row)
                }
            }
            .onChange(of: isChecking) { _, checking in
                if checking { AccessibilityNotification.Announcement("Checking account").post() }
            }
            // A name being edited keeps the arrows for the field
            .keyboardReorder { if !renaming { move($0, false) } }
            .focused($focus, equals: .row)
            .accessibilityElement(children: .contain)
            .modifier(RowDrag(enabled: position != nil && !isBusy, id: account.id, drop: drop) {
                row
                    .frame(width: width)
                    .themeSurface(.menu, fill: Theme.Colors.neutral2)
                    .scaleEffect(Theme.Motion.liftScale)
                    .padding(Theme.Spacing.l)
                    .padding(.bottom, Theme.Spacing.l)
            })
            // Move Up and Down are the reorder for a pointer that can't drag
            .contextMenu {
                Button("Rename") { startRenaming() }
                if let position {
                    Button("Move Up") { menuMove(-1) }
                        .keyboardShortcut(.upArrow, modifiers: [.option, .command])
                        .disabled(position.isFirst)
                    Button("Move Down") { menuMove(1) }
                        .keyboardShortcut(.downArrow, modifiers: [.option, .command])
                        .disabled(position.isLast)
                }
                if account.instance.origins == [.registeredHome] {
                    Divider()
                    Button("Remove") { store.removeHome(account.instance.home, for: provider) }
                }
            }
    }

    /// The new account has no fill until its sign-in lands: a dashed outline in the missing-data dash. Every other row
    /// is a `neutral-2` card that steps up to the shared `neutral-3` hover fill
    @ViewBuilder
    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous)
        if isAdding {
            shape.inset(by: Theme.Border.s / 2)
                .stroke(Theme.Calendar.missingOutline, style: StrokeStyle(lineWidth: Theme.Border.s, dash: Theme.Calendar.missingDash))
        } else {
            shape.fill(isHovered ? Theme.Colors.neutral3 : Theme.Colors.neutral2)
                .animation(hoverAnimation, value: isHovered)
        }
    }

    /// A menu item chosen with the pointer slides; one chosen from the keyboard lands at once
    private func menuMove(_ offset: Int) {
        move(offset, NSApp.currentEvent?.type != .keyDown)
    }

    private var displayName: String { account.displayName }

    /// Why the show switch takes no clicks, as its VoiceOver hint. A same-account home stays hidden while its twin
    /// shows; the pinned account stays shown, its switch held on
    private var switchHold: String? {
        if let twin = account.sameAccountAs { return "Same account as \(twin), so it stays hidden." }
        if isPinned { return "Featured limit is pinned to this account, so it stays shown. Choose another featured limit to hide it." }
        return nil
    }

    /// Rename shows for the pointer or for keyboard focus anywhere in the row, except while a sign-in waits, when the
    /// caption says so instead
    private var showsRename: Bool { !isBusy && (isHovered || focus != nil) }

    /// The pointer's hover eases with the small curve. Focus lands at once, as keyboard changes do
    private var hoverAnimation: Animation? {
        focus == nil ? Theme.Motion.small.animation(reduceMotion: reduceMotion) : nil
    }

    /// The row's content. Its fill is the caller's: the hover-aware card in the list, the menu surface while dragged
    private var row: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Layout.rowGap) {
                label
                if isWaiting, !isCancelling {
                    Button("Cancel") { store.cancelSignIn(rowID) }
                        .buttonStyle(AccountRecovery.compactOutline)
                        .focused($focus, equals: .cancel)
                        .accessibilityFocused($voiceOverFocus, equals: .cancel)
                        .accessibilityLabel("Cancel sign-in to \(displayName)")
                        .accessibilityHint(isAdding ? "Finish in your browser, or cancel to remove this new account" : "Finish in your browser")
                } else if !isChecking, !isCancelling {
                    showSwitch
                    if position != nil {
                        DragHandle(name: displayName) { move($0, false) }
                    }
                }
            }
            if case .waiting(let page?, let code) = signInState, !isCancelling {
                signInLinks(page: page, code: code)
            }
        }
        .padding(.vertical, Theme.Spacing.xs)
        .padding(.horizontal, Theme.Spacing.s)
    }

    /// The name over the caption, held to one line each
    private var label: some View {
        VStack(alignment: .leading, spacing: 0) {
            if renaming {
                // Opens on the name, selected, as Finder's rename does. Held to the name's line with a 1 pt inside
                // edge, and its inset sits outside the name's lane, so nothing moves when editing starts
                let field = RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous)
                TextField(account.displayName, text: $draft)
                    .textFieldStyle(.plain)
                    .themeText(.body)
                    .foregroundStyle(Theme.Colors.neutral10)
                    .focused($fieldFocused)
                    .frame(height: Theme.TextStep.s.lineHeight)
                    .padding(.horizontal, Theme.Spacing.xxs)
                    .background(Theme.Surface.field.spec.fill, in: field)
                    .overlay { field.strokeBorder(accent.ink, lineWidth: Theme.Border.s) }
                    .padding(.horizontal, -Theme.Spacing.xxs)
                    .onSubmit(commit)
                    .onExitCommand { renaming = false }
                    .onChange(of: fieldFocused) { _, focused in
                        if focused {
                            DispatchQueue.main.async { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
                        } else {
                            commit()
                        }
                    }
                    .accessibilityLabel("Account name")
            } else {
                Text(displayName)
                    .themeText(.body)
                    .foregroundStyle(Theme.Colors.neutral10)
                    .help(displayName)
                    .onTapGesture(count: 2, perform: startRenaming)
                    // The Rename link leaves the accessibility tree while it is hidden, so VoiceOver renames here
                    .accessibilityAction(named: "Rename", startRenaming)
                    // A waiting row reads as one phrase, "Account 2, waiting for sign-in"
                    .accessibilityLabel(isCancelling ? "\(displayName), cancelling sign-in"
                        : isWaiting ? "\(displayName), waiting for sign-in"
                        : isChecking ? "\(displayName), checking account" : displayName)
            }
            captionLine
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The plan or state, then the home. The state alone takes the error color. The home gives way in the middle first,
    /// since homes differ at their ends; then the plan or state at its tail. Sign in and Rename never do
    private var captionLine: some View {
        let caption = account.rowCaption(cancelling: isCancelling, waiting: isWaiting, checking: isChecking)
        return HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xxs) {
            if let status = caption.status {
                (Text(status).foregroundStyle(caption.isError ? Theme.Colors.errorText : Theme.Colors.neutral7)
                    + Text(" ·").foregroundStyle(Theme.Colors.neutral7))
                    .themeText(.caption)
                    .truncationMode(.tail)
                    .layoutPriority(1)
            }
            HuggingMiddleTruncation(text: caption.path)
                .themeText(.caption)
                .foregroundStyle(Theme.Colors.neutral7)
                .help(caption.path)
            if !isChecking, !isCancelling { signIn }
            if !renaming && !isBusy {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xxs) {
                    separator
                    Button(action: startRenaming) { Text("Rename").linkUnderline() }
                        .buttonStyle(.themeLink)
                        .focused($focus, equals: .rename)
                        .accessibilityLabel("Rename \(displayName)")
                }
                // Only the pointer's hover fades it. Focus arriving or leaving, after Escape or Return too, lands
                // at once. The layout below never animates
                .opacity(showsRename ? 1 : 0)
                .animation(Theme.Motion.small.animation(reduceMotion: reduceMotion), value: isHovered)
                // Hidden, it gives its room to the home first, so a home never truncates beside blank space.
                // Shown, it takes its whole width back
                .fixedSize(horizontal: showsRename, vertical: false)
                .layoutPriority(showsRename ? 0 : -1)
            }
        }
        // A waiting or checking row's name already says so
        .accessibilityHidden(isBusy)
    }

    private var showSwitch: some View {
        Toggle("Show \(displayName) in panel", isOn: Binding(get: { pendingShown ?? account.isShown }, set: {
            pendingShown = $0
            store.setAccountShown($0, for: account.id)
        }))
            .labelsHidden()
            .toggleStyle(ThemeSwitchStyle(held: isPinned))
            .disabled(switchHold != nil)
            .focused($focus, equals: .show)
            .help(account.showHelp(isPinned: isPinned))
            .accessibilityHint(switchHold ?? "")
    }

    private var separator: some View {
        Text("·")
            .themeText(.caption)
            .foregroundStyle(Theme.Colors.neutral7)
            .accessibilityHidden(true)
    }

    /// "· Sign in" at the caption's end. Only a shown home is collected, so only a shown home is known to be signed out.
    /// A browser sign-in reads "Checking…" once the CLI finishes, until the home's next collection reads the account
    @ViewBuilder
    private var signIn: some View {
        if account.isSignedOut || signInState == .checking, !isWaiting, store.canSignIn(rowID) {
            let checking = signInState == .checking
            let heldBack = !checking && store.signInHeldBack(rowID)
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xxs) {
                separator
                Button {
                    store.signIn(rowID)
                } label: {
                    Text(checking ? "Checking…" : "Sign in").linkUnderline()
                }
                .buttonStyle(.themeLinkMedium)
                .disabled(checking || heldBack)
                .focused($focus, equals: .signIn)
                .accessibilityLabel("Sign in to \(displayName)")
                .signInHint(AccountRecovery.hint, heldBackBy: heldBack ? provider : nil)
            }
            .fixedSize()
        }
    }

    /// A waiting sign-in's links under the row, once the CLI printed its page. Claude Code opens your browser itself and
    /// its page ends at a code, so it starts as one link that opens the code entry; Codex's and Grok's links come at once.
    /// Grok's page lets a browser already signed in finish without asking which account, so its links say so after them
    @ViewBuilder
    private func signInLinks(page: URL, code: UsageStore.CodeStatus) -> some View {
        if case .code = store.signInMethod(rowID)?.command.page {
            RowCodeSignIn(row: rowID, name: displayName, page: page, status: code, store: store, usingCode: opensCodeEntry)
        } else {
            PageLinks(row: rowID, name: displayName, page: page, store: store, focus: $focus)
            if AccountProvider.all[provider]?.signInClearsLogin == true {
                Text("Your browser may reuse the account it’s signed in to. For a different one, copy the link into another browser or a private window.")
                    .themeText(.caption)
                    .foregroundStyle(Theme.Colors.neutral7)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func focusLater(_ part: Part) {
        DispatchQueue.main.async {
            focus = part
            voiceOverFocus = part
        }
    }

    private func startRenaming() {
        draft = account.displayName
        renaming = true
        fieldFocused = true
    }

    private func commit() {
        guard renaming else { return }
        renaming = false
        if let name = account.rename(to: draft) {
            store.renameAccount(account.id, to: name)
        }
    }
}

/// "Open sign-in page" and "Copy link", 24 pt apart in the underlined link treatment. Copy link reads "Copied" for two
/// seconds in the width of its longer label
private struct PageLinks: View {
    let row: RowID
    let name: String
    let page: URL
    let store: UsageStore
    var focus: FocusState<AccountRow.Part?>.Binding? = nil

    var body: some View {
        HStack(spacing: Theme.Spacing.l) {
            Button { store.openSignInPage(row) } label: { Text("Open sign-in page").linkUnderline() }
                .buttonStyle(.themeLink)
                .modifier(OptionalFocus(focus: focus, part: .openPage))
                .help("Opens the sign-in page in your browser.")
                .accessibilityLabel("Open sign-in page for \(name)")
                .accessibilityHint("Opens it in your browser")
            CopyButton(title: "Copy link", copying: page.absoluteString, announcement: "Sign-in link copied", look: .link)
                .buttonStyle(.themeLink)
                .modifier(OptionalFocus(focus: focus, part: .copyLink))
                .help("Copies the link, for another browser or profile.")
                .accessibilityLabel("Copy sign-in link for \(name)")
        }
    }
}

private struct OptionalFocus: ViewModifier {
    let focus: FocusState<AccountRow.Part?>.Binding?
    let part: AccountRow.Part

    func body(content: Content) -> some View {
        if let focus { content.focused(focus, equals: part) } else { content }
    }
}

/// Claude Code's waiting row: "Sign in with a code instead" under it, which opens the page's links, a field for the
/// code, and the line that says where the code stands. It opens in place, with no motion. The draft lives only here, so
/// it goes with the row's wait and is never logged
private struct RowCodeSignIn: View {
    let row: RowID
    let name: String
    let page: URL
    let status: UsageStore.CodeStatus
    let store: UsageStore

    @Environment(\.accentChoice) private var accent
    @State var usingCode: Bool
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
        if usingCode || status != .notSent {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                PageLinks(row: row, name: name, page: page, store: store)
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    HStack(spacing: Theme.Spacing.xs) {
                        field
                        Button("Submit code", action: submit)
                            .buttonStyle(AccountRecovery.compactOutline)
                            .disabled(status == .sent || draft.allSatisfy(\.isWhitespace))
                    }
                    Text(note.text)
                        .themeText(.caption)
                        .foregroundStyle(note.isError ? Theme.Colors.errorText : Theme.Colors.neutral7)
                        .fixedSize(horizontal: false, vertical: true)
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
            Button {
                usingCode = true
                DispatchQueue.main.async { focus = .field }
            } label: {
                Text("Sign in with a code instead").linkUnderline()
            }
            .buttonStyle(.themeLink)
            .focused($focus, equals: .link)
            .accessibilityFocused($linkVoiceOverFocused)
            .accessibilityHint("Shows the sign-in page and a field for the code it gives you")
        }
    }

    /// The `outline` surface at the buttons' 24 pt height, with a `neutral-4` inside edge, in the accent ink while it
    /// holds focus
    private var field: some View {
        let editable = status != .sent
        let edge: ThemeColor = focus == .field ? accent.ink : editable ? Theme.Colors.neutral4 : Theme.Colors.neutral4.transparent()
        return TextField("Sign-in code", text: $draft, prompt: Text("Paste the code").foregroundStyle(Theme.Colors.neutral6))
            .textFieldStyle(.plain)
            .themeText(.caption)
            .foregroundStyle(editable ? Theme.Colors.neutral10 : Theme.Colors.neutral6)
            .frame(height: Theme.TextStep.xs.lineHeight)
            .padding(.horizontal, Theme.Layout.controlInset)
            .padding(.vertical, Theme.Spacing.xxs)
            .themeSurface(.outline, edge: edge, edgePlacement: .inside)
            .disabled(!editable)
            .focused($focus, equals: .field)
            .onSubmit(submit)
            // Escape folds back to the link only before a code goes. After that the entry stays, and Escape passes on to
            // the panel, which goes back
            .onKeyPress(.escape) {
                guard status == .notSent else { return .ignored }
                fold()
                return .handled
            }
            .onChange(of: draft) { incomplete = false }
            .accessibilityLabel("Sign-in code for \(name)")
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

/// Drags a row by its id and takes drops before it, once there is another row to reorder against
private struct RowDrag<Preview: View>: ViewModifier {
    let enabled: Bool
    let id: AccountID
    let drop: (AccountID) -> Bool
    @ViewBuilder let preview: () -> Preview

    func body(content: Content) -> some View {
        if enabled {
            content
                .onDrag { NSItemProvider(object: id.rawValue as NSString) } preview: { preview() }
                .dropDestination(for: String.self) { items, _ in
                    guard let raw = items.first, let dragged = AccountID(rawValue: raw) else { return false }
                    return drop(dragged)
                }
        } else {
            content
        }
    }
}

/// Middle truncation that hugs its text. A truncated `Text` keeps the whole width it was offered, which leaves a gap
/// before whatever follows it, so this picks the longest "head…tail" form that fits instead
private struct HuggingMiddleTruncation: View {
    let text: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Self.forms(text), id: \.self) { Text($0) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    /// The text, then shorter forms keeping its start and end around "…", down to one character
    static func forms(_ text: String) -> [String] {
        let characters = Array(text)
        guard characters.count > 2 else { return [text] }
        return [text] + stride(from: characters.count - 1, through: 1, by: -1).map { kept in
            String(characters.prefix((kept + 1) / 2)) + "…" + String(characters.suffix(kept / 2))
        }
    }
}
