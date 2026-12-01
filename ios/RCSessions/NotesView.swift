import SwiftUI

/// Notifications that aren't about a session (reminders and alerts other agents push through the
/// Mac helper), kept after the banner is gone.
struct NotesView: View {
    @Environment(SessionStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    /// A note to scroll to (opened from its notification).
    var focus: String?
    @State private var confirmClear = false

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if store.notes.isEmpty {
                    ContentUnavailableView("No notifications", systemImage: "bell",
                                           description: Text("Reminders and alerts that aren't about a chat show up here."))
                }
                ForEach(store.notes) { note in
                    NoteRow(note: note, highlighted: note.id == focus)
                        .id(note.id)
                        .contextMenu {
                            Button("Copy", systemImage: "doc.on.doc") {
                                UIPasteboard.general.string = note.title.isEmpty ? note.body : "\(note.title)\n\(note.body)"
                            }
                            if let link = note.link {
                                Button("Open link", systemImage: "safari") { openURL(link) }
                            }
                            Button("Delete", systemImage: "trash", role: .destructive) { Task { await store.deleteNote(note) } }
                        }
                        .swipeActions {
                            Button("Delete", systemImage: "trash", role: .destructive) { Task { await store.deleteNote(note) } }
                        }
                }
            }
            .onAppear { if let focus { proxy.scrollTo(focus, anchor: .top) } }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.loadNotes() }
        .task { await store.loadNotes() }
        .onDisappear { store.notesSeenAt = Date().timeIntervalSince1970 }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            ToolbarItem(placement: .topBarLeading) {
                if !store.notes.isEmpty {
                    Button("Clear all") { confirmClear = true }
                }
            }
        }
        .confirmationDialog("Clear all notifications?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear all", role: .destructive) { Task { await store.clearNotes() } }
        }
    }
}

private struct NoteRow: View {
    let note: Note
    let highlighted: Bool
    @Environment(SessionStore.self) private var store
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                if note.createdAt.timeIntervalSince1970 > store.notesSeenAt {
                    Circle().fill(Color.unread).frame(width: 7, height: 7).accessibilityLabel("New")
                }
                Text(note.title.isEmpty ? (note.source ?? "Notification") : note.title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(note.createdAt.shortRelative).font(.caption).foregroundStyle(.tertiary).monospacedDigit()
            }
            if !note.body.isEmpty {
                Text(note.body).font(.subheadline).textSelection(.enabled)
            }
            HStack(spacing: 12) {
                if let source = note.source, !note.title.isEmpty {
                    Text(source).font(.caption).foregroundStyle(.secondary)
                }
                if let link = note.link {
                    Button { openURL(link) } label: {
                        Label(link.host() ?? "Open link", systemImage: "safari").font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .padding(.vertical, 4)
        .listRowBackground(highlighted ? Color.accentColor.opacity(0.12) : nil)
    }
}
