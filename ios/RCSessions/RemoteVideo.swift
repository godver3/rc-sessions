import AVKit
import SwiftUI

/// A video Claude sent: its poster frame with a play button; tapping plays it full screen.
struct RemoteVideo: View {
    @Environment(SessionStore.self) private var store
    let src: String
    let poster: String?
    var caption: String? = nil
    var maxHeight: CGFloat = 260

    @State private var image: UIImage?
    @State private var playing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { playing = true } label: {
                ZStack {
                    if let image {
                        Image(uiImage: image).resizable().scaledToFit()
                    } else {
                        Rectangle().fill(Color(.secondarySystemBackground)).frame(width: 150, height: 240)
                    }
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 48))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.45))
                }
                .frame(maxHeight: maxHeight)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play video \(caption ?? "")")
            .accessibilityIdentifier("chat-video")
            if let caption, !caption.isEmpty {
                Label(caption, systemImage: "video").font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
        .task(id: poster) {
            guard image == nil, let poster, let client = store.client else { return }
            image = await ImageCache.shared.image(src: poster, client: client)
        }
        .fullScreenCover(isPresented: $playing) {
            if let client = store.client { VideoPlayerScreen(src: src, title: caption, client: client) }
        }
    }
}

/// Streams the video from the helper (with the token), with Share to save or post it.
struct VideoPlayerScreen: View {
    @Environment(\.dismiss) private var dismiss
    let src: String
    let title: String?
    let client: HelperClient

    @State private var player: AVPlayer?
    @State private var downloading = false
    @State private var shareFile: URL?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if let player {
                    VideoPlayer(player: player)
                } else {
                    Color.black
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .background(.black)
            .navigationTitle(title ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { player?.pause(); dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if downloading {
                        ProgressView()
                    } else {
                        Button { Task { await share() } } label: { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel("Share video")
                    }
                }
            }
            .alert("Couldn't get the video", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
            .sheet(item: Binding(get: { shareFile.map(ShareFile.init) }, set: { if $0 == nil { shareFile = nil } })) { file in
                ShareSheet(items: [file.url])
            }
        }
        .onAppear {
            guard player == nil, let asset = client.mediaAsset(src: src) else { return }
            let p = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            player = p
            p.play()
        }
        .onDisappear { player?.pause() }
    }

    /// The share sheet needs a local file (Save Video, YouTube, TikTok…), so download it first.
    private func share() async {
        downloading = true
        defer { downloading = false }
        do {
            shareFile = try await client.download(src: src, filename: title ?? "video.mp4")
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct ShareFile: Identifiable {
    let url: URL
    var id: String { url.path }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
