import SwiftUI

/// Native view of a session: the transcript from the Mac, plus a composer for sessions the helper
/// started (it types into their terminal). Prototype.
struct ChatView: View {
    @Environment(SessionStore.self) private var store
    @Environment(\.openURL) private var openURL

    let target: ChatTarget
    /// Called with a new session id after a resume or take over, so the view can follow it.
    var onRestart: (StartResult) -> Void = { _ in }

    @State private var items: [ChatItem] = []
    @State private var total = 0
    @State private var loaded = false
    /// Messages sent from here that haven't shown up in the transcript yet.
    @State private var outbox: [OutgoingMessage] = []
    @State private var attachments: [Attachment] = []
    @State private var working: String?
    @State private var error: String?
    @State private var showKeys = false
    @State private var expandedResults: Set<Int> = []
    @State private var composerFocused = false
    /// Whether the bottom of the chat is on screen; new messages only scroll the view when it is.
    @State private var atBottom = true
    /// Set once the user drags the chat, so the settle-to-bottom passes on open stop.
    @State private var userScrolled = false
    @State private var pending: PendingPrompt?
    @State private var waiting: String?
    @State private var screen: String?
    @State private var menu: TerminalMenu?
    @State private var form: TerminalForm?
    @State private var model: String?
    @State private var effort: String?
    /// Bumped after a tap so the poll loop fetches the new screen straight away.
    @State private var nudge = 0

    private var session: Session? { store.session(id: target.id) }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if !loaded {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                    } else if items.isEmpty {
                        Text("No messages yet.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity).padding(.top, 40)
                    }
                    // Older items are built lazily. The newest ones go in one plain stack, so
                    // that end of the chat always has its real height: lazy rows only get
                    // measured as they appear, which kept moving the bottom while scrolling to it.
                    ForEach(items.dropLast(Self.eagerTail)) { item in row(item) }
                    VStack(alignment: .leading, spacing: 10) {
                    ForEach(items.suffix(Self.eagerTail)) { item in row(item) }
                    ForEach(outbox) { message in
                        OutgoingBubble(message: message) {
                            Task { await retry(message) }
                        } discard: {
                            withAnimation { outbox.removeAll { $0.id == message.id } }
                        }
                    }
                    if session?.isBusy == true {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Working…").font(.footnote).foregroundStyle(.secondary)
                        }
                        .padding(.leading, 4)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .modifier(ChatScrollBehavior(atBottom: $atBottom, userScrolled: $userScrolled))
            .overlay(alignment: .bottomTrailing) {
                if !atBottom && loaded && !items.isEmpty {
                    Button { jumpToBottom(proxy) } label: {
                        Image(systemName: "arrow.down")
                            .font(.body.weight(.semibold))
                            .frame(width: 40, height: 40)
                            .background(.regularMaterial, in: Circle())
                            .overlay(Circle().strokeBorder(.quaternary))
                    }
                    .buttonStyle(.plain)
                    .padding(14)
                    .transition(.scale.combined(with: .opacity))
                    .accessibilityLabel("Jump to latest")
                }
            }
            .animation(.easeOut(duration: 0.15), value: atBottom)
            .onChange(of: items.count) { old, _ in
                if old == 0 {
                    // Rows are measured lazily, so the first jump to the bottom uses estimated
                    // heights. Re-check a few times while they settle, unless the user scrolls.
                    proxy.scrollTo("bottom", anchor: .bottom)
                    Task {
                        for ms in [60, 200, 450, 900, 1500] {
                            try? await Task.sleep(for: .milliseconds(ms))
                            if userScrolled { break }
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                    }
                } else if atBottom {
                    // Follow new messages only when already at the bottom.
                    withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }
        }
        .safeAreaInset(edge: .bottom) { bottomBar }
        .navigationTitle(session?.title ?? target.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if let s = session, let rid = s.remoteId {
                        Button("Open in Claude", systemImage: "arrow.up.forward.app") { openInClaude(rid, web: s.url) }
                        Button("Copy link", systemImage: "link") { UIPasteboard.general.string = s.url }
                    }
                    if let s = session {
                        let pinned = store.isPinned(s)
                        Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") { store.setPinned([s.id], !pinned) }
                    }
                    if session?.hasBackgroundTask == true {
                        Button("Stop background tasks", systemImage: "gearshape.2", role: .destructive) { Task { await stopBackground() } }
                    }
                    if session?.canType == true {
                        Button("Interrupt (Esc)", systemImage: "stop.circle") { Task { await send(key: "esc") } }
                        Picker(selection: Binding(get: { model ?? "" }, set: { m in Task { await switchModel(to: m) } })) {
                            ForEach(store.models) { Text($0.label).tag($0.id) }
                            if let model, !store.models.contains(where: { $0.id == model }) {
                                Text(store.modelLabel(model) ?? model).tag(model)
                            }
                        } label: {
                            Label("Model", systemImage: "cpu")
                            Text(store.modelLabel(model) ?? "")
                        }
                        .pickerStyle(.menu)
                        .disabled(session?.isBusy == true || session?.isWaiting == true)
                        Picker(selection: Binding(get: { effort ?? "" }, set: { e in Task { await switchEffort(to: e) } })) {
                            ForEach(store.efforts, id: \.self) { Text($0.capitalized).tag($0) }
                            if effort == nil { Text("Default").tag("") }
                        } label: {
                            Label("Effort", systemImage: "gauge.with.dots.needle.50percent")
                            Text(effort?.capitalized ?? "")
                        }
                        .pickerStyle(.menu)
                        .disabled(session?.isBusy == true || session?.isWaiting == true)
                    } else if let label = store.modelLabel(model) {
                        Text("Model: \(label)")
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("Session options")
            }
        }
        .task(id: target.id) { await poll() }
        .task { if store.models.isEmpty { await store.loadModels() } }
        // Anything that happens while the chat is open has been seen.
        .onAppear { store.markSeen(target.id); store.viewingSessionId = target.id }
        .onDisappear {
            store.markSeen(target.id)
            if store.viewingSessionId == target.id { store.viewingSessionId = nil }
        }
        .overlay {
            if let working {
                ProgressView(working)
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .alert("Couldn't do that", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    // MARK: Bottom bar

    @ViewBuilder private var bottomBar: some View {
        VStack(spacing: 8) {
            if pending != nil || waiting != nil {
                // Smaller while typing, so the keyboard doesn't bury the composer.
                CappedScroll(maxHeight: UIScreen.main.bounds.height * (composerFocused ? 0.22 : 0.5)) { promptCard }
            }
            if let s = session, s.canType {
                if showKeys || (waiting != nil && pending == nil && menu == nil) { keyRow }
                composer
            } else {
                notControllableBar
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    /// A question, permission prompt or other "waiting for input" state, above the composer.
    @ViewBuilder private var promptCard: some View {
        if let p = pending, p.kind == "question", let qs = p.questions, !qs.isEmpty {
            QuestionCard(questions: qs) { answers in await answer(answers) }
                .id(p.at ?? 0)
        } else if let p = pending, p.kind == "permission" {
            PermissionCard(tool: p.tool ?? "a tool", summary: p.summary ?? "", canAlways: p.canAlways ?? false) { decision in
                await decide(decision)
            }
            .id(p.at ?? 0)
        } else if let menu, session?.canType == true {
            MenuCard(menu: menu, screen: screen,
                     press: { key in await send(key: key); nudge += 1 },
                     typeText: { n, text in
                         await send(key: String(n))
                         try? await Task.sleep(for: .milliseconds(400))
                         do { try await store.client?.sendInput(sessionId: target.id, text: text, raw: true) }
                         catch { self.error = error.localizedDescription }
                         nudge += 1
                     })
        } else if let form, session?.canType == true {
            FormCard(form: form,
                     press: { row, key in
                         do { self.form = try await store.client?.pressForm(sessionId: target.id, row: row, key: key) }
                         catch { self.error = error.localizedDescription }
                         nudge += 1
                     },
                     cancel: { await send(key: "esc"); nudge += 1 })
        } else if let waiting {
            WaitingCard(reason: waiting, screen: screen, canType: session?.canType ?? false,
                        press: { key in await send(key: key); nudge += 1 })
        }
    }

    private var composer: some View {
        // The draft lives in its own view so typing redraws only the composer, not the whole chat.
        ChatComposer(attachments: $attachments, showKeys: $showKeys, composerFocused: $composerFocused,
                     isBusy: session?.isBusy == true,
                     send: { text in await sendDraft(text) },
                     stop: { await send(key: "esc") })
    }

    /// For answering permission menus and other terminal prompts.
    private var keyRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach([("Esc", "esc"), ("↵", "enter"), ("↑", "up"), ("↓", "down"), ("←", "left"), ("→", "right"),
                         ("Space", "space"), ("⇥", "tab"), ("1", "1"), ("2", "2"), ("3", "3"),
                         ("⇧⇥ mode", "shiftTab"), ("⌃C", "ctrlC")], id: \.1) { label, key in
                    Button(label) { Task { await send(key: key) } }
                        .buttonStyle(.bordered)
                        .font(.footnote.monospaced())
                }
            }
        }
        .contentMargins(.horizontal, 12, for: .scrollContent)
    }

    @ViewBuilder private var notControllableBar: some View {
        let s = session
        VStack(alignment: .leading, spacing: 8) {
            Text(readOnlyReason(s))
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack {
                if let s, s.heldOnMac {
                    Button("Take over", systemImage: "arrow.down.left.circle") { Task { await restart(takeOver: true) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(s.isBusy)
                } else if s == nil || !(s!.live) {
                    Button("Resume here", systemImage: "play.circle") { Task { await restart(takeOver: false) } }
                        .buttonStyle(.borderedProminent)
                }
                if let s, let rid = s.remoteId, s.remoteLive {
                    Button("Open in Claude", systemImage: "arrow.up.forward.app") { openInClaude(rid, web: s.url) }
                        .buttonStyle(.bordered)
                }
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func readOnlyReason(_ s: Session?) -> String {
        guard let s else { return "Read-only: this session isn't in the current list." }
        if s.heldOnMac {
            return s.isBusy ? "Open on the Mac and working. Take over once it's idle." : "Read-only: open in another app on the Mac. Take over to reply from here."
        }
        if s.remoteLive { return "Read-only here: this session wasn't started by RC Sessions. Reply in the Claude app." }
        return "Read-only: not running. Resume to continue it from here."
    }

    /// How many of the newest items are laid out in full rather than lazily.
    private static let eagerTail = 40

    private func row(_ item: ChatItem) -> some View {
        ChatItemView(item: item, expanded: expandedResults.contains(item.seq)) {
            if expandedResults.contains(item.seq) { expandedResults.remove(item.seq) }
            else { expandedResults.insert(item.seq) }
        }
        .equatable()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(item.seq == items.last?.seq ? "last-item" : "item")
    }

    /// Scrolls to the newest message, re-checking while rows above it settle their heights.
    private func jumpToBottom(_ proxy: ScrollViewProxy) {
        withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
        Task {
            for ms in [250, 400, 700] {
                try? await Task.sleep(for: .milliseconds(ms))
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    // MARK: Actions

    private func poll() async {
        guard let client = store.client else { return }
        var since = 0
        var lastListRefresh = Date.distantPast
        items = []
        while !Task.isCancelled {
            do {
                let page = try await client.transcript(sessionId: target.id, since: since)
                if !page.items.isEmpty {
                    items.append(contentsOf: page.items)
                    store.markSeen(target.id, force: false)
                }
                reconcileOutbox(with: page.items)
                if pending != page.pending { withAnimation { pending = page.pending } }
                if waiting != page.waiting { withAnimation { waiting = page.waiting } }
                if screen != page.screen { screen = page.screen }
                if menu != page.menu { withAnimation { menu = page.menu } }
                if form != page.form { withAnimation { form = page.form } }
                if let m = page.model { model = m }
                if let e = page.effort { effort = e }
                since = max(since, page.items.last?.seq ?? since, page.total)
                total = page.total
                loaded = true
            } catch is CancellationError { return } catch {}
            let busy = session?.isBusy == true || pending != nil || waiting != nil
            // Sleep in short steps so a tap (nudge) triggers an immediate refresh.
            let start = nudge
            for _ in 0..<(busy ? 6 : 12) {
                try? await Task.sleep(for: .milliseconds(250))
                if nudge != start || Task.isCancelled { break }
            }
            // Keep the working/idle status fresh while it's working; otherwise refresh now and then.
            // Only changes come back (see SessionStore.refresh), so this is cheap.
            if Date.now.timeIntervalSince(lastListRefresh) > (busy ? 2 : 10) {
                lastListRefresh = .now
                await store.refresh()
            }
        }
    }

    /// Sends the draft. It shows straight away as "Sending…" and stays until it appears in the
    /// transcript; if the request fails, the transcript is checked before calling it unsent.
    private func sendDraft(_ draft: String) async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return }
        let message = OutgoingMessage(text: text, images: attachments.map(\.jpeg), thumbnails: attachments.map(\.thumbnail))
        attachments = []
        withAnimation { outbox.append(message) }
        await deliver(message)
    }

    private func retry(_ message: OutgoingMessage) async {
        update(message.id) { $0.state = .sending }
        await deliver(message)
    }

    private func deliver(_ message: OutgoingMessage) async {
        guard let client = store.client else { return }
        do {
            if message.images.isEmpty {
                try await client.sendInput(sessionId: target.id, text: message.text)
            } else {
                try await client.sendMessage(sessionId: target.id, text: message.text, images: message.images)
            }
            update(message.id) { $0.state = .sent }
            Task { await store.refresh() }
        } catch {
            // A slow link can drop the reply even though the message got through; look for it.
            for _ in 0..<6 {
                try? await Task.sleep(for: .seconds(1.5))
                if !outbox.contains(where: { $0.id == message.id }) { return }   // seen in the transcript
            }
            update(message.id) { $0.state = .failed(error.localizedDescription) }
        }
    }

    private func update(_ id: UUID, _ change: (inout OutgoingMessage) -> Void) {
        guard let i = outbox.firstIndex(where: { $0.id == id }) else { return }
        change(&outbox[i])
    }

    /// Drops outbox entries once the transcript shows them (or a while after they were sent).
    private func reconcileOutbox(with newItems: [ChatItem]) {
        guard !outbox.isEmpty else { return }
        let userTexts = newItems.filter { $0.role == "user" && $0.kind == "text" }.map(\.text)
        withAnimation {
            outbox.removeAll { m in
                if case .failed = m.state { return false }
                let matched = userTexts.contains { t in m.text.isEmpty ? t.contains("[Image") : t.contains(m.text) }
                return matched || (m.state == .sent && Date().timeIntervalSince(m.created) > 30)
            }
        }
    }

    private func answer(_ answers: [QuestionAnswer]) async {
        do {
            try await store.client?.answer(sessionId: target.id, answers: answers)
            withAnimation { pending = nil }
            await store.refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func decide(_ decision: String) async {
        do {
            try await store.client?.answerPermission(sessionId: target.id, decision: decision)
            withAnimation { pending = nil }
            await store.refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func send(key: String) async {
        do { try await store.client?.sendInput(sessionId: target.id, key: key) }
        catch { self.error = error.localizedDescription }
    }

    private func switchModel(to id: String) async {
        guard let client = store.client, id != model else { return }
        working = "Switching model…"
        defer { working = nil }
        do {
            try await client.setModel(sessionId: target.id, model: id)
            model = id
            nudge += 1
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func switchEffort(to level: String) async {
        guard let client = store.client, !level.isEmpty, level != effort else { return }
        working = "Setting effort…"
        defer { working = nil }
        do {
            try await client.setEffort(sessionId: target.id, effort: level)
            effort = level
            nudge += 1
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func stopBackground() async {
        guard let client = store.client else { return }
        working = "Stopping background tasks…"
        defer { working = nil }
        do {
            _ = try await client.stopBackground(sessionId: target.id)
            await store.refresh()
            nudge += 1
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func restart(takeOver: Bool) async {
        guard let client = store.client else { return }
        working = takeOver ? "Taking over…" : "Starting on the Mac…"
        defer { working = nil }
        do {
            let result = takeOver ? try await client.takeOver(sessionId: target.id) : try await client.resume(sessionId: target.id)
            await store.refresh()
            onRestart(result)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func openInClaude(_ remoteId: String, web: String?) {
        openURL(URL(string: "claude://code/\(remoteId)")!) { accepted in
            if !accepted, let web, let url = URL(string: web) { openURL(url) }
        }
    }
}

/// A message sent from the app, until the transcript has it.
struct OutgoingMessage: Identifiable {
    enum State: Equatable { case sending, sent, failed(String) }
    let id = UUID()
    let text: String
    let images: [Data]
    let thumbnails: [UIImage]
    let created = Date()
    var state: State = .sending
}

struct OutgoingBubble: View {
    let message: OutgoingMessage
    let retry: () -> Void
    let discard: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack {
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 6) {
                    if !message.thumbnails.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(Array(message.thumbnails.enumerated()), id: \.offset) { _, t in
                                Image(uiImage: t).resizable().scaledToFill()
                                    .frame(width: 48, height: 48).clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                        }
                    }
                    if !message.text.isEmpty { Text(message.text) }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 16))
                .opacity(message.state == .sending ? 0.6 : 1)
            }
            switch message.state {
            case .sending:
                Text("Sending…").font(.caption2).foregroundStyle(.secondary)
            case .sent:
                Text("Sent").font(.caption2).foregroundStyle(.secondary)
            case .failed(let reason):
                HStack(spacing: 10) {
                    Text("Not sent: \(reason)").font(.caption2).foregroundStyle(.red).lineLimit(2)
                    Button("Retry", action: retry).font(.caption.weight(.semibold))
                    Button("Discard", role: .destructive, action: discard).font(.caption)
                }
            }
        }
        .accessibilityIdentifier("outgoing-message")
    }
}

/// Opens at the bottom. While the bottom is in view it stays pinned there as rows settle and new
/// content arrives; once scrolled up, the reading position is kept instead.
private struct ChatScrollBehavior: ViewModifier {
    @Binding var atBottom: Bool
    @Binding var userScrolled: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(atBottom ? .bottom : .top, for: .sizeChanges)
                .onScrollGeometryChange(for: Bool.self) { g in
                    // visibleRect is in content coordinates, so insets don't matter.
                    g.visibleRect.maxY >= g.contentSize.height - 80
                } action: { _, isAtBottom in
                    atBottom = isAtBottom
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting { userScrolled = true }
                }
        } else {
            content.defaultScrollAnchor(.bottom)
        }
    }
}

struct ChatItemView: View, Equatable {
    let item: ChatItem
    let expanded: Bool
    let toggle: () -> Void

    // The toggle closure is new on every redraw; compare only what's shown, so unchanged rows skip
    // re-rendering.
    nonisolated static func == (a: Self, b: Self) -> Bool { a.item == b.item && a.expanded == b.expanded }

    var body: some View {
        switch (item.role, item.kind) {
        case (_, "event"):
            // Claude Code's own notices (e.g. a background task finished), not something you sent.
            Label(item.text, systemImage: "bell")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .padding(.vertical, 2)
        case (_, "compact"):
            // Claude Code summarised the earlier conversation to free up context.
            HStack(spacing: 8) {
                Rectangle().fill(.quaternary).frame(height: 1)
                Label(item.text, systemImage: "rectangle.compress.vertical")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Rectangle().fill(.quaternary).frame(height: 1)
            }
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
        case (_, "image"):
            if let src = item.src {
                HStack {
                    if item.role == "user" { Spacer(minLength: 40) }
                    RemoteImage(src: src, caption: item.text.isEmpty ? nil : item.text)
                        .padding(.leading, item.role == "tool" ? 20 : 0)
                    if item.role != "user" { Spacer(minLength: 0) }
                }
            }
        case (_, "video"):
            if let src = item.src {
                HStack {
                    RemoteVideo(src: src, poster: item.poster, caption: item.text.isEmpty ? nil : item.text)
                    Spacer(minLength: 0)
                }
            }
        case ("user", _):
            VStack(alignment: .trailing, spacing: 3) {
                HStack {
                    Spacer(minLength: 40)
                    Text(item.text)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.accentColor.opacity(0.25), in: RoundedRectangle(cornerRadius: 16))
                }
                if item.queued == true {
                    Label("Sent while Claude was working", systemImage: "arrow.turn.down.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        case (_, "tool"):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: icon(for: item.name)).font(.caption).foregroundStyle(.secondary)
                Text(item.name ?? "Tool").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(item.text).font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(2)
            }
        case (_, "result"):
            if !item.text.isEmpty {
                Button(action: toggle) {
                    Text(item.text)
                        .font(.caption2.monospaced())
                        .foregroundStyle(item.error == true ? .red : .secondary)
                        .lineLimit(expanded ? nil : 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color(.secondarySystemBackground).opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .padding(.leading, 20)
            }
        default:
            VStack(alignment: .leading, spacing: 8) {
                MarkdownView(item.text)
                    .textSelection(.enabled)
                if let images = item.images, !images.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(images, id: \.self) { src in
                                RemoteImage(src: src, caption: imageName(src), maxHeight: 150)
                            }
                        }
                    }
                }
            }
        }
    }

    private func imageName(_ src: String) -> String? {
        URLComponents(string: src)?.queryItems?.first { $0.name == "path" }?.value.map { ($0 as NSString).lastPathComponent }
    }

    private func markdown(_ s: String) -> AttributedString {
        MarkdownCache.inline(s)
    }

    private func icon(for name: String?) -> String {
        switch name {
        case "Bash": "terminal"
        case "Read": "doc.text"
        case "Edit", "Write", "MultiEdit": "pencil"
        case "Grep", "Glob": "magnifyingglass"
        case "WebFetch", "WebSearch": "globe"
        case "Agent", "Task": "person.2"
        default: "wrench.and.screwdriver"
        }
    }
}

/// The message box and its buttons. Owns the draft so keystrokes don't redraw the transcript.
private struct ChatComposer: View {
    @Binding var attachments: [Attachment]
    @Binding var showKeys: Bool
    @Binding var composerFocused: Bool
    let isBusy: Bool
    let send: (String) async -> Void
    let stop: () async -> Void

    @State private var draft = ""

    private var isEmpty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AttachmentStrip(attachments: $attachments)
            HStack(alignment: .bottom, spacing: 8) {
                Button { withAnimation { showKeys.toggle() } } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.body)
                        .foregroundStyle(showKeys ? Color.accentColor : .secondary)
                        .frame(width: 32, height: 36)
                }
                .accessibilityLabel("Terminal keys")
                AttachmentPicker(attachments: $attachments, compact: true)
                PastableTextView(text: $draft, placeholder: "Message",
                                 isFocused: $composerFocused,
                                 onPasteImages: { images in withAnimation { attachments.add(images) } })
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                if isBusy && isEmpty {
                    // While Claude works, an empty composer offers Stop (Esc, Claude Code's interrupt).
                    Button { Task { await stop() } } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 30))
                    }
                    .accessibilityLabel("Stop")
                } else {
                    Button {
                        let text = draft
                        draft = ""
                        Task { await send(text) }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
                    }
                    .disabled(isEmpty)
                    .accessibilityLabel("Send")
                }
            }
        }
    }
}
