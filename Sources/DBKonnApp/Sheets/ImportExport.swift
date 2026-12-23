import AppKit
import DBKonnCore
import DBKonnUIModel
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Export

/// Exports the active tab: a table's rows (filtered and sorted as in the
/// grid, up to the export cap) or the selected query result.
@MainActor
enum ExportAction {
    static func canExport(_ tab: WorkspaceTab?) -> Bool {
        switch tab {
        case .table: true
        case .query(let q)?: q.exportableResult != nil
        case nil: false
        }
    }

    static func export(_ format: ExportFormat, tab: WorkspaceTab, model: AppModel) {
        Task {
            do {
                switch tab {
                case .table(let t):
                    model.status = "Reading \(t.name) for export…"
                    let (data, truncated) = try await t.exportData()
                    await save(data, format: format, truncated: truncated, model: model)
                case .query(let q):
                    guard let result = q.exportableResult else { return }
                    let truncated = result.rows.count > Exporter.maxRows
                    let data = ExportData(
                        columns: result.columns.map(\.name), rows: Array(result.rows.prefix(Exporter.maxRows)),
                        tableName: "query_result", engine: q.engine)
                    await save(data, format: format, truncated: truncated, model: model)
                }
            } catch {
                model.status = "Export failed"
                model.alert = "Export failed:\n\(error.userMessage)"
            }
        }
    }

    private static func save(_ data: ExportData, format: ExportFormat, truncated: Bool, model: AppModel) async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(data.tableName).\(format.fileExtension)"
        if let type = UTType(filenameExtension: format.fileExtension) { panel.allowedContentTypes = [type] }
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else {
            model.status = "Export cancelled"
            return
        }
        do {
            // Rendering 10,000 rows can take a moment; keep it off the main thread.
            try await Task.detached(priority: .userInitiated) {
                try Exporter.render(format, data).write(to: url, options: .atomic)
            }.value
            model.status = "Exported \(data.rows.count.formatted()) rows to \(url.lastPathComponent)"
            if truncated {
                model.alert = "Only the first \(Exporter.maxRows.formatted()) rows were exported to "
                    + "\(url.lastPathComponent). To export more, narrow the rows with a filter and export in parts, "
                    + "or use the database's own export tool."
            }
        } catch {
            model.status = "Export failed"
            model.alert = "Could not write \(url.lastPathComponent):\n\(error.localizedDescription)"
        }
    }
}

/// The toolbar's Export menu.
struct ExportMenu: View {
    let tab: WorkspaceTab
    @Environment(AppModel.self) private var model

    var body: some View {
        ThemedMenu {
            ForEach(ExportFormat.allCases) { format in
                Button(format.label) { ExportAction.export(format, tab: tab, model: model) }
            }
        } label: {
            Label("Export", systemImage: "square.and.arrow.up")
        }
        .disabled(!ExportAction.canExport(tab))
        .help("Export up to \(Exporter.maxRows.formatted()) rows")
    }
}

// MARK: - Open .sql file

@MainActor
enum OpenSQLFile {
    /// Load a `.sql` file into a new query tab, named after the file.
    static func run(session: ConnectionSession, model: AppModel) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "sql") ?? .plainText, .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let text = try readText(url)
            session.newQueryTab(sql: text, title: url.deletingPathExtension().lastPathComponent)
            model.status = "Loaded \(url.lastPathComponent)"
        } catch {
            model.alert = "Could not read \(url.lastPathComponent):\n\(error.localizedDescription)"
        }
    }
}

/// Files from other tools are usually UTF-8, sometimes Windows-1252.
private func readText(_ url: URL) throws -> String {
    let data = try Data(contentsOf: url)
    if let text = String(data: data, encoding: .utf8) { return text }
    if let text = String(data: data, encoding: .windowsCP1252) { return text }
    throw CocoaError(.fileReadInapplicableStringEncoding)
}
