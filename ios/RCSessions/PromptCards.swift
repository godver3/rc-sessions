import SwiftUI

/// Claude's AskUserQuestion, answered from the phone. The helper types the matching keys.
struct QuestionCard: View {
    let questions: [PendingQuestion]
    let submit: ([QuestionAnswer]) async -> Void

    @State private var answers: [QuestionAnswer]
    @State private var page = 0
    @State private var submitting = false

    init(questions: [PendingQuestion], submit: @escaping ([QuestionAnswer]) async -> Void) {
        self.questions = questions
        self.submit = submit
        _answers = State(initialValue: Array(repeating: QuestionAnswer(), count: questions.count))
    }

    private var complete: Bool {
        answers.allSatisfy { !$0.selected.isEmpty || !$0.other.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Claude is asking", systemImage: "questionmark.bubble.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.tint)
                Spacer()
                if questions.count > 1 {
                    Text("\(page + 1) of \(questions.count)").font(.caption).foregroundStyle(.secondary)
                }
            }
            if questions.count > 1 {
                // Tabs like the terminal's: one per question, ticked once answered.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(questions.indices, id: \.self) { i in
                            Button {
                                withAnimation { page = i }
                            } label: {
                                Label(questions[i].header.isEmpty ? "Q\(i + 1)" : questions[i].header,
                                      systemImage: answered(i) ? "checkmark.circle.fill" : "circle")
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(page == i ? Color.accentColor.opacity(0.25) : Color(.tertiarySystemBackground),
                                                in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            questionView(page)
            HStack {
                if questions.count > 1 && page < questions.count - 1 {
                    Button("Next") { withAnimation { page += 1 } }
                        .buttonStyle(.bordered)
                        .disabled(!answered(page))
                }
                Spacer()
                Button {
                    Task { submitting = true; await submit(answers); submitting = false }
                } label: {
                    if submitting { ProgressView() } else { Text("Submit answers") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!complete || submitting)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func answered(_ i: Int) -> Bool {
        !answers[i].selected.isEmpty || !answers[i].other.trimmingCharacters(in: .whitespaces).isEmpty
    }

    @ViewBuilder private func questionView(_ i: Int) -> some View {
        let q = questions[i]
        VStack(alignment: .leading, spacing: 6) {
            Text(q.question).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            if q.multiSelect {
                Text("Choose any").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(q.options.indices, id: \.self) { j in
                let option = q.options[j]
                let on = answers[i].selected.contains(j)
                Button {
                    toggle(question: i, option: j, multi: q.multiSelect)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: q.multiSelect ? (on ? "checkmark.square.fill" : "square")
                                                        : (on ? "largecircle.fill.circle" : "circle"))
                            .foregroundStyle(on ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label).foregroundStyle(.primary)
                            if let d = option.description, !d.isEmpty, d != option.label {
                                Text(d).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            // The terminal shows the highlighted option's preview beside the list; here, the
            // chosen option's (or the first one's until something is chosen).
            if let preview = (answers[i].selected.first.map { q.options[$0] } ?? q.options.first)?.preview, !preview.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Preview: \((answers[i].selected.first.map { q.options[$0].label }) ?? q.options[0].label)")
                        .font(.caption).foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(preview)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .padding(8)
                    }
                    .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            TextField(q.multiSelect ? "Other (optional)" : "Or type your own answer", text: Binding(
                get: { answers[i].other },
                set: { value in
                    answers[i].other = value
                    // A typed answer replaces the choice for single-select questions.
                    if !q.multiSelect && !value.isEmpty { answers[i].selected = [] }
                }
            ), axis: .vertical)
            .lineLimit(1...4)
            .textFieldStyle(.roundedBorder)
        }
    }

    private func toggle(question i: Int, option j: Int, multi: Bool) {
        if multi {
            if let k = answers[i].selected.firstIndex(of: j) { answers[i].selected.remove(at: k) }
            else { answers[i].selected.append(j) }
        } else {
            answers[i].selected = [j]
            answers[i].other = ""
            // Single choice: move on to the next question, like the terminal does (but stay put
            // when options have previews, so the chosen one can be read).
            let hasPreviews = questions[i].options.contains { !($0.preview ?? "").isEmpty }
            if i < questions.count - 1 && !hasPreviews { withAnimation { page = i + 1 } }
        }
    }
}

/// A tool permission prompt.
struct PermissionCard: View {
    let tool: String
    let summary: String
    let canAlways: Bool
    let decide: (String) async -> Void

    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Claude wants to use \(tool)", systemImage: "hand.raised.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            if !summary.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(summary).font(.footnote.monospaced()).padding(8)
                }
                .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Button("Deny", role: .destructive) { run("deny") }.buttonStyle(.bordered)
                Spacer()
                if canAlways {
                    Button("Always allow") { run("always") }.buttonStyle(.bordered)
                }
                Button("Allow") { run("allow") }.buttonStyle(.borderedProminent)
            }
            .disabled(busy)
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func run(_ decision: String) {
        Task { busy = true; await decide(decision); busy = false }
    }
}

/// Claude is waiting on something the helper couldn't describe; show the terminal text.
struct WaitingCard: View {
    let reason: String
    let screen: String?
    let canType: Bool
    var press: (String) async -> Void = { _ in }

    @State private var busy = false

    /// Keys offered by the dialog's hint line, e.g. "←/→ to change · Enter to continue · Esc to cancel".
    private var actions: [HintAction] { canType ? HintAction.parse(screen) : [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Claude is waiting: \(reason)", systemImage: "hourglass")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.yellow)
            if let screen, !screen.isEmpty {
                ScrollView {
                    Text(screen)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .defaultScrollAnchor(.bottom)
                .frame(maxHeight: 150)
                .padding(8)
                .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            }
            if !actions.isEmpty {
                HStack(spacing: 8) {
                    ForEach(actions) { a in
                        Button {
                            Task { busy = true; await press(a.key); busy = false }
                        } label: {
                            Text(a.label).frame(minWidth: a.primary ? 80 : nil)
                        }
                        .buttonStyle(.bordered)
                        .tint(a.primary ? .accentColor : nil)
                        .fontWeight(a.primary ? .semibold : .regular)
                        .accessibilityLabel(a.accessibility)
                    }
                }
                .disabled(busy)
            }
            Text(canType ? "This is the terminal on your Mac. Use the buttons, or the keys below (numbers pick options, ↵ confirms, Esc cancels)."
                         : "Answer it in the Claude app.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}

/// A menu read off the terminal (for prompts no hook described). Each tap sends the keys the
/// terminal expects; the card refreshes from the screen afterwards.
struct MenuCard: View {
    let menu: TerminalMenu
    let screen: String?
    let press: (String) async -> Void
    let typeText: (Int, String) async -> Void

    @State private var showTerminal = false
    @State private var textFor: Int?
    @State private var text = ""
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Claude is waiting for you", systemImage: "questionmark.bubble.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.tint)
            if let tabs = menu.tabs {
                Text(tabs.replacingOccurrences(of: "←", with: "").replacingOccurrences(of: "→", with: "")
                        .trimmingCharacters(in: .whitespaces))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let title = menu.title {
                Text(title).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(menu.options, id: \.n) { option in
                optionRow(option)
            }
            HStack(spacing: 8) {
                Button("Esc") { run { await press("esc") } }.buttonStyle(.bordered)
                if menu.multi || menu.tabs != nil {
                    Button("Next ⇥") { run { await press("tab") } }.buttonStyle(.bordered)
                }
                Spacer()
                Button {
                    withAnimation { showTerminal.toggle() }
                } label: {
                    Label("Terminal", systemImage: showTerminal ? "chevron.up" : "terminal")
                }
                .buttonStyle(.borderless)
                .font(.footnote)
            }
            .disabled(busy)
            if showTerminal, let screen {
                ScrollView(.horizontal) {
                    Text(screen)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder private func optionRow(_ option: MenuOption) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if option.takesText && option.checked == nil {
                    withAnimation { textFor = option.n }
                } else {
                    run { await press(String(option.n)) }
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if let checked = option.checked {
                        Image(systemName: checked ? "checkmark.square.fill" : "square")
                            .foregroundStyle(checked ? Color.accentColor : .secondary)
                    } else {
                        Text("\(option.n)")
                            .font(.footnote.monospacedDigit().weight(.semibold))
                            .frame(width: 22, height: 22)
                            .background(option.cursor ? Color.accentColor.opacity(0.3) : Color(.tertiarySystemBackground), in: Circle())
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.label).foregroundStyle(.primary)
                        if let d = option.description, !d.isEmpty, d != option.label {
                            Text(d).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 8)
                .background(option.cursor ? Color.accentColor.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy)
            if textFor == option.n {
                HStack {
                    TextField("Your answer", text: $text, axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.roundedBorder)
                    Button("Send") {
                        let value = text
                        run { await typeText(option.n, value) }
                        text = ""; textFor = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func run(_ action: @escaping () async -> Void) {
        Task { busy = true; await action(); busy = false }
    }
}

/// Keeps prompt cards to part of the screen; taller ones scroll.
struct CappedScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: Content
    @State private var height: CGFloat = 0

    var body: some View {
        ScrollView {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(max(height, 1), maxHeight))
    }
}

/// One key from a terminal dialog's hint line ("Enter to continue" -> a Continue button).
struct HintAction: Identifiable, Hashable {
    let key: String
    let label: String
    let accessibility: String
    let primary: Bool
    var id: String { key }

    static func parse(_ screen: String?) -> [HintAction] {
        guard let screen else { return [] }
        // The hint is the last line naming keys "to" do things.
        guard let line = screen.split(separator: "\n").last(where: { $0.contains(" to ") && $0.contains("·") || $0.contains("Enter to") })
        else { return [] }
        var out: [HintAction] = []
        for part in line.split(separator: "·") {
            let words = part.trimmingCharacters(in: .whitespaces)
            guard let r = words.range(of: " to ") else { continue }
            let keys = words[..<r.lowerBound].lowercased()
            let action = String(words[r.upperBound...])
            let title = action.prefix(1).uppercased() + action.dropFirst()
            switch keys {
            case "enter", "return", "↵": out.append(.init(key: "enter", label: title, accessibility: "\(title) (Enter)", primary: true))
            case "esc", "escape": out.append(.init(key: "esc", label: title, accessibility: "\(title) (Esc)", primary: false))
            case "tab": out.append(.init(key: "tab", label: title, accessibility: "\(title) (Tab)", primary: false))
            case "space": out.append(.init(key: "space", label: title, accessibility: "\(title) (Space)", primary: false))
            case "←/→", "←→", "left/right":
                out.append(.init(key: "left", label: "←", accessibility: "\(title): left", primary: false))
                out.append(.init(key: "right", label: "→", accessibility: "\(title): right", primary: false))
            case "↑/↓", "↑↓", "up/down":
                out.append(.init(key: "up", label: "↑", accessibility: "\(title): up", primary: false))
                out.append(.init(key: "down", label: "↓", accessibility: "\(title): down", primary: false))
            default: continue
            }
        }
        // Primary action last, like a dialog's confirm button.
        return out.filter { !$0.primary } + out.filter(\.primary)
    }
}

/// A Claude Code settings dialog shown as a form: switches for true/false rows, ‹ › for other
/// values, and its action rows (e.g. Continue) as buttons. Each change moves the terminal's cursor
/// to that row and presses ←/→ (or Enter), then the card reads the dialog again.
struct FormCard: View {
    let form: TerminalForm
    let press: (Int, String) async -> Void
    let cancel: () async -> Void

    @State private var busy = false
    @State private var showDetails = false

    private func run(_ row: Int, _ key: String) {
        Task { busy = true; await press(row, key); busy = false }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Claude Code is asking", systemImage: "slider.horizontal.3")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text(form.title).font(.headline)
            if let d = form.description {
                Text(d).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(showDetails ? nil : 3)
                    .onTapGesture { withAnimation { showDetails.toggle() } }
            }
            VStack(spacing: 0) {
                ForEach(Array(form.rows.enumerated()), id: \.offset) { i, row in
                    if let value = row.value {
                        HStack {
                            Text(row.label).font(.subheadline)
                            Spacer(minLength: 8)
                            if row.isToggle {
                                Toggle(row.label, isOn: Binding(get: { value == "true" }, set: { _ in run(i, "right") }))
                                    .labelsHidden()
                            } else {
                                Button { run(i, "left") } label: { Image(systemName: "chevron.left") }
                                    .accessibilityLabel("Previous \(row.label)")
                                Text(value).font(.subheadline.weight(.semibold)).frame(minWidth: 60)
                                Button { run(i, "right") } label: { Image(systemName: "chevron.right") }
                                    .accessibilityLabel("Next \(row.label)")
                            }
                        }
                        .buttonStyle(.borderless)
                        .padding(.vertical, 8)
                        if i + 1 < form.rows.count, form.rows[i + 1].value != nil { Divider() }
                    }
                }
            }
            .padding(.horizontal, 12)
            .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Button("Cancel") { Task { busy = true; await cancel(); busy = false } }
                    .buttonStyle(.bordered)
                Spacer()
                ForEach(Array(form.rows.enumerated()).filter { $0.element.value == nil }, id: \.offset) { i, row in
                    Button(row.label) { run(i, "enter") }
                        .buttonStyle(.borderedProminent)
                        .fontWeight(.semibold)
                }
            }
        }
        .disabled(busy)
        .overlay { if busy { ProgressView() } }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}
