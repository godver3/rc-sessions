import AVFoundation
import Foundation

struct HelperError: LocalizedError {
    let message: String
    /// Claude Code wants you to confirm you trust the folder before it starts there.
    var needsTrust = false
    /// Adding a folder that doesn't exist yet (it can be created).
    var missing = false
    var errorDescription: String? { message }
}

private struct HelperErrorBody: Decodable { let error: String?; let needsTrust: Bool?; let missing: Bool? }

/// API calls and image downloads use separate connection pools, so a slow image over a remote
/// link can't hold up sending a message or polling the chat.
private enum Sessions {
    static let api: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 4
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()
    static let media: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 3
        c.networkServiceType = .responsiveData
        return URLSession(configuration: c)
    }()
}

/// Talks to `helper/server.js` on the Mac.
struct HelperClient {
    let baseURL: URL
    let token: String

    init?(server: String, token: String) {
        var s = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "http://" + s }
        guard let url = URL(string: s) else { return nil }
        self.baseURL = url
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `include`: session ids to list even when older than `days` (pinned chats).
    func listing(days: Int, include: [String] = [], since: String? = nil) async throws -> Listing {
        var comps = URLComponents(url: baseURL.appending(path: "api/sessions"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "days", value: String(days))]
        if let since { comps.queryItems?.append(URLQueryItem(name: "since", value: since)) }
        if !include.isEmpty { comps.queryItems?.append(URLQueryItem(name: "include", value: include.joined(separator: ","))) }
        return try await send(URLRequest(url: comps.url!), timeout: 20)
    }

    /// `trust`: answer Claude Code's "do you trust this folder?" check for a folder it hasn't run in.
    func startSession(folder: String, name: String, prompt: String, permissionMode: String?, model: String?, effort: String?, images: [Data] = [], trust: Bool = false) async throws -> StartResult {
        struct Body: Encodable { let folder, name, prompt: String; let permissionMode, model, effort: String?; let images: [String]; let trust: Bool }
        return try await postJSON("api/sessions", body: Body(folder: folder, name: name, prompt: prompt, permissionMode: permissionMode,
                                                             model: model, effort: effort, images: images.map { $0.base64EncodedString() }, trust: trust), timeout: 120)
    }

    func models() async throws -> ModelsResponse {
        try await send(URLRequest(url: baseURL.appending(path: "api/models")), timeout: 15)
    }

    /// Without `refresh` the helper answers with what it last read (fast); a refresh takes ~10s.
    func usage(refresh: Bool) async throws -> UsageReport {
        var comps = URLComponents(url: baseURL.appending(path: "api/usage"), resolvingAgainstBaseURL: false)!
        if refresh { comps.queryItems = [URLQueryItem(name: "refresh", value: "1")] }
        return try await send(URLRequest(url: comps.url!), timeout: 60)
    }

    /// Sets a helper-started session's effort level for that session only.
    func setEffort(sessionId: String, effort: String) async throws {
        struct R: Decodable { let ok: Bool }
        let _: R = try await postJSON("api/sessions/\(sessionId)/effort", body: ["effort": effort], timeout: 30)
    }

    /// Moves a settings dialog's cursor to `row` and presses `key` (left, right or enter).
    /// Returns the dialog as it reads afterwards, or nil once it has closed.
    func pressForm(sessionId: String, row: Int, key: String) async throws -> TerminalForm? {
        struct Body: Encodable { let row: Int; let key: String }
        struct R: Decodable { let form: TerminalForm? }
        let r: R = try await postJSON("api/sessions/\(sessionId)/form", body: Body(row: row, key: key), timeout: 20)
        return r.form
    }

    /// Ends the background commands a finished turn left running. Returns how many were stopped.
    func stopBackground(sessionId: String) async throws -> Int {
        struct R: Decodable { let stopped: Int }
        let r: R = try await postJSON("api/sessions/\(sessionId)/stop-background", body: [String: String](), timeout: 20)
        return r.stopped
    }

    /// Switches a helper-started session's model for that session only.
    func setModel(sessionId: String, model: String) async throws {
        struct R: Decodable { let ok: Bool }
        let _: R = try await postJSON("api/sessions/\(sessionId)/model", body: ["model": model], timeout: 30)
    }

    /// A message with screenshots: the helper attaches each image, then types the text.
    func sendMessage(sessionId: String, text: String, images: [Data]) async throws {
        struct Body: Encodable { let text: String; let images: [String] }
        let _: [String: Bool] = try await postJSON("api/sessions/\(sessionId)/input",
                                                   body: Body(text: text, images: images.map { $0.base64EncodedString() }), timeout: 90)
    }

    func resume(sessionId: String) async throws -> StartResult {
        try await post("api/sessions/\(sessionId)/resume", body: [:])
    }

    /// Stops the Mac process holding the session (e.g. Claude desktop) and resumes it with Remote Control.
    func takeOver(sessionId: String) async throws -> StartResult {
        try await post("api/sessions/\(sessionId)/takeover", body: [:])
    }

    func transcript(sessionId: String, since: Int) async throws -> TranscriptPage {
        var comps = URLComponents(url: baseURL.appending(path: "api/sessions/\(sessionId)/transcript"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "since", value: String(since))]
        return try await send(URLRequest(url: comps.url!), timeout: 15)
    }

    /// Types a message (or a single key such as "esc", "enter", "1") into a helper-started session.
    func sendInput(sessionId: String, text: String? = nil, key: String? = nil, raw: Bool = false) async throws {
        var body: [String: String] = [:]
        if let text { body["text"] = text }
        if raw { body["raw"] = "1" }
        if let key { body["key"] = key }
        let _: [String: Bool] = try await post("api/sessions/\(sessionId)/input", body: body, timeout: 30)
    }

    func answer(sessionId: String, answers: [QuestionAnswer]) async throws {
        struct Body: Encodable { let answers: [QuestionAnswer] }
        let _: AnswerResult = try await postJSON("api/sessions/\(sessionId)/answer", body: Body(answers: answers), timeout: 60)
    }

    /// decision: "allow", "always" or "deny".
    func answerPermission(sessionId: String, decision: String) async throws {
        let _: AnswerResult = try await postJSON("api/sessions/\(sessionId)/answer", body: ["decision": decision], timeout: 30)
    }

    private struct AnswerResult: Decodable { let ok: Bool }

    private func postJSON<B: Encodable, T: Decodable>(_ path: String, body: B, timeout: TimeInterval) async throws -> T {
        var req = URLRequest(url: baseURL.appending(path: path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        return try await send(req, timeout: timeout)
    }

    /// Folders under the Mac's home folder matching a partly typed path (`~/ro`).
    func suggestDirs(_ path: String) async throws -> [DirSuggestion] {
        struct R: Decodable { let dirs: [DirSuggestion] }
        var comps = URLComponents(url: baseURL.appending(path: "api/dirs"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "path", value: path)]
        let r: R = try await send(URLRequest(url: comps.url!), timeout: 10)
        return r.dirs
    }

    /// Adds a folder to the helper's list so sessions can start there; `create` makes it if missing.
    func addFolder(path: String, create: Bool) async throws -> AddedFolder {
        struct Body: Encodable { let path: String; let create: Bool }
        return try await postJSON("api/folders", body: Body(path: path, create: create), timeout: 15)
    }

    func notificationsConfigured() async throws -> Bool {
        struct R: Decodable { let configured: Bool }
        let r: R = try await send(URLRequest(url: baseURL.appending(path: "api/notifications")), timeout: 15)
        return r.configured
    }

    /// Returns whether the Mac can send pushes yet.
    func registerDevice(token: String, env: String, finished: Bool, waiting: Bool) async throws -> Bool {
        struct Body: Encodable { let token, env: String; let finished, waiting: Bool }
        struct R: Decodable { let configured: Bool }
        let r: R = try await postJSON("api/devices", body: Body(token: token, env: env, finished: finished, waiting: waiting), timeout: 15)
        return r.configured
    }

    /// Notifications not tied to a session, newest first.
    func notes() async throws -> [Note] {
        struct R: Decodable { let notes: [Note] }
        let r: R = try await send(URLRequest(url: baseURL.appending(path: "api/notes")), timeout: 15)
        return r.notes
    }

    /// Deletes one note, or all of them when `id` is nil.
    func deleteNotes(id: String? = nil) async throws {
        var req = URLRequest(url: baseURL.appending(path: id.map { "api/notes/\($0)" } ?? "api/notes"))
        req.httpMethod = "DELETE"
        let _: [String: Bool] = try await send(req, timeout: 15)
    }

    func testNotification(token: String) async throws {
        let _: [String: Bool] = try await postJSON("api/notifications/test", body: ["token": token], timeout: 20)
    }

    /// A video the helper serves, streamed with the token (AVPlayer takes the header through the asset).
    func mediaAsset(src: String) -> AVURLAsset? {
        guard let url = URL(string: src, relativeTo: baseURL) else { return nil }
        return AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["Authorization": "Bearer \(token)"]])
    }

    /// Downloads a file the helper serves to a temporary file named `filename`.
    func download(src: String, filename: String) async throws -> URL {
        guard let url = URL(string: src, relativeTo: baseURL) else { throw HelperError(message: "Bad file path") }
        var req = URLRequest(url: url)
        req.timeoutInterval = 120
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (tmp, response) = try await Sessions.media.download(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw HelperError(message: "File not available") }
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appending(path: filename)
        try FileManager.default.moveItem(at: tmp, to: dest)
        return dest
    }

    /// Fetches an image the helper serves (`/api/images/…` or `/api/file?path=…`).
    func imageData(src: String) async throws -> Data {
        guard let url = URL(string: src, relativeTo: baseURL) else { throw HelperError(message: "Bad image path") }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await Sessions.media.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw HelperError(message: "Image not available") }
        return data
    }

    private func post<T: Decodable>(_ path: String, body: [String: String], timeout: TimeInterval = 90) async throws -> T {
        var req = URLRequest(url: baseURL.appending(path: path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        // Starting Claude on the Mac can take a while.
        return try await send(req, timeout: timeout)
    }

    private func send<T: Decodable>(_ request: URLRequest, timeout: TimeInterval) async throws -> T {
        var req = request
        req.timeoutInterval = timeout
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await Sessions.api.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let body = try? JSONDecoder().decode(HelperErrorBody.self, from: data)
            throw HelperError(message: body?.error ?? "The helper returned HTTP \(status)", needsTrust: body?.needsTrust ?? false, missing: body?.missing ?? false)
        }
        return try JSONDecoder.helper.decode(T.self, from: data)
    }
}
