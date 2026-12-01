import SwiftUI

/// Adds a folder on the Mac to the helper's list, so sessions can be started in it.
struct AddFolderView: View {
    @Environment(SessionStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    /// Called with the added folder's full path.
    var onAdded: (String) -> Void = { _ in }

    @State private var path = "~/"
    @State private var suggestions: [DirSuggestion] = []
    @State private var adding = false
    @State private var error: String?
    @State private var missing: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("~/folder", text: $path)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                        .submitLabel(.done)
                        .onSubmit { Task { await add(create: false) } }
                } header: {
                    Text("Folder on your Mac")
                } footer: {
                    Text("Inside your home folder. It stays in the folder list so you can start sessions there.")
                }
                if !suggestions.isEmpty {
                    Section("Suggestions") {
                        ForEach(suggestions) { d in
                            Button { path = d.path + "/" } label: {
                                Label(d.name, systemImage: "folder")
                            }
                        }
                    }
                }
                if let missing {
                    Section {
                        Button("Create \(missing) and add it", systemImage: "folder.badge.plus") { Task { await add(create: true) } }
                    } footer: {
                        Text("That folder doesn't exist yet.")
                    }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red).font(.footnote) }
                }
            }
            .navigationTitle("Add folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if adding { ProgressView() } else {
                        Button("Add") { Task { await add(create: false) } }.disabled(trimmed.count < 3)
                    }
                }
            }
            .task(id: path) {
                missing = nil
                error = nil
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let client = store.client else { return }
                if let dirs = try? await client.suggestDirs(path), !Task.isCancelled { suggestions = dirs }
            }
        }
    }

    private var trimmed: String {
        var p = path.trimmingCharacters(in: .whitespaces)
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    private func add(create: Bool) async {
        guard let client = store.client else { return }
        adding = true
        defer { adding = false }
        do {
            let r = try await client.addFolder(path: trimmed, create: create)
            await store.refresh()
            dismiss()
            onAdded(r.folder.path)
        } catch let e as HelperError where e.missing {
            missing = trimmed
        } catch {
            self.error = error.localizedDescription
        }
    }
}
