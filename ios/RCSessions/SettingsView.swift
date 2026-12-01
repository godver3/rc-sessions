import SwiftUI

struct SettingsView: View {
    @Environment(SessionStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var testResult: String?
    @State private var pushTestResult: String?

    var body: some View {
        @Bindable var store = store
        NavigationStack {
            Form {
                Section {
                    TextField("my-mac:4748", text: $store.server)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField("Token", text: $store.token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Mac helper")
                } footer: {
                    Text("Use the Mac's Tailscale name or IP and port 4748. The token is in rc-sessions/helper/.token on the Mac.")
                }
                Section {
                    Picker("Open chats in", selection: $store.openMode) {
                        ForEach(OpenMode.allCases) { Text($0.label).tag($0) }
                    }
                } footer: {
                    Text("The native view shows the transcript from your Mac. You can reply in it to sessions started, resumed or taken over from this app; others are read-only.")
                }
                Section {
                    ModelPicker(title: "Default model", selection: $store.defaultModel)
                    EffortPicker(title: "Default effort", selection: $store.defaultEffort)
                    NavigationLink("Usage") { UsageView() }
                } header: {
                    Text("Claude")
                } footer: {
                    Text("Used for sessions you start from this app (you can change it per session). Sessions you start on the Mac keep using the Mac's default.")
                }
                Section {
                    Toggle("When a chat finishes", isOn: $store.notifyFinished)
                    Toggle("When Claude needs input", isOn: $store.notifyWaiting)
                    if store.pushConfiguredOnMac == false {
                        Text("The Mac isn't set up to send notifications yet: it needs an APNs key (see the README in rc-sessions).")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    if let e = store.notificationError {
                        Text(e).font(.footnote).foregroundStyle(.red)
                    }
                    Button("Send test notification") {
                        Task {
                            do { try await store.sendTestNotification(); pushTestResult = "Sent. It should arrive in a moment." }
                            catch { pushTestResult = error.localizedDescription }
                        }
                    }
                    if let pushTestResult { Text(pushTestResult).font(.footnote).foregroundStyle(.secondary) }
                } header: {
                    Text("Notifications")
                } footer: {
                    Text("Sent by your Mac when a chat finishes after working for a while, or stops to ask you something. Tapping one opens the chat.")
                }
                Section {
                    Button("Test connection") { Task { await test() } }
                        .disabled(!store.isConfigured)
                    if let testResult { Text(testResult).font(.footnote).foregroundStyle(.secondary) }
                }
                if !store.hidden.isEmpty {
                    Section("Hidden folders") {
                        ForEach(store.hidden.sorted(), id: \.self) { path in
                            Text(path).font(.footnote)
                        }
                        .onDelete { idx in
                            let sorted = store.hidden.sorted()
                            for i in idx { store.hidden.remove(sorted[i]) }
                        }
                        Button("Show all folders") { store.hidden = [] }
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .task { await store.loadModels() }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss(); Task { await store.refresh(); await store.setUpNotifications() } }
                }
            }
        }
    }

    private func test() async {
        testResult = "Connecting…"
        guard let client = store.client else { return }
        do {
            let listing = try await client.listing(days: store.days)
            let count = listing.folders.reduce(0) { $0 + $1.sessions.count }
            testResult = "Connected to \(listing.host): \(listing.folders.count) folders, \(count) sessions."
        } catch {
            testResult = error.localizedDescription
        }
    }
}
