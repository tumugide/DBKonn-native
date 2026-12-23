import DBKonnCore
import DBKonnUIModel
import SwiftUI

struct MainView: View {
    @Environment(AppModel.self) private var model
    @Environment(UIState.self) private var ui
    @Environment(\.theme) private var theme
    @Environment(\.openSettings) private var openSettings
    @AppStorage("schemaSidebarWidth") private var sidebarWidth = 250.0

    private var actions: AppActions { AppActions(model: model, ui: ui, openSettings: { openSettings() }) }

    var body: some View {
        @Bindable var ui = ui
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if ui.showingConnectionRail {
                    ConnectionRail()
                    Rectangle().fill(theme.divider).frame(width: 1)
                }
                if let session = model.activeSession {
                    VStack(spacing: 0) {
                    if session.config.confirmWrites { ProductionBanner(name: session.config.name) }
                    HStack(spacing: 0) {
                        if ui.showingSidebar {
                            SchemaSidebar(session: session)
                                .frame(width: sidebarWidth)
                            SidebarDivider(width: $sidebarWidth)
                        }
                        WorkspaceView(session: session)
                            .frame(minWidth: 420, maxWidth: .infinity)
                    }
                    }
                    .id(session.id)
                } else {
                    WelcomeView()
                }
            }
            Rectangle().fill(theme.divider).frame(height: 1)
            StatusBar()
        }
        .windowBackdrop(theme)
        .foregroundStyle(theme.textPrimary)
        .font(theme.uiFont())
        .frame(minWidth: 900, minHeight: 560)
        .sheet(item: $ui.editingConnection) { config in
            ConnectionEditor(original: config)
        }
        .sheet(isPresented: $ui.showingHistory) { HistorySheet() }
        .sheet(isPresented: $ui.showingSchemaDiff) { SchemaDiffSheet() }
        .sheet(isPresented: $ui.showingERDiagram) {
            if let session = model.activeSession { ERDiagramSheet(session: session) }
        }
        .sheet(isPresented: $ui.showingQuickOpen, onDismiss: runChosenAction) {
            QuickOpenSheet(session: model.activeSession, actions: actions.quickActions)
        }
        .sheet(isPresented: $ui.showingCreateDatabase) { CreateDatabaseSheet() }
        .sheet(item: $ui.backupMode) { mode in
            if let session = model.activeSession { BackupSheet(mode: mode, session: session) }
        }
        .sheet(item: $ui.importing) { request in
            if let session = model.activeSession { ImportWizardSheet(request: request, session: session) }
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
        .alert(
            model.writePrompt?.title ?? "Confirm change",
            isPresented: Binding(
                get: { model.writePrompt != nil },
                set: { if !$0 { DispatchQueue.main.async { model.answerWritePrompt(false) } } }),
            presenting: model.writePrompt
        ) { prompt in
            Button(prompt.action, role: .destructive) { model.answerWritePrompt(true) }
            Button("Cancel", role: .cancel) { model.answerWritePrompt(false) }
        } message: { prompt in
            Text(prompt.message)
        }
        .alert(
            "Save your changes?",
            isPresented: Binding(
                get: { model.unsavedPrompt != nil },
                // Deferred: a button's own answer lands first, and this
                // cancel then finds nothing to answer.
                set: { if !$0 { DispatchQueue.main.async { model.answerUnsavedPrompt(.cancel) } } }),
            presenting: model.unsavedPrompt
        ) { _ in
            Button("Save") { model.answerUnsavedPrompt(.save) }
            Button("Discard", role: .destructive) { model.answerUnsavedPrompt(.discard) }
            Button("Cancel", role: .cancel) { model.answerUnsavedPrompt(.cancel) }
        } message: { prompt in
            Text("\(prompt.message) Save them before continuing, or discard them?")
        }
    }

    private func runChosenAction() {
        guard let action = ui.actionAfterQuickOpen else { return }
        ui.actionAfterQuickOpen = nil
        actions.perform(action)
    }
}

/// The line between the sidebar and the tabs, dragged to resize. Not an
/// `HSplitView`: AppKit draws that divider up through the title bar, across
/// the gap between glass panels.
private struct SidebarDivider: View {
    @Binding var width: Double
    @Environment(\.theme) private var theme
    @ViewState private var widthAtStart: Double?

    var body: some View {
        Rectangle().fill(theme.divider)
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .onHover { $0 ? NSCursor.resizeLeftRight.push() : NSCursor.pop() }
                    .gesture(
                        // Global: the divider moves with the drag.
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                let start = widthAtStart ?? width
                                widthAtStart = start
                                width = min(max(start + drag.translation.width, 190), 420)
                            }
                            .onEnded { _ in widthAtStart = nil })
            }
            .zIndex(1)
            .accessibilityHidden(true)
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
        .background(theme.chrome)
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
        .background(theme.chrome)
    }
}

/// A thin red strip on protected connections: you are on production.
struct ProductionBanner: View {
    let name: String
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.shield.fill")
            Text("PRODUCTION").fontWeight(.semibold)
            Text("· \(name) · changes ask first").foregroundStyle(.white.opacity(0.85))
        }
        .font(.system(size: 11))
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 3)
        .background(theme.danger, in: RoundedRectangle(cornerRadius: theme.usesGlass ? 8 : 0))
        .padding(.horizontal, theme.usesGlass ? 8 : 0)
        .padding(.bottom, theme.usesGlass ? 6 : 0)
        .accessibilityElement(children: .combine)
    }
}
