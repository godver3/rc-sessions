import SwiftUI

/// Images from the helper need the token, so AsyncImage can't load them.
@MainActor
final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, UIImage>()

    /// Already-loaded image, so views recreated while scrolling don't flash a placeholder.
    func cached(src: String) -> UIImage? { cache.object(forKey: src as NSString) }

    func image(src: String, client: HelperClient) async -> UIImage? {
        let key = src as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let data = try? await client.imageData(src: src), let image = UIImage(data: data) else { return nil }
        cache.setObject(image, forKey: key, cost: data.count)
        return image
    }
}

/// A thumbnail that opens a full-screen viewer when tapped.
struct RemoteImage: View {
    @Environment(SessionStore.self) private var store
    let src: String
    var caption: String? = nil
    var maxHeight: CGFloat = 220

    @State private var image: UIImage?
    @State private var failed = false
    @State private var viewing = false

    init(src: String, caption: String? = nil, maxHeight: CGFloat = 220) {
        self.src = src
        self.caption = caption
        self.maxHeight = maxHeight
        _image = State(initialValue: ImageCache.shared.cached(src: src))
    }

    /// Width / height from the helper (`w`, `h` on the src), used to reserve space before loading.
    private var aspect: CGFloat? {
        let q = URLComponents(string: src)?.queryItems
        guard let w = q?.first(where: { $0.name == "w" })?.value.flatMap(Double.init),
              let h = q?.first(where: { $0.name == "h" })?.value.flatMap(Double.init), w > 0, h > 0 else { return nil }
        return w / h
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: maxHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .onTapGesture { viewing = true }
                        .accessibilityLabel(caption ?? "Image")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityIdentifier("chat-image")
                } else if failed {
                    Label("Image unavailable", systemImage: "photo.badge.exclamationmark")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(10)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                } else if let aspect {
                    // Same size the image will have, so loading doesn't shift the chat.
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(.secondarySystemBackground))
                        .aspectRatio(aspect, contentMode: .fit)
                        .frame(maxHeight: maxHeight)
                        .overlay { ProgressView() }
                } else {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(.secondarySystemBackground))
                        .frame(width: 160, height: 110)
                        .overlay { ProgressView() }
                }
            }
            if let caption, !caption.isEmpty {
                Text(caption).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
        .task(id: src) {
            guard image == nil, let client = store.client else { return }
            image = await ImageCache.shared.image(src: src, client: client)
            failed = image == nil
        }
        .fullScreenCover(isPresented: $viewing) {
            if let image { ImageViewer(image: image, title: caption) }
        }
    }
}

/// Full-screen image with pinch to zoom, double-tap to toggle zoom, and share.
struct ImageViewer: View {
    @Environment(\.dismiss) private var dismiss
    let image: UIImage
    let title: String?

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .contentShape(Rectangle())
                    .gesture(
                        MagnifyGesture()
                            .onChanged { scale = max(1, min(6, lastScale * $0.magnification)) }
                            .onEnded { _ in
                                lastScale = scale
                                if scale == 1 { withAnimation { offset = .zero }; lastOffset = .zero }
                            }
                            .simultaneously(with: DragGesture()
                                .onChanged { v in
                                    guard scale > 1 else { return }
                                    offset = CGSize(width: lastOffset.width + v.translation.width,
                                                    height: lastOffset.height + v.translation.height)
                                }
                                .onEnded { _ in lastOffset = offset })
                    )
                    .onTapGesture(count: 2) {
                        withAnimation {
                            if scale > 1 { scale = 1; offset = .zero } else { scale = 2.5 }
                            lastScale = scale; lastOffset = offset
                        }
                    }
            }
            .background(.black)
            .navigationTitle(title ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: Image(uiImage: image), preview: SharePreview(title ?? "Image", image: Image(uiImage: image)))
                }
            }
        }
    }
}
