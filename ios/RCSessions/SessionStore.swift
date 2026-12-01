import Foundation
import Observation
import Security

enum OpenMode: String, CaseIterable, Identifiable {
    case claudeApp, native
    var id: String { rawValue }
    var label: String { self == .claudeApp ? "Claude app" : "Native view (beta)" }
}

/// Order of the flat (no folders) chat list.
enum ChatSort: String, CaseIterable, Identifiable {
    case newest, name
    var id: String { rawValue }
    var label: String { self == .newest ? "Newest first" : "Name" }
}

enum FolderSort: String, CaseIterable, Identifiable {
    case alphabetical, recent
    var id: String { rawValue }
    var label: String { self == .alphabetical ? "Name" : "Recent activity" }
}

@MainActor
@Observable
final class SessionStore {
    private(set) var listing: Listing?
    /// The Mac's load from the latest listing.
    private(set) var systemLoad: SystemLoad?
    @ObservationIgnored private var lastCacheSave = Date.distantPast
    /// The helper's revision of `listing`, and the query it was for, so refreshes fetch only changes.
    @ObservationIgnored private var listingRev: String?
    @ObservationIgnored private var listingQuery: String?
    private(set) var error: String?
    private(set) var isLoading = false

    var server: String { didSet { defaults.set(server, forKey: "server") } }
    var token: String { didSet { Keychain.token = token } }
    /// Look-back in days; 0 shows every chat. (New key, so the default of a week applies once.)
    var days: Int { didSet { defaults.set(days, forKey: "lookBackDays") } }
    /// Group chats under their folders, or show one list.
    var groupByFolder: Bool { didSet { defaults.set(groupByFolder, forKey: "groupByFolder") } }
    var chatSort: ChatSort { didSet { defaults.set(chatSort.rawValue, forKey: "chatSort") } }
    /// Where tapping a session opens it.
    var openMode: OpenMode { didSet { defaults.set(openMode.rawValue, forKey: "openMode") } }
    var folderSort: FolderSort { didSet { defaults.set(folderSort.rawValue, forKey: "folderSort") } }
    /// Include sessions that have never had Remote Control (they can still be resumed with it).
    var showMacOnly: Bool { didSet { defaults.set(showMacOnly, forKey: "showMacOnly") } }
    var collapsed: Set<String> { didSet { defaults.set(Array(collapsed), forKey: "collapsed") } }
    /// Folder paths the user explicitly hid.
    var hidden: Set<String> { didSet { defaults.set(Array(hidden), forKey: "hidden") } }
    /// Session ids the user explicitly hid. New sessions have new ids, so they still show up.
    var hiddenSessions: Set<String> { didSet { defaults.set(Array(hiddenSessions), forKey: "hiddenSessions") } }
    /// Pinned session ids, in the order they were pinned.
    var pinned: [String] { didSet { defaults.set(pinned, forKey: "pinned") } }
    /// When each session was last opened (seconds since 1970), for unread tracking.
    private var seen: [String: Double] { didSet { defaults.set(seen, forKey: "seen") } }
    /// Sessions with no `seen` entry count as read up to this time (first launch), so existing
    /// sessions don't all start out unread.
    private let seenBaseline: Double
    // MARK: Notifications
    var notifyFinished: Bool { didSet { defaults.set(notifyFinished, forKey: "notifyFinished"); Task { await sendDeviceRegistration() } } }
    var notifyWaiting: Bool { didSet { defaults.set(notifyWaiting, forKey: "notifyWaiting"); Task { await sendDeviceRegistration() } } }
    /// Whether the Mac helper has an APNs key set up (nil until asked).
    private(set) var pushConfiguredOnMac: Bool?
    var notificationError: String?
    /// Set when a notification is tapped; the list opens that chat.
    var openFromNotification: String?
    /// Set when a notification that isn't about a session is tapped; the list opens Notifications.
    var openNoteFromNotification: String?
    /// Notifications not tied to a session (reminders from other agents), newest first.
    private(set) var notes: [Note] = []
    /// When the Notifications list was last opened (seconds since 1970).
    var notesSeenAt: Double { didSet { defaults.set(notesSeenAt, forKey: "notesSeenAt") } }
    var unreadNotesCount: Int { notes.filter { $0.createdAt.timeIntervalSince1970 > notesSeenAt }.count }
    /// The chat on screen, so its own notifications don't show as banners.
    var viewingSessionId: String?

    /// Show the "Running" folder at the top of the list, collecting every working or waiting session.
    var showRunningFolder: Bool { didSet { defaults.set(showRunningFolder, forKey: "showRunningFolder") } }
    /// Show the Mac's CPU, memory and Claude process count above the list.
    var showMacLoad: Bool { didSet { defaults.set(showMacLoad, forKey: "showMacLoad") } }
    /// Show the "New" folder at the top of the list, collecting every unread session.
    var showNewFolder: Bool { didSet { defaults.set(showNewFolder, forKey: "showNewFolder") } }
    /// Show only sessions with new activity since they were last opened.
    var unreadOnly: Bool { didSet { defaults.set(unreadOnly, forKey: "unreadOnly") } }
    /// Show hidden folders and sessions (dimmed) so they can be unhidden.
    var showHidden: Bool { didSet { defaults.set(showHidden, forKey: "showHidden") } }
    /// Every folder ever seen (path -> name), so a folder never disappears just because its
    /// sessions fell out of the look-back window.
    private var knownFolders: [String: String] { didSet { defaults.set(knownFolders, forKey: "knownFolders") } }

    // MARK: Models and usage
    /// Model for new sessions ("" = the Mac's default).
    var defaultModel: String { didSet { defaults.set(defaultModel, forKey: "defaultModel") } }
    /// Effort for new sessions ("" = the Mac's default).
    var defaultEffort: String { didSet { defaults.set(defaultEffort, forKey: "defaultEffort") } }
    private(set) var efforts: [String] = ["low", "medium", "high", "xhigh", "max"]
    private(set) var macDefaultEffort: String?
    private(set) var models: [ModelInfo] = []
    private(set) var macDefaultModel: String?
    private(set) var usage: UsageReport?
    private(set) var usageLoading = false
    private(set) var usageError: String?

    private let defaults = UserDefaults.standard
    private let cacheURL = URL.cachesDirectory.appending(path: "listing.json")

    init() {
        server = defaults.string(forKey: "server") ?? ""
        token = Keychain.token ?? ""
        days = defaults.object(forKey: "lookBackDays") as? Int ?? 7
        groupByFolder = defaults.object(forKey: "groupByFolder") as? Bool ?? true
        chatSort = ChatSort(rawValue: defaults.string(forKey: "chatSort") ?? "") ?? .newest
        openMode = OpenMode(rawValue: defaults.string(forKey: "openMode") ?? "") ?? .claudeApp
        folderSort = FolderSort(rawValue: defaults.string(forKey: "folderSort") ?? "") ?? .alphabetical
        showMacOnly = defaults.object(forKey: "showMacOnly") as? Bool ?? true
        collapsed = Set(defaults.stringArray(forKey: "collapsed") ?? [])
        hidden = Set(defaults.stringArray(forKey: "hidden") ?? [])
        hiddenSessions = Set(defaults.stringArray(forKey: "hiddenSessions") ?? [])
        pinned = defaults.stringArray(forKey: "pinned") ?? []
        notesSeenAt = defaults.object(forKey: "notesSeenAt") as? Double ?? Date().timeIntervalSince1970
        showHidden = defaults.bool(forKey: "showHidden")
        knownFolders = defaults.dictionary(forKey: "knownFolders") as? [String: String] ?? [:]
        seen = defaults.dictionary(forKey: "seen") as? [String: Double] ?? [:]
        unreadOnly = defaults.bool(forKey: "unreadOnly")
        showNewFolder = defaults.object(forKey: "showNewFolder") as? Bool ?? true
        showRunningFolder = defaults.object(forKey: "showRunningFolder") as? Bool ?? true
        showMacLoad = defaults.object(forKey: "showMacLoad") as? Bool ?? true
        defaultModel = defaults.string(forKey: "defaultModel") ?? ""
        defaultEffort = defaults.string(forKey: "defaultEffort") ?? ""
        if let data = defaults.data(forKey: "usage") { usage = try? JSONDecoder.helper.decode(UsageReport.self, from: data) }
        notifyFinished = defaults.object(forKey: "notifyFinished") as? Bool ?? true
        notifyWaiting = defaults.object(forKey: "notifyWaiting") as? Bool ?? true
        var baseline = defaults.object(forKey: "seenBaseline") as? Double ?? Date().timeIntervalSince1970
        #if DEBUG
        // UI tests: start with everything from the last 3 days unread.
        if ProcessInfo.processInfo.environment["RCS_UNREAD_TEST"] != nil {
            baseline = Date().timeIntervalSince1970 - 3 * 86400
            seen = [:]
        } else if ProcessInfo.processInfo.environment["RCS_RESET"] != nil {
            baseline = Date().timeIntervalSince1970   // other tests start with nothing unread
            seen = [:]
        }
        #endif
        seenBaseline = baseline
        defaults.set(baseline, forKey: "seenBaseline")
        #if DEBUG
        // Lets the simulator and UI tests point at a helper without the setup sheet.
        let env = ProcessInfo.processInfo.environment
        if let s = env["RCS_SERVER"] { server = s }
        if let t = env["RCS_TOKEN"] { token = t }
        if env["RCS_RESET"] != nil { hidden = []; hiddenSessions = []; pinned = []; collapsed = []; showHidden = false; openMode = .claudeApp; unreadOnly = false }
        if let m = env["RCS_OPEN_MODE"], let mode = OpenMode(rawValue: m) { openMode = mode }
        #endif
        // Show the last listing straight away, so the order is there before the network answers.
        if let data = try? Data(contentsOf: cacheURL) {
            listing = try? JSONDecoder.helper.decode(Listing.self, from: data)
        }
        if let listing { remember(listing); systemLoad = listing.system }
        if let data = defaults.data(forKey: "models"), let r = try? JSONDecoder().decode(ModelsResponse.self, from: data) {
            applyModels(r)
        }
    }

    /// Writes the listing for the next launch, off the main thread and at most once a minute.
    private func saveCache(_ listing: Listing) {
        guard Date.now.timeIntervalSince(lastCacheSave) > 60 else { return }
        lastCacheSave = .now
        let url = cacheURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder.helper.encode(listing) { try? data.write(to: url) }
        }
    }

    private func remember(_ listing: Listing) {
        var known = knownFolders
        for f in listing.folders { known[f.path] = f.name }
        if known != knownFolders { knownFolders = known }
    }

    /// Handles `rcsessions://configure?server=…&token=…`, the setup link the helper prints.
    func configure(from url: URL) {
        guard url.scheme == "rcsessions", url.host() == "configure",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return }
        if let s = items.first(where: { $0.name == "server" })?.value { server = s }
        if let t = items.first(where: { $0.name == "token" })?.value { token = t }
        Task { await refresh(); await setUpNotifications() }
    }

    var isConfigured: Bool { client != nil && !token.isEmpty }
    var client: HelperClient? { HelperClient(server: server, token: token) }

    func refresh() async {
        guard let client, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            // The full list is large (1,000+ sessions), so after the first fetch ask only for what
            // changed since then. A change of look-back or pins needs a fresh full list.
            let query = "\(days)|\(pinned.sorted().joined(separator: ","))"
            let since = query == listingQuery ? listingRev : nil
            let response = try await client.listing(days: days, include: pinned, since: since)
            // The Mac's load changes on every fetch; keep it apart so it doesn't redraw every list.
            if systemLoad != response.system { systemLoad = response.system }
            let fresh: Listing
            if response.delta == true, let current = listing {
                let foldersSame = current.folders.map { [$0.path, $0.name, "\($0.served)"] } == response.folders.map { [$0.path, $0.name, "\($0.served)"] }
                fresh = foldersSame && (response.removed ?? []).isEmpty && response.folders.allSatisfy(\.sessions.isEmpty)
                    ? current : current.merging(response)
            } else {
                fresh = response
            }
            listingRev = response.rev
            listingQuery = query
            // Only replace the list, and redraw, when it changed.
            if listing?.host != fresh.host || listing?.folders != fresh.folders {
                listing = fresh
                remember(fresh)
                saveCache(fresh)
            }
            error = nil
            await loadNotes()
        } catch is CancellationError {
        } catch let e as URLError where e.code == .cancelled {
        } catch {
            self.error = error.localizedDescription
        }
    }

    func loadModels() async {
        guard let client, let r = try? await client.models() else { return }
        applyModels(r)
        if let data = try? JSONEncoder().encode(r) { defaults.set(data, forKey: "models") }
    }

    private func applyModels(_ r: ModelsResponse) {
        models = r.models
        macDefaultModel = r.macDefault
        if let e = r.efforts, !e.isEmpty { efforts = e }
        macDefaultEffort = r.macDefaultEffort
    }

    var macDefaultEffortLabel: String { macDefaultEffort.map { "Mac default (\($0))" } ?? "Mac default" }

    /// "Opus 5.5" for "claude-opus-5-5"; other ids as they are.
    func modelLabel(_ id: String?) -> String? {
        guard let id else { return nil }
        return models.first { $0.id == id }?.label ?? id.replacingOccurrences(of: "claude-", with: "")
    }

    var macDefaultLabel: String { macDefaultModel.map { "Mac default (\($0))" } ?? "Mac default" }

    // MARK: Notes

    func loadNotes() async {
        guard let client, let fresh = try? await client.notes() else { return }
        notes = fresh
    }

    func deleteNote(_ note: Note) async {
        notes.removeAll { $0.id == note.id }
        try? await client?.deleteNotes(id: note.id)
    }

    func clearNotes() async {
        notes = []
        try? await client?.deleteNotes()
    }

    /// Shows the last reading at once, then reads fresh numbers if it's over a minute old.
    func loadUsage(force: Bool = false) async {
        guard let client, !usageLoading else { return }
        usageLoading = true
        defer { usageLoading = false }
        do {
            if usage == nil && !force { setUsage(try await client.usage(refresh: false)) }
            if force || usage.map({ Date().timeIntervalSince($0.fetchedAt) > 60 }) ?? true {
                setUsage(try await client.usage(refresh: true))
            }
            usageError = nil
        } catch is CancellationError {
        } catch let e as URLError where e.code == .cancelled {
        } catch {
            usageError = error.localizedDescription
        }
    }

    private func setUsage(_ r: UsageReport) {
        usage = r
        if let data = try? JSONEncoder.helper.encode(r) { defaults.set(data, forKey: "usage") }
    }

    /// Asks the helper whether it can send pushes, then registers this phone if it can.
    func setUpNotifications() async {
        guard let client else { return }
        pushConfiguredOnMac = try? await client.notificationsConfigured()
        await NotificationsController.shared.requestAndRegister()
    }

    func sendDeviceRegistration() async {
        guard let client, let token = NotificationsController.shared.deviceToken else { return }
        do {
            pushConfiguredOnMac = try await client.registerDevice(token: token, env: NotificationsController.apnsEnvironment,
                                                                  finished: notifyFinished, waiting: notifyWaiting)
            notificationError = nil
        } catch {
            notificationError = error.localizedDescription
        }
    }

    func sendTestNotification() async throws {
        guard let client, let token = NotificationsController.shared.deviceToken else {
            throw HelperError(message: "This phone hasn't registered for notifications yet. Allow notifications for RC Sessions in Settings.")
        }
        try await client.testNotification(token: token)
    }

    func session(id: String) -> Session? {
        listing?.folders.lazy.flatMap(\.sessions).first { $0.id == id }
    }

    // MARK: Unread

    /// Finished (not working, waiting or running a background task) with activity since it was last opened.
    func isUnread(_ s: Session) -> Bool {
        guard let activity = s.lastActivity?.timeIntervalSince1970, !s.isRunning else { return false }
        return activity > (seen[s.id] ?? seenBaseline) + 1
    }

    /// Called on each poll that brings new messages; writing `seen` saves it and redraws every
    /// list, so skip it when this chat was marked in the last half minute (leaving the chat marks it too).
    func markSeen(_ id: String, force: Bool = true) {
        let now = Date().timeIntervalSince1970
        if !force, let last = seen[id], now - last < 30 { return }
        seen[id] = now
    }
    func markUnread(_ id: String) { seen[id] = 0 }

    func markAllSeen() {
        let now = Date().timeIntervalSince1970
        var all = seen
        for f in listing?.folders ?? [] { for s in f.sessions { all[s.id] = now } }
        seen = all
    }

    /// Sessions working, waiting for input or running a background task (outside hidden folders),
    /// waiting ones first, then newest.
    var runningSessions: [(session: Session, folder: Folder)] {
        (listing?.folders ?? []).filter { !isHidden($0) }
            .flatMap { f in f.sessions.filter { !isHidden($0) && $0.isRunning }.map { (session: $0, folder: f) } }
            .sorted { a, b in
                if a.session.isWaiting != b.session.isWaiting { return a.session.isWaiting }
                return (a.session.lastActivity ?? .distantPast) > (b.session.lastActivity ?? .distantPast)
            }
    }

    /// Every unread session (outside hidden folders and sessions), newest first, with its folder.
    var unreadSessions: [(session: Session, folder: Folder)] {
        (listing?.folders ?? []).filter { !isHidden($0) }
            .flatMap { f in f.sessions.filter { !isHidden($0) && isUnread($0) }.map { (session: $0, folder: f) } }
            .sorted { ($0.session.lastActivity ?? .distantPast) > ($1.session.lastActivity ?? .distantPast) }
    }

    /// Unread sessions you'd see (hidden folders and sessions don't count).
    var unreadCount: Int {
        (listing?.folders ?? []).filter { !isHidden($0) }
            .flatMap(\.sessions).filter { !isHidden($0) && isUnread($0) }.count
    }

    func isHidden(_ folder: Folder) -> Bool { hidden.contains(folder.path) }
    func isPinned(_ session: Session) -> Bool { pinned.contains(session.id) }

    func setPinned(_ ids: some Sequence<String>, _ pin: Bool) {
        if pin {
            for id in ids where !pinned.contains(id) { pinned.append(id) }
        } else {
            let drop = Set(ids)
            pinned.removeAll { drop.contains($0) }
        }
        if pin { Task { await refresh() } } // fetch any pinned chat older than the look-back window
    }

    /// Pinned sessions in pin order, with their folders. Pinning outranks hiding.
    var pinnedSessions: [(session: Session, folder: Folder)] {
        var byId: [String: (session: Session, folder: Folder)] = [:]
        for f in listing?.folders ?? [] { for s in f.sessions where pinned.contains(s.id) { byId[s.id] = (s, f) } }
        return pinned.compactMap { byId[$0] }
    }
    func isHidden(_ session: Session) -> Bool { hiddenSessions.contains(session.id) }

    /// Folders to show. A folder only drops out when the user hid it (or a search excludes it);
    /// folders with no recent or no visible sessions stay, empty.
    func folders(matching search: String) -> [Folder] {
        guard let listing else { return [] }
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        var all = listing.folders
        let present = Set(all.map(\.path))
        for (path, name) in knownFolders where !present.contains(path) {
            all.append(Folder(path: path, name: name, served: false, sessions: []))
        }
        var result: [Folder] = all.compactMap { folder in
            if isHidden(folder) && !showHidden && query.isEmpty { return nil }
            let folderMatches = folder.name.lowercased().contains(query)
            let sessions = folder.sessions.filter { s in
                (!unreadOnly || isUnread(s))
                    && (showMacOnly || s.remoteId != nil || s.live)
                    && (showHidden || !isHidden(s))
                    && (query.isEmpty || folderMatches || s.title.lowercased().contains(query)
                        || (s.lastPrompt?.lowercased().contains(query) ?? false))
            }
            if !query.isEmpty && sessions.isEmpty && !folderMatches { return nil }
            // The unread filter is an explicit choice, so folders with nothing unread drop out.
            if unreadOnly && sessions.isEmpty { return nil }
            return Folder(path: folder.path, name: folder.name, served: folder.served, sessions: sessions)
        }
        switch folderSort {
        case .alphabetical:
            result.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .recent:
            result.sort { ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast) }
        }
        return result
    }

    /// Counts for the "N hidden" row when hidden items aren't shown.
    var hiddenCounts: (folders: Int, sessions: Int) {
        let paths = Set((listing?.folders.map(\.path) ?? []) + knownFolders.keys)
        let ids = Set(listing?.folders.flatMap { $0.sessions.map(\.id) } ?? [])
        return (hidden.intersection(paths).count, hiddenSessions.intersection(ids).count)
    }

    /// Folders offered in the new-session picker.
    var allFolders: [Folder] { folders(matching: "") }

    /// Every visible chat in one list, for the no-folders view.
    func flatSessions(matching search: String) -> [(session: Session, folder: Folder)] {
        let items = folders(matching: search).flatMap { f in f.sessions.map { (session: $0, folder: f) } }
        switch chatSort {
        case .newest: return items.sorted { ($0.session.lastActivity ?? .distantPast) > ($1.session.lastActivity ?? .distantPast) }
        case .name: return items.sorted { $0.session.title.localizedCaseInsensitiveCompare($1.session.title) == .orderedAscending }
        }
    }
}

extension JSONEncoder {
    static let helper: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { date, encoder in
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var c = encoder.singleValueContainer()
            try c.encode(f.string(from: date))
        }
        return e
    }()
}

/// The helper token lives in the keychain rather than UserDefaults.
enum Keychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: Bundle.main.bundleIdentifier ?? "rcsessions",
        kSecAttrAccount as String: "helper-token",
    ]

    static var token: String? {
        get {
            var q = query
            q[kSecReturnData as String] = true
            var out: AnyObject?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set {
            SecItemDelete(query as CFDictionary)
            guard let newValue, !newValue.isEmpty else { return }
            var q = query
            q[kSecValueData as String] = Data(newValue.utf8)
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(q as CFDictionary, nil)
        }
    }
}
