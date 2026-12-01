import PhotosUI
import SwiftUI

/// A screenshot picked to send with a message, already scaled down for the trip to the Mac.
struct Attachment: Identifiable, Equatable {
    let id = UUID()
    let thumbnail: UIImage
    let jpeg: Data

    /// Longest side 2000 px, JPEG 0.8: plenty for Claude, small enough to send quickly.
    init?(data: Data) {
        guard let image = UIImage(data: data) else { return nil }
        let scale = min(1, 2000 / max(image.size.width, image.size.height))
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        guard let jpeg = resized.jpegData(compressionQuality: 0.8) else { return nil }
        self.jpeg = jpeg
        self.thumbnail = resized
    }

    init?(image: UIImage) {
        guard let data = image.pngData() ?? image.jpegData(compressionQuality: 1) else { return nil }
        self.init(data: data)
    }

    static func == (a: Attachment, b: Attachment) -> Bool { a.id == b.id }
}

extension Array where Element == Attachment {
    /// Adds pasted images, up to the limit.
    mutating func add(_ images: [UIImage], max: Int = 6) {
        for image in images where count < max {
            if let a = Attachment(image: image) { append(a) }
        }
    }
}

/// Photo picker button plus removable thumbnails.
struct AttachmentPicker: View {
    @Binding var attachments: [Attachment]
    var maxCount = 6
    var compact = false

    @State private var items: [PhotosPickerItem] = []

    var body: some View {
        PhotosPicker(selection: $items, maxSelectionCount: max(1, maxCount - attachments.count), matching: .images) {
            if compact {
                Image(systemName: "photo.badge.plus")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 36)
            } else {
                Label(attachments.isEmpty ? "Add screenshots" : "Add more", systemImage: "photo.badge.plus")
            }
        }
        .disabled(attachments.count >= maxCount)
        .accessibilityLabel("Attach screenshots")
        .onChange(of: items) { _, picked in
            guard !picked.isEmpty else { return }
            Task {
                for item in picked {
                    if let data = try? await item.loadTransferable(type: Data.self), let a = Attachment(data: data),
                       attachments.count < maxCount {
                        attachments.append(a)
                    }
                }
                items = []
            }
        }
    }
}

struct AttachmentStrip: View {
    @Binding var attachments: [Attachment]

    var body: some View {
        if !attachments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(attachments) { a in
                        Image(uiImage: a.thumbnail)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(alignment: .topTrailing) {
                                Button {
                                    withAnimation { attachments.removeAll { $0 == a } }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .black.opacity(0.7))
                                }
                                .offset(x: 6, y: -6)
                                .accessibilityLabel("Remove screenshot")
                            }
                            .accessibilityIdentifier("attachment-thumb")
                    }
                }
                .padding(.top, 6)
                .padding(.trailing, 6)
            }
        }
    }
}
