import DBKonnCore
import DBKonnUIModel
import SwiftUI

struct MainView: View {
    @Environment(AppModel.self) private var model
    @Environment(UIState.self) private var ui
    @Environment(\.theme) private var theme

    var body: some View {
        @Bindable var ui = ui
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if ui.showingConnectionRail {
                    ConnectionRail()
                    Rectangle().fill(theme.border).frame(width: 1)
                }
                if let session = model.activeSession {
                    HSplitView {
                        if ui.showingSidebar {
                            SchemaSidebar(session: session)
                                .frame(minWidth: 190, idealWidth: 250, maxWidth: 420)
                        }
                        WorkspaceView(session: session)
                            .frame(minWidth: 420)
                    }
                    .id(session.id)
                } else {
                    WelcomeView()
                }
            }
            Rectangle().fill(theme.border).frame(height: 1)
            StatusBar()
        }
        .background(theme.bgBase)
        .foregroundStyle(theme.textPrimary)
        .font(theme.uiFont())
        .frame(minWidth: 900, minHeight: 560)
        .sheet(item: $ui.editingConnection) { config in
            ConnectionEditor(original: config)
        }
        .sheet(isPresented: $ui.showingHistory) { HistorySheet() }
        .sheet(isPresented: $ui.showingCreateDatabase) { CreateDatabaseSheet() }
        .sheet(item: $ui.importingCSV) { request in
            if let session = model.activeSession { CSVImportSheet(request: request, session: session) }
        }
        .sheet(isPresented: Binding(get: { ui.ddl != nil }, set: { if !$0 { ui.ddl = nil } })) {
            if let ddl = ui.ddl { DDLSheet(title: ddl.title, text: ddl.text) }
        }
        .alert(
            "DBKonn",
            isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }),
            presenting: model.alert
        ) { _ in
            Button("OK") { model.alert = nil }
        } message: { Text($0) }
    }
}

/// Shown when no connection is open.
struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(UIState.self) private var ui
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 16) {
            Text("DBKonn").font(.system(size: 34, weight: .bold, design: .monospaced))
                .foregroundStyle(theme.accent)
            if let error = model.connectionsLoadError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(theme.danger)
                    .frame(maxWidth: 520)
                    .textSelection(.enabled)
            } else if model.connections.isEmpty {
                Text("No saved connections yet.").foregroundStyle(theme.textSecondary)
            } else {
                Text("Pick a connection on the left, or create a new one.").foregroundStyle(theme.textSecondary)
            }
            Button("New Connection…") { ui.editingConnection = ConnectionConfig(engine: .postgres) }
                .keyboardShortcut("n")
            if !model.connections.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.connections) { config in
                            Button {
                                Task { await model.connect(config) }
                            } label: {
                                HStack {
                                    Circle().fill(Color(hexString: config.color) ?? theme.textMuted)
                                        .frame(width: 8, height: 8)
                                    Text(config.name.isEmpty ? config.displayDescription : config.name)
                                    Spacer()
                                    Text(config.engine.uiName).foregroundStyle(theme.textMuted)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(theme.bgOverlay, in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(width: 360)
                }
                .frame(maxHeight: 280)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.bgSurface)
    }
}

/// The vertical strip of saved connections at the far left.
struct ConnectionRail: View {
    @Environment(AppModel.self) private var model
    @Environment(UIState.self) private var ui
    @Environment(\.theme) private var theme
    @ViewState private var confirmingDelete: ConnectionConfig?
    /// Which avatar is showing its detail popover. SwiftUI `.help` tooltips are
    /// unreliable on plain rail buttons, so hover opens a real details card.
    @ViewState private var previewingID: String?

    var body: some View {
        VStack(spacing: 8) {
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(model.connections) { config in
                        railButton(config)
                    }
                }
                .padding(.vertical, 10)
            }
            Spacer(minLength: 0)
            Button {
                ui.editingConnection = ConnectionConfig(engine: .postgres)
            } label: {
                Image(systemName: "plus").frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .help("New connection (⌘N)")
            .padding(.bottom, 10)
        }
        .frame(width: 56)
        .background(theme.bgSurface)
        .confirmationDialog(
            "Delete \(confirmingDelete?.name ?? "")?",
            isPresented: Binding(get: { confirmingDelete != nil }, set: { if !$0 { confirmingDelete = nil } }),
            presenting: confirmingDelete
        ) { config in
            Button("Delete", role: .destructive) { Task { await model.delete(config) } }
        } message: { _ in
            Text("The saved connection and its Keychain secrets are removed. The database itself is not touched.")
        }
    }

    private func railButton(_ config: ConnectionConfig) -> some View {
        let session = model.sessions.first { $0.config.id == config.id }
        let isActive = session != nil && session?.id == model.activeSessionID
        let color = Color(hexString: config.color) ?? theme.textMuted
        let displayName = config.name.isEmpty ? config.displayDescription : config.name
        return Button {
            previewingID = nil
            Task { await model.connect(config) }
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(isActive ? color.opacity(0.35) : theme.bgOverlay)
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(session != nil ? color : theme.border, lineWidth: session != nil ? 2 : 1)
                if model.connecting.contains(config.id) {
                    ProgressView().controlSize(.small)
                } else {
                    Text(initials(config)).font(.system(size: 12, weight: .bold, design: .monospaced))
                }
            }
            .frame(width: 38, height: 38)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(displayName)
        .accessibilityHint("\(config.engine.uiName). \(config.displayDescription)")
        .onHover { hovering in
            if hovering {
                previewingID = config.id
            } else if previewingID == config.id {
                // Brief delay so moving between avatars does not flash, and so
                // the popover can appear before hover ends from its own open.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(80))
                    if previewingID == config.id { previewingID = nil }
                }
            }
        }
        .popover(
            isPresented: Binding(
                get: { previewingID == config.id },
                set: { if !$0, previewingID == config.id { previewingID = nil } }),
            attachmentAnchor: .rect(.bounds),
            arrowEdge: .leading
        ) {
            ConnectionRailDetail(
                config: config,
                status: model.connecting.contains(config.id)
                    ? .connecting
                    : session == nil ? .disconnected : (isActive ? .active : .connected))
        }
        .contextMenu {
            Text(displayName)
            Text("\(config.engine.uiName) · \(config.displayDescription)")
            Divider()
            Button(session == nil ? "Connect" : "Focus") { Task { await model.connect(config) } }
            if let session {
                Button("Disconnect") { Task { await model.disconnect(session) } }
            }
            Divider()
            Button("Edit…") { ui.editingConnection = config }
            Button("Duplicate…") {
                var copy = config
                copy.id = ""
                copy.name += " copy"
                ui.editingConnection = copy
            }
            Divider()
            Button("Delete…", role: .destructive) { confirmingDelete = config }
        }
    }

    private func initials(_ config: ConnectionConfig) -> String {
        let name = config.name.isEmpty ? config.engine.uiName : config.name
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let letters = words.count > 1 ? words.prefix(2).compactMap(\.first) : Array(name.prefix(2))
        return String(letters).uppercased()
    }
}

/// Hover card for a connection rail avatar: name, engine, endpoint, and status.
private struct ConnectionRailDetail: View {
    enum Status {
        case disconnected, connecting, connected, active

        var label: String {
            switch self {
            case .disconnected: "Not connected"
            case .connecting: "Connecting…"
            case .connected: "Connected"
            case .active: "Active"
            }
        }
    }

    let config: ConnectionConfig
    let status: Status
    @Environment(\.theme) private var theme

    private var displayName: String {
        config.name.isEmpty ? config.displayDescription : config.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color(hexString: config.color) ?? theme.textMuted)
                    .frame(width: 8, height: 8)
                Text(displayName)
                    .font(theme.uiFont(13, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(2)
            }
            detailRow("Engine", config.engine.uiName)
            detailRow(config.engine == .sqlite ? "Path" : "Host", config.displayDescription)
            if let username = config.username, !username.isEmpty {
                detailRow("User", username)
            }
            if let ssh = config.ssh {
                detailRow("SSH", "\(ssh.username)@\(ssh.host):\(ssh.port)")
            }
            Text(status.label)
                .font(theme.uiFont(11, weight: .medium))
                .foregroundStyle(status == .disconnected ? theme.textMuted : theme.accent)
        }
        .padding(12)
        .frame(width: 260, alignment: .leading)
        .background(theme.bgSurface)
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(theme.uiFont(10))
                .foregroundStyle(theme.textMuted)
            Text(value)
                .font(theme.uiFont(12))
                .foregroundStyle(theme.textSecondary)
                .textSelection(.enabled)
                .lineLimit(3)
        }
    }
}

/// Status, connection summary, and transaction controls along the bottom.
struct StatusBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 12) {
            Text(model.status).lineLimit(1).foregroundStyle(theme.textSecondary)
            Spacer()
            if let session = model.activeSession {
                if session.isInTransaction {
                    Label("Transaction open", systemImage: "circle.fill")
                        .foregroundStyle(theme.danger)
                    Button("Commit") { Task { await session.commit() } }
                    Button("Rollback") { Task { await session.rollback() } }
                } else {
                    Button("Begin") { Task { await session.beginTransaction() } }
                        .help("Begin a transaction on this connection")
                }
                Text("\(session.engine.uiName) · \(session.config.displayDescription)")
                    .foregroundStyle(theme.textMuted)
                    .lineLimit(1)
            }
            ThemedMenu {
                ForEach(Theme.all) { theme in
                    Button(theme.label) { model.themeID = theme.id }
                }
            } label: {
                Text(Theme.named(model.themeID).label)
            }
        }
        .buttonStyle(.borderless)
        .tint(theme.accent)
        .font(theme.uiFont(11))
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(theme.bgSurface)
    }
}
