import SwiftUI

/// The Mac window: signed out → the "links to your phone" screen; signed in → the Messages list beside the selected chat.
struct MacRootView: View {
    @Environment(AccountSession.self) private var session
    @Environment(ConversationStore.self) private var store
    @Environment(MacNavigation.self) private var nav
    @Environment(NotificationCoordinator.self) private var notifications

    var body: some View {
        Group {
            switch session.phase {
            case .launching: SplashView()
            case .signedOut, .choosingMove: MacSignedOutView()
            case .signedIn: MacSignedInView()
            }
        }
        // Calls (as iOS's RootView hosts them): the notice, an incoming group call, the group invite, and the call screens.
        .alert("Call", isPresented: Binding(get: { store.calls.notice != nil }, set: { if !$0 { store.calls.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(store.calls.notice ?? "") }
        .alert("Group call", isPresented: Binding(get: { store.groupCalls.notice != nil }, set: { if !$0 { store.groupCalls.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(store.groupCalls.notice ?? "") }
        // New Message, Settings and About (LIME-615), from the sidebar and the menu bar; only while signed in.
        .sheet(isPresented: Binding(get: { nav.showNewMessage && session.phase == .signedIn }, set: { nav.showNewMessage = $0 }), onDismiss: { store.newMessageDismissals += 1 }) { NewMessageSheet().modifier(sheetEnvironment) }
        .sheet(isPresented: Binding(get: { nav.showSettings && session.phase == .signedIn }, set: { nav.showSettings = $0 })) { SettingsView().modifier(sheetEnvironment) }
        .sheet(isPresented: Binding(get: { nav.showAbout && session.phase == .signedIn }, set: { nav.showAbout = $0 })) { AboutView().modifier(sheetEnvironment) }
        .overlay(alignment: .top) { GroupIncomingBanner() }
        .sheet(isPresented: Binding(get: { store.groupCalls.invite != nil && !store.groupCalls.inCall }, set: { if !$0 { store.groupCalls.dismissInvite() } })) { GroupInviteSheet().modifier(sheetEnvironment) }
        .fullScreenCover(isPresented: Binding(get: { store.groupCalls.inCall && !store.groupCalls.minimized }, set: { _ in })) { GroupCallView().modifier(sheetEnvironment) }
        .fullScreenCover(isPresented: Binding(get: { store.calls.inCall && !store.calls.minimized }, set: { _ in })) { CallView().modifier(sheetEnvironment) }
    }
}

/// What a presented sheet or cover needs. On Mac Catalyst a sheet shown from the root did not see the objects the scene provides (the app aborted with
/// "No Observable object of type AccountSession found"), so the root hands them over by name.
private extension MacRootView {
    var sheetEnvironment: SheetEnvironment { SheetEnvironment(store: store, session: session, notifications: notifications, nav: nav) }
}

private struct SheetEnvironment: ViewModifier {
    let store: ConversationStore
    let session: AccountSession
    let notifications: NotificationCoordinator
    let nav: MacNavigation
    func body(content: Content) -> some View {
        content.environment(store).environment(session).environment(notifications).environment(nav)
    }
}

/// Production code, not under `#if DEBUG`: the Mac app has no real sign-in. It says so; in a Debug build only, "Use a test account" signs in as Ada Mac.
struct MacSignedOutView: View {
    @Environment(AccountSession.self) private var session
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 16) {
            Image("LimeLogo").resizable().scaledToFit().frame(width: 64, height: 64).accessibilityHidden(true)
            Text("lime on your Mac links to your phone. Coming soon.")
                .font(Theme.title).foregroundStyle(Theme.text).multilineTextAlignment(.center)
            #if DEBUG
            Button("Use a test account") { Task { problem = await MacTestAccount.signIn(session: session) } }
                .buttonStyle(.borderedProminent).tint(Theme.accent).foregroundStyle(Theme.accentInk)
                .accessibilityIdentifier("use-test-account")
            if let problem { Text(problem).font(Theme.secondary).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center) }
            #endif
        }
        .padding(32)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .limeBackground()
        .accessibilityElement(children: .contain)
    }
}

/// Messages (sidebar) and the selected chat (detail).
private struct MacSignedInView: View {
    @Environment(ConversationStore.self) private var store
    @Environment(AccountSession.self) private var session
    @Environment(NotificationCoordinator.self) private var notifications
    @Environment(MacNavigation.self) private var nav
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        // A plain side-by-side layout, not NavigationSplitView: on macOS 26 its sidebar floats over the detail, and the chat's full-width bars
        // (the composer, the Accept bar) are then laid out at the window's width but drawn from the sidebar's edge, running off the right side.
        HStack(spacing: 0) {
            if nav.columns != .detailOnly {
                MacSidebar()
                    .frame(width: 320)
                    // The wash and the hairline run the full height of the window, through the title-bar area (the list itself stays below it).
                    .background {
                        // Link: a soft wash. Call: the theme background, as iOS's call list draws it (so the header and the dock match the list).
                        if store.section == .call { ThemeBackgroundView().ignoresSafeArea() } else { Theme.surface.opacity(0.5).ignoresSafeArea() }
                    }
                Divider().ignoresSafeArea(edges: .vertical)
            }
            MacDetail()
                .frame(maxWidth: .infinity)
                // Views that size themselves from the window (the chat's title) should use this pane's width, not the whole window's.
                .onGeometryChange(for: CGSize.self) { $0.size } action: { WindowMetrics.shared.size = $0 }
        }
        .onChange(of: nav.selection) { _, _ in store.path = NavigationPath() }
        .onChange(of: scenePhase, initial: true) { _, phase in
            notifications.isActive = phase == .active
            Task {
                switch phase {
                case .active:
                    store.refreshStorageState()
                    await notifications.releaseHeld()
                    await session.appBecameActive()
                case .background: await session.appLeftForeground()
                default: break
                }
            }
        }
        .task { await notifications.refreshAuthorization() }
        .onAppear {
            // Minimising a group call opens that group's chat (unless it is already open), as on the phone.
            let store = store, notifications = notifications
            store.groupCalls.isViewingChat = { notifications.viewing?.conversationID == $0 }
            store.groupCalls.onMinimize = { conversationID in
                guard notifications.viewing?.conversationID != conversationID else { return }
                store.select(.link)
                var path = NavigationPath()
                path.append(conversationID)
                store.path = path
            }
        }
    }
}

/// The sidebar: the current section's name, its list (Messages for link), and the dock (link · call · jam) at the bottom.
private struct MacSidebar: View {
    @Environment(ConversationStore.self) private var store
    @Environment(MacNavigation.self) private var nav

    /// A search field at the top of the sidebar, as in Apple Messages. Tapping it opens iOS's search screen in the detail pane (⌘F does too).
    private var searchField: some View {
        Button { MacSearch.open(store) } label: {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                Text("Search").font(Theme.body)
                Spacer(minLength: 0)
            }
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
        .accessibilityLabel("Search").accessibilityHint("Opens search in the detail pane").accessibilityIdentifier("messages-search-button")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(MacSection.title(store.section)).font(Theme.title).foregroundStyle(Theme.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if store.section == .link {
                    // As Apple Messages: the compose button at the top of the list.
                    Button { nav.showNewMessage = true } label: {
                        Image(systemName: "square.and.pencil").environment(\.symbolVariants, .none).font(.system(size: 18)).foregroundStyle(Theme.text)
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("New message").accessibilityIdentifier("new-message-button")
                }
            }
            .padding(.leading, 16).padding(.trailing, 8).padding(.top, 4)
            if store.section != .jam { searchField }
            switch store.section {
            case .link: MacMessagesList()
            case .call:
                // iOS's call history as it is, in this column. It paints the theme background itself, so the sidebar's wash is off on this section.
                CallHistoryView()
            case .jam: MacJamList()
            }
            MacDock()
        }
        .task { if store.isLoaded { await store.reload() } }
    }
}

/// The names of the three sections as the sidebar's header shows them.
enum MacSection {
    static func title(_ section: ConversationStore.Section) -> String {
        switch section {
        case .link: "Messages"
        case .call: "Calls"
        case .jam: "jam"
        }
    }
    static func symbol(_ section: ConversationStore.Section) -> String {
        switch section {
        case .link: TabSymbols.link
        case .call: TabSymbols.call
        case .jam: TabSymbols.jam
        }
    }
}

/// The dock (LIME-612): link · call · jam, as the phone's tab bar. A symbol over a lowercase word; the current one in the text colour, the others
/// quieter (no lime fill). A small count on link (unread chats) and call (missed calls), not shown at accessibility text sizes.
private struct MacDock: View {
    @Environment(ConversationStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 0) {
                ForEach(ConversationStore.Section.allCases, id: \.self) { section in
                    button(section)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("sections")
    }

    private func badge(_ section: ConversationStore.Section) -> Int {
        switch section {
        case .link: store.unreadChatCount
        case .call: store.missedCalls
        case .jam: 0
        }
    }

    private func button(_ section: ConversationStore.Section) -> some View {
        let selected = store.section == section
        let count = badge(section)
        let shows = count > 0 && !typeSize.isAccessibilitySize
        return Button { store.select(section) } label: {
            VStack(spacing: 2) {
                Image(systemName: MacSection.symbol(section)).environment(\.symbolVariants, .none).font(.system(size: 18)).frame(height: 24)
                    .overlay(alignment: .topTrailing) {
                        if shows {
                            Text("\(count)").font(Theme.font(.caption2)).foregroundStyle(Theme.accentInk)
                                .padding(.horizontal, 5).background(Theme.accent, in: Capsule())
                                .offset(x: 12, y: -6)
                        }
                    }
                Text(section.rawValue).font(Theme.caption)
            }
            .foregroundStyle(selected ? Theme.text : Theme.textSecondary)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(TabNames.spoken(section.rawValue) + (count > 0 ? (section == .call ? ", \(count) missed" : ", \(count) unread") : ""))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("dock-\(section.rawValue)")
    }
}

/// jam's sidebar (LIME-614): the choices iOS's jam page has on its filter row (All · Posts · Articles · Podcasts · Drafts · Discover) and the Saved
/// filter. Choosing one sets `store.jamSegment` / `store.jamFilter` exactly as the page's own controls do; the page (the detail pane) follows.
private struct MacJamList: View {
    @Environment(ConversationStore.self) private var store
    @AppStorage(JamSaved.key) private var savedList: String = ""   // redraws when something is saved

    private var savedOnly: Bool { store.jamFilter.saved }

    var body: some View {
        ScrollView {
            VStack(spacing: 2) {
                ForEach(JamSegment.allCases.filter { $0 != .discover || store.openPostsEnabled }, id: \.self) { segment in
                    row(segment.title, symbol: Self.symbol(segment), on: store.jamSegment == segment && !savedOnly, id: "jam-side-\(segment.title)") {
                        store.jamFilter.saved = false
                        store.jamSegment = segment
                        store.jamPath = NavigationPath()
                    }
                }
                row("Saved", symbol: "bookmark", on: savedOnly, id: "jam-side-Saved") {
                    store.jamSegment = .all
                    store.jamFilter = JamFilter(saved: true)
                    store.jamPath = NavigationPath()
                }
            }
            .padding(.horizontal, 8).padding(.top, 4)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("jam-list")
    }

    private func row(_ title: String, symbol: String, on: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).environment(\.symbolVariants, .none).font(.system(size: 16)).frame(width: 24).accessibilityHidden(true)
                Text(title).font(Theme.body)
                Spacer(minLength: 0)
            }
            .foregroundStyle(on ? Theme.text : Theme.textSecondary)
            .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(on ? Theme.accent.opacity(0.3) : Color.clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier(id)
    }

    private static func symbol(_ segment: JamSegment) -> String {
        switch segment {
        case .all: "square.stack"
        case .posts: "text.bubble"
        case .articles: "doc.text"
        case .podcasts: "waveform"
        case .drafts: "pencil.line"
        case .discover: "safari"
        }
    }
}

/// The Messages list: pinned first and unread numbers (ConversationRow), and a Requests entry when there are requests. ↑/↓ move the selection.
private struct MacMessagesList: View {
    @Environment(ConversationStore.self) private var store
    @Environment(MacNavigation.self) private var nav

    var body: some View {
        @Bindable var nav = nav
        List(selection: $nav.selection) {
            if !store.requests.isEmpty {
                MacRequestsRow(count: store.requests.count)
                    .tag(MacNavigation.requestsID)
                    .listRowBackground(nav.selection == MacNavigation.requestsID ? Theme.accent.opacity(0.3) : Color.clear)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
            }
            ForEach(store.chats) { conversation in
                ConversationRow(conversation: conversation)
                    .tag(conversation.id)
                    .listRowBackground(nav.selection == conversation.id ? Theme.accent.opacity(0.3) : Color.clear)
                    .accessibilityIdentifier("conversation-row-\(conversation.id)")
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // The system's selection fill is drawn from the tint, with no text colour change: on dark it put pale text on pale green. lime draws its own
        // (a soft lime wash under the row, readable in light and dark), so the system's is turned clear.
        .tint(.clear)
        .accessibilityIdentifier("messages-list")
    }
}

/// The Requests entry (iOS's is private to MessagesView): a Mac version from the same pieces. Ask for plot-iOS: make `RequestsRow` internal.
private struct MacRequestsRow: View {
    let count: Int
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "envelope.badge").font(.system(size: 22)).foregroundStyle(Theme.accentInk)
                .frame(width: 44, height: 44).background(Theme.accent, in: Circle()).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Requests").font(Theme.title).foregroundStyle(Theme.text)
                Text(count == 1 ? "1 person wants to message you" : "\(count) people want to message you")
                    .font(Theme.secondary).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 8).padding(.vertical, 10)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Requests, \(count == 1 ? "1 person wants" : "\(count) people want") to message you")
        .accessibilityIdentifier("requests-row")
    }
}

/// The selected chat, or the Requests list, or "Choose a chat". Screens pushed from a chat (a thread, a group, a profile) go on `store.path`, as on the phone.
private struct MacDetail: View {
    @Environment(ConversationStore.self) private var store
    @Environment(MacNavigation.self) private var nav

    var body: some View {
        @Bindable var store = store
        switch store.section {
        case .link: linkDetail
        case .call: callDetail
        case .jam: JamPage().callMiniPlayerInset()   // owns its NavigationStack on `store.jamPath`, as on the phone
        }
    }

    /// What is opened from the call list: the same destinations as iOS's call tab, on `store.callPath`, with the mini player for a call in progress.
    private var callDetail: some View {
        @Bindable var store = store
        return NavigationStack(path: $store.callPath) {
            Text("Choose a call").font(Theme.title).foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity).limeBackground()
                .callMiniPlayerInset()
                .navigationDestination(for: CallSearchRoute.self) { _ in MessageSearchScreen(callsFirst: true).callMiniPlayerInset() }
                .navigationDestination(for: Conversation.ID.self) { ChatView(conversationID: $0) }
                .navigationDestination(for: ChatTarget.self) { ChatView(conversationID: $0.conversationID, focusMessageID: $0.messageID, focusWords: $0.words) }
                .navigationDestination(for: ThreadTarget.self) { ThreadView(target: $0).limeBack() }
                .navigationDestination(for: GroupTarget.self) { GroupDetailsView(target: $0).callMiniPlayerInset() }
                .navigationDestination(for: ProfileRoute.self) { ProfileView(route: $0).callMiniPlayerInset() }
                .navigationDestination(for: OrgRoute.self) { OrgProfileView(route: $0).callMiniPlayerInset() }
                .navigationDestination(for: SharedListRoute.self) { SharedListView(route: $0).callMiniPlayerInset().limeBack() }
        }
    }

    private var linkDetail: some View {
        @Bindable var store = store
        return NavigationStack(path: $store.path) {
            Group {
                if nav.selection == MacNavigation.requestsID {
                    RequestsView()
                } else if let id = nav.selection, store.conversation(id) != nil {
                    ChatView(conversationID: id).id(id)
                        .environment(\.chatIsPaneRoot, true)   // the chat is the root of this pane: no Back (LIME-338)
                } else {
                    Text("Choose a chat").font(Theme.title).foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).limeBackground()
                }
            }
            // A Mac window has no home-indicator safe area, which is what gives the composer its gap under it on iPhone: 12 pt, as in Messages.
            .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: 12) }
            .navigationDestination(for: Conversation.ID.self) { ChatView(conversationID: $0) }
            .navigationDestination(for: ChatTarget.self) { ChatView(conversationID: $0.conversationID, focusMessageID: $0.messageID, focusWords: $0.words) }
            .navigationDestination(for: ThreadTarget.self) { ThreadView(target: $0).limeBack() }
            .navigationDestination(for: GroupTarget.self) { GroupDetailsView(target: $0) }
            .navigationDestination(for: ProfileRoute.self) { ProfileView(route: $0) }
            .navigationDestination(for: MessagesRoute.self) { route in
                switch route {
                case .requests: RequestsView().limeBack()
                case .search: MessageSearchScreen()
                }
            }
        }
    }
}
