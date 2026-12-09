import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// Saved connections at the far left, in two sizes.
///
/// **Compact** is a strip of colored avatars, for when the tables need the
/// room. **Expanded** is a readable list: name, engine and host, live status,
/// a search field, and the open connections grouped above the saved ones —
/// what TablePlus shows on its welcome screen, kept beside the work.
///
/// Each avatar stays in the same place in both sizes, so the eye never has
/// to find a connection again after toggling (⌃⌘L, or the button at the
/// bottom). The width change is a critically damped spring: it settles
/// without overshoot, and becomes an instant switch under Reduce Motion.
struct ConnectionRail: View {
    @Environment(AppModel.self) private var model
    @Environment(UIState.self) private var ui
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var confirmingDelete: ConnectionConfig?
    /// Which avatar is showing its detail popover (compact mode only).
    @ViewState private var previewingID: String?
    @ViewState private var hoveredID: String?
    @ViewState private var search = ""
    @ViewState private var collapsedGroups = Set(UserDefaults.standard.stringArray(forKey: ConnectionRail.collapsedKey) ?? [])
    @ViewState private var newGroupFor: ConnectionConfig?
    @ViewState private var newGroupName = ""
    /// The group header a connection is being dragged over.
    @ViewState private var dropTargetID: String?
    @FocusState private var searchFocused: Bool

    static let collapsedKey = "connectionRail.collapsedGroups"
    static let compactWidth: CGFloat = 56
    static let expandedWidth: CGFloat = 248

    private var expanded: Bool { ui.connectionRailExpanded }

    var body: some View {
        VStack(spacing: 0) {
            if expanded { searchField }
            ScrollView {
                // Not lazy: there are only a handful of rows, and a lazy stack
                // can keep a row's old highlight when it moves to "Open".
                VStack(alignment: .leading, spacing: expanded ? 2 : 8) {
                    if expanded {
                        section("Open", open)
                        // Built from every match, open or not, so a group whose
                        // connections are all open keeps its header.
                        ForEach(ConnectionGrouping.sections(filtered)) { group in
                            groupSection(group)
                        }
                        if open.isEmpty && saved.isEmpty { emptySearch }
                    } else {
                        ForEach(ConnectionGrouping.flattened(model.connections)) { avatarButton($0) }
                    }
                }
                .padding(.vertical, 10)
                .padding(.horizontal, expanded ? 8 : 0)
                .frame(maxWidth: .infinity, alignment: expanded ? .leading : .center)
            }
            footer
        }
        .frame(width: expanded ? Self.expandedWidth : Self.compactWidth)
        .background(theme.bgSurface)
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 1), value: expanded)
        .onChange(of: expanded) { _, isExpanded in
            previewingID = nil
            if !isExpanded { search = "" }
        }
        .onChange(of: model.activeSessionID) {
            // Rows move when a connection opens or closes, and a row that
            // moves out from under the pointer never gets its hover-out.
            hoveredID = nil
            previewingID = nil
        }
        .onChange(of: model.sessions.count) { hoveredID = nil }
        .alert("New Group", isPresented: Binding(get: { newGroupFor != nil }, set: { if !$0 { newGroupFor = nil } })) {
            TextField("Group name", text: $newGroupName)
            Button("Move") {
                if let config = newGroupFor { move(config, to: newGroupName) }
                newGroupFor = nil
            }
            Button("Cancel", role: .cancel) { newGroupFor = nil }
        } message: {
            Text("The connection moves into this group.")
        }
        .confirmationDialog(
            "Delete \(confirmingDelete.map(displayName) ?? "")?",
            isPresented: Binding(get: { confirmingDelete != nil }, set: { if !$0 { confirmingDelete = nil } }),
            presenting: confirmingDelete
        ) { config in
            Button("Delete", role: .destructive) { Task { await model.delete(config) } }
        } message: { _ in
            Text("The saved connection and its Keychain secrets are removed. The database itself is not touched.")
        }
    }

    // MARK: - Data

    private func session(for config: ConnectionConfig) -> ConnectionSession? {
        model.sessions.first { $0.config.id == config.id }
    }

    private var filtered: [ConnectionConfig] {
        let terms = search.lowercased().split(separator: " ")
        guard !terms.isEmpty else { return model.connections }
        return model.connections.filter { config in
            let haystack = [config.name, config.engine.uiName, config.displayDescription, config.username ?? "",
                            config.ssh?.host ?? ""].joined(separator: " ").lowercased()
            return terms.allSatisfy { haystack.contains($0) }
        }
    }

    private var open: [ConnectionConfig] { filtered.filter { session(for: $0) != nil } }
    private var saved: [ConnectionConfig] { filtered.filter { session(for: $0) == nil } }

    private func displayName(_ config: ConnectionConfig) -> String {
        config.name.isEmpty ? config.displayDescription : config.name
    }

    private func status(_ config: ConnectionConfig) -> ConnectionRailDetail.Status {
        if model.connecting.contains(config.id) { return .connecting }
        guard let session = session(for: config) else { return .disconnected }
        return session.id == model.activeSessionID ? .active : .connected
    }

    // MARK: - Expanded

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(theme.textMuted)
            TextField("Search connections", text: $search)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit {
                    // Return opens the first match: type a few letters, hit
                    // Return, and you are in.
                    if let first = open.first ?? ConnectionGrouping.flattened(saved).first { connect(first) }
                }
                .onExitCommand { search = ""; searchFocused = false }
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(theme.textMuted)
                    .accessibilityLabel("Clear search")
            }
        }
        .font(theme.uiFont(12))
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(theme.bgOverlay, in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 8)
        .padding(.top, 10)
    }

    @ViewBuilder
    private func section(_ title: String, _ configs: [ConnectionConfig]) -> some View {
        if !configs.isEmpty {
            Text(title.uppercased())
                .font(theme.uiFont(10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(theme.textMuted)
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 2)
                .accessibilityAddTraits(.isHeader)
            ForEach(configs) { row($0) }
        }
    }

    /// A collapsible group. Open connections live in the "Open" section, but a
    /// group whose connections are all open still shows its header, so the
    /// group never vanishes (and still takes drops). Ungrouped connections
    /// show under a plain "Saved" header when groups exist, and with no header
    /// otherwise. Searching expands everything so matches are never hidden.
    /// Dropping a connection on a header moves it into that group.
    @ViewBuilder
    private func groupSection(_ group: ConnectionGrouping.Section) -> some View {
        let rest = group.connections.filter { session(for: $0) == nil }
        if let name = group.name {
            let collapsed = collapsedGroups.contains(group.id) && search.isEmpty
            let openCount = group.connections.count - rest.count
            Button { toggleGroup(group.id) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                        .frame(width: 10)
                    Text(name.uppercased())
                        .font(theme.uiFont(10, weight: .semibold))
                        .tracking(0.6)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(rest.isEmpty ? "all open" : openCount > 0 ? "\(rest.count) + \(openCount) open" : "\(rest.count)")
                        .font(theme.uiFont(10))
                }
                .foregroundStyle(theme.textMuted)
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 2)
                .background(dropTargetID == group.id ? theme.bgHover : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .dropDestination(for: String.self) { payloads, _ in
                dropConnections(payloads, into: name)
            } isTargeted: { dropTargetID = $0 ? group.id : (dropTargetID == group.id ? nil : dropTargetID) }
            .accessibilityLabel("\(name), \(group.connections.count) connections")
            .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
            .accessibilityAddTraits(.isHeader)
            if !collapsed {
                ForEach(rest) { row($0) }
            }
        } else if !rest.isEmpty {
            let hasGroups = !ConnectionGrouping.groupNames(model.connections).isEmpty
            if hasGroups {
                section("Saved", rest)
            } else {
                ForEach(rest) { row($0) }
            }
        }
    }

    /// Moves each dragged connection into `group`; `nil` ungroups.
    private func dropConnections(_ payloads: [String], into group: String?) -> Bool {
        var moved = false
        for payload in payloads {
            guard let id = ConnectionGrouping.connectionID(fromDragPayload: payload),
                  let config = model.connections.first(where: { $0.id == id })
            else { continue }
            move(config, to: group)
            moved = true
        }
        return moved
    }

    private func toggleGroup(_ id: String) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
            if collapsedGroups.contains(id) { collapsedGroups.remove(id) } else { collapsedGroups.insert(id) }
        }
        UserDefaults.standard.set(Array(collapsedGroups).sorted(), forKey: Self.collapsedKey)
    }

    private func move(_ config: ConnectionConfig, to group: String?) {
        guard let updated = ConnectionGrouping.moving(config, to: group) else { return }
        Task { try? await model.save(updated, password: nil, sshPassword: nil, sshKeyPassphrase: nil) }
    }

    private var emptySearch: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.connections.isEmpty ? "No saved connections yet." : "No connections match “\(search)”.")
                .foregroundStyle(theme.textSecondary)
            Button("New Connection…") { ui.editingConnection = ConnectionConfig(engine: .postgres) }
                .buttonStyle(.borderless)
                .tint(theme.accent)
        }
        .font(theme.uiFont(12))
        .padding(8)
    }

    private func row(_ config: ConnectionConfig) -> some View {
        let state = status(config)
        let color = Color(hexString: config.color) ?? theme.textMuted
        let isActive = state == .active
        let isHovered = hoveredID == config.id
        return Button { connect(config) } label: {
            HStack(spacing: 10) {
                avatar(config, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(displayName(config))
                        .font(theme.uiFont(12, weight: isActive ? .semibold : .medium))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(subtitle(config))
                        .font(theme.uiFont(10.5))
                        .foregroundStyle(theme.textMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 4)
                // Hovering an open row swaps the status dot for the close
                // button drawn on top, so nothing shifts.
                statusIndicator(state)
                    .frame(width: 18)
                    .opacity(isHovered && session(for: config) != nil ? 0 : 1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isActive ? color.opacity(0.22) : isHovered ? theme.bgHover : .clear))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(isActive ? theme.accent : .clear, lineWidth: 1.5))
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(PressableRowStyle())
        // An overlay, not a child: a button inside a button never gets the click.
        .overlay(alignment: .trailing) {
            if isHovered, let session = session(for: config) {
                closeButton(session, name: displayName(config))
                    .padding(.trailing, 8)
            }
        }
        .draggable(ConnectionGrouping.dragPayload(for: config))
        .onHover { hoveredID = $0 ? config.id : (hoveredID == config.id ? nil : hoveredID) }
        .help("\(config.engine.uiName) · \(config.displayDescription)\(config.ssh.map { " via SSH \($0.host)" } ?? "")")
        .accessibilityLabel(displayName(config))
        .accessibilityValue("\(config.engine.uiName), \(state.label)")
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .contextMenu { contextMenu(config) }
    }

    private func closeButton(_ session: ConnectionSession, name: String) -> some View {
        Button { Task { await model.disconnect(session) } } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 15))
                .symbolRenderingMode(.palette)
                .foregroundStyle(theme.textPrimary, theme.bgOverlay)
                .frame(width: 18, height: 18)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Close connection (⇧⌘W)")
        .accessibilityLabel("Close connection to \(name)")
    }

    private func subtitle(_ config: ConnectionConfig) -> String {
        // Short engine names leave room for the host, which is what tells
        // two connections apart; the full line is in the tooltip.
        let engine = switch config.engine {
        case .postgres: "Postgres"
        case .mysql: "MySQL"
        case .mssql: "MSSQL"
        case .sqlite: "SQLite"
        }
        var parts = [engine, config.displayDescription]
        if config.ssh != nil { parts.append("SSH") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func statusIndicator(_ state: ConnectionRailDetail.Status) -> some View {
        switch state {
        case .connecting:
            ProgressView().controlSize(.mini)
        case .connected, .active:
            Circle().fill(Color.green.opacity(0.85)).frame(width: 7, height: 7)
                .accessibilityHidden(true)
        case .disconnected:
            EmptyView()
        }
    }

    // MARK: - Compact

    private func avatarButton(_ config: ConnectionConfig) -> some View {
        let state = status(config)
        return Button { connect(config) } label: {
            avatar(config, size: 38)
        }
        .buttonStyle(PressableRowStyle())
        .overlay(alignment: .topTrailing) {
            if previewingID == config.id, let session = session(for: config) {
                closeButton(session, name: displayName(config))
                    .offset(x: 5, y: -5)
            }
        }
        .accessibilityLabel(displayName(config))
        .accessibilityHint("\(config.engine.uiName). \(config.displayDescription)")
        .onHover { hovering in
            if hovering {
                previewingID = config.id
            } else if previewingID == config.id {
                // A beat before closing, so sliding between avatars does not
                // flash the card closed and open again.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(80))
                    if previewingID == config.id { previewingID = nil }
                }
            }
        }
        .popover(
            isPresented: Binding(
                get: { previewingID == config.id && !expanded },
                set: { if !$0, previewingID == config.id { previewingID = nil } }),
            attachmentAnchor: .rect(.bounds),
            arrowEdge: .leading
        ) {
            ConnectionRailDetail(config: config, status: state)
        }
        .contextMenu { contextMenu(config) }
    }

    /// The colored initials tile, shared by both sizes.
    private func avatar(_ config: ConnectionConfig, size: CGFloat) -> some View {
        let state = status(config)
        let color = Color(hexString: config.color) ?? theme.textMuted
        let connected = state == .connected || state == .active
        return ZStack {
            RoundedRectangle(cornerRadius: size * 0.22)
                .fill(state == .active ? color.opacity(0.35) : theme.bgOverlay)
            RoundedRectangle(cornerRadius: size * 0.22)
                .strokeBorder(connected ? color : theme.border, lineWidth: connected ? 2 : 1)
            if state == .connecting && !expanded {
                ProgressView().controlSize(.small)
            } else {
                Text(initials(config))
                    .font(.system(size: size * 0.32, weight: .bold, design: .monospaced))
                    .foregroundStyle(theme.textPrimary)
            }
        }
        .frame(width: size, height: size)
    }

    private func initials(_ config: ConnectionConfig) -> String {
        let name = config.name.isEmpty ? config.engine.uiName : config.name
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let letters = words.count > 1 ? words.prefix(2).compactMap(\.first) : Array(name.prefix(2))
        return String(letters).uppercased()
    }

    // MARK: - Shared

    private var footer: some View {
        Group {
            if expanded {
                HStack(spacing: 4) {
                    Button { ui.editingConnection = ConnectionConfig(engine: .postgres) } label: {
                        Label("New Connection", systemImage: "plus")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .help("New connection (⌘N)")
                    toggleButton
                }
                .padding(.horizontal, 12)
            } else {
                VStack(spacing: 4) {
                    Button { ui.editingConnection = ConnectionConfig(engine: .postgres) } label: {
                        Image(systemName: "plus").frame(width: 34, height: 28).contentShape(Rectangle())
                    }
                    .help("New connection (⌘N)")
                    toggleButton
                }
            }
        }
        .buttonStyle(.plain)
        .font(theme.uiFont(12))
        .foregroundStyle(theme.textSecondary)
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Rectangle().fill(theme.border).frame(height: 1) }
    }

    private var toggleButton: some View {
        Button { ui.connectionRailExpanded.toggle() } label: {
            Image(systemName: expanded ? "sidebar.squares.left" : "sidebar.left")
                .frame(width: 34, height: 28)
                .contentShape(Rectangle())
        }
        .help(expanded ? "Collapse connections (⌃⌘L)" : "Expand connections (⌃⌘L)")
        .accessibilityLabel(expanded ? "Collapse connections" : "Expand connections")
    }

    private func connect(_ config: ConnectionConfig) {
        previewingID = nil
        Task { await model.connect(config) }
    }

    @ViewBuilder
    private func contextMenu(_ config: ConnectionConfig) -> some View {
        let session = session(for: config)
        Text(displayName(config))
        Text("\(config.engine.uiName) · \(config.displayDescription)")
        Divider()
        Button(session == nil ? "Connect" : "Focus") { connect(config) }
        if let session {
            Button("Close Connection") { Task { await model.disconnect(session) } }
        }
        Divider()
        Button("Edit…") { ui.editingConnection = config }
        Button("Duplicate…") {
            var copy = config
            copy.id = ""
            copy.name += " copy"
            ui.editingConnection = copy
        }
        Menu("Move to Group") {
            Button("None") { move(config, to: nil) }
                .disabled(ConnectionGrouping.normalized(config.group) == nil)
            let names = ConnectionGrouping.groupNames(model.connections)
            if !names.isEmpty { Divider() }
            ForEach(names, id: \.self) { name in
                Button(name) { move(config, to: name) }
                    .disabled(ConnectionGrouping.normalized(config.group)?.lowercased() == name.lowercased())
            }
            Divider()
            Button("New Group…") { newGroupName = ""; newGroupFor = config }
        }
        Divider()
        Button("Delete…", role: .destructive) { confirmingDelete = config }
    }
}

/// Feedback on press, not on release: the row dims the instant the pointer
/// goes down.
private struct PressableRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// Hover card for a compact rail avatar: name, engine, endpoint, and status.
struct ConnectionRailDetail: View {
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
