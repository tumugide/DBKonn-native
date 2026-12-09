import AppKit
import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// Compare two schemas and get the SQL that would make one match the other.
struct SchemaDiffSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    private struct Side: Equatable {
        var session: ConnectionSession.ID?
        var schema = ""
    }

    @ViewState private var source = Side()
    @ViewState private var target = Side()
    @ViewState private var diff: SchemaDiff?
    @ViewState private var includeDrops = false
    @ViewState private var progress: String?
    @ViewState private var error: String?
    @ViewState private var work: Task<Void, Never>?

    private var script: String? { diff.flatMap { SchemaMigration.script($0, includeDrops: includeDrops) } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: 10) {
                picker("Source (the structure you want)", $source)
                Button { (source, target) = (target, source); diff = nil } label: {
                    Image(systemName: "arrow.left.arrow.right")
                }
                .help("Swap direction")
                .accessibilityLabel("Swap source and target")
                picker("Target (the one to change)", $target)
                Spacer()
                if progress != nil {
                    Button("Stop") { work?.cancel() }
                } else {
                    Button("Compare", action: compare)
                        .keyboardShortcut(.defaultAction)
                        .disabled(source.session == nil || target.session == nil || source == target)
                }
            }
            .padding(12)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if let progress { ProgressView().controlSize(.small); Text(progress).foregroundStyle(theme.textMuted) }
                if let diff, progress == nil {
                    Text(diff.isEmpty ? "Identical" : "\(diff.items.count) object\(diff.items.count == 1 ? "" : "s") differ")
                        .foregroundStyle(theme.textMuted)
                }
                Spacer()
                if script != nil, diff?.isEmpty == false {
                    Toggle("Include drops", isOn: $includeDrops)
                        .help("Dropping tables and columns deletes their data. Off: those lines are commented out.")
                    Button("Copy SQL") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(script ?? "", forType: .string)
                    }
                    Button("Open in Query Editor", action: openScript)
                        .help("Opens the script on the target connection. Nothing runs until you run it.")
                }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 900, height: 600)
        .onAppear(perform: setDefaults)
        .onDisappear { work?.cancel() }
    }

    // MARK: - Pieces

    private func picker(_ title: String, _ side: Binding<Side>) -> some View {
        let session = model.sessions.first { $0.id == side.wrappedValue.session }
        return VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(theme.textMuted)
            HStack(spacing: 6) {
                Picker("Connection", selection: Binding(
                    get: { side.wrappedValue.session },
                    set: { id in
                        let session = model.sessions.first { $0.id == id }
                        side.wrappedValue = Side(session: id, schema: session.map(defaultSchema) ?? "")
                        diff = nil
                    })) {
                    ForEach(model.sessions) { Text(name($0)).tag(Optional($0.id)) }
                }
                .labelsHidden()
                .frame(width: 180)
                if let session, session.engine.supportsSchemas {
                    Picker("Schema", selection: Binding(
                        get: { side.wrappedValue.schema },
                        set: { side.wrappedValue.schema = $0; diff = nil })) {
                        ForEach(session.schemas, id: \.name) { Text($0.name).tag($0.name) }
                    }
                    .labelsHidden()
                    .frame(width: 130)
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let error {
            Text(error).foregroundStyle(theme.danger).textSelection(.enabled).padding()
        } else if let diff {
            if diff.isEmpty {
                Label("Both have the same structure.", systemImage: "checkmark.circle").foregroundStyle(theme.textSecondary)
            } else {
                HSplitView {
                    List(diff.items) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                badge(item.kind)
                                Text(item.table).fontWeight(.semibold)
                            }
                            ForEach(item.details, id: \.self) {
                                Text($0).font(.system(size: 11, design: .monospaced)).foregroundStyle(theme.textMuted)
                            }
                        }
                        .textSelection(.enabled)
                    }
                    .frame(minWidth: 320)
                    ScrollView([.vertical, .horizontal]) {
                        Text(script ?? "The two sides use different database engines, so no script is written.")
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .frame(minWidth: 340)
                }
            }
        } else {
            Text(model.sessions.count < 2
                ? "Pick two schemas. To compare two databases, open a second connection first."
                : "Pick what to compare, then press Compare.")
                .foregroundStyle(theme.textMuted)
        }
    }

    private func badge(_ kind: SchemaDiff.Kind) -> some View {
        let (text, color): (String, Color) = switch kind {
        case .added: ("MISSING IN TARGET", .green)
        case .removed: ("ONLY IN TARGET", theme.danger)
        case .changed: ("DIFFERENT", .orange)
        }
        return Text(text)
            .font(.system(size: 9, weight: .bold))
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(color.opacity(0.2), in: Capsule())
            .foregroundStyle(color)
    }

    // MARK: - Actions

    private func name(_ session: ConnectionSession) -> String {
        let base = session.config.name.isEmpty ? session.config.displayDescription : session.config.name
        return session.currentDatabase.map { session.engine == .sqlite ? base : "\(base) · \($0)" } ?? base
    }

    private func defaultSchema(_ session: ConnectionSession) -> String {
        guard session.engine.supportsSchemas else { return "" }
        let fallback = session.engine == .mssql ? "dbo" : "public"
        return session.selectedSchema
            ?? (session.schemas.contains { $0.name == fallback } ? fallback : session.schemas.first?.name ?? fallback)
    }

    private func setDefaults() {
        guard let active = model.activeSession else { return }
        let other = model.sessions.first { $0.id != active.id && $0.engine == active.engine } ?? active
        source = Side(session: active.id, schema: defaultSchema(active))
        target = Side(session: other.id, schema: defaultSchema(other))
    }

    private func compare() {
        guard let a = model.sessions.first(where: { $0.id == source.session }),
              let b = model.sessions.first(where: { $0.id == target.session })
        else { return }
        let (from, to) = (source, target)
        let (aConnection, bConnection) = (a.connection, b.connection)
        let (aEngine, bEngine) = (a.engine, b.engine)
        let (aSchema, bSchema) = (
            a.engine.supportsSchemas ? from.schema : a.schemaArgument,
            b.engine.supportsSchemas ? to.schema : b.schemaArgument)
        error = nil
        diff = nil
        progress = "Reading source…"
        work = Task {
            do {
                let left = try await SchemaSnapshot.load(from: aConnection, engine: aEngine, schema: aSchema) {
                    progress = "Reading source: table \($0 + 1) of \($1)"
                }
                let right = try await SchemaSnapshot.load(from: bConnection, engine: bEngine, schema: bSchema) {
                    progress = "Reading target: table \($0 + 1) of \($1)"
                }
                diff = SchemaDiff(source: left, target: right)
            } catch is CancellationError {
            } catch {
                self.error = error.userMessage
            }
            progress = nil
        }
    }

    private func openScript() {
        guard let script, let session = model.sessions.first(where: { $0.id == target.session }) else { return }
        model.activeSessionID = session.id
        session.newQueryTab(sql: script, title: "Schema changes")
        dismiss()
    }
}
