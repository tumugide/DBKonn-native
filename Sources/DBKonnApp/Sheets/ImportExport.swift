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

// MARK: - CSV import

/// A parsed CSV waiting for the user to pick its target table.
struct CSVImportRequest: Identifiable {
    let id = UUID()
    let fileName: String
    let csv: CSVTable
    /// Preselected when importing from an open table's tab.
    let table: TableInfo?
}

@MainActor
enum ImportCSVAction {
    /// Pick and parse a CSV (or TSV) file, then show the import sheet.
    static func run(session: ConnectionSession, into table: TableInfo?, ui: UIState, model: AppModel) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .tabSeparatedText, .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let separator: Unicode.Scalar = url.pathExtension.lowercased() == "tsv" ? "\t" : ","
        Task {
            do {
                let csv = try await Task.detached(priority: .userInitiated) {
                    CSVParser.parse(try readText(url), separator: separator)
                }.value
                guard !csv.headers.isEmpty, !csv.rows.isEmpty else {
                    model.alert = "\(url.lastPathComponent) has no usable header row or data rows."
                    return
                }
                ui.importingCSV = CSVImportRequest(fileName: url.lastPathComponent, csv: csv, table: table)
            } catch {
                model.alert = "Could not read \(url.lastPathComponent):\n\(error.localizedDescription)"
            }
        }
    }
}

struct CSVImportSheet: View {
    let request: CSVImportRequest
    let session: ConnectionSession
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var tableName: String?
    @ViewState private var busy = false
    @ViewState private var error: String?

    private static let previewRows = 8

    private var tables: [TableInfo] { session.tables.filter { $0.kind == .table } }
    /// The preselected table (which may be in another schema than the
    /// sidebar's) until the user picks one.
    private var target: TableInfo? {
        guard let tableName else { return request.table }
        if tableName == request.table?.name { return request.table }
        return tables.first { $0.name == tableName }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import CSV · \(request.fileName)").font(.title3.bold()).lineLimit(1)
            Picker("Into table:", selection: Binding(
                get: { target?.name ?? "" },
                set: { tableName = $0 }
            )) {
                if target == nil { Text("Choose a table").tag("") }
                ForEach(tables, id: \.name) { Text($0.name).tag($0.name) }
                if let table = request.table, !tables.contains(where: { $0.name == table.name }) {
                    Text(table.name).tag(table.name)
                }
            }
            Text("""
                \(request.csv.rows.count.formatted()) data row(s) · \(request.csv.headers.count) column(s). Columns \
                are matched to the table's by name, ignoring case; other CSV columns are skipped, and table \
                columns without a match take their defaults. Empty fields are imported as NULL.
                """)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            preview
            if let error {
                ScrollView {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 90)
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Text(session.isInTransaction
                     ? "Rows join the open transaction."
                     : "All rows are imported in one transaction, or none are.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(busy ? "Importing…" : "Import") { run() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(target == nil || busy)
            }
        }
        .padding(20)
        .frame(width: 680, height: 480)
    }

    private var preview: some View {
        ScrollView([.horizontal, .vertical]) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(request.csv.headers.enumerated()), id: \.offset) { _, header in
                        cell(header).bold()
                    }
                }
                ForEach(Array(request.csv.rows.prefix(Self.previewRows).enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(0..<request.csv.headers.count, id: \.self) { index in
                            cell(index < row.count ? row[index] : "")
                        }
                    }
                }
            }
            .font(.system(size: 11, design: .monospaced))
        }
        .frame(maxHeight: .infinity)
        .border(Color(nsColor: .separatorColor))
    }

    private func cell(_ text: String) -> some View {
        Text(text.isEmpty ? " " : text)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: 160, alignment: .leading)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .border(Color(nsColor: .separatorColor).opacity(0.5))
    }

    private func run() {
        guard let target else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let count = try await session.importCSV(request.csv, into: target)
                model.status = "Imported \(count.formatted()) row(s) from \(request.fileName) into \(target.name)"
                dismiss()
            } catch is CancellationError {
                // Declined the production confirmation; nothing was imported.
            } catch {
                self.error = error.userMessage
            }
        }
    }
}
