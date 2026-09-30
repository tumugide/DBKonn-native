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
        if version != coordinator.version || rows.count != coordinator.rows.count {
            coordinator.version = version
            coordinator.rows = rows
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

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let parent,
                  let columnIndex = columnNames.firstIndex(of: tableColumn.identifier.rawValue),
                  row < rows.count, columnIndex < rows[row].count
            else { return nil }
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

/// Adds ⌘C: copy the selected rows as tab-separated text.
final class GridTableView: NSTableView {
    weak var coordinator: DataGrid.Coordinator?

    @objc func copy(_ sender: Any?) {
        coordinator?.copySelection()
    }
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
