import AppKit
import DBKonnCore
import DBKonnDrivers
import DBKonnUIModel
import SwiftUI
import UniformTypeIdentifiers

enum BackupMode: String, Identifiable {
    case backup, restore
    var id: String { rawValue }
}

/// Back up a database to a file, or restore one from a file.
///
/// PostgreSQL and MySQL run their own tools (found automatically, or picked
/// by hand), as does SQL Server for a `.bacpac`; it can also back up on the
/// server. SQLite copies its file. SQLite and SQL Server restore `.sql`
/// scripts over the connection.
struct BackupSheet: View {
    let mode: BackupMode
    let session: ConnectionSession
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    @ViewState private var database = ""
    @ViewState private var options = BackupOptions(format: .postgresCustom)
    @ViewState private var restoreOptions = RestoreOptions()
    @ViewState private var restoreFile: URL?
    @ViewState private var restoreKind: RestoreSource = .sqlScript
    @ViewState private var newDatabase = ""
    @ViewState private var intoNewDatabase = false
    @ViewState private var serverPath = ""

    @ViewState private var tool: DumpTool?
    @ViewState private var toolSearchDone = false
    @ViewState private var phase = Phase.idle
    @ViewState private var log: [String] = []
    @ViewState private var fraction: Double?
    @ViewState private var showingLog = false
    @ViewState private var work: Task<Void, Never>?

    enum Phase: Equatable {
        case idle, running
        case finished(String, URL?)
        case failed(String)
    }

    private var engine: DbEngine { session.engine }
    private var running: Bool { phase == .running }
    private var formats: [BackupFormat] { BackupFormat.available(for: engine) }

    /// Which tool this run needs, if any.
    private var toolKind: DumpToolKind? {
        switch mode {
        case .backup: options.format.tool
        case .restore: BackupRunner.restoreTool(for: engine, kind: restoreKind)
        }
    }

    private var backsUpOnServer: Bool { options.format == .mssqlServerFile }

    private var usesScriptRunner: Bool {
        mode == .restore && (engine == .sqlite || (engine == .mssql && restoreKind == .sqlScript))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            if mode == .backup { backupForm } else { restoreForm }
            if toolKind != nil { toolRow }
            statusArea
            footer
        }
        .padding(20)
        .frame(width: 520)
        .task { await prepare() }
        .onChange(of: toolKind) { Task { await findTool() } }
        .onDisappear { work?.cancel() }
    }

    // MARK: - Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(mode == .backup ? "Back Up Database" : "Restore Database").font(.title3.bold())
            Text("\(session.config.name.isEmpty ? session.config.displayDescription : session.config.name) · \(engine.uiName)")
                .foregroundStyle(theme.textMuted)
        }
    }

    @ViewBuilder
    private var databasePicker: some View {
        if engine != .sqlite {
            LabeledContent(mode == .backup ? "Database" : "Into") {
                VStack(alignment: .leading, spacing: 6) {
                    if usesScriptRunner {
                        // The script runs over the open connection.
                        Text(database.isEmpty ? "The connection's database" : database)
                    } else if mode == .restore {
                        Picker("", selection: $intoNewDatabase) {
                            Text("Existing database").tag(false)
                            Text("New database").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    if intoNewDatabase && mode == .restore {
                        TextField("new_database_name", text: $newDatabase).textFieldStyle(.roundedBorder)
                    } else if !usesScriptRunner {
                        ThemedPicker(selection: $database, options: session.databases.map { ($0, $0) })
                            .frame(maxWidth: 280)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var backupForm: some View {
        databasePicker
        if formats.count > 1 {
            LabeledContent("Format") {
                Picker("", selection: $options.format) {
                    ForEach(formats) { Text($0.label).tag($0) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
        }
        if backsUpOnServer {
            LabeledContent("File on server") {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("/var/opt/mssql/backup/db.bak", text: $serverPath).textFieldStyle(.roundedBorder)
                    Text("SQL Server writes the backup itself, so this path is on the server, not this Mac. A file already there is overwritten.")
                        .font(.caption).foregroundStyle(theme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if engine != .mssql {
            if engine != .sqlite {
                LabeledContent("Contents") {
                    ThemedPicker(selection: $options.contents, options: BackupOptions.Contents.allCases.map { ($0, $0.label) })
                        .frame(maxWidth: 200)
                }
                LabeledContent("Options") {
                    VStack(alignment: .leading, spacing: 4) {
                        if engine == .postgres {
                            Toggle("Skip owners and privileges, so it restores under any role", isOn: $options.skipOwnership)
                        }
                        if engine == .mysql {
                            Toggle("Include stored procedures and functions", isOn: $options.includeRoutines)
                        }
                        if engine == .mysql || options.format == .postgresPlain {
                            Toggle("Drop each table before recreating it", isOn: $options.includeDrop)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var restoreForm: some View {
        LabeledContent("File") {
            HStack {
                if let restoreFile {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(restoreFile.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Text(restoreKind.label).font(.caption).foregroundStyle(theme.textMuted)
                    }
                } else {
                    Text("No file chosen").foregroundStyle(theme.textMuted)
                }
                Spacer()
                Button(restoreFile == nil ? "Choose File…" : "Change…") { chooseRestoreFile() }
            }
        }
        databasePicker
        if restoreKind == .bacpac {
            Text("A .bacpac needs a new or empty database.")
                .font(.caption).foregroundStyle(theme.textMuted)
        } else {
          LabeledContent("Options") {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Stop at the first error", isOn: $restoreOptions.stopOnError)
                if restoreKind == .postgresArchive {
                    Toggle("Drop existing objects before restoring them", isOn: $restoreOptions.clean)
                    Toggle("Skip owners and privileges", isOn: $restoreOptions.skipOwnership)
                }
            }
          }
        }
        if let problem = restoreProblem {
            Label(problem, systemImage: "exclamationmark.triangle")
                .foregroundStyle(theme.danger)
        } else if restoreFile != nil {
            Label("""
                This writes into “\(targetDatabase)”. Tables in the file are created there, and data is added \
                to tables that already exist\(restoreOptions.clean ? "; existing objects in the file are dropped first" : "").
                """, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(theme.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var toolRow: some View {
        if let kind = toolKind {
            LabeledContent("Tool") {
                HStack(alignment: .firstTextBaseline) {
                    if let tool {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(tool.name) \(tool.version)\(tool.isMariaDB ? " (MariaDB)" : "")")
                            Text(tool.url.deletingLastPathComponent().path)
                                .font(.caption).foregroundStyle(theme.textMuted)
                                .lineLimit(1).truncationMode(.head)
                        }
                    } else if !toolSearchDone {
                        ProgressView().controlSize(.small)
                        Text("Looking for \(kind.displayName)…").foregroundStyle(theme.textMuted)
                    } else {
                        Text("\(kind.displayName) was not found. \(kind.installHint)")
                            .foregroundStyle(theme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button("Choose…") { chooseTool(kind) }
                        .help("Use a specific \(kind.displayName), for example one matching the server's version")
                }
            }
            if kind == .sqlPackage {
                Text("sqlpackage only takes the password on its command line, so other programs on this Mac can see it while it runs.")
                    .font(.caption).foregroundStyle(theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var statusArea: some View {
        switch phase {
        case .idle:
            EmptyView()
        case .running:
            VStack(alignment: .leading, spacing: 6) {
                if let fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                Text(log.last ?? "Starting…")
                    .font(.caption.monospaced())
                    .foregroundStyle(theme.textMuted)
                    .lineLimit(1).truncationMode(.middle)
            }
        case .finished(let message, _):
            Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                .textSelection(.enabled)
        case .failed(let message):
            ScrollView {
                Text(message).foregroundStyle(theme.danger).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
        }
        if !log.isEmpty && phase != .idle {
            DisclosureGroup("Details", isExpanded: $showingLog) {
                ScrollView {
                    Text(log.suffix(200).joined(separator: "\n"))
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 120)
                .background(theme.bgOverlay, in: RoundedRectangle(cornerRadius: 6))
            }
            .font(.caption)
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            if case .finished(_, let url?) = phase {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            if running {
                Button("Stop") { work?.cancel() }
                    .keyboardShortcut(.cancelAction)
            } else {
                Button(isFinished ? "Done" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if !isFinished {
                    if mode == .backup {
                        Button(backsUpOnServer ? "Back Up" : "Back Up…") { startBackup() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(!canBackUp)
                    } else {
                        Button("Restore into “\(targetDatabase)”", role: .destructive) { startRestore() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(!canRestore)
                    }
                }
            }
        }
    }

    // MARK: - State

    private var isFinished: Bool { if case .finished = phase { true } else { false } }

    private var targetDatabase: String {
        if engine == .sqlite { return session.config.name.isEmpty ? "this database" : session.config.name }
        return intoNewDatabase && mode == .restore ? newDatabase : database
    }

    private var canBackUp: Bool {
        if backsUpOnServer { return !database.isEmpty && !serverPath.trimmingCharacters(in: .whitespaces).isEmpty }
        if engine == .sqlite { return true }
        return !database.isEmpty && tool != nil
    }

    private var restoreProblem: String? {
        guard restoreFile != nil else { return nil }
        if session.isInTransaction {
            return "This connection has an open transaction, which could block the restore. Commit or roll it back first."
        }
        switch (engine, restoreKind) {
        case (.postgres, .postgresArchive), (_, .sqlScript): break
        case (_, .postgresArchive): return "A PostgreSQL archive can only be restored into PostgreSQL."
        case (.mssql, .bacpac): break
        case (_, .bacpac): return "A .bacpac can only be restored into SQL Server."
        case (_, .sqliteFile): return "This is a SQLite database file. Open it as a SQLite connection instead."
        }
        return nil
    }

    private var canRestore: Bool {
        guard restoreFile != nil, restoreProblem == nil, !targetDatabase.isEmpty || engine == .sqlite else { return false }
        if intoNewDatabase, (try? AlterBuilder.validateDatabaseName(newDatabase)) == nil { return false }
        return usesScriptRunner || tool != nil
    }

    private func prepare() async {
        options = BackupOptions(format: formats.first ?? .postgresCustom)
        database = engine == .mysql
            ? (session.schemaArgument ?? session.databases.first ?? "")
            : (session.currentDatabase ?? session.databases.first ?? "")
        if engine == .mssql { await suggestServerPath() }
        await findTool()
    }

    private func findTool() async {
        guard let kind = toolKind else { tool = nil; return }
        toolSearchDone = false
        tool = await Task.detached(priority: .userInitiated) { DumpToolLocator.best(kind) }.value
        toolSearchDone = true
    }

    /// SQL Server knows where it keeps backups.
    private func suggestServerPath() async {
        let connection = session.connection
        let directory = try? await connection.execute(
            sql: "SELECT CAST(SERVERPROPERTY('InstanceDefaultBackupPath') AS NVARCHAR(4000))"
        ).rows.first?.first?.textValue
        let separator = (directory?.contains("\\") ?? false) ? "\\" : "/"
        let base = directory.map { $0.hasSuffix(separator) ? $0 : $0 + separator } ?? "/var/opt/mssql/data/"
        serverPath = "\(base)\(database)-\(Self.stamp()).bak"
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return formatter.string(from: Date())
    }

    // MARK: - Pickers

    private func chooseRestoreFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a backup to restore"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        restoreFile = url
        restoreKind = RestoreSource.detect(url)
        intoNewDatabase = restoreKind == .bacpac
        if usesScriptRunner { database = session.currentDatabase ?? "" }
        phase = .idle
        log = []
    }

    private func chooseTool(_ kind: DumpToolKind) {
        let panel = NSOpenPanel()
        panel.message = "Choose \(kind.displayName)"
        panel.directoryURL = tool?.url.deletingLastPathComponent() ?? URL(fileURLWithPath: "/opt/homebrew/bin")
        panel.treatsFilePackagesAsDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if let picked = DumpToolLocator.probe(url) {
            UserDefaults.standard.set(url.path, forKey: kind.overrideKey)
            tool = picked
        } else {
            phase = .failed("\(url.lastPathComponent) did not answer --version like \(kind.displayName).")
        }
    }

    // MARK: - Running

    private func begin() {
        phase = .running
        log = []
        fraction = nil
    }

    private func progressHandler() -> BackupRunner.Progress {
        { event in
            Task { @MainActor in
                switch event {
                case .log(let line):
                    log.append(line)
                    if log.count > 400 { log.removeFirst(log.count - 400) }
                case .fraction(let value):
                    fraction = value
                }
            }
        }
    }

    private func startBackup() {
        if backsUpOnServer {
            runServerBackup()
            return
        }
        let panel = NSSavePanel()
        let base = engine == .sqlite ? URL(fileURLWithPath: session.config.resolvedSQLitePath).deletingPathExtension().lastPathComponent : database
        panel.nameFieldStringValue = "\(base)-\(Self.stamp()).\(options.format.fileExtension)"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        begin()
        let (options, database, tool, session, model) = (options, database, tool, session, model)
        let progress = progressHandler()
        work = Task {
            do {
                let config = try await model.withSecrets(session.config)
                try await BackupRunner.backup(
                    config, database: database, options: options, to: url, tool: tool,
                    hostKeyApprover: HostKeyPrompt.ask, progress: progress)
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                phase = .finished("Saved \(url.lastPathComponent) (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)))", url)
                model.status = "Backed up \(database.isEmpty ? "database" : database)"
            } catch is CancellationError {
                phase = .failed("Stopped. No backup was saved.")
            } catch {
                phase = .failed(error.userMessage)
            }
        }
    }

    private func runServerBackup() {
        begin()
        let (database, path, connection) = (database, serverPath.trimmingCharacters(in: .whitespaces), session.connection)
        work = Task {
            do {
                // COPY_ONLY leaves the server's own backup chain untouched.
                let sql = "BACKUP DATABASE \(SQLQuoting.quoteIdentifier(.mssql, database)) TO DISK = @p1 WITH COPY_ONLY, INIT, STATS = 10"
                log.append(sql)
                _ = try await connection.execute(sql: sql, binds: [.text(path)])
                phase = .finished("Backed up \(database) to \(path) on the server.", nil)
            } catch {
                phase = .failed(error.userMessage)
            }
        }
    }

    private func startRestore() {
        guard let file = restoreFile else { return }
        let (engine, kind, options, tool, session, model) = (engine, restoreKind, restoreOptions, tool, session, model)
        let target = targetDatabase
        let createFirst = intoNewDatabase
        let progress = progressHandler()
        work = Task {
            // Creating the database asks by itself.
            if !createFirst {
                guard await session.confirmRestore(file.lastPathComponent, into: target) else { return }
            }
            begin()
            var skipped = 0
            do {
                if createFirst { try await session.createDatabase(target) }
                if usesScriptRunner {
                    try await restoreScript(file, engine: engine, stopOnError: options.stopOnError)
                } else {
                    let config = try await model.withSecrets(session.config)
                    skipped = try await BackupRunner.restore(
                        config, database: target, from: file, kind: kind, options: options, tool: tool,
                        hostKeyApprover: HostKeyPrompt.ask, progress: progress)
                }
                phase = skipped == 0
                    ? .finished("Restored \(file.lastPathComponent) into \(target).", nil)
                    : .failed("Restored \(file.lastPathComponent) into \(target), but \(skipped) error\(skipped == 1 ? " was" : "s were") skipped. See Details.")
                model.status = skipped == 0 ? "Restored into \(target)" : "Restored into \(target) with errors"
                await session.refreshAll()
            } catch is CancellationError {
                phase = .failed("Stopped. What ran before stopping stays in \(target).")
            } catch {
                phase = .failed("\(error.userMessage)\n\nWhat ran before the error stays in \(target).")
                await session.refreshAll()
            }
        }
    }

    /// SQLite and SQL Server: run the script over DBKonn's own connection.
    private func restoreScript(_ file: URL, engine: DbEngine, stopOnError: Bool) async throws {
        let data = try Data(contentsOf: file)
        guard let script = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) else {
            throw DBKonnError.encoding("\(file.lastPathComponent) is not a text file")
        }
        let batches = SQLScriptRunner.batches(script, engine: engine)
        log.append("\(batches.count) batch\(batches.count == 1 ? "" : "es") to run")
        let failures = try await SQLScriptRunner.run(batches, on: session.connection, stopOnError: stopOnError) { done, total in
            Task { @MainActor in fraction = Double(done) / Double(max(total, 1)) }
        }
        log += failures
        if !failures.isEmpty {
            throw DBKonnError.query("\(failures.count) batch(es) failed; the rest ran. See Details.")
        }
    }
}
