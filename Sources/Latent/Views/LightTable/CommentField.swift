import AppKit
import SwiftUI

/// The comment of one photo. Two lines high, more with the text up to a limit, then it scrolls.
struct CommentField: View {
    let library: LibraryModel
    let photo: RollFrame

    var body: some View {
        let draft = library.commentDraft
        let text = draft?.id == photo.id ? draft?.text ?? "" : photo.comment?.text ?? ""
        CommentEditor(library: library, photoID: photo.id, text: text)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("Add a comment")
                        .font(Font(CommentTextView.textFont))
                        .foregroundStyle(DarkroomTheme.secondaryText)
                        .padding(.horizontal, CommentTextView.inset.width)
                        .padding(.vertical, CommentTextView.inset.height)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
    }
}

/// Return starts a new line, which SwiftUI's text field doesn't do. Escape saves and gives the keyboard back to the grid.
private struct CommentEditor: NSViewRepresentable {
    let library: LibraryModel
    let photoID: UUID
    let text: String

    func makeCoordinator() -> Coordinator { Coordinator(library: library, photoID: photoID) }

    func makeNSView(context: Context) -> NSScrollView {
        let view = CommentTextView(frame: .zero)
        view.string = text
        view.delegate = context.coordinator
        context.coordinator.view = view
        view.font = CommentTextView.textFont
        view.textColor = .labelColor
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.textContainerInset = CommentTextView.inset
        view.textContainer?.lineFragmentPadding = 0
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        view.autoresizingMask = .width
        view.setAccessibilityLabel("Comment")
        let scroll = CommentScrollView()
        scroll.documentView = view
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text, !view.hasMarkedText() else { return }
        view.string = text
        // Its steps are about the text that was replaced.
        context.coordinator.typing.removeAllActions()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        func height(_ text: String) -> CGFloat {
            // The space makes a last empty line count.
            (text + " ").boundingRect(
                with: NSSize(width: max(width - 2 * CommentTextView.inset.width, 1), height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: CommentTextView.textFont]
            ).height
        }
        let line = height("")
        return CGSize(width: width, height: ceil(min(max(height(text), 2 * line), 10 * line)) + 2 * CommentTextView.inset.height)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        private let library: LibraryModel
        private let photoID: UUID
        /// Its own, so that undoing the typing can't reach anything else.
        let typing = UndoManager()
        fileprivate weak var view: NSTextView?

        init(library: LibraryModel, photoID: UUID) {
            self.library = library
            self.photoID = photoID
            super.init()
            // Undoing the typing doesn't always count as a change of the text.
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(textWasChanged), name: name, object: typing)
            }
        }

        func undoManager(for view: NSTextView) -> UndoManager? { typing }

        func textDidChange(_ notification: Notification) { textWasChanged() }

        @objc private func textWasChanged() {
            if let view { library.typeComment(view.string, for: photoID) }
        }

        func textDidEndEditing(_ notification: Notification) { library.commitComment() }

        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            (view as? CommentTextView)?.endTyping(library)
            return true
        }
    }
}

final class CommentTextView: NSTextView {
    static let textFont = NSFont.systemFont(ofSize: 11.5)
    static let inset = NSSize(width: 7, height: 6)

    /// A click anywhere else ends the typing, also on a button or an empty place, which don't take the keyboard focus.
    static func endTyping(clicked event: NSEvent, _ library: LibraryModel) {
        // Tools that drive the app in the background send a click without a place before each key.
        guard !event.locationInWindow.x.isNaN,
              let view = event.window?.firstResponder as? CommentTextView, let field = view.enclosingScrollView,
              !field.bounds.contains(field.convert(event.locationInWindow, from: nil)) else { return }
        view.endTyping(library)
    }

    func endTyping(_ library: LibraryModel) {
        window?.makeFirstResponder(nil)
        // Nothing to give it to in the loupe, where the keys work without.
        library.focusGrid()
    }
}

/// Lets the inspector scroll while there is nothing to scroll in here.
private final class CommentScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        if let text = documentView, text.frame.height > contentView.bounds.height {
            super.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }
}
