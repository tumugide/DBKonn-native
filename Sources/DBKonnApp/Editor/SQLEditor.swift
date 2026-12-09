import AppKit
import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// The SQL editor: an `NSTextView` highlighted by the same tokenizer the
/// validator and statement splitter use, so colouring, ⌘⏎'s statement
/// boundaries, and error markers can never disagree.
struct SQLEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange
    var dialect: DbEngine
    var error: SQLParseError?
    var theme: Theme
    /// Schema-aware completion: tables, columns, functions and keywords.
    var completion: SchemaCompletionSource

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        // `NSTextView.scrollableTextView()` with our subclass as the document.
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let textView = CompletionTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        scroll.documentView = textView
        textView.completion = context.coordinator.completion
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.font = Theme.dataFont
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.string = text
        context.coordinator.textView = textView
        context.coordinator.completion.textView = textView
        context.coordinator.applyTheme()
        context.coordinator.highlight()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let previousTheme = coordinator.parent.theme.id
        let previousError = coordinator.parent.error
        coordinator.parent = self
        coordinator.completion.theme = theme
        if coordinator.completion.source !== completion { coordinator.completion.source = completion }
        guard let textView = coordinator.textView else { return }
        if textView.string != text {
            textView.string = text
            coordinator.highlight()
        } else if previousTheme != theme.id || previousError != error {
            coordinator.applyTheme()
            coordinator.highlight()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SQLEditor
        weak var textView: NSTextView?

        let completion: CompletionController

        init(_ parent: SQLEditor) {
            self.parent = parent
            completion = CompletionController(source: parent.completion, theme: parent.theme)
        }

        func applyTheme() {
            guard let textView else { return }
            textView.backgroundColor = NSColor(parent.theme.bgBase)
            textView.insertionPointColor = NSColor(parent.theme.accent)
            textView.textColor = NSColor(parent.theme.textPrimary)
            textView.selectedTextAttributes = [.backgroundColor: NSColor(parent.theme.selection)]
            (textView.enclosingScrollView)?.backgroundColor = NSColor(parent.theme.bgBase)
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            highlight()
            completion.textChanged()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView else { return }
            let range = textView.selectedRange()
            completion.selectionChanged()
            DispatchQueue.main.async { self.parent.selection = range }
        }

        /// Re-colour the whole document from a fresh token stream. Tokenizing
        /// is linear and fast; scripts in an editor are small.
        func highlight() {
            guard let textView, let storage = textView.textStorage else { return }
            let theme = parent.theme
            let length = (storage.string as NSString).length
            let full = NSRange(location: 0, length: length)
            storage.beginEditing()
            storage.setAttributes(
                [.font: Theme.dataFont, .foregroundColor: NSColor(theme.textPrimary)], range: full)
            for token in SQLTokenizer(dialect: parent.dialect).tokenize(storage.string) {
                let range = NSRange(location: token.offset, length: token.length)
                guard range.length > 0, NSMaxRange(range) <= length else { continue }
                let color: Color? =
                    switch token.kind {
                    case .keyword: theme.keyword
                    case .stringLiteral: theme.string
                    case .numericLiteral: theme.number
                    case .comment: theme.comment
                    case .bindParameter: theme.accent
                    case .quotedIdentifier: theme.textPrimary
                    case .operatorSymbol, .punctuation: theme.textSecondary
                    default: nil
                    }
                if let color { storage.addAttribute(.foregroundColor, value: NSColor(color), range: range) }
                if token.kind == .keyword {
                    storage.addAttribute(
                        .font, value: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold), range: range)
                }
            }
            if let error = parent.error, let offset = error.offset, offset <= length {
                // Underline the offending word.
                let text = storage.string as NSString
                var end = offset
                while end < length, let scalar = UnicodeScalar(text.character(at: end)),
                      !CharacterSet.whitespacesAndNewlines.contains(scalar)
                {
                    end += 1
                }
                let range = NSRange(location: offset, length: max(1, min(end, length) - offset))
                if NSMaxRange(range) <= length {
                    storage.addAttributes(
                        [.underlineStyle: NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue,
                         .underlineColor: NSColor(theme.danger)],
                        range: range)
                }
            }
            storage.endEditing()
        }
    }
}
