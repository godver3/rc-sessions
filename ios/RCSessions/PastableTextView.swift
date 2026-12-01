import SwiftUI
import UIKit

/// A growing text field that also accepts pasted images (screenshots), which SwiftUI's TextField
/// ignores. Pasted images go to `onPasteImages`; pasted text behaves as usual.
struct PastableTextView: UIViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var isFocused: Binding<Bool>? = nil
    var minLines = 1
    var maxLines = 6
    var onPasteImages: ([UIImage]) -> Void

    func makeUIView(context: Context) -> ImagePasteTextView {
        let view = ImagePasteTextView()
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        view.textContainer.lineFragmentPadding = 4
        view.isScrollEnabled = false
        view.accessibilityLabel = placeholder
        view.accessibilityIdentifier = placeholder
        view.placeholder.text = placeholder
        view.onPasteImages = onPasteImages
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: ImagePasteTextView, context: Context) {
        // SwiftUI calls this on every redraw of the chat (the screen polls every second). The text
        // view owns its text while you type; only a change made outside it (the draft cleared after
        // sending) is pushed in. Rewriting it mid-edit breaks autocorrect and the keyboard trackpad.
        if text != context.coordinator.lastFromView {
            context.coordinator.lastFromView = text
            if view.text != text {
                view.text = text
                let end = (text as NSString).length
                if view.isFirstResponder { view.selectedRange = NSRange(location: end, length: 0) }
                view.updatePlaceholder()
            }
        }
        view.onPasteImages = onPasteImages
        context.coordinator.parent = self
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ImagePasteTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 300
        let line = uiView.font?.lineHeight ?? 20
        let insets = uiView.textContainerInset.top + uiView.textContainerInset.bottom
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let height = min(max(fitting, line * CGFloat(minLines) + insets), line * CGFloat(maxLines) + insets)
        // Toggling scrolling re-lays out the text and can move the caret, so only change it when needed.
        let scrolls = fitting > height
        if uiView.isScrollEnabled != scrolls { uiView.isScrollEnabled = scrolls }
        return CGSize(width: width, height: height)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: PastableTextView
        /// The text the view last reported, so a binding update that's just an echo is ignored.
        var lastFromView: String?
        init(_ parent: PastableTextView) { self.parent = parent }

        func textViewDidChange(_ textView: UITextView) {
            lastFromView = textView.text
            parent.text = textView.text
            (textView as? ImagePasteTextView)?.updatePlaceholder()
            textView.invalidateIntrinsicContentSize()
        }
        func textViewDidBeginEditing(_ textView: UITextView) { parent.isFocused?.wrappedValue = true }
        func textViewDidEndEditing(_ textView: UITextView) { parent.isFocused?.wrappedValue = false }
    }
}

final class ImagePasteTextView: UITextView {
    var onPasteImages: (([UIImage]) -> Void)?
    let placeholder = UILabel()

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        placeholder.textColor = .placeholderText
        placeholder.font = .preferredFont(forTextStyle: .body)
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            placeholder.topAnchor.constraint(equalTo: topAnchor, constant: 8),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func updatePlaceholder() { placeholder.isHidden = !text.isEmpty }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) && UIPasteboard.general.hasImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        let board = UIPasteboard.general
        if board.hasImages, let images = board.images, !images.isEmpty {
            onPasteImages?(images)
            // A screenshot copied with text (rare) still pastes the text too.
            if board.hasStrings, let s = board.string, !s.isEmpty { super.paste(sender) }
            return
        }
        super.paste(sender)
    }
}
