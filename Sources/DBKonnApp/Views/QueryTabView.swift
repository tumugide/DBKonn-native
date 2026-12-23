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
    /// Observed so the footer follows a change made in Settings.
    @AppStorage(QueryLimits.rowCapKey) private var rowCap = QueryLimits.defaultRowCap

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
        // The database picker and Run keep their names in a narrow pane; the
        // rest fall back to icons.
        ViewThatFits(in: .horizontal) {
            toolbarRow.labelStyle(.titleAndIcon)
            toolbarRow.labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(theme.textPrimary)
        .tint(theme.accent)
        .font(theme.uiFont(11))
        .padding(.horizontal, 10)
        .frame(height: theme.usesGlass ? 36 : 30)
        .background(theme.bgSurface)
    }

    private var toolbarRow: some View {
        HStack(spacing: 12) {
            runControl.labelStyle(.titleAndIcon)
            explainControl
            QueryContextPicker(session: session)
            // Last on this side, so appearing moves nothing else.
            if tab.running || tab.explaining {
                ProgressView().controlSize(.small).tint(theme.accent)
            }
            if tab.running {
                Button { tab.cancel() } label: { Label("Stop", systemImage: "stop.fill") }
                    .help("Stop the query (\(AppAction.stop.shortcutLabel))")
            }
            Spacer(minLength: 0)
            ExportMenu(tab: .query(tab))
            savedMenu
        }
    }

    /// Run, with Run All behind the chevron.
    private var runControl: some View {
        let what = tab.selection.length > 0 ? "Run Selection" : "Run Statement"
        return HStack(spacing: 6) {
            Button { tab.runAtCaret() } label: {
                Label("Run", systemImage: "play.fill").fontWeight(.semibold)
            }
            .help(tab.selection.length > 0
                ? "Run the selection (\(AppAction.runStatement.shortcutLabel))"
                : "Run the statement under the caret, or the selection (\(AppAction.runStatement.shortcutLabel))")
            .accessibilityLabel(what)
            ThemedMenu {
                Button(what) { tab.runAtCaret() }
                Button("Run All") { tab.run(.all) }
            } label: { EmptyView() }
                .help("Run All (\(AppAction.runAll.shortcutLabel))")
                .accessibilityLabel("More ways to run")
        }
        .foregroundStyle(theme.accent)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background {
            if theme.usesGlass {
                Glass(shape: Capsule(), tint: theme.accent.opacity(0.14))
            } else {
                RoundedRectangle(cornerRadius: 5).fill(theme.accent.opacity(0.14))
            }
        }
        .opacity(tab.running ? 0.5 : 1)
        .disabled(tab.running)
    }

    /// Explain, with Explain Analyze behind the chevron where the engine has it.
    private var explainControl: some View {
        HStack(spacing: 4) {
            Button { ExplainAction.run(tab, analyze: false) } label: {
                Label("Explain", systemImage: AppAction.explain.symbol)
            }
            .help(tab.canExplain
                ? "The execution plan of the statement under the caret (\(AppAction.explain.shortcutLabel))"
                : "Execution plans are not supported for \(session.engine.uiName) yet")
            if ExplainRequest.supportsAnalyze(session.engine) {
                ThemedMenu {
                    Button("Explain") { ExplainAction.run(tab, analyze: false) }
                    Button("Explain Analyze…") { ExplainAction.run(tab, analyze: true) }
                } label: { EmptyView() }
                    .help("Explain Analyze runs the statement to measure it (\(AppAction.explainAnalyze.shortcutLabel))")
                    .accessibilityLabel("More ways to explain")
            }
        }
        .disabled(tab.running || tab.explaining || !tab.canExplain)
    }

    private var savedMenu: some View {
        ThemedMenu {
            let saved = model.savedQueries.filter { $0.connId == session.config.id }
            Button("Save Query…") { savingName = "" }
                .disabled(tab.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Divider()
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
            .help("Save this query, or open a saved one")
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
                ? "Fetch the next \(ResultPaging.pageSize(rowCap: rowCap).formatted()) rows and append them."
                : "Fetch the next rows with OFFSET paging. Without an ORDER BY the server may return rows in a different order between pages; add one for stable pages.")
            if tab.loadingMore { ProgressView().controlSize(.mini) }
        } else if let next = QueryLimits.nextRowCap(after: rowCap) {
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
            Text("Raise the row cap in Settings and re-run to see more.")
            SettingsLink { Text("Settings…") }
                .buttonStyle(.borderless).foregroundStyle(theme.accent)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
