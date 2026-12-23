import DBKonnCore
import Foundation
import Observation

/// The state of the import wizard: the file and how it is read, where it
/// goes, how errors are handled, and the run itself. No view code, so the
/// rules (what can run, what the mapping is) are testable.
@MainActor @Observable
public final class ImportWizardModel {
    public enum Step: Int, Sendable, CaseIterable {
        case source, target, options, running, done
    }

    public enum TargetKind: String, Sendable, CaseIterable, Identifiable {
        case existing, newTable
        public var id: String { rawValue }
    }

    public let session: ConnectionSession
    public private(set) var url: URL
    public var step = Step.source

    // MARK: Source

    public var format: ImportFormat
    public var parse: ImportParseOptions
    public private(set) var preview: ImportPreview?
    /// The start of a SQL script, for the preview pane.
    public private(set) var scriptHead = ""
    public private(set) var sourceError: String?
    public private(set) var loadingPreview = false
    @ObservationIgnored private var previewTask: Task<Void, Never>?

    // MARK: Target

    public var targetKind = TargetKind.existing {
        didSet { recheck() }
    }
    public private(set) var tableName: String?
    public private(set) var tableColumns: [ColumnInfo] = []
    private var tableSchema: String?
    public var mapping = ImportMapping(targets: []) {
        didSet { recheck() }
    }
    public var newTableName = ""
    public var newColumns: [NewTableColumn] = [] {
        didSet { recheck() }
    }
    /// Cells in the sample that will not load, under the current target.
    public private(set) var issues: [ImportRowIssue] = []
    public private(set) var loadingTable = false
    public private(set) var targetError: String?

    // MARK: Options

    public var mode = ImportConflictMode.insert
    public var keyColumns: Set<String> = []
    public var useTransaction = true
    public var onError = ImportJob.ErrorPolicy.abort
    public var batchSize = 500
    public var rowLimitText = ""
    public var stopScriptOnError = true

    public static let batchSizes = [100, 500, 1000, 5000]

    // MARK: Run

    public private(set) var progress = ImportProgress()
    public private(set) var result: ImportResult?
    public private(set) var runError: String?
    @ObservationIgnored private var runTask: Task<Void, Never>?

    public init(session: ConnectionSession, url: URL, table: TableInfo?) {
        self.session = session
        self.url = url
        let detected = (try? ImportDetection.detect(url: url))
        format = detected?.format ?? ImportFormat.guess(fileExtension: url.pathExtension)
        parse = detected?.options ?? ImportParseOptions()
        newTableName = Self.tableName(from: url)
        if let table {
            tableName = table.name
            Task { await selectTable(table) }
        }
        reloadPreview()
    }

    // MARK: - Source

    public var engine: DbEngine { session.engine }
    public var fileName: String { url.lastPathComponent }

    /// Pick another file; everything about the old one is dropped.
    public func replaceFile(_ newURL: URL) {
        url = newURL
        let detected = (try? ImportDetection.detect(url: newURL))
        format = detected?.format ?? ImportFormat.guess(fileExtension: newURL.pathExtension)
        parse = detected?.options ?? ImportParseOptions()
        newTableName = Self.tableName(from: newURL)
        reloadPreview()
    }

    /// Read the preview again, after a change to the format or parse options.
    public func reloadPreview() {
        previewTask?.cancel()
        sourceError = nil
        loadingPreview = true
        let url = url, format = format, parse = parse
        previewTask = Task { [weak self] in
            let outcome: Result<(ImportPreview?, String), Error> = await Task.detached(priority: .userInitiated) {
                do {
                    if format.isTabular {
                        return .success((try ImportReader.preview(url: url, format: format, options: parse), ""))
                    }
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let head = try handle.read(upToCount: 4000) ?? Data()
                    return .success((nil, String(decoding: head, as: UTF8.self)))
                } catch {
                    return .failure(error)
                }
            }.value
            guard !Task.isCancelled, let self else { return }
            self.loadingPreview = false
            switch outcome {
            case .success(let (preview, head)):
                self.preview = preview
                self.scriptHead = head
                if let preview { self.sourceChanged(columns: preview.columns) }
            case .failure(let error):
                self.preview = nil
                self.sourceError = error.userMessage
            }
        }
    }

    /// The file's columns changed (a new file, another delimiter, the header
    /// toggle): match them to the table again and re-infer a new table.
    private func sourceChanged(columns: [String]) {
        if mapping.targets.count != columns.count || !tableColumns.isEmpty {
            mapping = ImportMapping.auto(source: columns, table: tableColumns.map(\.name))
        }
        if let preview {
            newColumns = NewTableSpec.inferColumns(headers: columns, rows: preview.sample, engine: engine)
        }
        refreshKeyColumns()
        recheck()
    }

    /// Whether the first step can go on.
    public var sourceProblem: String? {
        if loadingPreview { return "Reading the file…" }
        if let sourceError { return sourceError }
        if format.isTabular {
            guard let preview else { return "Reading the file…" }
            if preview.sample.isEmpty { return "The file has no data rows." }
        }
        return nil
    }

    // MARK: - Target

    public var availableTables: [TableInfo] { session.tables.filter { $0.kind == .table } }

    /// Choose the table rows go into, and fetch its columns.
    public func selectTable(_ table: TableInfo) async {
        tableName = table.name
        targetKind = .existing
        loadingTable = true
        targetError = nil
        defer { loadingTable = false }
        do {
            let (schema, columns) = try await session.importColumns(of: table)
            guard tableName == table.name else { return }
            tableSchema = schema
            tableColumns = columns
            mapping = ImportMapping.auto(source: preview?.columns ?? [], table: columns.map(\.name))
            refreshKeyColumns()
        } catch {
            tableColumns = []
            targetError = error.userMessage
        }
    }

    /// Re-run the type check over the sample.
    public func recheck() {
        guard let preview, format.isTabular else {
            issues = []
            return
        }
        switch targetKind {
        case .existing:
            let pairs = mapping.pairs.compactMap { pair -> (Int, ImportTarget)? in
                guard let column = tableColumns.first(where: { $0.name == pair.target }) else { return nil }
                return (pair.source, ImportTarget(column: column))
            }
            issues = ImportRowConverter(sourceIndexes: pairs.map(\.0), targets: pairs.map(\.1))
                .issues(in: preview.sample)
        case .newTable:
            let included = newColumns.filter(\.include)
            issues = ImportRowConverter(sourceIndexes: included.map(\.sourceIndex), targets: included.map(\.target))
                .issues(in: preview.sample)
        }
    }

    /// Issues in one file column, for marking it in the mapping list.
    public func issues(forSourceColumn index: Int) -> [ImportRowIssue] {
        let name: String?
        switch targetKind {
        case .existing: name = index < mapping.targets.count ? mapping.targets[index] : nil
        case .newTable: name = newColumns.first { $0.sourceIndex == index && $0.include }?.name
        }
        guard let name else { return [] }
        return issues.filter { $0.column == name }
    }

    private func refreshKeyColumns() {
        let mapped = Set(mapping.targets.compactMap { $0 })
        let primary = tableColumns.filter { $0.isPrimaryKey && mapped.contains($0.name) }.map(\.name)
        keyColumns = Set(primary)
    }

    public var newTableSpec: NewTableSpec {
        NewTableSpec(schema: session.schemaArgument, name: newTableName.trimmingCharacters(in: .whitespaces), columns: newColumns)
    }

    /// Why the target step cannot go on, or `nil`.
    public var targetProblem: String? {
        guard format.isTabular else { return nil }
        switch targetKind {
        case .existing:
            if tableName == nil { return "Choose a table." }
            if loadingTable { return "Reading the table…" }
            if let targetError { return targetError }
            return mapping.problem
        case .newTable:
            if availableTables.contains(where: { $0.name.caseInsensitiveCompare(newTableSpec.name) == .orderedSame }) {
                return "A table named \(newTableSpec.name) already exists."
            }
            return newTableSpec.problem
        }
    }

    // MARK: - Options

    public var supportedModes: [ImportConflictMode] {
        ImportConflictMode.allCases.filter { $0.isSupported(by: engine) }
    }

    /// Table columns written by the mapping, which the keys are chosen from.
    public var mappedColumnNames: [String] {
        mapping.pairs.map(\.target)
    }

    public var rowLimit: Int? {
        let digits = rowLimitText.filter(\.isNumber)
        return Int(digits).flatMap { $0 > 0 ? $0 : nil }
    }

    public var optionsProblem: String? {
        guard format.isTabular else { return nil }
        if targetKind == .existing, mode == .upsert, keyColumns.isEmpty {
            return "Choose the columns that identify an existing row."
        }
        return nil
    }

    /// The job as configured, or `nil` for a script or an incomplete setup.
    public func makeJob() -> ImportJob? {
        guard format.isTabular else { return nil }
        let target: ImportJob.Target
        switch targetKind {
        case .existing:
            guard let tableName else { return nil }
            target = .existing(ImportJob.ExistingTarget(
                schema: tableSchema, table: tableName, columns: tableColumns, mapping: mapping, mode: mode,
                keyColumns: mappedColumnNames.filter { keyColumns.contains($0) }))
        case .newTable:
            target = .newTable(newTableSpec)
        }
        return ImportJob(
            url: url, format: format, parse: parse, target: target, batchSize: batchSize,
            useTransaction: useTransaction, onError: onError, rowLimit: rowLimit)
    }

    /// A sentence saying what Import will do.
    public var summary: String {
        guard format.isTabular else {
            return "Runs every statement in \(fileName), \(stopScriptOnError ? "stopping at the first error" : "continuing past errors")."
        }
        let target = targetKind == .existing ? (tableName ?? "the table") : newTableSpec.name
        var parts = ["\(targetKind == .newTable ? "Creates \(target) and loads" : "Loads") \(fileName)\(targetKind == .newTable ? "" : " into \(target)")"]
        parts.append(useTransaction ? (session.isInTransaction ? "inside your open transaction" : "in one transaction") : "without a transaction")
        parts.append(onError == .abort ? "stopping at the first error" : "skipping rows that fail")
        return parts.joined(separator: ", ") + "."
    }

    // MARK: - Run

    public var isRunning: Bool { step == .running }

    public func start() {
        guard runTask == nil else { return }
        runError = nil
        result = nil
        progress = ImportProgress()
        step = .running
        let sink: @Sendable (ImportProgress) -> Void = { [weak self] update in
            Task { @MainActor in self?.progress = update }
        }
        let job = makeJob()
        runTask = Task { [weak self] in
            guard let self else { return }
            do {
                let outcome: ImportResult?
                if let job {
                    outcome = try await session.runImport(job, fileName: fileName, progress: sink)
                } else {
                    outcome = try await session.runImportScript(
                        url: url, encoding: parse.encoding, stopOnError: stopScriptOnError, progress: sink)
                }
                if let outcome {
                    result = outcome
                    session.setStatus(outcome.headline)
                    step = .done
                } else {
                    step = .options  // Declined the production confirmation.
                }
            } catch {
                runError = error.userMessage
                step = .options
            }
            runTask = nil
        }
    }

    /// Stop between batches; what a transaction wrote is rolled back.
    public func cancelRun() { runTask?.cancel() }

    public func shutDown() {
        previewTask?.cancel()
        runTask?.cancel()
    }

    public var reportText: String {
        let table = format.isTabular ? (targetKind == .existing ? tableName ?? "" : newTableSpec.name) : "script"
        return result?.report(table: table, file: fileName) ?? ""
    }

    private static func tableName(from url: URL) -> String {
        ImportTypeMapper.columnName(from: url.deletingPathExtension().lastPathComponent, position: 0)
            .replacingOccurrences(of: "column1", with: "imported")
    }
}
