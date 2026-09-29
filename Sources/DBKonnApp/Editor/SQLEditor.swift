import AppKit
import DBKonnCore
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
    /// Words offered by completion: table and column names.
    var completions: [String]

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let textView = scroll.documentView as! NSTextView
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
        context.coordinator.applyTheme()
        context.coordinator.highlight()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let previousTheme = coordinator.parent.theme.id
        let previousError = coordinator.parent.error
        coordinator.parent = self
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

        init(_ parent: SQLEditor) { self.parent = parent }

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
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView else { return }
            let range = textView.selectedRange()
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

        // ⌥⎋ / F5 completion: keywords plus the session's table and column names.
        func textView(
            _ textView: NSTextView, completions words: [String], forPartialWordRange charRange: NSRange,
            indexOfSelectedItem index: UnsafeMutablePointer<Int>?
        ) -> [String] {
            let partial = (textView.string as NSString).substring(with: charRange).lowercased()
            guard !partial.isEmpty else { return [] }
            let keywords = SQLCompletion.keywords(for: parent.dialect)
            let candidates = Set(parent.completions + keywords)
            return candidates.filter { $0.lowercased().hasPrefix(partial) && $0.lowercased() != partial }
                .sorted { $0.count == $1.count ? $0 < $1 : $0.count < $1.count }
        }
    }
}

enum SQLCompletion {
    static func keywords(for dialect: DbEngine) -> [String] {
        let common = [
            "SELECT", "FROM", "WHERE", "GROUP BY", "ORDER BY", "HAVING", "LIMIT", "OFFSET", "JOIN",
            "LEFT JOIN", "INNER JOIN", "ON", "AND", "OR", "NOT", "NULL", "IS NULL", "IS NOT NULL",
            "INSERT INTO", "VALUES", "UPDATE", "SET", "DELETE FROM", "CREATE TABLE", "ALTER TABLE",
            "DROP TABLE", "DISTINCT", "COUNT", "SUM", "AVG", "MIN", "MAX", "AS", "IN", "LIKE",
            "BETWEEN", "CASE", "WHEN", "THEN", "ELSE", "END", "UNION", "EXISTS", "WITH", "BEGIN",
            "COMMIT", "ROLLBACK",
        ]
        switch dialect {
        case .postgres: return common + ["ILIKE", "RETURNING", "COALESCE", "NOW()", "::"]
        case .mysql: return common + ["SHOW TABLES", "DESCRIBE", "IFNULL", "NOW()"]
        case .sqlite: return common + ["PRAGMA", "IFNULL", "CURRENT_TIMESTAMP"]
        case .mssql: return common + ["TOP", "ISNULL", "GETDATE()", "SYSDATETIME()"]
        }
    }
}
