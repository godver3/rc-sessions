import Foundation

struct Listing: Codable {
    let host: String
    let generatedAt: Date
    let folders: [Folder]
    /// The Mac's load when the list was made (older helpers don't send it).
    let system: SystemLoad?
    /// Pass back as `since` to get only what changed (newer helpers).
    var rev: String? = nil
    /// This response holds only sessions changed since the given rev; every folder is still listed.
    var delta: Bool? = nil
    /// With `delta`: ids that dropped out of the list.
    var removed: [String]? = nil

    /// Applies a delta response to this (full) listing.
    func merging(_ d: Listing) -> Listing {
        var drop = Set(d.removed ?? [])
        for f in d.folders { for s in f.sessions { drop.insert(s.id) } }
        let old = Dictionary(folders.map { ($0.path, $0.sessions) }, uniquingKeysWith: { a, _ in a })
        // A session that moved folder shows up as changed in its new one, so drop it everywhere.
        let folders = d.folders.map { f in
            var sessions = (old[f.path] ?? []).filter { !drop.contains($0.id) } + f.sessions
            sessions.sort { ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast) }
            return Folder(path: f.path, name: f.name, served: f.served, sessions: sessions)
        }
        return Listing(host: d.host, generatedAt: d.generatedAt, folders: folders, system: d.system, rev: d.rev)
    }
}

struct SystemLoad: Codable, Hashable {
    let cpu: Int?
    let load: [Double]
    let cores: Int
    let memUsedGB: Double
    let memTotalGB: Int
    let memPercent: Int
    let swapUsedGB: Double?
    let claudeProcesses: Int
    let simulators: Int
    /// The internal disk and attached drives (newer helpers only).
    let disks: [DiskSpace]?
}

struct DiskSpace: Codable, Hashable {
    let name: String
    let path: String
    let usedGB: Int
    let freeGB: Int
    let totalGB: Int
    let percent: Int
}

struct Folder: Codable, Identifiable, Hashable {
    var id: String { path }
    let path: String
    let name: String
    /// A `claude remote-control` server is running in this folder.
    let served: Bool
    let sessions: [Session]

    var lastActivity: Date? { sessions.compactMap(\.lastActivity).max() }
}

struct Session: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let lastPrompt: String?
    let createdAt: Date?
    let lastActivity: Date?
    /// claude.ai id (`session_…`) if the session has ever had Remote Control.
    let remoteId: String?
    let url: String?
    /// A Claude process for this session is running on the Mac.
    let live: Bool
    /// Running on the Mac with Remote Control connected, so it can be continued from the phone.
    let remoteLive: Bool
    let status: String?
    let source: String?
    /// Started by the helper, so the native view can type into it.
    let controllable: Bool?

    /// Working: busy (thinking) or shell (running a command).
    var isBusy: Bool { status == "busy" || status == "shell" }
    var isWaiting: Bool { status == "waiting" }
    /// The turn is over but a background command Claude started (e.g. a monitor) is still running.
    var hasBackgroundTask: Bool { status == "background" }
    /// Not finished: working, waiting for input, or a background task still running.
    var isRunning: Bool { isBusy || isWaiting || hasBackgroundTask }
    var canType: Bool { controllable ?? false }
    /// Open on the Mac in another app (e.g. Claude desktop) without Remote Control.
    var heldOnMac: Bool { live && !remoteLive }
}

/// A session to show in the native chat view.
struct ChatTarget: Identifiable, Hashable {
    let id: String
    let title: String
}

struct ChatItem: Codable, Identifiable, Hashable {
    let seq: Int
    let role: String      // user | assistant | tool
    let kind: String      // text | tool | result
    let text: String
    let name: String?
    let error: Bool?
    let ts: Date?
    /// For `kind == "image"` or `"video"`: helper path of the file.
    let src: String?
    /// For `kind == "video"`: helper path of its poster frame.
    let poster: String?
    /// Image files on the Mac mentioned in a text item.
    let images: [String]?
    /// A message sent while Claude was working, delivered between its steps.
    let queued: Bool?
    var id: Int { seq }
}

struct TranscriptPage: Codable {
    let items: [ChatItem]
    let total: Int
    /// A question or permission prompt Claude is waiting on (helper-started sessions only).
    let pending: PendingPrompt?
    /// Claude Code's "waiting for" reason when the session is blocked on input.
    let waiting: String?
    /// The model behind the latest reply (or the last /model switch).
    let model: String?
    /// Effort level from the session's status bar (helper-started sessions).
    let effort: String?
    /// The session's terminal screen, when it's waiting on something no hook described.
    let screen: String?
    /// The menu read off that screen, if it shows one.
    let menu: TerminalMenu?
    /// A settings dialog read off that screen (rows changed with ←/→), if it shows one.
    let form: TerminalForm?
}

/// A Claude Code settings dialog, e.g. "Teach auto mode about your environment?".
struct TerminalForm: Codable, Hashable {
    let title: String
    let description: String?
    let rows: [FormRow]
    let hint: String?
}

struct FormRow: Codable, Hashable {
    let label: String
    /// nil for an action row such as Continue.
    let value: String?
    let cursor: Bool

    var isToggle: Bool { value == "true" || value == "false" }
}

/// A selection menu read off the session's terminal (numbers pick options).
struct TerminalMenu: Codable, Hashable {
    let title: String?
    let options: [MenuOption]
    let multi: Bool
    let hint: String?
    let tabs: String?
}

struct MenuOption: Codable, Hashable {
    let n: Int
    let label: String
    let description: String?
    let cursor: Bool
    let checked: Bool?

    /// Options that open a text field in the terminal.
    var takesText: Bool { label.range(of: #"^(Type something|Other|Something else|No, and tell Claude)"#, options: .regularExpression) != nil }
}

struct PendingPrompt: Codable, Hashable {
    let kind: String              // question | permission
    let at: Double?
    let questions: [PendingQuestion]?
    let tool: String?
    let summary: String?
    let canAlways: Bool?
}

struct PendingQuestion: Codable, Hashable {
    let question: String
    let header: String
    let multiSelect: Bool
    let options: [PendingOption]
}

struct PendingOption: Codable, Hashable {
    let label: String
    let description: String?
    /// Monospaced preview Claude attached to the option (shown beside the list in the terminal).
    let preview: String?
}

struct QuestionAnswer: Codable {
    var selected: [Int] = []
    var other: String = ""
}

/// A model the app offers (ids work with `claude --model`).
struct ModelInfo: Codable, Hashable, Identifiable {
    let id: String
    let label: String
    let blurb: String?
}

struct ModelsResponse: Codable {
    let models: [ModelInfo]
    /// The Mac's own default (the "model" setting in ~/.claude/settings.json), e.g. "opus".
    let macDefault: String?
    let efforts: [String]?
    let macDefaultEffort: String?
}

/// Plan limits as Claude Code's /usage shows them.
struct UsageReport: Codable, Hashable {
    let fetchedAt: Date
    let limits: [UsageLimit]
}

struct UsageLimit: Codable, Hashable, Identifiable {
    var id: String { label }
    let label: String
    let percent: Double
    let resets: String?
    let resetsAt: Date?
    let windowHours: Double?

    /// How far through the limit's window we are versus how much is used, as of `now`.
    func pace(at now: Date = .now) -> UsagePace? {
        guard let resetsAt, let windowHours, windowHours > 0 else { return nil }
        let window = windowHours * 3600, left = resetsAt.timeIntervalSince(now)
        guard left > 0, left <= window else { return nil }
        let elapsed = (1 - left / window) * 100
        var runsOut: Date?
        if elapsed >= 2, percent > 0, percent < 100 {
            let t = now.addingTimeInterval((100 - percent) / percent * (window - left))
            if t < resetsAt { runsOut = t }
        }
        return UsagePace(elapsed: elapsed, delta: percent - elapsed, runsOut: runsOut, isWeek: windowHours >= 168)
    }
}

struct UsagePace {
    let elapsed: Double
    /// Percent used minus percent of the window gone; positive means using faster than the clock.
    let delta: Double
    /// When 100% would be reached at the rate so far, if before the reset.
    let runsOut: Date?
    let isWeek: Bool
}

struct StartResult: Codable {
    let remoteId: String
    let sessionId: String?
    let url: String
}

extension JSONDecoder {
    static let helper: JSONDecoder = {
        let d = JSONDecoder()
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        d.dateDecodingStrategy = .custom { decoder in
            let s = try decoder.singleValueContainer().decode(String.self)
            if let date = withFraction.date(from: s) ?? plain.date(from: s) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Bad date \(s)"))
        }
        return d
    }()
}

/// A notification not tied to a session (e.g. a reminder another agent pushed), kept on the Mac.
struct Note: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let body: String
    let source: String?
    let url: String?
    let createdAt: Date

    /// The note's own link, or the first web link in its text.
    var link: URL? {
        if let url, let u = URL(string: url) { return u }
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        return detector?.firstMatch(in: body, range: NSRange(body.startIndex..., in: body))?.url
    }
}

struct DirSuggestion: Codable, Hashable, Identifiable {
    var id: String { path }
    let name: String
    /// `~/…`
    let path: String
}

struct AddedFolder: Codable {
    struct F: Codable { let path: String; let name: String }
    let folder: F
    let created: Bool?
}
