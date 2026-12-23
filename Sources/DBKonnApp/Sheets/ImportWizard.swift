import AppKit
import DBKonnCore
import DBKonnUIModel
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Entry point

/// A file picked for import, waiting for the wizard.
struct ImportRequest: Identifiable {
    let id = UUID()
    let url: URL
    /// Preselected when importing from an open table's tab.
    let table: TableInfo?
}

@MainActor
enum ImportAction {
    /// Pick a file, then show the import wizard.
    static func run(session: ConnectionSession, into table: TableInfo?, ui: UIState, model: AppModel) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [
            .commaSeparatedText, .tabSeparatedText, .json, .plainText,
            UTType(filenameExtension: "ndjson"), UTType(filenameExtension: "jsonl"), UTType(filenameExtension: "sql"),
        ].compactMap { $0 }
        panel.allowsMultipleSelection = false
        panel.message = "Choose a CSV, TSV, JSON, NDJSON, or SQL file to import"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        ui.importing = ImportRequest(url: url, table: table)
    }
}

// MARK: - Wizard

struct ImportWizardSheet: View {
    let request: ImportRequest
    let session: ConnectionSession
    @Environment(AppModel.self) private var appModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var wizard: ImportWizardModel?
    @ViewState private var copied = false

    var body: some View {
        Group {
            if let wizard {
                content(wizard)
            } else {
                ProgressView().controlSize(.small).frame(width: 300, height: 120)
            }
        }
        .onAppear {
            if wizard == nil { wizard = ImportWizardModel(session: session, url: request.url, table: request.table) }
        }
        .onDisappear { wizard?.shutDown() }
    }

    private func content(_ w: ImportWizardModel) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            header(w)
            Divider()
            Group {
                switch w.step {
                case .source: SourceStep(wizard: w, choose: { chooseFile(w) })
                case .target: TargetStep(wizard: w)
                case .options: OptionsStep(wizard: w)
                case .running: RunningStep(wizard: w)
                case .done: ResultStep(wizard: w, copied: $copied)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            footer(w)
        }
        .padding(20)
        .frame(width: 780, height: 600)
    }

    // MARK: Header

    private func header(_ w: ImportWizardModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Import").font(.title3.bold())
                Text("\(w.fileName) · into \(session.config.name.isEmpty ? session.config.displayDescription : session.config.name)")
                    .foregroundStyle(theme.textMuted).lineLimit(1).truncationMode(.middle)
            }
            HStack(spacing: 6) {
                let steps: [(ImportWizardModel.Step, String)] =
                    w.format.isTabular
                    ? [(.source, "File"), (.target, "Target"), (.options, "Options"), (.running, "Import")]
                    : [(.source, "File"), (.options, "Options"), (.running, "Run")]
                ForEach(Array(steps.enumerated()), id: \.offset) { index, item in
                    let current = item.0 == w.step || (item.0 == .running && w.step == .done)
                    HStack(spacing: 5) {
                        Text("\(index + 1)")
                            .font(.system(size: 10, weight: .semibold)).monospacedDigit()
                            .frame(width: 16, height: 16)
                            .background(current ? theme.accent : theme.bgOverlay, in: Circle())
                            .foregroundStyle(current ? theme.bgBase : theme.textMuted)
                        Text(item.1).font(.callout).foregroundStyle(current ? theme.textPrimary : theme.textMuted)
                    }
                    if index < steps.count - 1 {
                        Rectangle().fill(theme.border).frame(width: 18, height: 1)
                    }
                }
            }
        }
    }

    // MARK: Footer

    private func footer(_ w: ImportWizardModel) -> some View {
        HStack {
            switch w.step {
            case .source:
                if let problem = w.sourceProblem, !w.loadingPreview {
                    Text(problem).font(.caption).foregroundStyle(theme.danger).lineLimit(2)
                }
            case .target:
                if let problem = w.targetProblem { Text(problem).font(.caption).foregroundStyle(theme.textMuted).lineLimit(2) }
            case .options:
                if let error = w.runError {
                    Text(error).font(.caption).foregroundStyle(theme.danger).lineLimit(3).textSelection(.enabled)
                } else if let problem = w.optionsProblem {
                    Text(problem).font(.caption).foregroundStyle(theme.textMuted)
                } else {
                    Text(w.summary).font(.caption).foregroundStyle(theme.textMuted).lineLimit(2)
                }
            case .running, .done:
                EmptyView()
            }
            Spacer()
            switch w.step {
            case .source:
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Next") { w.step = w.format.isTabular ? .target : .options }
                    .keyboardShortcut(.defaultAction)
                    .disabled(w.sourceProblem != nil)
            case .target:
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Back") { w.step = .source }
                Button("Next") { w.step = .options }
                    .keyboardShortcut(.defaultAction)
                    .disabled(w.targetProblem != nil)
            case .options:
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Back") { w.step = w.format.isTabular ? .target : .source }
                Button(w.format.isTabular ? "Import" : "Run Script") { w.start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(w.optionsProblem != nil)
            case .running:
                Button("Cancel Import", role: .cancel) { w.cancelRun() }.keyboardShortcut(.cancelAction)
            case .done:
                Button("Import Another…") { chooseFile(w, restart: true) }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .frame(minHeight: 28)
    }

    private func chooseFile(_ w: ImportWizardModel, restart: Bool = false) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        w.replaceFile(url)
        w.step = .source
        copied = false
    }
}

// MARK: - Step 1: file

private struct SourceStep: View {
    let wizard: ImportWizardModel
    let choose: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        @Bindable var w = wizard
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                LabeledContent("Format") {
                    ThemedPicker(selection: $w.format, options: ImportFormat.allCases.map { ($0, $0.label) })
                        .frame(width: 140)
                }
                LabeledContent("Encoding") {
                    ThemedPicker(selection: $w.parse.encoding, options: ImportEncoding.allCases.map { ($0, $0.label) })
                        .frame(width: 170)
                }
                Spacer()
                if let size = w.preview?.fileSize, size > 0 {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        .font(.caption).foregroundStyle(theme.textMuted)
                }
                Button("Choose Another File…", action: choose).controlSize(.small)
            }
            if w.format == .delimited { delimitedOptions(wizard) }
            if w.format.isTabular { tabularOptions(wizard) }
            previewArea
        }
        .onChange(of: w.format) { w.reloadPreview() }
        .onChange(of: w.parse) { w.reloadPreview() }
    }

    @ViewBuilder
    private func delimitedOptions(_ model: ImportWizardModel) -> some View {
        @Bindable var w = model
        let quoteChoices: [(Unicode.Scalar?, String)] = [("\"", "Double quote"), ("'", "Single quote"), (nil, "None")]
        HStack(spacing: 10) {
            LabeledContent("Delimiter") {
                ThemedPicker(
                    selection: $w.parse.delimited.delimiter,
                    options: DelimitedOptions.delimiterChoices.map { ($0.scalar, $0.label) }
                )
                .frame(width: 110)
            }
            LabeledContent("Quote") {
                ThemedPicker(selection: $w.parse.delimited.quote, options: quoteChoices.map { ($0.0, $0.1) })
                    .frame(width: 120)
            }
            Toggle("First row is a header", isOn: $w.parse.delimited.hasHeader)
            Spacer()
        }
    }

    @ViewBuilder
    private func tabularOptions(_ model: ImportWizardModel) -> some View {
        @Bindable var w = model
        HStack(spacing: 10) {
            Toggle("Empty fields are NULL", isOn: $w.parse.emptyAsNull)
            LabeledContent("Also NULL when equal to") {
                TextField("e.g. NULL or \\N", text: $w.parse.nullToken)
                    .textFieldStyle(.roundedBorder).frame(width: 130)
            }
            Spacer()
        }
    }

    @ViewBuilder
    private var previewArea: some View {
        if wizard.loadingPreview {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = wizard.sourceError {
            ErrorBox(text: error)
        } else if let preview = wizard.preview {
            VStack(alignment: .leading, spacing: 6) {
                PreviewGrid(columns: preview.columns, rows: Array(preview.shown))
                Text(previewCaption(preview)).font(.caption).foregroundStyle(theme.textMuted)
            }
        } else if !wizard.scriptHead.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ScrollView {
                    Text(wizard.scriptHead).font(.system(size: 11, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8).textSelection(.enabled)
                }
                .background(theme.bgOverlay, in: RoundedRectangle(cornerRadius: 6))
                Text("The script runs statement by statement. It can change or delete data, so read it first.")
                    .font(.caption).foregroundStyle(theme.textMuted)
            }
        }
    }

    private func previewCaption(_ preview: ImportPreview) -> String {
        var text = "\(preview.columns.count) column(s). Showing the first \(min(preview.sample.count, ImportLimits.previewRows)) row(s)"
        if preview.sample.count >= ImportLimits.lookaheadRows { text += "; the first \(ImportLimits.lookaheadRows) are used for type checks" }
        if preview.droppedFields > 0 { text += ". \(preview.droppedFields) record(s) have more fields than columns; the extras are dropped" }
        return text + "."
    }
}

// MARK: - Step 2: target

private struct TargetStep: View {
    let wizard: ImportWizardModel
    @Environment(\.theme) private var theme

    var body: some View {
        @Bindable var w = wizard
        VStack(alignment: .leading, spacing: 12) {
            Picker("", selection: $w.targetKind) {
                Text("Existing table").tag(ImportWizardModel.TargetKind.existing)
                Text("New table").tag(ImportWizardModel.TargetKind.newTable)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            switch w.targetKind {
            case .existing: existing(w)
            case .newTable: newTable(w)
            }
            if !w.issues.isEmpty { issueList(w) }
        }
    }

    // Existing

    @ViewBuilder
    private func existing(_ w: ImportWizardModel) -> some View {
        HStack {
            LabeledContent("Into table") {
                ThemedPicker(
                    selection: Binding(
                        get: { w.tableName ?? "" },
                        set: { name in
                            if let info = w.availableTables.first(where: { $0.name == name }) {
                                Task { await w.selectTable(info) }
                            }
                        }),
                    options: [("", "Choose a table")] + w.availableTables.map { ($0.name, $0.name) }
                )
                .frame(width: 260)
            }
            if w.loadingTable { ProgressView().controlSize(.small) }
            Spacer()
            Button("Match by Name") {
                w.mapping = ImportMapping.auto(source: w.preview?.columns ?? [], table: w.tableColumns.map(\.name))
            }
            .controlSize(.small).disabled(w.tableColumns.isEmpty)
        }
        if let error = w.targetError { ErrorBox(text: error) }
        if !w.tableColumns.isEmpty, let preview = w.preview {
            ScrollView {
                VStack(spacing: 0) {
                    mappingHeader
                    ForEach(Array(preview.columns.enumerated()), id: \.offset) { index, name in
                        MappingRow(wizard: w, index: index, name: name, sample: sample(preview, index))
                        Divider().opacity(0.4)
                    }
                }
            }
            .background(theme.bgOverlay.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            unmappedNote(w)
        }
    }

    private var mappingHeader: some View {
        HStack {
            Text("File column").frame(width: 190, alignment: .leading)
            Text("Example").frame(width: 150, alignment: .leading)
            Text("Table column").frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.caption.weight(.semibold)).foregroundStyle(theme.textMuted)
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private func sample(_ preview: ImportPreview, _ index: Int) -> String {
        for row in preview.sample.prefix(20) where index < row.count && row[index] != .null {
            return row[index].displayText
        }
        return ""
    }

    @ViewBuilder
    private func unmappedNote(_ w: ImportWizardModel) -> some View {
        let mapped = Set(w.mapping.targets.compactMap { $0 })
        let missing = w.tableColumns.filter { !mapped.contains($0.name) }
        let required = missing.filter { !$0.nullable && $0.defaultValue == nil && !$0.isPrimaryKey }
        if !required.isEmpty {
            Label("Not mapped, NOT NULL, no default: \(required.map(\.name).joined(separator: ", ")). Rows will fail unless the database fills them in.", systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(theme.danger).fixedSize(horizontal: false, vertical: true)
        } else if !missing.isEmpty {
            Text("Not in the file, so they take their defaults: \(missing.map(\.name).joined(separator: ", ")).")
                .font(.caption).foregroundStyle(theme.textMuted).lineLimit(2)
        }
    }

    // New table

    @ViewBuilder
    private func newTable(_ model: ImportWizardModel) -> some View {
        @Bindable var w = model
        HStack {
            LabeledContent("Table name") {
                TextField("table_name", text: $w.newTableName).textFieldStyle(.roundedBorder).frame(width: 240)
            }
            Spacer()
            Text("Types are guessed from the first \(min(w.preview?.sample.count ?? 0, ImportLimits.lookaheadRows)) rows. Change any that are wrong.")
                .font(.caption).foregroundStyle(theme.textMuted).lineLimit(2).frame(maxWidth: 320, alignment: .trailing)
        }
        ScrollView {
            VStack(spacing: 0) {
                HStack {
                    Text("").frame(width: 24)
                    Text("Name").frame(width: 190, alignment: .leading)
                    Text("Type").frame(width: 170, alignment: .leading)
                    Text("Not null").frame(width: 60, alignment: .leading)
                    Text("Key").frame(width: 40, alignment: .leading)
                    Text("Example").frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption.weight(.semibold)).foregroundStyle(theme.textMuted)
                .padding(.horizontal, 10).padding(.vertical, 6)
                ForEach($w.newColumns) { $column in
                    NewColumnRow(
                        column: $column, engine: w.engine,
                        sample: w.preview.map { sample($0, column.sourceIndex) } ?? "",
                        hasIssue: !w.issues(forSourceColumn: column.sourceIndex).isEmpty)
                    Divider().opacity(0.4)
                }
            }
        }
        .background(theme.bgOverlay.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
    }

    // Issues

    private func issueList(_ w: ImportWizardModel) -> some View {
        DisclosureGroup {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(w.issues.prefix(60).enumerated()), id: \.offset) { _, issue in
                        Text("Row \(issue.row) · \(issue.column): \(issue.message)")
                            .font(.system(size: 11, design: .monospaced)).foregroundStyle(theme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .textSelection(.enabled)
            }
            .frame(maxHeight: 90)
        } label: {
            Label(
                "\(w.issues.count >= 200 ? "200+" : String(w.issues.count)) value(s) in the first rows will not convert",
                systemImage: "exclamationmark.triangle"
            )
            .font(.callout).foregroundStyle(theme.danger)
        }
    }
}

private struct MappingRow: View {
    let wizard: ImportWizardModel
    let index: Int
    let name: String
    let sample: String
    @Environment(\.theme) private var theme

    var body: some View {
        let target = index < wizard.mapping.targets.count ? wizard.mapping.targets[index] : nil
        let info = wizard.tableColumns.first { $0.name == target }
        let problems = wizard.issues(forSourceColumn: index)
        HStack {
            Text(name).lineLimit(1).truncationMode(.middle).frame(width: 190, alignment: .leading)
                .foregroundStyle(target == nil ? theme.textMuted : theme.textPrimary)
            Text(sample).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.tail)
                .foregroundStyle(theme.textMuted).frame(width: 150, alignment: .leading)
            HStack(spacing: 6) {
                ThemedPicker(
                    selection: Binding(
                        get: { target ?? "" },
                        set: { value in
                            var next = wizard.mapping
                            if index < next.targets.count { next.targets[index] = value.isEmpty ? nil : value }
                            // A table column takes one file column: move it here.
                            if !value.isEmpty {
                                for other in next.targets.indices where other != index && next.targets[other] == value {
                                    next.targets[other] = nil
                                }
                            }
                            wizard.mapping = next
                        }),
                    options: [("", "Skip")] + wizard.tableColumns.map { ($0.name, $0.name) }
                )
                .frame(width: 170)
                if let info {
                    Text(info.fullType ?? info.dataType).font(.caption).foregroundStyle(theme.textMuted).lineLimit(1)
                }
                Spacer(minLength: 0)
                if !problems.isEmpty {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.danger)
                        .help("\(problems.count) value(s) in the first rows will not convert, e.g. row \(problems[0].row): \(problems[0].message)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
        .padding(.horizontal, 10).padding(.vertical, 4)
    }
}

private struct NewColumnRow: View {
    @Binding var column: NewTableColumn
    let engine: DbEngine
    let sample: String
    let hasIssue: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        HStack {
            Toggle("", isOn: $column.include).labelsHidden().frame(width: 24)
            TextField("name", text: $column.name).textFieldStyle(.roundedBorder).frame(width: 190)
                .disabled(!column.include)
            TextField("type", text: $column.sqlType).textFieldStyle(.roundedBorder).frame(width: 140)
                .font(.system(size: 11, design: .monospaced)).disabled(!column.include)
            ThemedMenu {
                ForEach(ImportTypeMapper.choices(engine: engine), id: \.self) { type in
                    Button(type) { column.sqlType = type }
                }
            } label: {
                Image(systemName: "list.bullet")
            }
            .frame(width: 24).disabled(!column.include)
            Toggle("", isOn: Binding(get: { !column.nullable || column.isPrimaryKey }, set: { column.nullable = !$0 }))
                .labelsHidden().frame(width: 60, alignment: .leading).disabled(!column.include || column.isPrimaryKey)
            Toggle("", isOn: $column.isPrimaryKey).labelsHidden().frame(width: 40, alignment: .leading)
                .disabled(!column.include)
            HStack {
                Text(sample).font(.system(size: 11, design: .monospaced)).lineLimit(1).foregroundStyle(theme.textMuted)
                Spacer(minLength: 0)
                if hasIssue {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.danger)
                        .help("Some values in the first rows do not fit this type")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
        .opacity(column.include ? 1 : 0.5)
        .padding(.horizontal, 10).padding(.vertical, 3)
    }
}

// MARK: - Step 3: options

private struct OptionsStep: View {
    let wizard: ImportWizardModel
    @Environment(\.theme) private var theme

    var body: some View {
        @Bindable var w = wizard
        VStack(alignment: .leading, spacing: 14) {
            if w.format.isTabular {
                if w.targetKind == .existing { conflictSection(w) }
                errorSection(w)
                speedSection(w)
            } else {
                Toggle("Stop at the first statement that fails", isOn: $w.stopScriptOnError)
                Text("Statements run in order over this connection. They are not wrapped in a transaction, because a script may manage its own, so statements that ran before an error stay in effect.")
                    .font(.caption).foregroundStyle(theme.textMuted).fixedSize(horizontal: false, vertical: true)
            }
            if w.session.config.confirmWrites {
                Label("This connection is marked as production. You will be asked to confirm before anything is written.", systemImage: "lock")
                    .font(.caption).foregroundStyle(theme.textMuted)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func conflictSection(_ model: ImportWizardModel) -> some View {
        @Bindable var w = model
        GroupBox("When a row's key already exists") {
            VStack(alignment: .leading, spacing: 8) {
                ThemedPicker(selection: $w.mode, options: w.supportedModes.map { ($0, $0.label) }).frame(width: 300)
                if w.mode != .insert {
                    Text("Rows are matched on these columns:").font(.caption).foregroundStyle(theme.textMuted)
                    FlowRow(items: w.mappedColumnNames) { name in
                        Toggle(name, isOn: Binding(
                            get: { w.keyColumns.contains(name) },
                            set: { on in if on { w.keyColumns.insert(name) } else { w.keyColumns.remove(name) } }))
                            .toggleStyle(.checkbox)
                    }
                    Text("They need a primary key or unique index on the table, or the database refuses the statement.")
                        .font(.caption).foregroundStyle(theme.textMuted)
                }
                if w.engine == .mssql {
                    Text("SQL Server imports insert only: skipping or updating duplicates would need MERGE.")
                        .font(.caption).foregroundStyle(theme.textMuted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
    }

    @ViewBuilder
    private func errorSection(_ model: ImportWizardModel) -> some View {
        @Bindable var w = model
        GroupBox("If a row cannot be imported") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("", selection: $w.onError) {
                    Text("Stop at the first error").tag(ImportJob.ErrorPolicy.abort)
                    Text("Skip bad rows and report them").tag(ImportJob.ErrorPolicy.skipBadRows)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Toggle(
                    w.session.isInTransaction ? "Join your open transaction" : "Wrap in one transaction",
                    isOn: $w.useTransaction
                )
                .disabled(w.session.isInTransaction)
                Text(errorExplanation(w))
                    .font(.caption).foregroundStyle(theme.textMuted).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
    }

    private func errorExplanation(_ w: ImportWizardModel) -> String {
        let tx = w.session.isInTransaction
        switch (w.onError, w.useTransaction || tx) {
        case (.abort, true):
            return tx ? "The first error stops the import. Rows already loaded stay in your open transaction for you to commit or roll back."
                : "All or nothing: the first error rolls everything back."
        case (.abort, false):
            return "The first error stops the import. Rows loaded before it stay in the table."
        case (.skipBadRows, true):
            return "Bad rows are left out and listed afterwards; the rest are committed together."
        case (.skipBadRows, false):
            return "Bad rows are left out and listed afterwards. Each batch is saved as it goes, so cancelling keeps what was loaded."
        }
    }

    @ViewBuilder
    private func speedSection(_ model: ImportWizardModel) -> some View {
        @Bindable var w = model
        GroupBox("Batches") {
            HStack(spacing: 16) {
                LabeledContent("Rows per statement") {
                    ThemedPicker(
                        selection: $w.batchSize,
                        options: ImportWizardModel.batchSizes.map { ($0, $0.formatted()) }
                    )
                    .frame(width: 90)
                }
                LabeledContent("Stop after") {
                    HStack(spacing: 4) {
                        TextField("all", text: $w.rowLimitText).textFieldStyle(.roundedBorder).frame(width: 90)
                        Text("rows").foregroundStyle(theme.textMuted)
                    }
                }
                Spacer()
            }
            .padding(6)
        }
    }
}

/// Items laid out in rows that wrap.
private struct FlowRow<Item: Hashable, Content: View>: View {
    let items: [Item]
    @ViewBuilder let content: (Item) -> Content

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), alignment: .leading)], alignment: .leading, spacing: 4) {
            ForEach(items, id: \.self) { content($0) }
        }
    }
}

// MARK: - Running and result

private struct RunningStep: View {
    let wizard: ImportWizardModel
    @Environment(\.theme) private var theme

    var body: some View {
        let p = wizard.progress
        VStack(alignment: .leading, spacing: 14) {
            Spacer()
            Text(wizard.format.isTabular ? "Importing \(wizard.fileName)…" : "Running \(wizard.fileName)…").font(.headline)
            ProgressView(value: min(max(p.fraction, 0), 1))
            if wizard.format.isTabular {
                Text("\(p.rowsRead.formatted()) read · \(p.rowsWritten.formatted()) written\(p.rowsFailed > 0 ? " · \(p.rowsFailed.formatted()) skipped" : "")")
                    .monospacedDigit().foregroundStyle(theme.textMuted)
            } else {
                Text("\(p.rowsRead.formatted()) statement(s) run").monospacedDigit().foregroundStyle(theme.textMuted)
            }
            Text("Cancelling stops after the current batch\(wizard.useTransaction ? " and rolls back what was loaded" : "").")
                .font(.caption).foregroundStyle(theme.textMuted)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 60)
    }
}

private struct ResultStep: View {
    let wizard: ImportWizardModel
    @Binding var copied: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        if let result = wizard.result {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: icon(result)).font(.title2).foregroundStyle(result.isSuccess && result.failures.isEmpty ? theme.accent : theme.danger)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(result.headline).font(.headline)
                        Text(detail(result)).font(.callout).foregroundStyle(theme.textMuted)
                    }
                }
                if case .failed(let message) = result.outcome {
                    ErrorBox(text: message)
                }
                if !result.failures.isEmpty {
                    HStack {
                        Text("\(result.rowsFailed.formatted()) problem(s)").font(.callout.weight(.semibold))
                        Spacer()
                        Button(copied ? "Copied" : "Copy Report") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(wizard.reportText, forType: .string)
                            copied = true
                        }
                        .controlSize(.small)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(result.failures.enumerated()), id: \.offset) { _, failure in
                                Text(failure.line).font(.system(size: 11, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            if result.failuresNotListed > 0 {
                                Text("… and \(result.failuresNotListed.formatted()) more (not listed).")
                                    .font(.caption).foregroundStyle(theme.textMuted)
                            }
                        }
                        .textSelection(.enabled).padding(8)
                    }
                    .background(theme.bgOverlay, in: RoundedRectangle(cornerRadius: 6))
                } else {
                    HStack {
                        Spacer()
                        Button(copied ? "Copied" : "Copy Summary") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(wizard.reportText, forType: .string)
                            copied = true
                        }
                        .controlSize(.small)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func icon(_ result: ImportResult) -> String {
        switch result.outcome {
        case .completed: result.failures.isEmpty ? "checkmark.circle" : "exclamationmark.circle"
        case .cancelled: "stop.circle"
        case .failed: "xmark.octagon"
        }
    }

    private func detail(_ r: ImportResult) -> String {
        var parts: [String] = []
        if r.scriptBatches == 0 {
            parts.append("\(r.rowsRead.formatted()) row(s) read")
            if r.rowsWritten > 0 { parts.append("\(r.rowsWritten.formatted()) written") }
            if r.duplicatesSkipped > 0 { parts.append("\(r.duplicatesSkipped.formatted()) duplicate(s) skipped") }
        }
        if let table = r.createdTable { parts.append("created \(table)") }
        if r.stoppedAtLimit { parts.append("stopped at the row limit") }
        if r.droppedFields > 0 { parts.append("extra fields dropped in \(r.droppedFields.formatted()) record(s)") }
        parts.append(String(format: "%.1f s", r.elapsed))
        return parts.joined(separator: " · ")
    }
}

// MARK: - Shared pieces

private struct ErrorBox: View {
    let text: String
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView {
            Text(text).foregroundStyle(theme.danger).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 90)
    }
}

/// The first rows of a file, as a grid.
private struct PreviewGrid: View {
    let columns: [String]
    let rows: [[RowValue]]
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(columns.enumerated()), id: \.offset) { _, name in cell(name, header: true) }
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(0..<columns.count, id: \.self) { index in
                            let value = index < row.count ? row[index] : .null
                            cell(value == .null ? "NULL" : value.displayText, dim: value == .null)
                        }
                    }
                }
            }
            .font(.system(size: 11, design: .monospaced))
        }
        .frame(maxHeight: .infinity)
        .background(theme.bgOverlay.opacity(0.4))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.border))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func cell(_ text: String, header: Bool = false, dim: Bool = false) -> some View {
        Text(text.isEmpty ? " " : text)
            .fontWeight(header ? .semibold : .regular)
            .foregroundStyle(dim ? theme.textMuted : theme.textPrimary)
            .lineLimit(1).truncationMode(.tail)
            .frame(maxWidth: 170, alignment: .leading)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .border(theme.border.opacity(0.5), width: 0.5)
    }
}
