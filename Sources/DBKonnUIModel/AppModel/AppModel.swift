import DBKonnCore
import Foundation
import Observation

/// The root of the app's state: saved connections, open sessions, and
/// app-wide settings. Views observe it; they never talk to drivers directly.
@MainActor @Observable
public final class AppModel {
    public private(set) var connections: [ConnectionConfig] = []
    /// A `connections.json` that failed to parse. Shown loudly and never
    /// overwritten until the user fixes or removes the file.
    public private(set) var connectionsLoadError: String?
    public private(set) var savedQueries: [SavedQuery] = []
    /// Statements run, newest first, across all connections.
    public private(set) var history: [HistoryEntry] = []

    public private(set) var sessions: [ConnectionSession] = []
    public var activeSessionID: ConnectionSession.ID?
    /// Connection ids currently connecting, for spinners in the rail.
    public private(set) var connecting: Set<String> = []

    public var status = "Ready"
    /// The latest error worth an alert.
    public var alert: String?

    /// Unsaved grid changes are about to be replaced: the question on screen.
    public private(set) var unsavedPrompt: UnsavedPrompt?
    public private(set) var writePrompt: WritePrompt?

    public var themeID: String {
        didSet { UserDefaults.standard.set(themeID, forKey: "dbkonn.theme") }
    }

    @ObservationIgnored let registry: ConnectionRegistry
    @ObservationIgnored private let connector: ConnectionRegistry.Connector
    @ObservationIgnored private let connectionStore = JSONFileStore<ConnectionConfig>.connections
    @ObservationIgnored private let savedQueryStore = JSONFileStore<SavedQuery>.savedQueries
    @ObservationIgnored private let historyStore = JSONFileStore<HistoryEntry>(
        url: AppSupport.directory.appendingPathComponent("query_history.json"), describing: "query history")

    public init(connector: @escaping ConnectionRegistry.Connector) {
        registry = ConnectionRegistry(connector: connector)
        self.connector = connector
        themeID = UserDefaults.standard.string(forKey: "dbkonn.theme") ?? "macos"
    }

    public var activeSession: ConnectionSession? {
        sessions.first { $0.id == activeSessionID }
    }

    // MARK: - Saved connections

    public func loadConnections() async {
        do {
            connections = try await connectionStore.load()
            connectionsLoadError = nil
        } catch {
            connectionsLoadError = error.userMessage
        }
        savedQueries = (try? await savedQueryStore.load()) ?? []
        history = (try? await historyStore.load()) ?? []
    }

    /// Save a connection. Secrets go to the Keychain; `connections.json`
    /// never sees them. A `nil` secret leaves the stored one alone; an empty
    /// string deletes it.
    public func save(
        _ config: ConnectionConfig, password: String?, sshPassword: String?, sshKeyPassphrase: String?
    ) async throws {
        guard connectionsLoadError == nil else {
            throw DBKonnError.storage("connections.json could not be read, so it will not be overwritten.")
        }
        var config = config
        if config.id.isEmpty { config.id = UUID().uuidString.lowercased() }
        config.password = nil
        config.ssh?.password = nil
        config.ssh?.keyPassphrase = nil

        func store(_ secret: String?, _ account: String) throws {
            guard let secret else { return }
            if secret.isEmpty {
                Keychain.deletePassword(for: account)
            } else {
                try Keychain.setPassword(secret, for: account)
            }
        }
        try store(password, Keychain.Account.database(config.id))
        try store(sshPassword, Keychain.Account.ssh(config.id))
        try store(sshKeyPassphrase, Keychain.Account.sshKey(config.id))

        let saved = config
        try await connectionStore.update { list in
            if let i = list.firstIndex(where: { $0.id == saved.id }) {
                list[i] = saved
            } else {
                list.append(saved)
            }
        }
        await loadConnections()
    }

    public func delete(_ config: ConnectionConfig) async {
        do {
            if let session = sessions.first(where: { $0.config.id == config.id }) {
                await disconnect(session)
            }
            let id = config.id
            try await connectionStore.update { $0.removeAll { $0.id == id } }
            Keychain.deletePassword(for: Keychain.Account.database(id))
            Keychain.deletePassword(for: Keychain.Account.ssh(id))
            Keychain.deletePassword(for: Keychain.Account.sshKey(id))
            await loadConnections()
        } catch {
            alert = error.userMessage
        }
    }

    // MARK: - Sessions

    /// Fill in secrets the config does not carry transiently.
    public func withSecrets(_ config: ConnectionConfig) async throws -> ConnectionConfig {
        var config = config
        guard !config.id.isEmpty else { return config }
        if config.password == nil, config.engine != .sqlite {
            config.password = try await Keychain.password(for: Keychain.Account.database(config.id))
        }
        if var ssh = config.ssh {
            if ssh.password == nil { ssh.password = try await Keychain.password(for: Keychain.Account.ssh(config.id)) }
            if ssh.keyPassphrase == nil {
                ssh.keyPassphrase = try await Keychain.password(for: Keychain.Account.sshKey(config.id))
            }
            config.ssh = ssh
        }
        return config
    }

    /// Open (or focus) a session for `config`.
    public func connect(_ config: ConnectionConfig) async {
        if let existing = sessions.first(where: { $0.config.id == config.id }) {
            activeSessionID = existing.id
            return
        }
        do {
            _ = try await open(config)
            saveWorkspace()
        } catch {
            status = "Connection failed"
            alert = "Could not connect to \(config.name.isEmpty ? config.displayDescription : config.name):\n\(error.userMessage)"
        }
    }

    private func open(_ config: ConnectionConfig) async throws -> ConnectionSession {
        connecting.insert(config.id)
        status = "Connecting to \(config.name)…"
        defer { connecting.remove(config.id) }
        let resolved = try await withSecrets(config)
        let registry = self.registry
        // Over SSH the connect may wait on the user to confirm a new host
        // key; otherwise nothing legitimate takes this long, and a spinner
        // that never stops is worse than an error that says why.
        let connection = try await withTimeout("connecting to \(config.displayDescription)", limit: Self.connectLimit(config)) {
            try await registry.connect(resolved)
        }
        let session = ConnectionSession(config: config, connection: connection, app: self)
        sessions.append(session)
        activeSessionID = session.id
        status = "Connected to \(config.name)"
        await session.refreshSchema()
        return session
    }

    /// Try a connection without saving it or opening a session.
    public func test(_ config: ConnectionConfig) async -> Result<Void, Error> {
        do {
            let resolved = try await withSecrets(config)
            let connector = self.connector
            let connection = try await withTimeout("connect", limit: Self.connectLimit(config)) {
                try await connector(resolved)
            }
            try await connection.testConnection()
            await connection.close()
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    /// Over SSH the connect may wait on the user to confirm a new host key;
    /// the tunnel has its own login timeout for the rest.
    static func connectLimit(_ config: ConnectionConfig) -> Duration {
        config.ssh == nil ? .seconds(45) : .seconds(300)
    }

    // MARK: - Unsaved changes

    /// Ask what to do with unsaved changes. One question at a time: a second
    /// asker while one is open is told to stop.
    func askAboutUnsavedChanges(_ message: String) async -> UnsavedChoice {
        guard unsavedPrompt == nil else { return .cancel }
        return await withCheckedContinuation { continuation in
            unsavedPrompt = UnsavedPrompt(message: message, continuation: continuation)
        }
    }

    /// Ask before changing data on a protected connection. `false` = called off.
    func confirmWrite(title: String, message: String, action: String) async -> Bool {
        guard writePrompt == nil else { return false }
        return await withCheckedContinuation { continuation in
            writePrompt = WritePrompt(title: title, message: message, action: action, continuation: continuation)
        }
    }

    public func answerWritePrompt(_ confirmed: Bool) {
        guard let prompt = writePrompt else { return }
        writePrompt = nil
        prompt.continuation.resume(returning: confirmed)
    }

    /// The answer from the alert. Safe to call twice: only the first counts.
    public func answerUnsavedPrompt(_ choice: UnsavedChoice) {
        guard let prompt = unsavedPrompt else { return }
        unsavedPrompt = nil
        prompt.continuation.resume(returning: choice)
    }

    /// Settle every tab's unsaved changes before something closes them all
    /// (disconnect, quit). `false` means the user called it off, or a save
    /// failed.
    public func resolveUnsavedChanges(in sessions: [ConnectionSession]? = nil) async -> Bool {
        for session in sessions ?? self.sessions {
            guard await session.resolveUnsavedChanges() else { return false }
        }
        return true
    }

    public func disconnect(_ session: ConnectionSession) async {
        guard await session.resolveUnsavedChanges() else { return }
        session.cancelAll()
        await registry.disconnect(session.config.id)
        sessions.removeAll { $0.id == session.id }
        if activeSessionID == session.id { activeSessionID = sessions.last?.id }
        status = "Disconnected from \(session.config.name)"
        // A disconnected session is not reopened at the next launch.
        saveWorkspace()
    }

    /// Reconnect a session to another database on the same server.
    func reconnect(_ session: ConnectionSession, database: String) async throws -> any DatabaseConnection {
        var config = try await withSecrets(session.config)
        config.database = database
        return try await registry.connect(config)
    }

    // MARK: - Saved queries

    public func saveQuery(name: String, sql: String, connectionID: String) async {
        let query = SavedQuery(connId: connectionID, name: name, sql: sql)
        do {
            try await savedQueryStore.update { $0.append(query) }
            savedQueries = try await savedQueryStore.load()
        } catch {
            alert = error.userMessage
        }
    }

    public func deleteSavedQuery(_ query: SavedQuery) async {
        do {
            let id = query.id
            try await savedQueryStore.update { $0.removeAll { $0.id == id } }
            savedQueries = try await savedQueryStore.load()
        } catch {
            alert = error.userMessage
        }
    }

    // MARK: - History

    static let historyLimit = 500

    func recordHistory(_ sql: String, connectionID: String) {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if history.first?.sql == trimmed, history.first?.connId == connectionID { return }
        history.insert(HistoryEntry(connId: connectionID, sql: trimmed), at: 0)
        if history.count > Self.historyLimit { history.removeLast(history.count - Self.historyLimit) }
        let snapshot = history
        let store = historyStore
        Task { try? await store.save(snapshot) }
    }

    public func clearHistory() {
        history = []
        let store = historyStore
        Task { try? await store.save([]) }
    }

    // MARK: - Workspace restore and background refresh

    /// Set while ``restoreWorkspace()`` runs, so a half-restored workspace
    /// is never saved over the full one.
    @ObservationIgnored private var restoring = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    public static let backgroundRefreshInterval: Duration = .seconds(30)

    /// Write what is open now to `workspace.json`.
    public func saveWorkspace() {
        guard !restoring, connectionsLoadError == nil else { return }
        let active = activeSession?.config.id
        WorkspaceSnapshot(activeConnectionID: active, sessions: sessions.map(\.snapshot)).save()
    }

    /// Reconnect the sessions open at the last quit and reopen their tabs.
    /// Failures are collected into one alert rather than one per connection.
    public func restoreWorkspace() async {
        guard connectionsLoadError == nil, sessions.isEmpty, let snapshot = WorkspaceSnapshot.load() else { return }
        restoring = true
        defer { restoring = false }
        var failures: [String] = []
        for stored in snapshot.sessions {
            // A connection deleted since is skipped.
            guard var config = connections.first(where: { $0.id == stored.connectionID }),
                  !sessions.contains(where: { $0.config.id == stored.connectionID })
            else { continue }
            if let database = stored.database, !database.isEmpty { config.database = database }
            do {
                try await open(config).restore(stored)
            } catch {
                failures.append("\(config.name): \(error.userMessage)")
            }
        }
        if let id = snapshot.activeConnectionID, let session = sessions.first(where: { $0.config.id == id }) {
            activeSessionID = session.id
        }
        if !failures.isEmpty {
            status = "Some connections could not be reopened"
            alert = "Could not reopen:\n\n" + failures.joined(separator: "\n\n")
        }
    }

    /// Every 30s, refresh the active session's table list, so objects
    /// created elsewhere appear, and save the workspace (query text changes
    /// between structural saves). Only the active session is refreshed; its
    /// generation check discards results for a database the user has since
    /// switched away from.
    public func startBackgroundRefresh() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.backgroundRefreshInterval)
                guard let self, !Task.isCancelled else { return }
                await activeSession?.backgroundRefresh()
                await keepSessionsAlive()
                saveWorkspace()
            }
        }
    }

    /// Ping idle sessions so servers and NAT boxes do not drop them, and
    /// replace any that died (a Mac that slept wakes to dead sockets).
    public func keepSessionsAlive() async {
        for session in sessions where !session.isBusy {
            if let connection = session.connection as? any KeepAlive {
                await connection.keepAlive()
            }
        }
    }

    /// Save the workspace and close every connection, for app termination.
    public func shutdown() async {
        refreshTask?.cancel()
        saveWorkspace()
        await registry.disconnectAll()
    }
}


/// One statement from the query history.
public struct HistoryEntry: Codable, Identifiable, Sendable, Equatable {
    public var id: UUID
    public var connId: String
    public var sql: String
    public var ranAt: Date

    public init(id: UUID = UUID(), connId: String, sql: String, ranAt: Date = Date()) {
        self.id = id
        self.connId = connId
        self.sql = sql
        self.ranAt = ranAt
    }
}

/// What to do with unsaved grid changes.
public enum UnsavedChoice: Sendable {
    case save, discard, cancel
}

/// The open question about unsaved changes, answered once.
public struct UnsavedPrompt: Identifiable {
    public let id = UUID()
    public let message: String
    let continuation: CheckedContinuation<UnsavedChoice, Never>
}

/// The open question about a change on a protected connection.
public struct WritePrompt: Identifiable {
    public let id = UUID()
    public let title: String
    public let message: String
    public let action: String
    let continuation: CheckedContinuation<Bool, Never>
}
