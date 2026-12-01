import SwiftUI

/// Plan usage (current session window and week), as Claude Code's /usage shows it on the Mac.
struct UsageView: View {
    @Environment(SessionStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// Shown as its own sheet (rather than pushed from Settings).
    var showsDone = false

    var body: some View {
        List {
            if let usage = store.usage {
                Section {
                    ForEach(usage.limits) { UsageRow(limit: $0) }
                } footer: {
                    if store.usageLoading {
                        Text("Updating…")
                    } else {
                        Text("Updated \(usage.fetchedAt, format: .relative(presentation: .named)). Read from Claude Code's /usage on your Mac; pull to refresh.")
                    }
                }
            } else if store.usageLoading {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Reading usage from your Mac…").foregroundStyle(.secondary)
                    }
                }
            }
            if let e = store.usageError {
                Section { Text(e).font(.footnote).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Usage")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.loadUsage(force: true) }
        .toolbar {
            if showsDone {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task { await store.loadUsage() }
    }
}

private struct UsageRow: View {
    let limit: UsageLimit

    private var tint: Color { limit.percent >= 90 ? .red : limit.percent >= 70 ? .orange : .accentColor }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(limit.label).font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(Int(limit.percent.rounded()))% used").font(.subheadline.monospacedDigit()).foregroundStyle(tint)
            }
            ProgressView(value: min(limit.percent, 100), total: 100).tint(tint)
                .overlay(alignment: .leading) {
                    if let pace = limit.pace() {
                        GeometryReader { geo in
                            Rectangle().fill(.primary.opacity(0.7)).frame(width: 2, height: 10)
                                .position(x: geo.size.width * pace.elapsed / 100, y: geo.size.height / 2)
                        }
                        .accessibilityHidden(true)
                    }
                }
            if let pace = limit.pace() {
                PaceLine(pace: pace)
            }
            if let resets = limit.resets {
                Text("Resets \(resets)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private struct PaceLine: View {
    let pace: UsagePace

    var body: some View {
        let d = Int(abs(pace.delta).rounded())
        let verdict = d < 3 ? "On pace" : pace.delta > 0 ? "\(d)% ahead of pace" : "\(d)% behind pace"
        let color: Color = pace.runsOut != nil ? .red : pace.delta >= 3 ? .orange : .green
        let span = pace.isWeek ? "week" : "window"
        var text = "\(verdict) · \(Int(pace.elapsed.rounded()))% of the \(span) gone"
        if let t = pace.runsOut {
            text += " · runs out \(t.formatted(.dateTime.weekday(.abbreviated).hour().minute())) at this rate"
        }
        return Text(text).font(.caption.weight(.semibold)).foregroundStyle(color)
    }
}
