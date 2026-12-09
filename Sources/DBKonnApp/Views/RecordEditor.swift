import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// The side panel for one row: a loaded row or a new one.
///
/// Edits are staged as they are typed, exactly like editing in the grid,
/// and saved with everything else by Save Changes (⌘S).
struct RecordEditor: View {
    let tab: TableTab
    /// The display row shown; `nil` when nothing is selected.
    let rowIndex: Int?
    var onClose: () -> Void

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

    /// A new, unsaved row.
    private var isInsert: Bool { rowIndex.flatMap(tab.insertion(at:)) != nil }
    private var original: [RowValue]? {
        guard let rowIndex, rowIndex < tab.rows.count else { return nil }
        return tab.rows[rowIndex]
    }
    private var isDeleted: Bool { rowIndex.map(tab.isMarkedForDeletion) ?? false }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(isInsert ? "New Row" : rowIndex == nil ? "Row" : "Row \(rowIndex.map { $0 + 1 } ?? 0)")
                    .font(theme.uiFont(12, weight: .semibold))
                if isDeleted {
                    Text("Will be deleted").font(theme.uiFont(10)).foregroundStyle(theme.danger)
                }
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
        // A change made elsewhere (the grid, Revert, Discard) redraws the
        // fields; one this editor just staged does not.
        .onChange(of: tab.pendingVersion) { _, version in
            if version != draft.stagedVersion { reset() }
        }
        .onChange(of: draft.fields) { _, _ in stage() }
    }

    /// Fill the fields from the row as it stands: loaded values with any
    /// staged changes on top, or a new row's staged values and defaults.
    private func reset() {
        guard let rowIndex else { draft.fields = []; return }
        if let original {
            draft.fields = original.indices.map { column in
                Self.field(tab.stagedValue(row: rowIndex, column: column) ?? .value(original[column]))
            }
        } else if isInsert {
            draft.fields = tab.columns.indices.map { column in
                tab.stagedValue(row: rowIndex, column: column).map(Self.field)
                    ?? FieldDraft(text: "", isNull: false, useDefault: true)
            }
        } else {
            draft.fields = []
        }
    }

    private static func field(_ value: EditValue) -> FieldDraft {
        switch value {
        case .now: FieldDraft(text: "", isNull: false, isNow: true)
        case .value(let v): FieldDraft(text: v.isNull ? "" : v.displayText, isNull: v.isNull)
        }
    }

    /// Push the fields into the staged changes.
    private func stage() {
        guard let rowIndex, tab.isEditable, !isDeleted,
              draft.fields.count == tab.columns.count
        else { return }
        var changes: [Int: EditValue] = [:]
        for index in draft.fields.indices where !(isInsert && draft.fields[index].useDefault) {
            let value = editValue(index)
            if let original, index < original.count, value.matches(original[index]) { continue }
            changes[index] = value
        }
        // Filling the fields from the row lands here too, and stages nothing.
        guard changes != currentChanges(rowIndex) else { return }
        tab.stage(row: rowIndex, changes: changes)
        draft.stagedVersion = tab.pendingVersion
    }

    /// What is staged now, in the same shape ``stage()`` builds, so an
    /// unchanged form stages nothing.
    private func currentChanges(_ row: Int) -> [Int: EditValue] {
        var changes: [Int: EditValue] = [:]
        for column in tab.columns.indices {
            if let staged = tab.stagedValue(row: row, column: column) {
                changes[column] = staged
            } else if let original, column < original.count {
                changes[column] = .value(original[column])
            }
        }
        guard let original else { return changes }
        return changes.filter { column, value in column >= original.count || !value.matches(original[column]) }
    }

    // MARK: - Fields

    @ViewBuilder
    private func field(_ index: Int) -> some View {
        let column = tab.columns[index]
        let kind = ColumnTypeClass(column.dataType)
        let readOnly = !tab.isEditable || kind == .binary || isDeleted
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

    // MARK: - Actions

    private var actions: some View {
        HStack {
            Button(isInsert ? "Remove Row" : "Revert Row") {
                if let rowIndex { tab.revert([rowIndex]) }
            }
            .disabled(!rowHasChanges)
            Spacer()
            Text(rowHasChanges ? "Unsaved · ⌘S to save" : "Edits are staged until saved")
                .font(theme.uiFont(10))
                .foregroundStyle(rowHasChanges ? Color.orange : theme.textMuted)
        }
        .padding(8)
        .background(theme.bgSurface)
    }

    private var rowHasChanges: Bool {
        guard let rowIndex else { return false }
        return isInsert || isDeleted || tab.pending.edits[rowIndex] != nil
    }

    private func editValue(_ index: Int) -> EditValue {
        let field = draft.fields[index]
        if field.isNow { return .now }
        if field.isNull { return .value(.null) }
        return EditValue.parse(field.text, dataType: tab.columns[index].dataType)
    }

}

/// The record editor's pending edits.
@MainActor @Observable
final class RecordDraft {
    var fields: [RecordEditor.FieldDraft] = []
    /// The pending version this editor's own last stage produced.
    var stagedVersion = -1
}
