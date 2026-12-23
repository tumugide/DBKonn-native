import AppKit
import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// Create or edit a saved connection.
///
/// Secrets typed here go to the Keychain on save. For an existing connection
/// the password fields start empty; leaving them empty keeps what is stored.
struct ConnectionEditor: View {
    let original: ConnectionConfig
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    @ViewState private var config: ConnectionConfig
    @ViewState private var password = ""
    @ViewState private var sshPassword = ""
    @ViewState private var sshPassphrase = ""
    @ViewState private var useSSH: Bool
    @ViewState private var url = ""
    @ViewState private var testResult: (ok: Bool, message: String)?
    @ViewState private var busy = false
    /// Follows `productionHint` once typing pauses, so the form does not jump
    /// while "product" passes through "prod".
    @ViewState private var shownHint: ProductionHint?
    @ViewState private var hintDismissed = false

    init(original: ConnectionConfig) {
        self.original = original
        _config = ViewState(wrappedValue: original)
        _useSSH = ViewState(wrappedValue: original.ssh != nil)
        _shownHint = ViewState(wrappedValue: ProductionHint.detect(original))
    }

    private var isNew: Bool { original.id.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $config.name, prompt: Text("Production"))
                    Picker("Engine", selection: $config.engine) {
                        ForEach(DbEngine.allCases, id: \.self) { Text($0.uiName).tag($0) }
                    }
                    groupField
                    colorPicker
                    Toggle("Production: ask before changing data", isOn: $config.confirmWrites)
                        .help("Shows a red banner and asks before queries or saved edits that change data or schema.")
                    if let shownHint, !config.confirmWrites, !hintDismissed {
                        productionHintRow(shownHint)
                    }
                }
                Section("From a URL") {
                    HStack {
                        TextField("URL", text: $url, prompt: Text("postgres://user:pass@host:5432/db"))
                            .labelsHidden()
                        Button("Fill") { fillFromURL() }.disabled(url.isEmpty)
                    }
                }
                if config.engine == .sqlite {
                    Section("Database File") {
                        HStack {
                            TextField("Path", text: Binding(
                                get: { config.filePath ?? "" }, set: { config.filePath = $0.isEmpty ? nil : $0 }))
                            Button("Choose…", action: chooseFile)
                        }
                    }
                } else {
                    serverSection
                    tlsSection
                    sshSection
                }
            }
            .formStyle(.grouped)

            if let testResult {
                Label(testResult.message, systemImage: testResult.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(testResult.ok ? theme.accent : theme.danger)
                    .textSelection(.enabled)
                    .padding(.horizontal, 20).padding(.bottom, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Test") { test() }.disabled(busy)
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(connect: false) }.disabled(busy)
                Button("Save & Connect") { save(connect: true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
            }
            .padding(16)
        }
        .frame(width: 540, height: 640)
        .task(id: productionHint) {
            guard shownHint != productionHint else { return }
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            shownHint = productionHint
        }
    }

    private var productionHint: ProductionHint? {
        var current = config
        if !useSSH { current.ssh = nil }
        return ProductionHint.detect(current)
    }

    // MARK: - Sections

    private var groupField: some View {
        HStack {
            TextField("Group", text: Binding(
                get: { config.group ?? "" },
                set: { config.group = $0.isEmpty ? nil : $0 }
            ), prompt: Text("None"))
            let names = ConnectionGrouping.groupNames(model.connections)
            if !names.isEmpty {
                Menu {
                    Button("None") { config.group = nil }
                    Divider()
                    ForEach(names, id: \.self) { name in
                        Button(name) { config.group = name }
                    }
                } label: {
                    Image(systemName: "folder")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Choose an existing group")
                .accessibilityLabel("Existing groups")
            }
        }
    }

    private var colorPicker: some View {
        HStack {
            Text("Colour")
            Spacer()
            ForEach(connectionColors, id: \.self) { hex in
                Circle()
                    .fill(Color(hexString: hex)!)
                    .frame(width: 16, height: 16)
                    .overlay(Circle().stroke(Color.primary, lineWidth: config.color == hex ? 2 : 0))
                    .onTapGesture { config.color = config.color == hex ? nil : hex }
            }
        }
    }

    private func productionHintRow(_ hint: ProductionHint) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(theme.accent)
                .accessibilityHidden(true)
            Text(hint.message)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Turn On") { config.confirmWrites = true }
                .controlSize(.small)
                .accessibilityLabel("Turn on asking before changing data")
            Button { hintDismissed = true } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Dismiss this suggestion")
                .accessibilityLabel("Dismiss production suggestion")
        }
    }

    private var serverSection: some View {
        Section("Server") {
            TextField("Host", text: optional(\.host), prompt: Text("localhost"))
            TextField("Port", text: Binding(
                get: { config.port.map(String.init) ?? "" },
                set: { config.port = UInt16($0.filter(\.isNumber)) }
            ), prompt: Text(config.engine.defaultPort.map(String.init) ?? ""))
            TextField("User", text: optional(\.username))
            SecureField("Password", text: $password, prompt: Text(isNew ? "" : "Saved in Keychain — type to replace"))
            TextField("Database", text: optional(\.database))
        }
    }

    private var tlsSection: some View {
        Section("TLS") {
            Picker("SSL mode", selection: $config.sslMode) {
                Text("Prefer").tag(SslMode.prefer)
                Text("Require").tag(SslMode.require)
                Text("Disable").tag(SslMode.disable)
            }
            if config.engine == .mssql && config.sslMode == .require {
                Text("On SQL Server, Require also verifies the server certificate, against the CA below or the system trust store.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if config.sslMode == .require {
                pathField("CA certificate", \.caCertPath)
                pathField("Client certificate", \.clientCertPath)
                pathField("Client key", \.clientKeyPath)
                Toggle("Verify the server's hostname", isOn: Binding(
                    get: { config.tls?.verifyHostname ?? false },
                    set: { value in
                        var tls = config.tls ?? TlsConfig()
                        tls.verifyHostname = value
                        config.tls = tls
                    }))
            }
        }
    }

    private var sshSection: some View {
        Section("SSH Tunnel") {
            Toggle("Connect through an SSH tunnel", isOn: $useSSH)
            if useSSH {
                TextField("SSH host", text: sshBinding(\.host))
                TextField("SSH port", text: Binding(
                    get: { String(config.ssh?.port ?? 22) },
                    set: { value in
                        var ssh = config.ssh ?? SshConfig(host: "", username: "")
                        ssh.port = UInt16(value.filter(\.isNumber)) ?? 22
                        config.ssh = ssh
                    }))
                TextField("SSH user", text: sshBinding(\.username))
                SecureField("SSH password", text: $sshPassword, prompt: Text(isNew ? "" : "Saved in Keychain"))
                HStack {
                    TextField("Private key", text: Binding(
                        get: { config.ssh?.keyPath ?? "" },
                        set: { value in
                            var ssh = config.ssh ?? SshConfig(host: "", username: "")
                            ssh.keyPath = value.isEmpty ? nil : value
                            config.ssh = ssh
                        }))
                    Button("Choose…") {
                        if let path = pickFile() {
                            var ssh = config.ssh ?? SshConfig(host: "", username: "")
                            ssh.keyPath = path
                            config.ssh = ssh
                        }
                    }
                }
                SecureField("Key passphrase", text: $sshPassphrase)
                Text("""
                    Uses the private key if one is chosen, then the password. Ed25519 and ECDSA keys \
                    are supported, with or without a passphrase; RSA keys are not yet. Server keys are \
                    checked against ~/.ssh/known_hosts and DBKonn's own list, and a new server asks \
                    you to confirm its fingerprint.
                    """)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Bindings

    private func optional(_ keyPath: WritableKeyPath<ConnectionConfig, String?>) -> Binding<String> {
        Binding(
            get: { config[keyPath: keyPath] ?? "" },
            set: { config[keyPath: keyPath] = $0.isEmpty ? nil : $0 })
    }

    private func sshBinding(_ keyPath: WritableKeyPath<SshConfig, String>) -> Binding<String> {
        Binding(
            get: { config.ssh?[keyPath: keyPath] ?? "" },
            set: { value in
                var ssh = config.ssh ?? SshConfig(host: "", username: "")
                ssh[keyPath: keyPath] = value
                config.ssh = ssh
            })
    }

    private func pathField(_ label: String, _ keyPath: WritableKeyPath<TlsConfig, String?>) -> some View {
        HStack {
            TextField(label, text: Binding(
                get: { config.tls?[keyPath: keyPath] ?? "" },
                set: { value in
                    var tls = config.tls ?? TlsConfig()
                    tls[keyPath: keyPath] = value.isEmpty ? nil : value
                    config.tls = tls
                }))
            Button("Choose…") {
                if let path = pickFile() {
                    var tls = config.tls ?? TlsConfig()
                    tls[keyPath: keyPath] = path
                    config.tls = tls
                }
            }
        }
    }

    // MARK: - Actions

    private func fillFromURL() {
        do {
            var parsed = try ConnectionConfig(url: url)
            parsed.id = config.id
            parsed.name = config.name.isEmpty ? (parsed.database ?? parsed.host ?? "") : config.name
            parsed.color = config.color
            parsed.confirmWrites = config.confirmWrites
            parsed.group = config.group
            if let urlPassword = parsed.password { password = urlPassword }
            parsed.password = nil
            config = parsed
            useSSH = false
            testResult = nil
        } catch {
            testResult = (false, error.userMessage)
        }
    }

    private func chooseFile() {
        if let path = pickFile() { config.filePath = path }
    }

    private func pickFile() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    /// The config as it would be saved, with the password carried
    /// transiently for testing.
    private var prepared: ConnectionConfig {
        var prepared = config
        if !useSSH { prepared.ssh = nil }
        if prepared.name.trimmingCharacters(in: .whitespaces).isEmpty {
            prepared.name = prepared.engine == .sqlite
                ? URL(fileURLWithPath: prepared.filePath ?? "SQLite").lastPathComponent
                : (prepared.database ?? prepared.host ?? prepared.engine.uiName)
        }
        return prepared
    }

    private func test() {
        var candidate = prepared
        if !password.isEmpty { candidate.password = password }
        if !sshPassword.isEmpty { candidate.ssh?.password = sshPassword }
        if !sshPassphrase.isEmpty { candidate.ssh?.keyPassphrase = sshPassphrase }
        busy = true
        testResult = nil
        Task {
            let result = await model.test(candidate)
            busy = false
            switch result {
            case .success: testResult = (true, "Connection succeeded")
            case .failure(let error): testResult = (false, error.userMessage)
            }
        }
    }

    private func save(connect: Bool) {
        busy = true
        Task {
            defer { busy = false }
            do {
                var toSave = prepared
                if toSave.id.isEmpty { toSave.id = UUID().uuidString.lowercased() }
                try await model.save(
                    toSave,
                    password: password.isEmpty ? nil : password,
                    sshPassword: sshPassword.isEmpty ? nil : sshPassword,
                    sshKeyPassphrase: sshPassphrase.isEmpty ? nil : sshPassphrase)
                dismiss()
                if connect { await model.connect(toSave) }
            } catch {
                testResult = (false, error.userMessage)
            }
        }
    }
}
