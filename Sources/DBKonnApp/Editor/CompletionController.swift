import AppKit
import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// An `NSTextView` that lets the completion popup see key presses first.
final class CompletionTextView: NSTextView {
    weak var completion: CompletionController?

    override func keyDown(with event: NSEvent) {
        if completion?.handleKeyDown(event) == true { return }
        super.keyDown(with: event)
        completion?.finishKeyDown()
    }

    override func mouseDown(with event: NSEvent) {
        completion?.dismiss()
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        completion?.dismiss()
        super.scrollWheel(with: event)
    }

    override func resignFirstResponder() -> Bool {
        completion?.dismiss()
        return super.resignFirstResponder()
    }
}

/// Drives the completion popup for one editor: when to open it, what it
/// shows, and what the keys do. Suggestions come from
/// ``SchemaCompletionSource`` and are computed from cached metadata, so
/// typing never waits on the database.
///
/// - Typing a letter, digit or `.` opens it (once a word is started or after
///   a dot); ⌃Space opens it anywhere.
/// - ↑ ↓ choose; Tab or Return accept; Esc dismisses.
@MainActor
final class CompletionController: NSObject {
    weak var textView: NSTextView?
    var source: SchemaCompletionSource {
        didSet { source.onChange = { [weak self] in self?.sourceDidChange() } }
    }
    var theme: Theme

    private var panel: NSPanel?
    private var hosting: NSHostingView<CompletionListView>?
    private var context: SQLCompletionContext?
    private var items: [SQLSuggestion] = []
    private var selected = 0
    /// A typed character that should open the popup once it lands.
    private var pendingAuto = false
    /// The last request, so a metadata fetch that lands can refresh it.
    private var active: (caret: Int, force: Bool)?

    private static let rowHeight: CGFloat = 22
    private static let width: CGFloat = 380
    private static let visibleRows = 9

    init(source: SchemaCompletionSource, theme: Theme) {
        self.source = source
        self.theme = theme
        super.init()
        source.onChange = { [weak self] in self?.sourceDidChange() }
    }

    var isVisible: Bool { panel?.isVisible == true }

    // MARK: - Events

    /// Returns `true` when the popup consumed the key.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        // ⌃Space: complete here, whatever was typed.
        if event.keyCode == 49, flags == .control {
            refresh(force: true)
            return true
        }
        if isVisible {
            switch (event.keyCode, flags.isEmpty) {
            case (125, true): move(1); return true
            case (126, true): move(-1); return true
            case (48, true), (36, true), (76, true):
                accept(selected)
                return true
            case (53, _): dismiss(); active = nil; return true
            default: break
            }
        }
        if flags.isDisjoint(with: [.command, .control]),
           let scalar = event.characters?.unicodeScalars.first,
           CharacterSet.alphanumerics.contains(scalar) || "_.\"`[".unicodeScalars.contains(scalar)
        {
            pendingAuto = true
        }
        return false
    }

    func finishKeyDown() { pendingAuto = false }

    /// The text changed (typing, paste, undo).
    func textChanged() {
        if pendingAuto || isVisible { refresh(force: false) }
        pendingAuto = false
    }

    /// The caret moved: drop the popup if it left the word being completed.
    func selectionChanged() {
        guard isVisible, let textView, let context else { return }
        let range = textView.selectedRange()
        let bounds = context.replaceRange
        if range.length > 0 || range.location < bounds.lowerBound || range.location > bounds.upperBound {
            dismiss()
        }
    }

    private func sourceDidChange() {
        guard let textView, let active, textView.selectedRange().location == active.caret else { return }
        refresh(force: active.force)
    }

    // MARK: - Showing

    private func refresh(force: Bool) {
        guard let textView, !textView.hasMarkedText(), textView.selectedRange().length == 0 else {
            dismiss()
            return
        }
        let caret = textView.selectedRange().location
        active = (caret, force)
        let answer = source.complete(sql: textView.string, caret: caret)
        guard !answer.suggestions.isEmpty, force || answer.context.triggersAutomatically else {
            dismiss()
            return
        }
        context = answer.context
        // Keep the highlighted entry while refining the same list.
        let previous = items.indices.contains(selected) ? items[selected].id : nil
        items = answer.suggestions
        selected = previous.flatMap { id in items.firstIndex { $0.id == id } } ?? 0
        show()
    }

    private func show() {
        guard let textView, let window = textView.window, let context else { return }
        let panel = self.panel ?? makePanel()
        render()

        let rows = min(items.count, Self.visibleRows)
        let height = CGFloat(rows) * Self.rowHeight + 8
        let anchor = textView.firstRect(
            forCharacterRange: NSRange(location: context.replaceRange.lowerBound, length: 0), actualRange: nil)
        let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        var origin = NSPoint(x: anchor.minX - 8, y: anchor.minY - height - 2)
        if origin.y < screen.minY { origin.y = anchor.maxY + 2 }
        origin.x = min(max(origin.x, screen.minX + 4), screen.maxX - Self.width - 4)
        panel.setFrame(NSRect(x: origin.x, y: origin.y, width: Self.width, height: height), display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    private func render() {
        let view = CompletionListView(
            items: items, selected: selected, theme: theme, rowHeight: Self.rowHeight,
            onPick: { [weak self] index in self?.accept(index) })
        if let hosting { hosting.rootView = view }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 100),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        let hosting = NSHostingView(rootView: CompletionListView(
            items: [], selected: 0, theme: theme, rowHeight: Self.rowHeight, onPick: { _ in }))
        panel.contentView = hosting
        self.hosting = hosting
        self.panel = panel
        return panel
    }

    func dismiss() {
        guard let panel, panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    // MARK: - Choosing

    private func move(_ delta: Int) {
        guard !items.isEmpty else { return }
        selected = max(0, min(items.count - 1, selected + delta))
        render()
    }

    private func accept(_ index: Int) {
        guard items.indices.contains(index), let textView, let context else { return }
        let item = items[index]
        var range = NSRange(location: context.replaceRange.lowerBound, length: context.replaceRange.count)
        // A closing quote that already follows the word is replaced with it.
        let text = textView.string as NSString
        if context.isQuoted, item.insert.hasSuffix("\""), NSMaxRange(range) < text.length,
           text.character(at: NSMaxRange(range)) == 0x22 {
            range.length += 1
        } else if context.isQuoted, item.insert.hasSuffix("`"), NSMaxRange(range) < text.length,
                  text.character(at: NSMaxRange(range)) == 0x60 {
            range.length += 1
        } else if context.isQuoted, item.insert.hasSuffix("]"), NSMaxRange(range) < text.length,
                  text.character(at: NSMaxRange(range)) == 0x5D {
            range.length += 1
        }
        dismiss()
        active = nil
        // Picking a schema continues straight into its tables.
        pendingAuto = item.kind == .schema
        guard textView.shouldChangeText(in: range, replacementString: item.insert) else { return }
        textView.insertText(item.insert, replacementRange: range)
        pendingAuto = false
    }
}

/// The popup's list.
struct CompletionListView: View {
    let items: [SQLSuggestion]
    let selected: Int
    let theme: Theme
    let rowHeight: CGFloat
    let onPick: (Int) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        row(item, selected: index == selected)
                            .id(index)
                            .onTapGesture { onPick(index) }
                    }
                }
                .padding(4)
            }
            .onChange(of: selected) { proxy.scrollTo(selected) }
        }
        .background {
            // Its own window, so the material has to see through that.
            if theme.usesGlass { WindowMaterial(material: .menu) } else { theme.bgOverlay }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.border, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Completions")
    }

    private func row(_ item: SQLSuggestion, selected: Bool) -> some View {
        HStack(spacing: 8) {
            Text(badge(item.kind))
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(color(item.kind))
                .frame(width: 16, height: 16)
                .background(color(item.kind).opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
            Text(item.label)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(item.detail)
                .font(theme.uiFont(10.5))
                .foregroundStyle(theme.textMuted)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .frame(height: rowHeight)
        .background(selected ? theme.selection : .clear, in: RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
    }

    private func badge(_ kind: SQLSuggestion.Kind) -> String {
        switch kind {
        case .keyword: "K"
        case .function: "ƒ"
        case .table: "T"
        case .view: "V"
        case .column: "C"
        case .schema: "S"
        }
    }

    private func color(_ kind: SQLSuggestion.Kind) -> Color {
        switch kind {
        case .keyword: theme.keyword
        case .function: theme.number
        case .table, .view: theme.accent
        case .column: theme.string
        case .schema: theme.textSecondary
        }
    }
}
