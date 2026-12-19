import AppKit
import SwiftUI
import MacrestCore

/// Starting points for the "Command" source. A backend is just a command that prints the secret,
/// so adding one is one line here (or nothing: users can type any command).
enum SecretTemplates {
    static let all: [(name: String, command: String)] = [
        ("1Password (op)", "op read op://Vault/Item/password"),
        ("Bitwarden (bw)", "bw get password ITEM"),
        ("pass", "pass show backup/restic"),
        ("HashiCorp Vault", "vault kv get -field=password secret/restic"),
        ("AWS Secrets Manager", "aws secretsmanager get-secret-value --secret-id ID --query SecretString --output text"),
    ]
}

/// One credential variable handed to restic (e.g. B2_ACCOUNT_ID). Kinds mirror the password sources.
struct EnvRow: Identifiable {
    enum Kind: String, CaseIterable, Identifiable {
        case stored = "Value", keychain = "Keychain", command = "Command", file = "File", none = "None"
        var id: String { rawValue }
    }
    let id = UUID()
    var key = ""
    var kind: Kind = .stored
    var value = ""      // typed value, command, or file path
    var service = ""    // keychain
    var account = ""    // keychain

    init(key: String = "", kind: Kind = .stored) { self.key = key; self.kind = kind }

    init(key: String, source: SecretSource, storedValue: String) {
        self.key = key
        switch source {
        case .stored: kind = .stored; value = storedValue
        case .none: kind = .none
        case .keychain(let s, let a): kind = .keychain; service = s; account = a
        case .command(let c): kind = .command; value = c
        case .file(let f): kind = .file; value = f
        }
    }

    var source: SecretSource {
        switch kind {
        case .stored: return .stored
        case .keychain: return .keychain(service: service, account: account)
        case .command: return .command(value)
        case .file: return .file(value)
        case .none: return .none
        }
    }
}

/// The one editor for any secret: where it comes from, plus that source's fields.
/// Used for the repository password and every backend credential.
struct SecretSourceFields: View {
    @Binding var row: EnvRow
    var allowNone = false
    var valueLabel = "Value"

    /// A labelled, visibly editable field (bordered, with placeholder).
    private func field(_ label: String, _ text: Binding<String>, prompt: String, secure: Bool = false) -> some View {
        LabeledContent(label) {
            Group {
                if secure { SecureField("", text: text, prompt: Text(prompt)) }
                else { TextField("", text: text, prompt: Text(prompt)) }
            }
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.leading)
            .frame(minWidth: 280, maxWidth: 380)
        }
    }

    var body: some View {
        Picker("Source", selection: $row.kind) {
            ForEach(EnvRow.Kind.allCases.filter { allowNone || $0 != .none }) { Text($0.rawValue).tag($0) }
        }
        .onChange(of: row.kind) { _, k in
            if k == .keychain && row.account.isEmpty { row.account = NSUserName() }  // the usual account on a personal Mac
        }
        switch row.kind {
        case .stored: field(valueLabel, $row.value, prompt: "saved in your Keychain", secure: true)
        case .keychain:
            field("Item name", $row.service, prompt: "the item's Name in Keychain Access (its “service”)")
            field("Account", $row.account, prompt: NSUserName())
            Menu("Choose an existing item…") {
                let items = Keychain.existingItems()
                if items.isEmpty { Text("No generic passwords found") }
                ForEach(Array(items.prefix(200).enumerated()), id: \.offset) { _, it in
                    Button("\(it.service)  ·  \(it.account)") { row.service = it.service; row.account = it.account }
                }
            }
            .fixedSize()
        case .command:
            LabeledContent("Command") {
                HStack {
                    TextField("", text: $row.value, prompt: Text("a command that prints the value"))
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .frame(minWidth: 240, maxWidth: 380)
                    Menu {
                        ForEach(SecretTemplates.all, id: \.name) { t in Button(t.name) { row.value = t.command } }
                    } label: { Label("Templates", systemImage: "text.badge.plus") }
                    .menuStyle(.borderlessButton).labelStyle(.iconOnly).fixedSize()
                    .help("Fill in an example command")
                }
            }
        case .file: field("File", $row.value, prompt: "/path/to/file containing the value")
        case .none: EmptyView()
        }
    }
}

/// Common backends: which variables restic needs. Rows are added empty; the user picks where each comes from.
enum BackendTemplates {
    static let all: [(name: String, keys: [String])] = [
        ("Backblaze B2", ["B2_ACCOUNT_ID", "B2_ACCOUNT_KEY"]),
        ("Amazon S3 / S3-compatible", ["AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"]),
        ("Azure Blob", ["AZURE_ACCOUNT_NAME", "AZURE_ACCOUNT_KEY"]),
        ("Google Cloud Storage", ["GOOGLE_PROJECT_ID", "GOOGLE_APPLICATION_CREDENTIALS"]),
        ("Swift / OpenStack", ["OS_AUTH_URL", "OS_USERNAME", "OS_PASSWORD"]),
    ]
}

private func lines(_ s: String) -> [String] {
    s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
}

struct PlanEditor: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    let isNew: Bool
    let restoreOnly: Bool

    @State private var plan: Plan
    @State private var pathsText: String
    @State private var excludesText: String
    @State private var excludeFilesText: String
    @State private var excludeFromFiles: Bool
    @State private var flagsText: String
    @State private var tagsText: String
    @State private var overdueText: String
    @State private var setupTimeoutText: String
    @State private var pwRow: EnvRow
    @State private var envRows: [EnvRow] = []
    @State private var status: String?
    @State private var needsInit = false
    @State private var busy = false

    init(plan: Plan) {
        isNew = plan.id.isEmpty
        restoreOnly = plan.restoreOnly
        _plan = State(initialValue: plan)
        _pathsText = State(initialValue: plan.paths.joined(separator: "\n"))
        _excludesText = State(initialValue: plan.excludes.joined(separator: "\n"))
        _excludeFilesText = State(initialValue: plan.excludeFiles.joined(separator: "\n"))
        _excludeFromFiles = State(initialValue: !plan.excludeFiles.isEmpty)
        _flagsText = State(initialValue: plan.repo.flags.joined(separator: "\n"))
        _tagsText = State(initialValue: plan.extraTags.joined(separator: ", "))
        _overdueText = State(initialValue: plan.expectedWithinHours.map { String(Int($0)) } ?? "")
        _setupTimeoutText = State(initialValue: String(Int(plan.setupTimeout)))
        _pwRow = State(initialValue: EnvRow(key: "password", source: plan.repo.password, storedValue: ""))
    }

    private var idProblem: String? {
        if plan.id.isEmpty { return nil }
        if !LaunchAgent.isValidID(plan.id) { return "Use letters, numbers, - and _ only." }
        if isNew && app.config.plans.contains(where: { $0.id == plan.id }) { return "A backup with this name exists." }
        return nil
    }

    private var valid: Bool {
        LaunchAgent.isValidID(plan.id) && idProblem == nil && !plan.repo.uri.isEmpty
            && (restoreOnly || (!lines(pathsText).isEmpty && plan.schedule.isValid))
    }

    private func assemble() -> Plan {
        var p = plan
        p.paths = restoreOnly ? [] : lines(pathsText)
        // Either/or: only the chosen kind is kept.
        p.excludes = restoreOnly || excludeFromFiles ? [] : lines(excludesText)
        p.excludeFiles = restoreOnly || !excludeFromFiles ? [] : lines(excludeFilesText)
        p.repo.flags = lines(flagsText)
        p.repo.password = pwRow.source
        p.repo.env = Dictionary(envRows.filter { !$0.key.isEmpty }.map { ($0.key, $0.source) }, uniquingKeysWith: { _, b in b })
        p.extraTags = tagsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let h = Double(overdueText.trimmingCharacters(in: .whitespaces)), h > 0 { p.expectedWithinHours = h } else { p.expectedWithinHours = nil }
        p.setupCommand = restoreOnly ? "" : p.setupCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        p.teardownCommand = restoreOnly ? "" : p.teardownCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        if let t = Double(setupTimeoutText.trimmingCharacters(in: .whitespaces)), t > 0 { p.setupTimeout = t } else { p.setupTimeout = Plan.defaultSetupTimeout }
        return p
    }

    private func stored() -> StoredSecrets {
        StoredSecrets(password: pwRow.kind == .stored && !pwRow.value.isEmpty ? pwRow.value : nil,
                      env: Dictionary(envRows.filter { !$0.key.isEmpty && $0.kind == .stored }.map { ($0.key, $0.value) },
                                      uniquingKeysWith: { _, b in b }))
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $plan.id).disabled(!isNew)
                    if let p = idProblem { Text(p).font(.caption).foregroundStyle(.red) }
                    if !restoreOnly {
                        Toggle("Enabled", isOn: $plan.enabled)
                        Toggle("Ask 5 minutes before scheduled runs", isOn: $plan.askFirst)
                            .help("A notification offers Run Now, Postpone 1 Hour or Skip. No answer means it runs.")
                    }
                }
                if !restoreOnly {
                    Section("Back up (one path per line)") {
                        TextEditor(text: $pathsText).font(.callout.monospaced()).frame(height: 60)
                        Button("Add Folder…", action: addFolders)
                    }
                    Section("Exclude") {
                        Picker("From", selection: $excludeFromFiles) {
                            Text("Patterns").tag(false)
                            Text("File").tag(true)
                        }
                        .pickerStyle(.segmented)
                        if excludeFromFiles {
                            TextEditor(text: $excludeFilesText).font(.callout.monospaced()).frame(height: 50)
                            HStack {
                                Button("Choose File…", action: addExcludeFiles)
                                Text("One path per line. Read by restic at backup time, not copied.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } else {
                            TextEditor(text: $excludesText).font(.callout.monospaced()).frame(height: 50)
                            Text("restic patterns, one per line.").font(.caption).foregroundStyle(.secondary)
                        }
                        Toggle("Skip cache folders (CACHEDIR.TAG)", isOn: $plan.excludeCaches)
                        Toggle("Stay on the source’s volume", isOn: $plan.oneFileSystem)
                            .help("Don't descend into other disks or network mounts found under the backed-up folders.")
                    }
                }
                Section("Destination") {
                    TextField("Repository", text: $plan.repo.uri,
                              prompt: Text("/Volumes/Backup/restic, b2:bucket:path, s3:…, sftp:user@host:/path, rclone:remote:path"))
                }
                if !restoreOnly {
                    Section {
                        labelled("Setup", "Runs before every backup, before the destination is checked, e.g. a command that mounts it. Must be safe to run when already mounted. If it fails, the backup couldn’t start.") {
                            TextField("", text: $plan.setupCommand, prompt: Text("anylinuxfs mount /dev/disk5 -o zpool=tank"))
                                .textFieldStyle(.roundedBorder).font(.callout.monospaced())
                        }
                        labelled("Give it (seconds)", "How long setup may take before the backup is called off.") {
                            TextField("", text: $setupTimeoutText).textFieldStyle(.roundedBorder).frame(width: 120)
                        }
                        labelled("Teardown", "Runs after every backup, whatever the outcome, e.g. an unmount.") {
                            TextField("", text: $plan.teardownCommand, prompt: Text("anylinuxfs unmount"))
                                .textFieldStyle(.roundedBorder).font(.callout.monospaced())
                        }
                    } header: {
                        Text("Before and after (optional)")
                    } footer: {
                        Text("Shell commands, with Homebrew on PATH and MACREST_PLAN / MACREST_REPOSITORY set. Test Connection runs setup, the checks and teardown; whether the sources can be read is checked by the runner at backup time, since Full Disk Access belongs to it.")
                    }
                }
                Section("Repository password") {
                    SecretSourceFields(row: $pwRow, allowNone: true, valueLabel: "Password")
                }
                Section {
                    if envRows.isEmpty {
                        Text("None. Cloud backends such as B2 or S3 need their keys here; local and SFTP repositories usually don't.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach($envRows) { $row in
                        HStack {
                            TextField("Variable", text: $row.key, prompt: Text("B2_ACCOUNT_ID"))
                                .textFieldStyle(.roundedBorder).font(.callout.monospaced())
                            Button(role: .destructive) { envRows.removeAll { $0.id == row.id } } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless).help("Remove this variable")
                        }
                        SecretSourceFields(row: $row)
                        Divider()
                    }
                    HStack {
                        Button("Add Variable") { envRows.append(EnvRow()) }
                        Menu("Add for backend…") {
                            ForEach(BackendTemplates.all, id: \.name) { t in
                                Button(t.name) {
                                    for k in t.keys where !envRows.contains(where: { $0.key == k }) { envRows.append(EnvRow(key: k)) }
                                }
                            }
                        }
                        .fixedSize()
                    }
                } header: {
                    Text("Backend credentials")
                } footer: {
                    Text("Environment variables passed to restic for the destination above.")
                }
                if !restoreOnly {
                    Section("Schedule") { ScheduleEditor(schedule: $plan.schedule) }
                    Section("Keep") { RetentionEditor(r: $plan.retention) }
                }
                Section {
                    DisclosureGroup("Advanced") {
                        VStack(alignment: .leading, spacing: 10) {
                            labelled("Extra restic flags", "One argument per line, e.g. -o then sftp.args=…") {
                                TextEditor(text: $flagsText).font(.callout.monospaced()).frame(height: 44)
                            }
                            if !restoreOnly {
                                labelled("Tags", "Also tag new snapshots with these (comma-separated), and treat existing snapshots carrying all of them as this backup's. Use this to adopt backups made before macrest.") {
                                    TextField("", text: $tagsText, prompt: Text("laptop")).textFieldStyle(.roundedBorder)
                                }
                                labelled("Warn after (hours)", "Alert when the repository has no snapshot newer than this. Leave empty to derive it from the schedule (currently \(Int(plan.schedule.expectedWindowHours)) h).") {
                                    TextField("", text: $overdueText, prompt: Text("automatic")).textFieldStyle(.roundedBorder).frame(width: 120)
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                }
                if let s = status { Text(s).font(.callout).textSelection(.enabled) }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("Test Connection") { test() }.disabled(busy || plan.repo.uri.isEmpty)
                if needsInit { Button("Initialize Repository") { initialize() }.disabled(busy) }
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    app.savePlan(assemble(), stored: stored())
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid)
            }
            .padding()
        }
        .frame(width: 640, height: 820)
        .onAppear {
            guard !isNew else { return }
            let repo = plan.repo
            pwRow = EnvRow(key: "password", source: repo.password,
                           storedValue: repo.password == .stored ? (Keychain.loadValue(account: repo.key + "/password") ?? "") : "")
            var values: [String: String] = [:]
            for (k, src) in repo.env where src == .stored {
                values[k] = Keychain.loadValue(account: repo.key + "/env/" + k) ?? ""
            }
            envRows = repo.env.keys.sorted().map { EnvRow(key: $0, source: repo.env[$0]!, storedValue: values[$0] ?? "") }
        }
    }

    private func test() {
        busy = true; status = nil; needsInit = false
        let p = assemble(), r = p.repo, s = stored()
        if !p.setupCommand.isEmpty || !p.teardownCommand.isEmpty {
            // Same preflight as a real run: setup, the checks, teardown.
            Task {
                let problem = await app.preflight(p, s) { status = $0.label + "…" }
                busy = false
                status = problem.map { "Couldn’t start · " + $0 } ?? "Ready: setup, destination and repository all check out."
                needsInit = problem?.contains("needs initializing") == true
            }
            return
        }
        Task {
            let res = await app.probe(r, s)
            busy = false
            switch res {
            case .ok: status = "Connected."
            case .notInitialized: status = "No repository at that location yet."; needsInit = true
            case .failed(let m): status = m
            }
        }
    }

    private func initialize() {
        busy = true
        let r = assemble().repo, s = stored()
        Task {
            do { try await app.initRepo(r, s); status = "Repository initialized."; needsInit = false } catch {
                status = error.localizedDescription
            }
            busy = false
        }
    }

    @ViewBuilder private func labelled<C: View>(_ title: String, _ help: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.subheadline.weight(.medium))
            content()
            Text(help).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func addExcludeFiles() {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowsMultipleSelection = true
        p.showsHiddenFiles = true
        guard p.runModal() == .OK else { return }
        excludeFilesText = (lines(excludeFilesText) + p.urls.map(\.path)).joined(separator: "\n")
    }

    private func addFolders() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = true
        p.allowsMultipleSelection = true
        guard p.runModal() == .OK else { return }
        let add = p.urls.map(\.path)
        pathsText = (lines(pathsText) + add).joined(separator: "\n")
    }
}

struct ScheduleEditor: View {
    @Binding var schedule: Schedule

    private var time: Binding<Date> {
        Binding(
            get: { Calendar.current.date(from: DateComponents(hour: schedule.hour, minute: schedule.minute)) ?? Date() },
            set: { d in
                let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                schedule.hour = c.hour ?? 0
                schedule.minute = c.minute ?? 0
            })
    }

    private func dayBinding(_ d: Int) -> Binding<Bool> {
        Binding(
            get: { schedule.weekdays.contains(d) },
            set: { on in if on { schedule.weekdays.insert(d) } else { schedule.weekdays.remove(d) } })
    }

    var body: some View {
        Picker("Frequency", selection: $schedule.kind) {
            ForEach(Schedule.Kind.allCases) { Text($0.label).tag($0) }
        }
        .onChange(of: schedule.kind) { old, new in
            // The hourly offset is an implementation detail: assign it on entering hourly, clear it on leaving.
            if new == .hourly { schedule.minute = Schedule.jitteredMinute() }
            else if old == .hourly { schedule.minute = 0 }
        }
        switch schedule.kind {
        case .hourly:
            EmptyView()
        case .daily:
            HStack {
                ForEach(0..<7, id: \.self) { d in
                    Toggle(Schedule.dayNames[d], isOn: dayBinding(d)).toggleStyle(.button)
                }
            }
            DatePicker("Time", selection: time, displayedComponents: .hourAndMinute)
        case .monthly:
            Stepper("Day of month: \(schedule.day)", value: $schedule.day, in: 1...28)
            DatePicker("Time", selection: time, displayedComponents: .hourAndMinute)
        case .interval:
            Picker("Every", selection: $schedule.intervalHours) {
                ForEach(Schedule.intervalChoices, id: \.self) { Text("\($0) hours").tag($0) }
            }
            DatePicker("Starting at", selection: time, displayedComponents: .hourAndMinute)
        }
        Text(schedule.isValid ? detail : "Pick at least one day").font(.caption).foregroundStyle(.secondary)
    }

    private var detail: String {
        schedule.kind == .hourly ? "Every hour" : schedule.summary
    }
}

/// Retention as a strategy first: pick a policy, see what it means; the raw counts are only for "Custom".
struct RetentionEditor: View {
    @Binding var r: Retention
    @State private var custom: Bool

    struct Preset: Identifiable {
        let id: String, name: String, blurb: String, value: Retention
    }
    static let presets: [Preset] = [
        .init(id: "all", name: "Keep everything", blurb: "Nothing is ever deleted. The repository grows without bound.",
              value: Retention(keepDaily: nil, keepWeekly: nil, keepMonthly: nil)),
        .init(id: "recent", name: "Most recent 30", blurb: "Only the 30 newest snapshots.",
              value: Retention(keepLast: 30, keepDaily: nil, keepWeekly: nil, keepMonthly: nil)),
        .init(id: "balanced", name: "Balanced", blurb: "Daily for a week, weekly for a month, monthly for a year.",
              value: Retention()),
        .init(id: "graduated", name: "Time Machine style", blurb: "Hourly for a day, daily for a month, weekly for 3 months, monthly for 2 years.",
              value: Retention(keepHourly: 24, keepDaily: 30, keepWeekly: 12, keepMonthly: 24)),
    ]

    init(r: Binding<Retention>) {
        _r = r
        _custom = State(initialValue: !Self.presets.contains { $0.value == r.wrappedValue })
    }

    private var selection: Binding<String> {
        Binding(
            get: { custom ? "custom" : (Self.presets.first { $0.value == r }?.id ?? "custom") },
            set: { id in
                if let p = Self.presets.first(where: { $0.id == id }) { custom = false; r = p.value } else { custom = true }
            })
    }

    private func count(_ label: String, _ b: Binding<Int?>) -> some View {
        let n = Binding<Int>(get: { b.wrappedValue ?? 0 }, set: { b.wrappedValue = $0 > 0 ? $0 : nil })
        return Stepper(value: n, in: 0...9999) {
            HStack {
                Text(label)
                Spacer()
                Text(n.wrappedValue == 0 ? "off" : String(n.wrappedValue)).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    var body: some View {
        Picker("Strategy", selection: selection) {
            ForEach(Self.presets) { Text($0.name).tag($0.id) }
            Text("Custom").tag("custom")
        }
        if custom {
            count("Newest snapshots", $r.keepLast)
            count("Hourly", $r.keepHourly)
            count("Daily", $r.keepDaily)
            count("Weekly", $r.keepWeekly)
            count("Monthly", $r.keepMonthly)
            count("Yearly", $r.keepYearly)
            Text("Each count keeps that many of the newest snapshots per period. Off means that rule is not applied.")
                .font(.caption).foregroundStyle(.secondary)
        } else if let p = Self.presets.first(where: { $0.value == r }) {
            Text(p.blurb).font(.caption).foregroundStyle(.secondary)
        }
        if !r.isEmpty {
            Text("Older snapshots are deleted and space is reclaimed after each backup, for this plan's snapshots only.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
