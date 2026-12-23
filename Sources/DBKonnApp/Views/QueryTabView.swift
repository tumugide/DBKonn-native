import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// A SQL editor tab: toolbar, editor, and one result tab per statement.
struct QueryTabView: View {
    let tab: QueryTab
    let session: ConnectionSession
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @ViewState private var gridSelection = IndexSet()
    @ViewState private var savingName: String?
    @ViewState private var limitsVersion = 0

    var body: some View {
        @Bindable var tab = tab
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(theme.border).frame(height: 1)
            VSplitView {
                VStack(spacing: 0) {
                    SQLEditor(
                        text: $tab.sql, selection: $tab.selection, dialect: session.engine,
                        error: tab.syntaxError, theme: theme, completion: tab.completion)
                    if let error = tab.syntaxError {
                        HStack {
                            Image(systemName: "exclamationmark.circle")
                            Text("\(error.line.map { "Line \($0): " } ?? "")\(error.message)")
                                .lineLimit(1)
                            Spacer()
                            Text("advisory — you can still run it").foregroundStyle(theme.textMuted)
                        }
                        .font(theme.uiFont(11))
                        .foregroundStyle(theme.danger)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(theme.bgSurface)
                    }
                }
                .frame(minHeight: 120, idealHeight: 260)
                results.frame(minHeight: 120)
            }
        }
        .sheet(isPresented: $tab.showingPlan) { PlanSheet(tab: tab) }
        .alert("Save Query", isPresented: Binding(get: { savingName != nil }, set: { if !$0 { savingName = nil } })) {
            TextField("Name", text: Binding(get: { savingName ?? "" }, set: { savingName = $0 }))
            Button("Save") {
                let name = savingName ?? ""
                savingName = nil
                guard !name.isEmpty else { return }
                Task { await model.saveQuery(name: name, sql: tab.sql, connectionID: session.config.id) }
            }
            Button("Cancel", role: .cancel) { savingName = nil }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button {
                tab.runAtCaret()
            } label: {
                Label(tab.selection.length > 0 ? "Run Selection" : "Run Statement", systemImage: "play.fill")
            }
            .disabled(tab.running)
            .help("⌘⏎ — the selection, or the statement under the caret")
            Button { tab.run(.all) } label: { Label("Run All", systemImage: "forward.fill") }
                .disabled(tab.running)
                .help("⇧⌘⏎")
            Button { tab.cancel() } label: { Label("Stop", systemImage: "stop.fill") }
                .disabled(!tab.running)
                .help("⌘.")
            ProgressView().controlSize(.small).tint(theme.accent)
                .opacity(tab.running || tab.explaining ? 1 : 0)
            QueryContextPicker(session: session)
            Spacer()
            Button { ExplainAction.run(tab, analyze: false) } label: {
                Label("Explain", systemImage: "point.3.connected.trianglepath.dotted")
            }
            .disabled(tab.running || tab.explaining || !tab.canExplain)
            .help(tab.canExplain
                ? "⌘E — the execution plan of the statement under the caret (⌥⌘E to analyze)"
                : "Execution plans are not supported for \(session.engine.uiName) yet")
            ThemedMenu {
                Section("Timeout") {
                    ForEach(QueryLimits.timeoutChoices, id: \.self) { seconds in
                        Button {
                            QueryLimits.timeoutSeconds = seconds
                            limitsVersion += 1
                        } label: {
                            Text((QueryLimits.timeoutSeconds == seconds ? "✓ " : "") + QueryLimits.label(seconds: seconds))
                        }
                    }
                }
                Section("Row cap") {
                    ForEach(QueryLimits.rowCapChoices, id: \.self) { rows in
                        Button {
                            QueryLimits.rowCap = rows
                            limitsVersion += 1
                        } label: {
                            Text((QueryLimits.rowCap == rows ? "✓ " : "") + QueryLimits.label(rows: rows))
                        }
                    }
                }
            } label: { Label("Limits", systemImage: "gauge.with.dots.needle.33percent") }
                .id(limitsVersion)
            ExportMenu(tab: .query(tab))
            ThemedMenu {
                let saved = model.savedQueries.filter { $0.connId == session.config.id }
                if saved.isEmpty { Text("No saved queries") }
                ForEach(saved) { query in
                    Button(query.name) { tab.sql = query.sql }
                }
                if !saved.isEmpty {
                    Divider()
                    Menu("Delete") {
                        ForEach(saved) { query in
                            Button(query.name) { Task { await model.deleteSavedQuery(query) } }
                        }
                    }
                }
            } label: { Label("Saved", systemImage: "bookmark") }
            Button { savingName = "" } label: { Label("Save", systemImage: "square.and.arrow.down") }
                .disabled(tab.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(theme.textPrimary)
        .tint(theme.accent)
        .labelStyle(.titleAndIcon)
        .font(theme.uiFont(11))
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(theme.bgSurface)
    }

    @ViewBuilder
    private var results: some View {
        VStack(spacing: 0) {
            if tab.outcomes.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 1) {
                        ForEach(Array(tab.outcomes.enumerated()), id: \.element.id) { index, outcome in
                            let active = outcome.id == tab.selectedOutcome?.id
                            Text("\(index + 1). \(outcome.summary)")
                                .lineLimit(1)
                                .foregroundStyle(outcome.error != nil ? theme.danger : theme.textPrimary)
                                .padding(.horizontal, 10).frame(height: 24)
                                .background(active ? theme.bgBase : theme.bgSurface)
                                .onTapGesture { tab.selectedOutcomeID = outcome.id }
                                .help(outcome.sql)
                        }
                    }
                }
                .font(theme.uiFont(11))
                .background(theme.bgSurface)
                Rectangle().fill(theme.border).frame(height: 1)
            }
            if let outcome = tab.selectedOutcome {
                outcomeView(outcome)
            } else {
                Text(tab.running ? "Running…" : "Results appear here. ⌘⏎ runs the statement under the caret.")
                    .foregroundStyle(theme.textMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(theme.bgBase)
    }

    @ViewBuilder
    private func outcomeView(_ outcome: StatementOutcome) -> some View {
        if let error = outcome.error {
            ScrollView {
                Text(error)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(theme.danger)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        } else if let result = outcome.result, !result.columns.isEmpty {
            VStack(spacing: 0) {
                DataGrid(
                    columns: result.columns, rows: result.rows, version: outcome.id.hashValue,
                    selection: $gridSelection, theme: theme,
                    contextMenu: { row, column in
                        [
                            GridMenuItem(title: "Copy Value") { copy(result.rows[row][column].displayText) },
                            GridMenuItem(title: "Copy Selected Rows") {
                                copy(DataGrid.tsv(gridSelection.sorted().map { result.rows[$0] }, header: nil))
                            },
                            GridMenuItem(title: "Copy All with Header") {
                                copy(DataGrid.tsv(result.rows, header: result.columns.map(\.name)))
                            },
                        ]
                    })
                    .overlay {
                        if result.rows.isEmpty { Text("No rows").foregroundStyle(theme.textMuted) }
                    }
                HStack {
                    if outcome.truncatedFrom != nil {
                        Text("Showing first \(result.rowCount.formatted()) rows (row cap reached) · \(result.executionTimeMs) ms")
                            .foregroundStyle(theme.danger)
                        moreRowsActions(outcome)
                    } else {
                        Text("\(result.rowCount) rows · \(result.executionTimeMs) ms")
                    }
                    Spacer()
                }
                .font(theme.uiFont(11))
                .foregroundStyle(theme.textMuted)
                .padding(.horizontal, 10).frame(height: 22)
                .background(theme.bgSurface)
            }
        } else if let result = outcome.result {
            VStack(spacing: 6) {
                Image(systemName: "checkmark.circle").font(.title2).foregroundStyle(theme.accent)
                Text("\(result.affectedRows ?? 0) row(s) affected · \(result.executionTimeMs) ms")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// "Load more" where the statement can be paged safely, else a re-run with
    /// a higher cap.
    @ViewBuilder
    private func moreRowsActions(_ outcome: StatementOutcome) -> some View {
        if tab.canLoadMore(outcome) {
            Button {
                tab.loadMore()
            } label: {
                Text("Load more")
            }
            .buttonStyle(.borderless).foregroundStyle(theme.accent)
            .disabled(tab.running)
            .help(tab.pagesAreOrdered(outcome)
                ? "Fetch the next \(ResultPaging.pageSize(rowCap: QueryLimits.rowCap).formatted()) rows and append them."
                : "Fetch the next rows with OFFSET paging. Without an ORDER BY the server may return rows in a different order between pages; add one for stable pages.")
            if tab.loadingMore { ProgressView().controlSize(.mini) }
        } else if let next = QueryLimits.nextRowCap(after: QueryLimits.rowCap) {
            Button {
                tab.raiseCapAndRerun(outcome)
            } label: {
                Text("Raise cap to \(next.formatted()) & re-run")
            }
            .buttonStyle(.borderless).foregroundStyle(theme.accent)
            .disabled(tab.running)
            .help("This statement cannot be paged safely (it has its own LIMIT/TOP, locks, or no ORDER BY on SQL Server). Re-runs it from the start with a higher row cap.")
        } else if outcome.result?.rows.count ?? 0 >= ResultPaging.maxLoadedRows {
            Text("Limit reached — narrow the query or use Export.")
        } else {
            Text("Raise the row cap in Limits and re-run to see more.")
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
