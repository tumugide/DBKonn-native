import AppKit
import DBKonnCore
import SwiftUI

/// A context-menu entry for a grid cell.
struct GridMenuItem {
    var title: String
    var action: (() -> Void)?
    var isEnabled = true

    static var separator: GridMenuItem { GridMenuItem(title: "", action: nil) }
}

/// What a cell shows beyond its value: whether it holds an unsaved change.
enum GridCellState {
    case clean
    /// A changed cell of a loaded row, showing its new text.
    case edited(String)
    /// A cell of a new row: its staged text, or `nil` for the default.
    case inserted(String?)
    /// A cell of a row marked for deletion.
    case deleted
}

/// Inline editing: which cells take typing, and where typed text goes.
struct GridEditing {
    /// Rows beyond the loaded ones: new, unsaved rows.
    var extraRows = 0
    /// Bumped whenever staged changes do, to redraw.
    var version = 0
    var state: (_ row: Int, _ column: Int) -> GridCellState = { _, _ in .clean }
    var canEdit: (_ row: Int, _ column: Int) -> Bool = { _, _ in false }
    /// The text the editor starts with.
    var initialText: (_ row: Int, _ column: Int) -> String = { _, _ in "" }
    var commit: (_ row: Int, _ column: Int, _ text: String) -> Void = { _, _, _ in }
    /// ⌫ on the selection.
    var delete: (() -> Void)?
}

/// The data grid: an `NSTableView`, not a SwiftUI list — a page may hold
/// 50,000 rows, and only a cell-reusing table stays responsive at that size.
struct DataGrid: NSViewRepresentable {
    var columns: [ColumnInfo]
    var rows: [[RowValue]]
    /// Changes whenever `rows` is replaced, so the table reloads only then.
    var version: Int
    var sortColumn: String?
    var sortDescending = false
    @Binding var selection: IndexSet
    var theme: Theme
    var onSort: ((String) -> Void)?
    var onDoubleClick: ((Int) -> Void)?
    /// Items for a right-click on (row, column), given the current selection.
    var contextMenu: ((_ row: Int, _ column: Int) -> [GridMenuItem])?
    /// Unset for read-only grids (query results, views).
    var editing: GridEditing?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = GridTableView()
        table.coordinator = context.coordinator
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.usesAlternatingRowBackgroundColors = false
        table.gridStyleMask = [.solidVerticalGridLineMask, .solidHorizontalGridLineMask]
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.rowHeight = 22
        table.style = .plain
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        table.headerView = GridHeaderView(frame: NSRect(x: 0, y: 0, width: 0, height: 26))
        table.cornerView = GridCornerView(frame: NSRect(x: 0, y: 0, width: 16, height: 26))

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        context.coordinator.table = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let table = coordinator.table else { return }

        table.backgroundColor = NSColor(theme.bgBase)
        table.gridColor = NSColor(theme.border)
        scroll.backgroundColor = NSColor(theme.bgBase)
        let chrome = GridChrome(theme: theme)
        (table.headerView as? GridHeaderView)?.chrome = chrome
        (table.cornerView as? GridCornerView)?.chrome = chrome

        let names = columns.map(\.name)
        if names != coordinator.columnNames {
            coordinator.columnNames = names
            rebuildColumns(table)
        }
        let editVersion = editing?.version ?? 0
        let extraRows = editing?.extraRows ?? 0
        if version != coordinator.version || rows.count != coordinator.rows.count {
            coordinator.version = version
            coordinator.rows = rows
            coordinator.editVersion = editVersion
            coordinator.extraRows = extraRows
            coordinator.cancelEditing()
            table.reloadData()
        } else if editVersion != coordinator.editVersion || extraRows != coordinator.extraRows {
            coordinator.editVersion = editVersion
            coordinator.extraRows = extraRows
            table.reloadData()
        } else if coordinator.themeID != theme.id {
            table.reloadData()
        }
        coordinator.themeID = theme.id

        for column in table.tableColumns {
            (column.headerCell as? GridHeaderCell)?.sortAscending =
                column.identifier.rawValue == sortColumn ? !sortDescending : nil
        }
        table.headerView?.needsDisplay = true
        table.cornerView?.needsDisplay = true
        if table.selectedRowIndexes != selection {
            coordinator.syncingSelection = true
            table.selectRowIndexes(selection, byExtendingSelection: false)
            coordinator.syncingSelection = false
        }
    }

    private func rebuildColumns(_ table: NSTableView) {
        for column in table.tableColumns { table.removeTableColumn(column) }
        let sample = rows.prefix(50)
        for (index, info) in columns.enumerated() {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(info.name))
            column.headerCell = GridHeaderCell(textCell: "")
            let header = info.isPrimaryKey ? "🔑 \(info.name)" : info.name
            column.title = header
            column.headerToolTip = "\(info.name) — \(info.dataType)\(info.nullable ? "" : " NOT NULL")"
            let widest = sample.map { index < $0.count ? min(Self.cellText($0[index]).count, 48) : 0 }.max() ?? 0
            column.width = CGFloat(min(max(max(widest, header.count + 2) * 7 + 18, 70), 380))
            column.minWidth = 40
            table.addTableColumn(column)
        }
    }

    /// The single-line text for a cell. Truncation is a view concern: the
    /// model holds the full value.
    static func cellText(_ value: RowValue) -> String {
        switch value {
        case .null: return "NULL"
        case .binary(let data): return "0x" + data.hexPreview(maxBytes: 32)
        default:
            let text = value.displayText
            let firstLine = text.prefix { $0 != "\n" && $0 != "\r" }
            return firstLine.count > 400 ? String(firstLine.prefix(400)) + "…" : String(firstLine) + (firstLine.count < text.count ? " …" : "")
        }
    }

    /// Tab-separated text for rows, for the clipboard.
    static func tsv(_ rows: [[RowValue]], header: [String]?) -> String {
        var lines: [String] = []
        if let header { lines.append(header.joined(separator: "\t")) }
        for row in rows {
            lines.append(row.map { $0.isNull ? "NULL" : $0.displayText.replacingOccurrences(of: "\t", with: " ") }
                .joined(separator: "\t"))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: DataGrid?
        weak var table: NSTableView?
        var columnNames: [String] = []
        var rows: [[RowValue]] = []
        var version = -1
        var themeID = ""
        var syncingSelection = false
        var editVersion = 0
        var extraRows = 0
        /// The column last clicked, where Return starts editing.
        var focusedColumn = 0
        private var editor: GridCellEditor?

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count + extraRows }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let parent,
                  let columnIndex = columnNames.firstIndex(of: tableColumn.identifier.rawValue)
            else { return nil }
            let state = parent.editing?.state(row, columnIndex) ?? .clean
            guard row >= rows.count || columnIndex < rows[row].count else { return nil }
            let id = NSUserInterfaceItemIdentifier("cell")
            let field: NSTextField
            if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField {
                field = reused
            } else {
                field = NSTextField(labelWithString: "")
                field.identifier = id
                field.lineBreakMode = .byTruncatingTail
                field.cell?.truncatesLastVisibleLine = true
            }
            field.drawsBackground = false
            let theme = parent.theme
            switch state {
            case .clean:
                break
            case .edited(let text):
                return styled(field, text: text, color: theme.textPrimary, tint: .orange)
            case .inserted(let text?):
                return styled(field, text: text, color: theme.textPrimary, tint: .green)
            case .inserted(nil):
                return styled(field, text: "DEFAULT", color: theme.textMuted, tint: .green, italic: true)
            case .deleted:
                guard row < rows.count else { break }
                let styledField = styled(field, text: DataGrid.cellText(rows[row][columnIndex]), color: theme.textMuted, tint: theme.danger)
                styledField.attributedStringValue = NSAttributedString(string: styledField.stringValue, attributes: [
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .foregroundColor: NSColor(theme.textMuted),
                    .font: Theme.dataFont,
                ])
                return styledField
            }
            guard row < rows.count else { return field }
            let value = rows[row][columnIndex]
            field.stringValue = DataGrid.cellText(value)
            switch value {
            case .null:
                field.font = NSFontManager.shared.convert(Theme.dataFont, toHaveTrait: .italicFontMask)
                field.textColor = NSColor(parent.theme.textMuted)
                field.alignment = .left
            case .integer, .float:
                field.font = Theme.dataFont
                field.textColor = NSColor(parent.theme.textPrimary)
                field.alignment = .right
            default:
                field.font = Theme.dataFont
                field.textColor = NSColor(parent.theme.textPrimary)
                field.alignment = .left
            }
            return field
        }

        /// A cell holding an unsaved change: its text over a tint.
        private func styled(_ field: NSTextField, text: String, color: Color, tint: Color, italic: Bool = false) -> NSTextField {
            let firstLine = text.prefix { $0 != "\n" && $0 != "\r" }
            field.stringValue = String(firstLine.prefix(400)) + (firstLine.count < text.count ? " …" : "")
            field.font = italic ? NSFontManager.shared.convert(Theme.dataFont, toHaveTrait: .italicFontMask) : Theme.dataFont
            field.textColor = NSColor(color)
            field.alignment = .left
            field.drawsBackground = true
            field.backgroundColor = NSColor(tint).withAlphaComponent(0.2)
            return field
        }

        // MARK: Inline editing

        /// Open an editor over a cell. Return saves and stays, Tab moves to
        /// the next editable column, Escape cancels; clicking away saves.
        func beginEditing(row: Int, column: Int) {
            guard let table, let editing = parent?.editing, editing.canEdit(row, column),
                  let tableColumn = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == columnNames[safe: column] })
            else { return }
            cancelEditing()
            table.scrollRowToVisible(row)
            table.scrollColumnToVisible(tableColumn)
            let frame = table.frameOfCell(atColumn: tableColumn, row: row)
            let initial = editing.initialText(row, column)
            let editor = GridCellEditor(frame: frame)
            editor.stringValue = initial
            editor.font = Theme.dataFont
            editor.onFinish = { [weak self, weak editor] action in
                guard let self, let editor, self.editor === editor else { return }
                self.editor = nil
                let text = editor.stringValue
                editor.removeFromSuperview()
                table.window?.makeFirstResponder(table)
                guard action != .cancel else { return }
                if text != initial { self.parent?.editing?.commit(row, column, text) }
                if action == .next || action == .previous {
                    self.editNeighbour(of: row, column: column, forward: action == .next)
                }
            }
            table.addSubview(editor)
            self.editor = editor
            focusedColumn = column
            table.window?.makeFirstResponder(editor)
            editor.currentEditor()?.selectAll(nil)
        }

        private func editNeighbour(of row: Int, column: Int, forward: Bool) {
            guard let editing = parent?.editing else { return }
            var next = column + (forward ? 1 : -1)
            while columnNames.indices.contains(next) {
                if editing.canEdit(row, next) {
                    // After the reload the commit causes.
                    DispatchQueue.main.async { self.beginEditing(row: row, column: next) }
                    return
                }
                next += forward ? 1 : -1
            }
        }

        func cancelEditing() {
            guard let editor else { return }
            self.editor = nil
            editor.removeFromSuperview()
        }

        /// Return on the selection edits its first row at the last-clicked column.
        func editSelection() {
            guard let table, let row = table.selectedRowIndexes.first else { return }
            beginEditing(row: row, column: focusedColumn)
        }

        func deleteSelection() { parent?.editing?.delete?() }

        func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
            parent?.onSort?(tableColumn.identifier.rawValue)
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncingSelection, let table else { return }
            let selected = table.selectedRowIndexes
            // Defer: SwiftUI state must not change during a view update.
            DispatchQueue.main.async { self.parent?.selection = selected }
        }

        @objc func doubleClicked(_ sender: NSTableView) {
            guard sender.clickedRow >= 0 else { return }
            if sender.clickedColumn >= 0,
               let column = columnNames.firstIndex(of: sender.tableColumns[sender.clickedColumn].identifier.rawValue),
               parent?.editing?.canEdit(sender.clickedRow, column) == true
            {
                beginEditing(row: sender.clickedRow, column: column)
                return
            }
            parent?.onDoubleClick?(sender.clickedRow)
        }

        func copySelection() {
            guard let table else { return }
            let selected = table.selectedRowIndexes.filter { $0 < rows.count }.map { rows[$0] }
            guard !selected.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(DataGrid.tsv(selected, header: nil), forType: .string)
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, let parent, table.clickedRow >= 0 else { return }
            let row = table.clickedRow
            if !table.selectedRowIndexes.contains(row) {
                table.selectRowIndexes([row], byExtendingSelection: false)
            }
            let column: Int = {
                guard table.clickedColumn >= 0 else { return 0 }
                let id = table.tableColumns[table.clickedColumn].identifier.rawValue
                return columnNames.firstIndex(of: id) ?? 0
            }()
            let items = parent.contextMenu?(row, column) ?? []
            for item in items {
                if item.action == nil && item.title.isEmpty {
                    menu.addItem(.separator())
                    continue
                }
                let menuItem = NSMenuItem(title: item.title, action: #selector(runMenuItem(_:)), keyEquivalent: "")
                menuItem.target = self
                menuItem.isEnabled = item.isEnabled
                menuItem.representedObject = MenuAction(item.action)
                menu.addItem(menuItem)
            }
        }

        @objc func runMenuItem(_ sender: NSMenuItem) {
            (sender.representedObject as? MenuAction)?.run()
        }
    }
}

/// Boxes a closure for `NSMenuItem.representedObject`.
private final class MenuAction: NSObject {
    let action: (() -> Void)?
    init(_ action: (() -> Void)?) { self.action = action }
    func run() { action?() }
}

/// Adds ⌘C (copy rows as tab-separated text), Return (edit the cell), and
/// ⌫ (delete the selected rows), and remembers the clicked column.
final class GridTableView: NSTableView {
    weak var coordinator: DataGrid.Coordinator?

    @objc func copy(_ sender: Any?) {
        coordinator?.copySelection()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let column = self.column(at: point)
        if column >= 0, let coordinator,
           let index = coordinator.columnNames.firstIndex(of: tableColumns[column].identifier.rawValue)
        {
            coordinator.focusedColumn = index
        }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.isEmpty, let coordinator {
            switch event.keyCode {
            case 36, 76:  // Return, Enter
                coordinator.editSelection()
                return
            case 51, 117:  // Delete, Forward Delete
                coordinator.deleteSelection()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }
}

/// The text field laid over a cell while it is edited.
final class GridCellEditor: NSTextField, NSTextFieldDelegate {
    enum Finish { case save, next, previous, cancel }
    var onFinish: ((Finish) -> Void)?
    private var finished = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = true
        isBezeled = false
        focusRingType = .none
        drawsBackground = true
        backgroundColor = .textBackgroundColor
        textColor = .textColor
        lineBreakMode = .byClipping
        usesSingleLineMode = true
        cell?.isScrollable = true
        delegate = self
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func finish(_ action: Finish) {
        guard !finished else { return }
        finished = true
        onFinish?(action)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): finish(.save)
        case #selector(NSResponder.insertTab(_:)): finish(.next)
        case #selector(NSResponder.insertBacktab(_:)): finish(.previous)
        case #selector(NSResponder.cancelOperation(_:)): finish(.cancel)
        default: return false
        }
        return true
    }

    /// Focus moved elsewhere: keep what was typed.
    func controlTextDidEndEditing(_ notification: Notification) {
        finish(.save)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: - Header

/// The header's colours and font, taken from the theme. The system header
/// draws a translucent material of its own, which sits a shade off every
/// theme — most visibly on an empty table, where the header is all there is.
struct GridChrome {
    var background = NSColor.windowBackgroundColor
    var border = NSColor.separatorColor
    var text = NSColor.secondaryLabelColor
    var font = NSFont.systemFont(ofSize: 11, weight: .semibold)

    init() {}

    init(theme: Theme) {
        background = NSColor(theme.bgSurface)
        border = NSColor(theme.border)
        text = NSColor(theme.textSecondary)
        font = theme.monospacedChrome
            ? .monospacedSystemFont(ofSize: 11, weight: .semibold)
            : .systemFont(ofSize: 11, weight: .semibold)
    }
}

final class GridHeaderView: NSTableHeaderView {
    var chrome = GridChrome()

    override func draw(_ dirtyRect: NSRect) {
        chrome.background.setFill()
        bounds.intersection(dirtyRect).fill()
        super.draw(dirtyRect)
    }
}

/// A column header drawn in theme colours, with a chevron for the sort.
///
/// It stores no object references: AppKit copies header cells, and a Swift
/// subclass's object properties do not survive `NSCell`'s copy. The colours
/// come from the header view it draws in.
final class GridHeaderCell: NSTableHeaderCell {
    /// `true` ascending, `false` descending, `nil` not the sort column.
    var sortAscending: Bool?

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        let chrome = (controlView as? GridHeaderView)?.chrome ?? GridChrome()
        chrome.background.setFill()
        cellFrame.fill()
        chrome.border.setFill()
        NSRect(x: cellFrame.maxX - 1, y: cellFrame.minY, width: 1, height: cellFrame.height).fill()
        NSRect(x: cellFrame.minX, y: cellFrame.maxY - 1, width: cellFrame.width, height: 1).fill()
        drawInterior(withFrame: cellFrame, in: controlView)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let chrome = (controlView as? GridHeaderView)?.chrome ?? GridChrome()
        var textFrame = cellFrame.insetBy(dx: 6, dy: 0)
        if let sortAscending,
           let image = NSImage(systemSymbolName: sortAscending ? "chevron.up" : "chevron.down", accessibilityDescription: nil)?
               .withSymbolConfiguration(
                   NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)
                       .applying(NSImage.SymbolConfiguration(paletteColors: [chrome.text])))
        {
            let size = image.size
            let rect = NSRect(
                x: textFrame.maxX - size.width, y: cellFrame.midY - size.height / 2,
                width: size.width, height: size.height)
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            textFrame.size.width -= size.width + 4
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let title = NSAttributedString(string: stringValue, attributes: [
            .font: chrome.font, .foregroundColor: chrome.text, .paragraphStyle: paragraph,
        ])
        let height = ceil(chrome.font.ascender - chrome.font.descender)
        title.draw(
            with: NSRect(x: textFrame.minX, y: cellFrame.midY - height / 2, width: max(textFrame.width, 0), height: height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// The square above the vertical scroller, beside the header.
final class GridCornerView: NSView {
    var chrome = GridChrome()

    override func draw(_ dirtyRect: NSRect) {
        chrome.background.setFill()
        bounds.intersection(dirtyRect).fill()
        chrome.border.setFill()
        let bottom = isFlipped ? bounds.maxY - 1 : bounds.minY
        NSRect(x: bounds.minX, y: bottom, width: bounds.width, height: 1).fill()
    }
}
