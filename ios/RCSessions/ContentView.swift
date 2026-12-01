import SwiftUI

struct ContentView: View {
    @Environment(SessionStore.self) private var store
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    @State private var search = ""
    @State private var showSettings = false
    @State private var showUsage = false
    @State private var showAddFolder = false
    /// The Notifications sheet, and which note to show first (from a tapped notification).
    @State private var showNotes = false
    @State private var focusNote: String?
    @State private var newSessionFolder: Folder?
    @State private var showNewSessionPicker = false
    @State private var pendingSession: Session?
    @State private var working: String?
    @State private var alert: String?
    /// Folders showing every session rather than the first few.
    @State private var expandedFolders: Set<String> = []
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<String> = []
    @State private var chatPath: [ChatTarget] = []

    private var isEditing: Bool { editMode.isEditing }

    private let previewCount = 5

    var body: some View {
        NavigationStack(path: $chatPath) {
            content
                .navigationTitle(store.listing?.host ?? "RC Sessions")
                .navigationBarTitleDisplayMode(.inline)
                .searchable(text: $search, prompt: "Search sessions")
                .refreshable { await store.refresh() }
                .toolbar { toolbar }
                .navigationDestination(for: ChatTarget.self) { target in
                    ChatView(target: target)
                }
        }
        .task(id: scenePhase) {
            // Poll while the app is in the foreground.
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await store.refresh()
                // Only changes come back, so keep close to live while sessions run; otherwise every 10 s.
                try? await Task.sleep(for: .seconds(store.runningSessions.isEmpty ? 10 : 3))
            }
        }
        .onAppear { if !store.isConfigured { showSettings = true } }
        .onChange(of: store.openFromNotification) { _, id in
            guard let id else { return }
            store.openFromNotification = nil
            openSession(id: id)
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(isPresented: $showUsage) { NavigationStack { UsageView(showsDone: true) } }
        .sheet(isPresented: $showAddFolder) { AddFolderView() }
        .sheet(isPresented: $showNotes, onDismiss: { focusNote = nil }) { NavigationStack { NotesView(focus: focusNote) } }
        .onChange(of: store.openNoteFromNotification) { _, id in
            guard let id else { return }
            store.openNoteFromNotification = nil
            focusNote = id
            showNotes = true
        }
        .sheet(item: $newSessionFolder) { folder in
            NewSessionView(initialFolder: folder.path, defaultModel: store.defaultModel, defaultEffort: store.defaultEffort) { result in started(result, title: "New session") }
        }
        .sheet(isPresented: $showNewSessionPicker) {
            NewSessionView(initialFolder: nil, defaultModel: store.defaultModel, defaultEffort: store.defaultEffort) { result in started(result, title: "New session") }
        }
        .confirmationDialog(pendingSession?.title ?? "", isPresented: Binding(
            get: { pendingSession != nil }, set: { if !$0 { pendingSession = nil } }
        ), titleVisibility: .visible, presenting: pendingSession) { session in
            if session.heldOnMac {
                Button("Take over from the Mac", role: .destructive) { Task { await resume(session, takeOver: true) } }
                    .disabled(session.isBusy)
            } else {
                Button("Resume with Remote Control") { Task { await resume(session) } }
            }
            Button("View here (read-only)") { chatPath.append(ChatTarget(id: session.id, title: session.title)) }
            if let rid = session.remoteId {
                Button("Open last remote session") { open(remoteURL(rid, web: session.url)) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { session in
            Text(session.heldOnMac
                 ? (session.isBusy
                    ? "This session is working in another app on the Mac. Take over once it's idle."
                    : "This session is open in another app on the Mac (e.g. Claude desktop) without Remote Control. Taking over closes it there and continues it here with Remote Control.")
                 : "This session isn't running. Resuming starts it on the Mac with Remote Control.")
        }
        .alert("Couldn't do that", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(alert ?? "") }
        .overlay {
            if let working {
                ProgressView(working)
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    @ViewBuilder private var content: some View {
        let folders = store.folders(matching: search)
        if store.listing == nil {
            if let error = store.error {
                ContentUnavailableView("Can't reach the Mac", systemImage: "desktopcomputer.trianglebadge.exclamationmark", description: Text(error))
            } else if store.isConfigured {
                ProgressView("Loading sessions…")
            } else {
                ContentUnavailableView("Set up the helper", systemImage: "gearshape", description: Text("Add your Mac's address and token in Settings."))
            }
        } else if folders.isEmpty && !search.isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            List(selection: $selection) {
                if let error = store.error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange)
                }
                if store.showMacLoad, let load = store.systemLoad {
                    MacLoadBar(load: load)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                        .listRowBackground(Color.clear)
                }
                pinnedChatsSection
                runningSection
                newSection
                if store.groupByFolder {
                    ForEach(folders) { folder in
                        folderSection(folder)
                    }
                } else {
                    let items = store.flatSessions(matching: search)
                    Section("Chats") {
                        ForEach(items, id: \.session.id) { item in
                            sessionRow(item.session, folderHidden: store.isHidden(item.folder), folderName: item.folder.name)
                        }
                        if items.isEmpty {
                            Text("No chats").font(.footnote).foregroundStyle(.tertiary).selectionDisabled()
                        }
                    }
                }
                hiddenSummary
            }
            .listStyle(.sidebar)
            .environment(\.editMode, $editMode)
        }
    }

    private static let pinnedFolderKey = "__pinned__"
    private static let newFolderKey = "__new__"
    private static let runningFolderKey = "__running__"

    /// Whether pinned folders (Pinned, Running, New) show: not while searching, filtering or selecting.
    private var showPinned: Bool { search.isEmpty && !store.unreadOnly && !isEditing }

    /// "Pinned": chats the user pinned, in pin order, at the very top. They also stay in their folder.
    @ViewBuilder private var pinnedChatsSection: some View {
        let pinned = store.pinnedSessions
        if showPinned && !pinned.isEmpty {
            pinnedSection(key: Self.pinnedFolderKey, title: "Pinned", icon: "pin.fill", tint: .yellow,
                          items: pinned, unread: { _ in false }) {
                EmptyView()
            }
        }
    }

    /// "Running": every session working, waiting for input or running a background task, pinned at the top.
    @ViewBuilder private var runningSection: some View {
        let running = store.runningSessions
        if store.showRunningFolder && showPinned && !running.isEmpty {
            pinnedSection(key: Self.runningFolderKey, title: "Running", icon: "bolt.fill", tint: .orange,
                          items: running, unread: { _ in false }) {
                EmptyView()
            }
        }
    }

    /// "New": every unread session, pinned above the folders. Sessions also stay in their folder.
    @ViewBuilder private var newSection: some View {
        let unread = store.unreadSessions
        if store.showNewFolder && showPinned && !unread.isEmpty {
            pinnedSection(key: Self.newFolderKey, title: "New", icon: "sparkles", tint: .unread,
                          items: unread, unread: { _ in true }) {
                Button {
                    withAnimation { store.markAllSeen() }
                } label: {
                    Image(systemName: "checkmark.circle").font(.body.weight(.medium))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Mark all as read")
            }
        }
    }

    /// A collapsible folder of sessions gathered from every folder, each row showing its folder.
    private func pinnedSection<Trailing: View>(key: String, title: String, icon: String, tint: Color,
                                               items: [(session: Session, folder: Folder)],
                                               unread: @escaping (Session) -> Bool,
                                               @ViewBuilder trailing: () -> Trailing) -> some View {
        let collapsed = store.collapsed.contains(key)
        return Section {
            if !collapsed {
                ForEach(items, id: \.session.id) { item in
                    Button { tap(item.session) } label: {
                        SessionRow(session: item.session, unread: unread(item.session) || store.isUnread(item.session),
                                   folderName: item.folder.name)
                    }
                    .contextMenu { sessionMenu(item.session) }
                    .swipeActions(edge: .leading) {
                        if store.isUnread(item.session) {
                            Button("Read", systemImage: "envelope.open") { withAnimation { store.markSeen(item.session.id) } }
                                .tint(.purple)
                        }
                    }
                    .swipeActions(edge: .trailing) { pinButton(item.session) }
                    .selectionDisabled()
                }
            }
        } header: {
            HStack(spacing: 6) {
                Button {
                    withAnimation {
                        if collapsed { store.collapsed.remove(key) } else { store.collapsed.insert(key) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .rotationEffect(.degrees(collapsed ? 0 : 90))
                        Image(systemName: icon).font(.caption).foregroundStyle(tint)
                        Text(title).font(.subheadline.weight(.semibold)).textCase(nil)
                        Text("\(items.count)").font(.caption).foregroundStyle(.tertiary)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("pinned-\(title)")
                trailing()
            }
            .foregroundStyle(.secondary)
        }
    }

    /// "N hidden · Show": the way back to hidden folders and sessions.
    @ViewBuilder private var hiddenSummary: some View {
        let counts = store.hiddenCounts
        if search.isEmpty && (counts.folders > 0 || counts.sessions > 0) {
            Section {
                Button {
                    withAnimation { store.showHidden.toggle() }
                } label: {
                    HStack {
                        Image(systemName: store.showHidden ? "eye.slash" : "eye")
                        Text(hiddenLabel(counts))
                        Spacer()
                        Text(store.showHidden ? "Hide them" : "Show").foregroundStyle(.tint)
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                .selectionDisabled()
            }
        }
    }

    private func hiddenLabel(_ c: (folders: Int, sessions: Int)) -> String {
        var parts: [String] = []
        if c.folders > 0 { parts.append("\(c.folders) hidden folder\(c.folders == 1 ? "" : "s")") }
        if c.sessions > 0 { parts.append("\(c.sessions) hidden session\(c.sessions == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    private func folderSection(_ folder: Folder) -> some View {
        let collapsed = store.collapsed.contains(folder.path) && search.isEmpty
        let showAll = expandedFolders.contains(folder.path) || !search.isEmpty || isEditing
        let shown = showAll ? folder.sessions : Array(folder.sessions.prefix(previewCount))
        let folderHidden = store.isHidden(folder)
        return Section {
            if !collapsed {
                ForEach(shown) { session in
                    sessionRow(session, folderHidden: folderHidden)
                }
                if folder.sessions.isEmpty {
                    Text("No recent sessions")
                        .font(.footnote).foregroundStyle(.tertiary)
                        .selectionDisabled()
                }
                if folder.sessions.count > shown.count {
                    Button("Show \(folder.sessions.count - shown.count) more") { expandedFolders.insert(folder.path) }
                        .font(.footnote)
                        .selectionDisabled()
                }
            }
        } header: {
            FolderHeader(folder: folder, collapsed: collapsed, hidden: folderHidden, editing: isEditing,
                         toggle: { toggle(folder) },
                         newSession: { newSessionFolder = folder },
                         setHidden: { hide in setHidden(folder, hide) },
                         selectAll: { selectAll(in: folder) })
        }
    }

    @ViewBuilder private func sessionRow(_ session: Session, folderHidden: Bool, folderName: String? = nil) -> some View {
        let hidden = store.isHidden(session)
        Group {
            if isEditing {
                SessionRow(session: session, hidden: hidden, unread: store.isUnread(session), folderName: folderName, pinned: store.isPinned(session))
            } else {
                Button { tap(session) } label: { SessionRow(session: session, hidden: hidden, unread: store.isUnread(session), folderName: folderName, pinned: store.isPinned(session)) }
                    .contextMenu { sessionMenu(session) }
            }
        }
        .opacity(folderHidden ? 0.5 : 1)
        .tag(session.id)
        .swipeActions(edge: .leading) {
            if store.isUnread(session) {
                Button("Read", systemImage: "envelope.open") { store.markSeen(session.id) }.tint(.purple)
            } else {
                Button("Unread", systemImage: "envelope.badge") { store.markUnread(session.id) }.tint(.purple)
            }
            pinButton(session)
        }
        .swipeActions(edge: .trailing) {
            if hidden {
                Button("Unhide", systemImage: "eye") { setHidden([session.id], false) }.tint(.blue)
            } else {
                Button("Hide", systemImage: "eye.slash") { setHidden([session.id], true) }.tint(.gray)
            }
        }
    }

    private func pinButton(_ session: Session) -> some View {
        let pinned = store.isPinned(session)
        return Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") {
            withAnimation { store.setPinned([session.id], !pinned) }
        }
        .tint(.yellow)
    }

    @ViewBuilder private func sessionMenu(_ session: Session) -> some View {
        Button("Open in native view", systemImage: "text.bubble") {
            store.markSeen(session.id)
            chatPath.append(ChatTarget(id: session.id, title: session.title))
        }
        if let rid = session.remoteId {
            Button("Open in Claude", systemImage: "arrow.up.forward.app") { store.markSeen(session.id); open(remoteURL(rid, web: session.url)) }
            Button("Copy link", systemImage: "link") { UIPasteboard.general.string = session.url }
        }
        if !session.remoteLive && !session.live {
            Button("Resume with Remote Control", systemImage: "play") { Task { await resume(session) } }
        }
        if session.heldOnMac && !session.isBusy {
            Button("Take over from the Mac", systemImage: "arrow.down.left.circle") { Task { await resume(session, takeOver: true) } }
        }
        if session.hasBackgroundTask {
            Button("Stop background tasks", systemImage: "gearshape.2", role: .destructive) { Task { await stopBackground(session) } }
        }
        if store.isPinned(session) {
            Button("Unpin", systemImage: "pin.slash") { withAnimation { store.setPinned([session.id], false) } }
        } else {
            Button("Pin", systemImage: "pin") { withAnimation { store.setPinned([session.id], true) } }
        }
        if store.isUnread(session) {
            Button("Mark as read", systemImage: "envelope.open") { store.markSeen(session.id) }
        } else {
            Button("Mark as unread", systemImage: "envelope.badge") { store.markUnread(session.id) }
        }
        if store.isHidden(session) {
            Button("Unhide", systemImage: "eye") { setHidden([session.id], false) }
        } else {
            Button("Hide", systemImage: "eye.slash") { setHidden([session.id], true) }
        }
        Button("Select…", systemImage: "checkmark.circle") {
            selection = [session.id]
            withAnimation { editMode = .active }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if isEditing {
            ToolbarItem(placement: .topBarLeading) {
                Button("Done") { endEditing() }.fontWeight(.semibold)
            }
            ToolbarItemGroup(placement: .bottomBar) {
                let ids = Array(selection)
                let allHidden = !ids.isEmpty && ids.allSatisfy { store.hiddenSessions.contains($0) }
                let allPinned = !ids.isEmpty && ids.allSatisfy { store.pinned.contains($0) }
                Text(selection.isEmpty ? "Select sessions" : "\(selection.count) selected")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button(allPinned ? "Unpin" : "Pin") { store.setPinned(ids, !allPinned); endEditing() }
                    .disabled(selection.isEmpty)
                if allHidden {
                    Button("Unhide") { setHidden(selection, false); endEditing() }
                } else {
                    Button("Hide") { setHidden(selection, true); endEditing() }
                        .disabled(selection.isEmpty)
                }
            }
        } else {
            ToolbarItem(placement: .topBarLeading) {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
            }
            ToolbarItem(placement: .topBarLeading) {
                let count = store.unreadCount
                if count > 0 || store.unreadOnly {
                    Button {
                        withAnimation { store.unreadOnly.toggle() }
                    } label: {
                        Text(store.unreadOnly ? "Show all" : "\(count) new")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(store.unreadOnly ? Color.secondary : Color.unread)
                    }
                    .accessibilityLabel(store.unreadOnly ? "Show all sessions" : "Show \(count) unread sessions")
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                @Bindable var store = store
                if !store.notes.isEmpty {
                    let unread = store.unreadNotesCount
                    Button { showNotes = true } label: {
                        Image(systemName: unread > 0 ? "bell.badge" : "bell")
                            .symbolRenderingMode(unread > 0 ? .multicolor : .monochrome)
                    }
                    .accessibilityLabel(unread > 0 ? "Notifications, \(unread) new" : "Notifications")
                }
                Menu {
                    Button("Select sessions", systemImage: "checkmark.circle") {
                        withAnimation { editMode = .active }
                    }
                    Toggle("Group by folder", isOn: $store.groupByFolder)
                    if store.groupByFolder {
                        Picker("Sort folders by", selection: $store.folderSort) {
                            ForEach(FolderSort.allCases) { Text($0.label).tag($0) }
                        }
                    } else {
                        Picker("Sort chats by", selection: $store.chatSort) {
                            ForEach(ChatSort.allCases) { Text($0.label).tag($0) }
                        }
                    }
                    Picker("Open chats in", selection: $store.openMode) {
                        ForEach(OpenMode.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("Show Running folder", isOn: $store.showRunningFolder)
                    Toggle("Show New folder", isOn: $store.showNewFolder)
                    Toggle("Show Mac load", isOn: $store.showMacLoad)
                    Toggle("Unread only", isOn: $store.unreadOnly)
                    if store.unreadCount > 0 {
                        Button("Mark all as read", systemImage: "envelope.open") { store.markAllSeen() }
                    }
                    Toggle("Show hidden", isOn: $store.showHidden)
                    Toggle("Show Mac-only sessions", isOn: $store.showMacOnly)
                    Picker("Look back", selection: $store.days) {
                        Text("Past day").tag(1)
                        Text("Past week").tag(7)
                        Text("Past 2 weeks").tag(14)
                        Text("Past month").tag(30)
                        Text("Past 3 months").tag(90)
                        Text("All chats").tag(0)
                    }
                    if !store.collapsed.isEmpty {
                        Button("Expand all folders") { store.collapsed = [] }
                    }
                    Divider()
                    Button("Add folder", systemImage: "folder.badge.plus") { showAddFolder = true }
                    Button("Usage", systemImage: "gauge.with.dots.needle.33percent") { showUsage = true }
                    Button("Notifications", systemImage: "bell") { showNotes = true }
                } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
                    .accessibilityLabel("View options")
                Button { showNewSessionPicker = true } label: { Image(systemName: "square.and.pencil") }
                    .disabled(store.listing == nil)
            }
        }
    }

    // MARK: Actions

    private func setHidden(_ ids: Set<String>, _ hide: Bool) {
        withAnimation {
            if hide { store.hiddenSessions.formUnion(ids) } else { store.hiddenSessions.subtract(ids) }
        }
    }

    private func setHidden(_ folder: Folder, _ hide: Bool) {
        withAnimation {
            if hide { store.hidden.insert(folder.path) } else { store.hidden.remove(folder.path) }
        }
    }

    private func selectAll(in folder: Folder) {
        let ids = Set(folder.sessions.map(\.id))
        if ids.isSubset(of: selection) { selection.subtract(ids) } else { selection.formUnion(ids) }
    }

    private func endEditing() {
        withAnimation { editMode = .inactive }
        selection = []
    }

    private func toggle(_ folder: Folder) {
        withAnimation {
            if store.collapsed.contains(folder.path) { store.collapsed.remove(folder.path) }
            else { store.collapsed.insert(folder.path) }
        }
    }

    /// Opens a chat by id (from a notification), the way a tap in the list would.
    private func openSession(id: String) {
        if let session = store.session(id: id) {
            if store.openMode == .native { chatPath = [] }
            tap(session)
        } else {
            store.markSeen(id)
            chatPath = [ChatTarget(id: id, title: "Session")]
        }
    }

    private func tap(_ session: Session) {
        store.markSeen(session.id)
        if store.openMode == .native {
            chatPath.append(ChatTarget(id: session.id, title: session.title))
        } else if session.remoteLive, let rid = session.remoteId {
            open(remoteURL(rid, web: session.url))
        } else {
            pendingSession = session
        }
    }

    private func resume(_ session: Session, takeOver: Bool = false) async {
        guard let client = store.client else { return }
        working = takeOver ? "Taking over…" : "Starting on the Mac…"
        defer { working = nil }
        do {
            let result = takeOver ? try await client.takeOver(sessionId: session.id) : try await client.resume(sessionId: session.id)
            await store.refresh()
            started(result, title: session.title)
        } catch {
            alert = error.localizedDescription
        }
    }

    private func stopBackground(_ session: Session) async {
        guard let client = store.client else { return }
        working = "Stopping background tasks…"
        defer { working = nil }
        do {
            _ = try await client.stopBackground(sessionId: session.id)
            await store.refresh()
        } catch {
            alert = error.localizedDescription
        }
    }

    /// After a new session, resume or take over: open it where the user chose.
    private func started(_ result: StartResult, title: String) {
        if store.openMode == .native, let id = result.sessionId {
            if chatPath.last?.id != id { chatPath.append(ChatTarget(id: id, title: title)) }
        } else {
            open(remoteURL(result.remoteId, web: result.url))
        }
    }

    private func remoteURL(_ remoteId: String, web: String?) -> (app: URL, web: URL?) {
        (URL(string: "claude://code/\(remoteId)")!, web.flatMap(URL.init(string:)))
    }

    /// Prefer the Claude app; fall back to claude.ai in the browser.
    private func open(_ target: (app: URL, web: URL?)) {
        openURL(target.app) { accepted in
            if !accepted, let web = target.web { openURL(web) }
        }
    }
}

struct FolderHeader: View {
    let folder: Folder
    let collapsed: Bool
    let hidden: Bool
    let editing: Bool
    let toggle: () -> Void
    let newSession: () -> Void
    let setHidden: (Bool) -> Void
    let selectAll: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: toggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                    Text(folder.name)
                        .font(.subheadline.weight(.semibold))
                        .textCase(nil)
                    if folder.served {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.caption2)
                            .foregroundStyle(.green)
                            .accessibilityLabel("Remote Control server running")
                    }
                    if hidden {
                        Image(systemName: "eye.slash").font(.caption2)
                    }
                    Text("\(folder.sessions.count)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if editing {
                if !folder.sessions.isEmpty {
                    Button("Select all", action: selectAll)
                        .font(.caption.weight(.medium))
                        .textCase(nil)
                        .buttonStyle(.borderless)
                }
            } else {
                Menu {
                    Button("New session", systemImage: "plus", action: newSession)
                    if hidden {
                        Button("Unhide folder", systemImage: "eye") { setHidden(false) }
                    } else {
                        Button("Hide folder", systemImage: "eye.slash") { setHidden(true) }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.body.weight(.medium))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("\(folder.name) options")
                Button(action: newSession) {
                    Image(systemName: "plus").font(.body.weight(.medium))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("New session in \(folder.name)")
            }
        }
        .foregroundStyle(.secondary)
        .opacity(hidden ? 0.6 : 1)
    }
}

struct SessionRow: View {
    let session: Session
    var hidden = false
    /// New activity since it was last opened.
    var unread = false
    /// Shown in the New folder, where sessions from every folder are mixed.
    var folderName: String? = nil
    /// Pinned, shown with a pin in its own folder.
    var pinned = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            StatusDot(session: session)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if pinned {
                        Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.yellow)
                            .accessibilityLabel("Pinned")
                    }
                    Text(session.title)
                        .lineLimit(1)
                        .fontWeight(unread ? .semibold : .regular)
                        .foregroundStyle(session.remoteLive || unread ? .primary : .secondary)
                }
                if let folderName {
                    HStack(spacing: 4) {
                        Image(systemName: "folder").font(.caption2)
                        Text(folderName).font(.caption).lineLimit(1)
                    }
                    .foregroundStyle(.secondary)
                } else if let prompt = session.lastPrompt, prompt != session.title {
                    Text(prompt)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                if let date = session.lastActivity {
                    HStack(spacing: 4) {
                        if unread {
                            Circle().fill(Color.unread).frame(width: 7, height: 7)
                                .accessibilityLabel("Unread")
                        }
                        Text(date.shortRelative)
                            .font(.caption.weight(unread ? .semibold : .regular))
                            .monospacedDigit()
                            .foregroundStyle(unread ? AnyShapeStyle(Color.unread) : AnyShapeStyle(.tertiary))
                    }
                }
                if session.isWaiting {
                    Text("Needs input").font(.caption2.weight(.semibold)).foregroundStyle(.yellow)
                } else if session.hasBackgroundTask {
                    Label("Background task", systemImage: "gearshape.2")
                        .labelStyle(.titleAndIcon)
                        .font(.caption2)
                        .foregroundStyle(.teal)
                } else if hidden {
                    Label("Hidden", systemImage: "eye.slash").labelStyle(.iconOnly)
                        .font(.caption2).foregroundStyle(.tertiary)
                } else if session.remoteId == nil {
                    // rc-server sessions whose process has ended can't be mapped back to claude.ai.
                    Text(session.source == "sdk-cli" ? "RC ended" : "Mac only")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
        .opacity(hidden ? 0.5 : 1)
        .contentShape(Rectangle())
    }
}

struct StatusDot: View {
    let session: Session

    var body: some View {
        Group {
            if session.isWaiting {
                Circle().fill(.yellow)
            } else if session.isBusy {
                Circle().fill(.orange)
            } else if session.hasBackgroundTask {
                Circle().fill(.teal)
            } else if session.remoteLive {
                Circle().fill(.green)
            } else if session.live {
                Circle().fill(.blue)
            } else {
                Circle().strokeBorder(.tertiary, lineWidth: 1)
            }
        }
        .frame(width: 8, height: 8)
        .accessibilityLabel(session.isWaiting ? "Needs input" : session.isBusy ? "Working" : session.hasBackgroundTask ? "Background task" : session.remoteLive ? "Connected" : session.live ? "Open on Mac" : "Not running")
    }
}

extension Color {
    /// Unread marker; distinct from the status dots (green, blue, orange, yellow).
    static let unread = Color.purple
}

extension Date {
    var shortRelative: String {
        let s = -timeIntervalSinceNow
        switch s {
        case ..<60: return "now"
        case ..<3600: return "\(Int(s / 60))m"
        case ..<86400: return "\(Int(s / 3600))h"
        case ..<(86400 * 7): return "\(Int(s / 86400))d"
        default: return formatted(.dateTime.month(.abbreviated).day())
        }
    }
}

/// The Mac's CPU, memory, swap and Claude process count, tinted as they climb.
struct MacLoadBar: View {
    let load: SystemLoad

    private func tint(_ value: Double, warn: Double, bad: Double) -> Color {
        value >= bad ? .red : value >= warn ? .orange : .secondary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Narrow screens drop the small labels rather than wrap.
            ViewThatFits(in: .horizontal) {
                row(details: true)
                row(details: false)
            }
            if let disks = load.disks, !disks.isEmpty {
                ViewThatFits(in: .horizontal) {
                    diskRow(disks, details: true)
                    diskRow(disks, details: false)
                }
            }
        }
        .font(.caption.monospacedDigit())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Mac: CPU \(load.cpu ?? 0) percent, load \(Int(load.load.first ?? 0)), memory \(load.memPercent) percent, swap \(Int(load.swapUsedGB ?? 0)) gigabytes, \(load.claudeProcesses) Claude processes, \(load.simulators) simulators"
            + (load.disks ?? []).map { ", \($0.name) disk \($0.percent) percent full, \(Self.size($0.freeGB)) free" }.joined())
        .accessibilityIdentifier("mac-load")
    }

    private func row(details: Bool) -> some View {
        // Load average per core says more about an overloaded Mac than a single CPU reading.
        let perCore = (load.load.first ?? 0) / Double(max(load.cores, 1))
        return HStack(spacing: 14) {
            stat("cpu", load.cpu.map { "\($0)%" } ?? "–", tint(Double(load.cpu ?? 0), warn: 80, bad: 95),
                 detail: details ? "load \(String(format: "%.0f", load.load.first ?? 0))" : nil, detailTint: tint(perCore, warn: 2, bad: 6))
            stat("memorychip", "\(load.memPercent)%", tint(Double(load.memPercent), warn: 80, bad: 92),
                 detail: details ? load.swapUsedGB.map { "swap \(String(format: "%.0f", $0)) GB" } : nil,
                 detailTint: tint(load.swapUsedGB ?? 0, warn: 8, bad: 16))
            stat("sparkle", "\(load.claudeProcesses)", tint(Double(load.claudeProcesses), warn: 40, bad: 80), detail: details ? "Claude" : nil)
            if load.simulators > 0 {
                stat("iphone", "\(load.simulators)", tint(Double(load.simulators), warn: 2, bad: 3), detail: details ? "sims" : nil)
            }
            Spacer(minLength: 0)
        }
    }

    private func diskRow(_ disks: [DiskSpace], details: Bool) -> some View {
        HStack(spacing: 14) {
            ForEach(disks, id: \.path) { d in
                stat("internaldrive", "\(d.name) \(d.percent)%", tint(Double(d.percent), warn: 85, bad: 95),
                     detail: details ? "\(Self.size(d.freeGB)) free" : nil)
            }
            Spacer(minLength: 0)
        }
    }

    static func size(_ gb: Int) -> String {
        gb >= 1000 ? String(format: "%.1f TB", Double(gb) / 1000) : "\(gb) GB"
    }

    private func stat(_ icon: String, _ value: String, _ color: Color, detail: String? = nil, detailTint: Color = .secondary) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).foregroundStyle(.secondary)
            Text(value).fontWeight(.semibold).foregroundStyle(color == .secondary ? .primary : color)
            if let detail { Text(detail).foregroundStyle(detailTint == .secondary ? Color.secondary : detailTint) }
        }
        .lineLimit(1)
    }
}
