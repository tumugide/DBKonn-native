import AppKit
import DBKonnCore
import DBKonnUIModel
import SwiftUI

// MARK: - Structure

/// Columns and indexes of a table, with add / rename / drop column and
/// create / drop index. Every change shows the SQL that ran.
struct StructureSheet: View {
    let tab: TableTab
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    @ViewState private var selectedColumn: String?
    @ViewState private var selectedIndex: String?
    @ViewState private var lastSQL: String?
    @ViewState private var error: String?
    @ViewState private var busy = false
    @ViewState private var confirming: AlterRequest?

    // Add column
    @ViewState private var newName = ""
    @ViewState private var newType = ""
    @ViewState private var newNullable = true
    @ViewState private var newDefault = ""
    // Rename
    @ViewState private var renameTo = ""
    // Create index
    @ViewState private var indexName = ""
    @ViewState private var indexColumns: Set<String> = []
    @ViewState private var indexUnique = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Structure of \(tab.name)").font(.title3.bold())
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading) {
                    Text("Columns").font(.headline)
                    Table(tab.columns, selection: $selectedColumn) {
                        TableColumn("Name") { c in Text(c.isPrimaryKey ? "🔑 \(c.name)" : c.name) }
                        TableColumn("Type", value: \.dataType)
                        TableColumn("Null") { c in Text(c.nullable ? "YES" : "NO") }.width(40)
                        TableColumn("Default") { c in Text(c.defaultValue ?? "").foregroundStyle(.secondary) }
                    }
                    .frame(minHeight: 200)
                    HStack {
                        TextField("Rename to", text: $renameTo).frame(width: 160)
                        Button("Rename") {
                            if let old = selectedColumn { apply(.renameColumn(oldName: old, newName: renameTo)) }
                        }
                        .disabled(selectedColumn == nil || renameTo.isEmpty)
                        Spacer()
                        Button("Drop Column…", role: .destructive) {
                            if let name = selectedColumn { confirming = .dropColumn(name: name) }
                        }
                        .disabled(selectedColumn == nil)
                    }
                    GroupBox("Add Column") {
                        HStack {
                            TextField("name", text: $newName)
                            TextField("type, e.g. VARCHAR(255)", text: $newType)
                            TextField("default", text: $newDefault)
                            Toggle("Nullable", isOn: $newNullable)
                            Button("Add") {
                                apply(.addColumn(
                                    name: newName, dataType: newType, nullable: newNullable,
                                    defaultValue: newDefault.isEmpty ? nil : newDefault))
                            }
                            .disabled(newName.isEmpty || newType.isEmpty)
                        }
                    }
                }
                VStack(alignment: .leading) {
                    Text("Indexes").font(.headline)
                    List(tab.indexes, id: \.name, selection: $selectedIndex) { index in
                        VStack(alignment: .leading) {
                            Text(index.name)
                            Text("\(index.isPrimary ? "PRIMARY · " : index.isUnique ? "UNIQUE · " : "")\(index.columns.joined(separator: ", "))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(minHeight: 120)
                    Button("Drop Index…", role: .destructive) {
                        if let name = selectedIndex { confirming = .dropIndex(name: name) }
                    }
                    .disabled(selectedIndex == nil)
                    GroupBox("Create Index") {
                        VStack(alignment: .leading) {
                            TextField("index name", text: $indexName)
                            ScrollView {
                                VStack(alignment: .leading) {
                                    ForEach(tab.columns, id: \.name) { column in
                                        Toggle(column.name, isOn: Binding(
                                            get: { indexColumns.contains(column.name) },
                                            set: { if $0 { indexColumns.insert(column.name) } else { indexColumns.remove(column.name) } }))
                                    }
                                }
                            }
                            .frame(height: 90)
                            HStack {
                                Toggle("Unique", isOn: $indexUnique)
                                Spacer()
                                Button("Create") {
                                    let ordered = tab.columns.map(\.name).filter(indexColumns.contains)
                                    apply(.createIndex(name: indexName, columns: ordered, unique: indexUnique))
                                }
                                .disabled(indexName.isEmpty || indexColumns.isEmpty)
                            }
                        }
                    }
                }
                .frame(width: 260)
            }
            if let lastSQL {
                Text(lastSQL).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .foregroundStyle(theme.accent)
            }
            if let error {
                Text(error).foregroundStyle(theme.danger).textSelection(.enabled)
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 860, height: 600)
        .confirmationDialog(
            "This cannot be undone.",
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            presenting: confirming
        ) { request in
            Button(request.operationName, role: .destructive) { apply(request) }
        }
    }

    private func apply(_ request: AlterRequest) {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                lastSQL = try await tab.alter(request)
                newName = ""; newType = ""; newDefault = ""; renameTo = ""; indexName = ""; indexColumns = []
            } catch is CancellationError {
                // Declined the production confirmation; nothing ran.
            } catch {
                self.error = error.userMessage
            }
        }
    }
}

extension ColumnInfo: Identifiable {
    public var id: String { name }
}

// MARK: - DDL

struct DDLSheet: View {
    let title: String
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.bold())
            ScrollView {
                Text(text)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640, height: 480)
    }
}

// MARK: - History

struct HistorySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var search = ""

    private var entries: [HistoryEntry] {
        let connection = model.activeSession?.config.id
        return model.history.filter {
            (connection == nil || $0.connId == connection)
                && (search.isEmpty || $0.sql.localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Query History").font(.title3.bold())
                Spacer()
                TextField("Search", text: $search).textFieldStyle(.roundedBorder).frame(width: 220)
            }
            List(entries) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.sql).font(.system(.body, design: .monospaced)).lineLimit(3)
                    Text(entry.ranAt.formatted(date: .abbreviated, time: .standard))
                        .font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { open(entry) }
                .contextMenu {
                    Button("Open in New Query Tab") { open(entry) }
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(entry.sql, forType: .string)
                    }
                }
            }
            .overlay {
                if entries.isEmpty {
                    Text(search.isEmpty ? "No queries run on this connection yet" : "Nothing matches “\(search)”")
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Clear History", role: .destructive) { model.clearHistory() }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 720, height: 520)
    }

    private func open(_ entry: HistoryEntry) {
        model.activeSession?.newQueryTab(sql: entry.sql)
        dismiss()
    }
}

// MARK: - Create database

struct CreateDatabaseSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    @ViewState private var error: String?
    @ViewState private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Create Database").font(.title3.bold())
            TextField("Name", text: $name).textFieldStyle(.roundedBorder)
            Text("Letters, digits, and underscores; not starting with a digit; at most 63 characters.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            try await model.activeSession?.createDatabase(name)
                            dismiss()
                        } catch is CancellationError {
                            // Declined the production confirmation.
                        } catch {
                            self.error = error.userMessage
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || busy)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}
