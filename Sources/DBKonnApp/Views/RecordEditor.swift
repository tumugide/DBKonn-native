import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// The side panel for editing one row, or composing a new one.
struct RecordEditor: View {
    let tab: TableTab
    /// The row being edited; `nil` composes a new row.
    let rowIndex: Int?
    var onClose: () -> Void
    var onInserted: () -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    /// The pending edits. Owned by the parent: this view deliberately holds
    /// no `@State`, because in this SDK `@State` here resolves to the SwiftUI
    /// *macro*, whose plugin the Command Line Tools do not ship.
    @Bindable var draft: RecordDraft

    /// One field's pending state.
    struct FieldDraft: Equatable {
        var text: String
        var isNull: Bool
        var isNow = false
        /// Insert mode: leave the column out so it takes its default.
        var useDefault = false
    }

    private var isInsert: Bool { rowIndex == nil }
    private var original: [RowValue]? {
        guard let rowIndex, rowIndex < tab.rows.count else { return nil }
        return tab.rows[rowIndex]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(isInsert ? "New Row" : "Row \(rowIndex.map { $0 + 1 } ?? 0)")
                    .font(theme.uiFont(12, weight: .semibold))
                Spacer()
                Button { onClose() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
            }
            .padding(8)
            .background(theme.bgSurface)
            Rectangle().fill(theme.border).frame(height: 1)

            if !isInsert && original == nil {
                Text("Select a row to see its values.")
                    .foregroundStyle(theme.textMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if draft.fields.count == tab.columns.count {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(tab.columns.indices, id: \.self) { index in
                            field(index)
                        }
                    }
                    .padding(10)
                }
                Rectangle().fill(theme.border).frame(height: 1)
                actions
            }
        }
        .background(theme.bgBase)
        .onAppear(perform: reset)
        .onChange(of: rowIndex) { _, _ in reset() }
        .onChange(of: tab.rowsVersion) { _, _ in reset() }
    }

    private func reset() {
        if let original {
            draft.fields = original.map { FieldDraft(text: $0.isNull ? "" : $0.displayText, isNull: $0.isNull) }
        } else {
            draft.fields = tab.columns.map { _ in FieldDraft(text: "", isNull: false, useDefault: true) }
        }
    }

    // MARK: - Fields

    @ViewBuilder
    private func field(_ index: Int) -> some View {
        let column = tab.columns[index]
        let kind = ColumnTypeClass(column.dataType)
        let readOnly = !tab.isEditable || kind == .binary
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                if column.isPrimaryKey { Image(systemName: "key.fill").font(.system(size: 9)).foregroundStyle(theme.accent) }
                Text(column.name).font(theme.uiFont(11, weight: .semibold))
                Text(column.dataType).font(theme.uiFont(10)).foregroundStyle(theme.textMuted).lineLimit(1)
                Spacer()
                if isInsert {
                    Toggle("Default", isOn: $draft.fields[index].useDefault)
                        .toggleStyle(.checkbox).font(theme.uiFont(10))
                }
                if column.nullable && !readOnly && !draft.fields[index].useDefault {
                    Toggle("NULL", isOn: $draft.fields[index].isNull)
                        .toggleStyle(.checkbox).font(theme.uiFont(10))
                }
            }
            if draft.fields[index].useDefault {
                Text(column.defaultValue.map { "Default: \($0)" } ?? "Default")
                    .font(theme.uiFont(11)).foregroundStyle(theme.textMuted)
            } else if draft.fields[index].isNull {
                Text("NULL").italic().foregroundStyle(theme.textMuted)
            } else if draft.fields[index].isNow {
                HStack {
                    Text(EditValue.nowExpression(tab.engine)).foregroundStyle(theme.accent)
                    Button("Clear") { draft.fields[index].isNow = false }.buttonStyle(.borderless)
                }
            } else {
                editor(index, column: column, kind: kind, readOnly: readOnly)
            }
        }
    }

    @ViewBuilder
    private func editor(_ index: Int, column: ColumnInfo, kind: ColumnTypeClass, readOnly: Bool) -> some View {
        let text = $draft.fields[index].text
        if readOnly {
            Text(kind == .binary ? (original.map { DataGrid.cellText($0[index]) } ?? "") : text.wrappedValue)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .foregroundStyle(theme.textSecondary)
        } else if let values = column.enumValues, !values.isEmpty {
            Picker("", selection: text) {
                ForEach(values, id: \.self) { Text($0).tag($0) }
                if !values.contains(text.wrappedValue) { Text(text.wrappedValue).tag(text.wrappedValue) }
            }
            .labelsHidden()
        } else if kind == .boolean {
            Picker("", selection: text) {
                Text("false").tag("false")
                Text("true").tag("true")
                if text.wrappedValue != "true" && text.wrappedValue != "false" {
                    Text(text.wrappedValue.isEmpty ? "—" : text.wrappedValue).tag(text.wrappedValue)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        } else if kind == .json || text.wrappedValue.contains("\n") || text.wrappedValue.count > 80 {
            TextEditor(text: text)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 70, maxHeight: 200)
                .scrollContentBackground(.hidden)
                .background(theme.bgSurface, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(theme.border))
        } else {
            HStack {
                TextField("", text: text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                if kind == .dateTime || kind == .date || kind == .time {
                    Button("Now") { draft.fields[index].isNow = true }
                        .buttonStyle(.borderless)
                        .help("Set to the database's current time")
                }
            }
        }
    }

    // MARK: - Saving

    private var actions: some View {
        HStack {
            Button("Revert", action: reset).disabled(!hasChanges)
            Spacer()
            if draft.saving { ProgressView().controlSize(.small) }
            Button(isInsert ? "Insert" : "Save") { save() }
                .keyboardShortcut("s")
                .disabled(!tab.isEditable || draft.saving || (!isInsert && !hasChanges))
        }
        .padding(8)
        .background(theme.bgSurface)
    }

    private var hasChanges: Bool {
        guard let original, draft.fields.count == original.count else { return isInsert }
        return draft.fields.indices.contains { changed($0, original[$0]) }
    }

    private func changed(_ index: Int, _ value: RowValue) -> Bool {
        let field = draft.fields[index]
        if field.isNow { return true }
        if field.isNull != value.isNull { return true }
        return !field.isNull && field.text != value.displayText
    }

    private func editValue(_ index: Int) -> EditValue {
        let field = draft.fields[index]
        if field.isNow { return .now }
        if field.isNull { return .value(.null) }
        let kind = ColumnTypeClass(tab.columns[index].dataType)
        switch kind {
        case .boolean:
            let lower = field.text.lowercased()
            if ["true", "t", "1", "yes"].contains(lower) { return .value(.bool(true)) }
            if ["false", "f", "0", "no"].contains(lower) { return .value(.bool(false)) }
        case .numeric:
            if let integer = Int64(field.text) { return .value(.integer(integer)) }
            if let double = Double(field.text) { return .value(.float(double)) }
        default:
            break
        }
        return .value(.text(field.text))
    }

    private func save() {
        draft.saving = true
        Task {
            defer { draft.saving = false }
            do {
                if isInsert {
                    var values: [Int: EditValue] = [:]
                    for index in draft.fields.indices where !draft.fields[index].useDefault {
                        values[index] = editValue(index)
                    }
                    try await tab.insert(values: values)
                    onInserted()
                } else if let rowIndex, let original {
                    var changes: [Int: EditValue] = [:]
                    for index in draft.fields.indices where changed(index, original[index]) {
                        changes[index] = editValue(index)
                    }
                    try await tab.update(row: rowIndex, changes: changes)
                }
            } catch {
                model.alert = error.userMessage
            }
        }
    }
}

/// The record editor's pending edits.
@MainActor @Observable
final class RecordDraft {
    var fields: [RecordEditor.FieldDraft] = []
    var saving = false
}
