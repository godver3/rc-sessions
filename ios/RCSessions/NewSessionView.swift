import SwiftUI

struct NewSessionView: View {
    @Environment(SessionStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let onStarted: (StartResult) -> Void

    @State private var folder: String
    @State private var name = ""
    @State private var prompt = ""
    @State private var permissionMode = ""
    @State private var model: String
    @State private var effort: String
    @State private var attachments: [Attachment] = []
    @State private var starting = false
    @State private var error: String?
    @State private var askTrust = false
    @State private var showAddFolder = false

    private static let modes: [(String, String)] = [
        ("", "Mac default"), ("default", "Ask"), ("acceptEdits", "Accept edits"),
        ("auto", "Auto"), ("plan", "Plan"),
    ]

    init(initialFolder: String?, defaultModel: String, defaultEffort: String, onStarted: @escaping (StartResult) -> Void) {
        _folder = State(initialValue: initialFolder ?? "")
        _model = State(initialValue: defaultModel)
        _effort = State(initialValue: defaultEffort)
        self.onStarted = onStarted
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Folder") {
                    Picker("Folder", selection: $folder) {
                        if folder.isEmpty { Text("Choose…").tag("") }
                        ForEach(store.allFolders) { f in
                            Text(f.name).tag(f.path)
                        }
                    }
                    .pickerStyle(.navigationLink)
                    if !folder.isEmpty {
                        Text(folder).font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Add folder…", systemImage: "folder.badge.plus") { showAddFolder = true }
                }
                Section {
                    TextField("Name (optional)", text: $name)
                    PastableTextView(text: $prompt, placeholder: "First message (optional)", minLines: 3, maxLines: 8,
                                     onPasteImages: { images in withAnimation { attachments.add(images) } })
                        .padding(.horizontal, -8)
                } footer: {
                    Text("Starts `claude --remote-control` in this folder on your Mac, then opens it in Claude.")
                }
                Section {
                    AttachmentPicker(attachments: $attachments)
                    AttachmentStrip(attachments: $attachments)
                } header: {
                    Text("Screenshots")
                } footer: {
                    Text("Sent with the first message. You can also paste screenshots into the message.")
                }
                Section {
                    ModelPicker(selection: $model)
                    EffortPicker(selection: $effort)
                    Picker("Permissions", selection: $permissionMode) {
                        ForEach(Self.modes, id: \.0) { Text($0.1).tag($0.0) }
                    }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red).font(.footnote) }
                }
            }
            .navigationTitle("New session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if starting { ProgressView() } else {
                        Button("Start") { Task { await start() } }.disabled(folder.isEmpty)
                    }
                }
            }
            .interactiveDismissDisabled(starting)
            .confirmationDialog("Trust this folder?", isPresented: $askTrust, titleVisibility: .visible) {
                Button("Trust this folder and start") { Task { await start(trust: true) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Claude Code hasn't run in \(folder) before. It asks you to confirm it's a project you created or trust, since Claude will be able to read, edit and run files there.")
            }
            .task { await store.loadModels() }
            .sheet(isPresented: $showAddFolder) { AddFolderView { path in folder = path } }
        }
    }

    private func start(trust: Bool = false) async {
        guard let client = store.client else { return }
        starting = true
        error = nil
        defer { starting = false }
        do {
            let result = try await client.startSession(
                folder: folder, name: name, prompt: prompt,
                permissionMode: permissionMode.isEmpty ? nil : permissionMode,
                model: model.isEmpty ? nil : model,
                effort: effort.isEmpty ? nil : effort,
                images: attachments.map(\.jpeg), trust: trust)
            dismiss()
            onStarted(result)
            await store.refresh()
        } catch let e as HelperError where e.needsTrust {
            askTrust = true
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Model choice for new sessions; "" means the Mac's default.
struct ModelPicker: View {
    @Environment(SessionStore.self) private var store
    var title = "Model"
    @Binding var selection: String

    var body: some View {
        Picker(title, selection: $selection) {
            Text(store.macDefaultLabel).tag("")
            ForEach(store.models) { Text($0.label).tag($0.id) }
            // A saved choice the helper no longer offers.
            if !selection.isEmpty && !store.models.contains(where: { $0.id == selection }) {
                Text(store.modelLabel(selection) ?? selection).tag(selection)
            }
        }
    }
}

/// Effort for new sessions; "" means the Mac's default.
struct EffortPicker: View {
    @Environment(SessionStore.self) private var store
    var title = "Effort"
    @Binding var selection: String

    var body: some View {
        Picker(title, selection: $selection) {
            Text(store.macDefaultEffortLabel).tag("")
            ForEach(store.efforts, id: \.self) { Text($0.capitalized).tag($0) }
        }
    }
}
