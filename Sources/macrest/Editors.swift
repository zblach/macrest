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
    /// A value is already saved for this slot: an empty field keeps it. Only then does the placeholder say so.
    var hasSaved = false
    var simple = false
    @State private var changeSource = false
    /// Generic-password items (service + account only; secrets are never read), loaded once per field.
    @State private var items: [(service: String, account: String)] = []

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
        if simple && row.kind == .stored && !changeSource {
            Button("Use another password source…") { changeSource = true }.buttonStyle(.link)
        } else {
            Picker("Source", selection: $row.kind) {
                ForEach(EnvRow.Kind.allCases.filter { allowNone || $0 != .none }) { Text($0.rawValue).tag($0) }
            }
        }
        switch row.kind {
        case .stored: field(valueLabel, $row.value, prompt: hasSaved ? "saved — type to replace" : valueLabel.lowercased(), secure: true)
        case .keychain:
            // A Keychain item is service + account together; it is picked, never typed, so the link can't break.
            LabeledContent("Item") {
                HStack(spacing: 8) {
                    if row.service.isEmpty {
                        itemMenu("Choose an Item…")
                    } else {
                        Text(KeychainLabel.label(service: row.service, account: row.account, among: items))
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            .help("Keychain item “\(row.service)”, account “\(row.account)”")
                        if !items.isEmpty && !items.contains(where: { $0.service == row.service && $0.account == row.account }) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                .help("No such item in your Keychain")
                        }
                        itemMenu("Change…")
                    }
                }
            }
            .onAppear { if items.isEmpty { items = Commands.bundled().keychainItems() } }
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

    private func itemMenu(_ title: String) -> some View {
        Menu(title) {
            if items.isEmpty { Text("No passwords found in your Keychain") }
            ForEach(Array(items.prefix(300).enumerated()), id: \.offset) { _, it in
                Button(KeychainLabel.label(service: it.service, account: it.account, among: items)) {
                    row.service = it.service; row.account = it.account
                }
            }
        }
        .fixedSize()
    }
}

/// The Test Connection light: a small LED like a stoplight, with a word beside it (colour is never the only signal).
struct ConnectionLED: View {
    let state: ConnectionLight.State
    var step: String?
    var connectedText = "Connected"
    @State private var showError = false

    private var look: (Color, String) {
        switch state {
        case .untested: return (.orange, "Untested")
        case .testing: return (.secondary, step ?? "Testing…")
        case .connected: return (.green, connectedText)
        case .empty: return (.orange, "No backups here yet")
        case .failed(let m): return (.red, m.split(separator: "\n").first.map(String.init) ?? m)
        }
    }

    var body: some View {
        let (color, text) = look
        HStack(spacing: 6) {
            if state == .testing {
                ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 10, height: 10)
            } else {
                Circle().fill(color).frame(width: 9, height: 9)
                    .shadow(color: color.opacity(0.7), radius: 2)
                    .overlay(Circle().strokeBorder(.black.opacity(0.15), lineWidth: 0.5))
            }
            Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
        }
        .frame(maxWidth: 260, alignment: .leading)
        .contentShape(Rectangle())
        .help({ if case .failed(let m) = state { return m } else { return "" } }())
        .onTapGesture { if case .failed = state { showError = true } }
        .popover(isPresented: $showError, arrowEdge: .top) {
            if case .failed(let m) = state {
                Text(m).font(.callout).textSelection(.enabled).padding(12).frame(width: 360, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Connection: " + text)
    }
}


private func lines(_ s: String) -> [String] {
    s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
}

struct PlanEditor: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    private let isNew: Bool
    @State private var plan: Plan
    @State private var pathsText: String
    @State private var excludesText: String
    @State private var excludeFilesText: String
    @State private var tagsText: String
    @State private var adoptionText: String
    @State private var flagText: String
    @State private var rotation: [String] = []
    @State private var loadedRotation = false
    @State private var addingRotation = false
    @State private var suggestions: Set<String>
    @State private var adoptionPreview: String?
    @State private var initialAdoption: String
    @State private var overdueText: String
    /// The repository sheet: an existing one to edit, or a new one.
    @State private var repoSheet: Repo?
    @State private var light = ConnectionLight()
    @State private var step: String?
    @State private var optionsOpen = false
    /// What the last Test found that won't stop a backup but is worth knowing (sparse images, other volumes).
    @State private var accessIssue: AccessIssue?
    @State private var headsUps: [HeadsUp.Item] = []
    private static let newRepoTag = "\u{0}new"

    init(plan: Plan) {
        isNew = plan.id.isEmpty
        var plan = plan
        if plan.id.isEmpty {
            plan.oneFileSystem = true
        }
        if plan.schedule.kind == .daily && !plan.schedule.runsEveryDay { plan.schedule.kind = .weekly }
        let previous = plan.excludePreset.flatMap(ExcludePreset.load)?.entries.map(\.pattern).filter { !plan.presetDisabled.contains($0) } ?? []
        _suggestions = State(initialValue: Set(plan.selectedExclusions ?? previous))
        _flagText = State(initialValue: plan.backupFlags.joined(separator: "\n"))
        let adoption = (plan.adoptionTags ?? plan.extraTags).joined(separator: ", ")
        _adoptionText = State(initialValue: adoption)
        _initialAdoption = State(initialValue: adoption)
        _plan = State(initialValue: plan)
        _pathsText = State(initialValue: plan.paths.joined(separator: "\n"))
        _excludesText = State(initialValue: plan.excludes.joined(separator: "\n"))
        _excludeFilesText = State(initialValue: plan.excludeFiles.joined(separator: "\n"))
        _tagsText = State(initialValue: plan.extraTags.joined(separator: ", "))
        _overdueText = State(initialValue: plan.expectedWithinHours.map { String(Int($0)) } ?? "")
    }

    private static let homePreset = ExcludePreset.load(ExcludePreset.macOSHome)
    private var allDestinations: [String] { [plan.repositoryID] + rotation }
    private var canConnect: Bool {
        lines(pathsText).contains { MountedVolumes.root($0) != nil } ||
        allDestinations.allSatisfy { MountedVolumes.root(app.config.repository($0)?.uri ?? "") != nil }
    }

    private var nameProblem: String? {
        app.config.nameProblem(plan.name, planID: plan.id)
    }

    private var valid: Bool {
        !plan.name.trimmingCharacters(in: .whitespaces).isEmpty && nameProblem == nil && app.config.repository(plan.repositoryID) != nil
            && !lines(pathsText).isEmpty && plan.schedule.isValid
            && (plan.schedule.kind != .connected || canConnect)
            && (overdueText.isEmpty || (1...876000).contains(Int(overdueText) ?? 0))
            && Plan.flagProblem(lines(flagText)) == nil
            && (adoptionText == initialAdoption || adoptionText.isEmpty || adoptionPreview != nil)
            && Set(allDestinations).count == allDestinations.count
            && !assemble().extraTags.contains { $0.hasPrefix("plan:") || $0.hasPrefix("plan-id:") }
    }

    private func assemble() -> Plan {
        var p = plan
        if let r = app.config.repository(p.repositoryID) { p.repo = r }
        p.name = p.name.trimmingCharacters(in: .whitespacesAndNewlines)
        p.paths = lines(pathsText)
        p.volumeIDs = p.volumeIDs.filter { p.paths.contains($0.key) }
        p.excludes = lines(excludesText)
        p.excludeFiles = lines(excludeFilesText)
        p.selectedExclusions = suggestions.sorted()
        p.excludePreset = nil
        p.presetDisabled = []
        p.backupFlags = lines(flagText)
        p.adoptionTags = adoptionText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        p.extraTags = tagsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let h = Double(overdueText.trimmingCharacters(in: .whitespaces)), h > 0 { p.expectedWithinHours = h } else { p.expectedWithinHours = nil }
        return p
    }

    /// Picker selection; choosing "Add Destination…" opens the sheet and leaves the selection where it was.
    private var repoChoice: Binding<String> {
        Binding(get: { plan.repositoryID }, set: { v in
            if v == Self.newRepoTag { repoSheet = Repo() } else { plan.repositoryID = v }
        })
    }

    /// Fingerprint of everything the plan's test depends on; any change makes the light untested again.
    private var inputsKey: Int {
        var h = Hasher()
        let p = assemble()
        h.combine(p)
        return h.finalize()
    }

    var body: some View {
        EditorSheet(light: light, step: step, connectedText: "Ready to back up", testTitle: "Test",
                    optionsCaption: "Source paths, snapshot tags and backup arguments.",
                    optionsOpen: $optionsOpen, saveTitle: "Save", canTest: valid, canSave: valid, busy: light.state == .testing,
                    width: 600, height: 700, test: test, save: {
                        var saved = assemble()
                        let volumes = MountedVolumes.current()
                        for path in saved.paths where saved.volumeIDs[path] == nil { saved.volumeIDs[path] = volumes.identity(path) }
                        app.savePlan(saved, offerTest: light.state == .untested, rotation: rotation)
                        return true
                    }) {
            Section {
                TextField("Name", text: $plan.name, prompt: Text("e.g. Documents"))
                if let p = nameProblem { Text(p).font(.caption).foregroundStyle(.red) }
            }
            Section("What to back up") {
                ForEach(Array(lines(pathsText).enumerated()), id: \.offset) { index, path in
                    HStack {
                        Label(path, systemImage: "folder").lineLimit(1).truncationMode(.middle).help(path)
                        Spacer()
                        Button("Remove", systemImage: "minus.circle") {
                            var paths = lines(pathsText)
                            if paths.indices.contains(index) { paths.remove(at: index) }
                            pathsText = paths.joined(separator: "\n")
                        }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                Button("Add Files or Folders…", systemImage: "folder.badge.plus", action: addFolders)
                Toggle("Stay on each source’s volume", isOn: $plan.oneFileSystem)
                    .help("Skip other disks and network mounts inside the selected folders.")
            }
            exclusions
            Section {
                if app.config.repositories.isEmpty {
                    Button("Choose Drive or Folder…", systemImage: "externaldrive") { chooseDestinationFolder() }
                    Button("Server or Cloud Storage…", systemImage: "cloud") { repoSheet = Repo(uri: "sftp::") }
                } else {
                    LabeledContent("Destination") {
                        HStack {
                            Picker("", selection: repoChoice) {
                                if plan.repositoryID.isEmpty { Text("Choose…").tag("") }
                                ForEach(app.config.repositories.filter { !rotation.contains($0.ref) }, id: \.ref) { r in Text(r.displayName).tag(r.ref) }
                                Divider()
                                Text("Add Destination…").tag(Self.newRepoTag)
                            }
                            .labelsHidden()
                            Button(app.config.repository(plan.repositoryID)?.hasHooks == true ? "Review…" : "Edit…") { repoSheet = app.config.repository(plan.repositoryID) }
                                .disabled(app.config.repository(plan.repositoryID) == nil)
                        }
                    }
                }
                if !plan.repositoryID.isEmpty { rotationFields }
            } header: {
                Text("Where to")
            } footer: {
                if let r = app.config.repository(plan.repositoryID) {
                    let others = app.config.plans(using: r.ref).filter { $0.id != plan.id }.map(\.name)
                    Text(r.uri).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    if !others.isEmpty { Text("Also used by " + others.joined(separator: ", ")) }
                    if r.hasHooks { Text(Repo.reviewMessage).foregroundStyle(.orange) }
                } else {
                    Text("Choose a drive, a folder or online storage. You can use the same destination for several backups.")
                }
            }
            scheduleFields
            if !headsUps.isEmpty {
                Section {
                    ForEach(HeadsUp.summary(headsUps), id: \.self) { Text($0).font(.callout) }
                    ForEach(headsUps, id: \.path) { item in
                        HStack {
                            Text(item.path).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).help(item.path)
                            Spacer()
                            if item.kind == .sparse {
                                Text("\(ActivityTracker.size(item.logical)) · \(ActivityTracker.size(item.onDisk)) on disk")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Button("Exclude") { exclude(item.path) }.controlSize(.small)
                        }
                    }
                } header: {
                    Label("Heads-up", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } footer: {
                    Text("Sparse disk images take almost no space but restic reads every byte, so they make backups slow. Exclude adds the path to this backup’s excludes.")
                }
            }
            Section("Keep") {
                RetentionEditor(r: $plan.retention)
                Toggle("Pause retention and keep all snapshots", isOn: $plan.retentionPaused)
            }
        } options: {
            options
        } extraButtons: {
            if case .failed = light.state, accessIssue == .folders {
                Button("Open Files & Folders…") { NSWorkspace.shared.open(Privacy.filesAndFoldersURL) }
            }
            if case .failed = light.state, accessIssue == .fullDisk {
                // The one-time fix, right where the test said so: add macrest-run to Full Disk Access.
                Button("Open Privacy & Security…") { NSWorkspace.shared.open(Privacy.settingsURL) }
                Button("Show macrest-run") { NSWorkspace.shared.activateFileViewerSelecting([app.runnerURL]) }
            }
        }
        .onChange(of: plan.repositoryID) { _, _ in adoptionPreview = nil }
        .onChange(of: inputsKey) { _, k in light.inputsChanged(k) }
        .onAppear {
            if !loadedRotation {
                rotation = app.config.rotation(for: plan).filter { $0.id != plan.id }.map(\.repositoryID)
                loadedRotation = true
            }
        }
        .onAppear { if DemoLaunch.autoTest { DispatchQueue.main.async { test() } } }
        .sheet(item: $repoSheet, onDismiss: { addingRotation = false }) { r in
            RepositoryEditor(repo: r, isNew: app.config.repository(r.ref) == nil) { saved in
                if addingRotation {
                    if !allDestinations.contains(saved.ref) { rotation.append(saved.ref) }
                } else { plan.repositoryID = saved.ref }
            }.environmentObject(app)
        }
    }

    private func exclude(_ path: String) {
        if !lines(excludesText).contains(path) { excludesText = (lines(excludesText) + [path]).joined(separator: "\n") }
        headsUps.removeAll { $0.path == path || $0.path.hasPrefix(path + "/") }
    }

    /// The plan's test: the runner's preflight on the edited plan (destination, server, password, sources).
    /// Test is already an explicit, interactive request. Let the runner check current access.
    private func test() {
        step = nil
        accessIssue = nil
        headsUps = []
        let key = inputsKey
        light.begin(key)
        let p = assemble()
        Task {
            let problem = await app.testPlan(p, access: { issue in Task { @MainActor in accessIssue = issue } }, step: { s in Task { @MainActor in step = s } },
                                             headsUp: { item in Task { @MainActor in headsUps.append(item) } })
            light.finish(key, error: problem)
            step = nil
        }
    }

    /// Everything that has a sensible default, folded away so a new backup is four decisions.
    @ViewBuilder private var options: some View {
        VStack(alignment: .leading, spacing: 12) {
            labelled("Source paths", "One file or folder per line.") {
                TextEditor(text: $pathsText).font(.callout.monospaced()).frame(height: 60)
            }
            labelled("Snapshot tags", "Comma-separated labels for new snapshots. Names beginning with plan: or plan-id: are reserved.") {
                TextField("", text: $tagsText, prompt: Text("laptop")).textFieldStyle(.roundedBorder)
            }
            DisclosureGroup("Adopt existing snapshots") {
                Text("Count this Mac’s older snapshots with all these tags toward backup health. This does not change retention.")
                TextField("Matching tags", text: $adoptionText).onChange(of: adoptionText) { _, _ in adoptionPreview = nil }
                Button("Preview Matches") { previewAdoption() }.disabled(adoptionText.isEmpty || plan.repositoryID.isEmpty)
                if let preview = adoptionPreview { Text(preview) }
            }
            labelled("Backup arguments", "Only for this backup. One per line. Supports --force, --ignore-ctime, --ignore-inode, --with-atime, --no-scan and --read-concurrency=N.") {
                TextEditor(text: $flagText).font(.callout.monospaced()).frame(height: 40)
                if let issue = Plan.flagProblem(lines(flagText)) { Text(issue).foregroundStyle(.red) }
            }
        }
    }

    private func previewAdoption() {
        let draft = assemble()
        let input = adoptionText
        Task {
            do {
                let snapshots = try await app.snapshots(draft)
                guard input == adoptionText, draft.repositoryID == plan.repositoryID else { return }
                let matches = snapshots.filter { snap in
                    let tags = snap.tags ?? []
                    return !tags.contains { $0.hasPrefix("plan-id:") } && !(draft.adoptionTags ?? []).isEmpty
                        && (draft.adoptionTags ?? []).allSatisfy(tags.contains) && app.identity.all.contains(snap.hostname)
                }
                adoptionPreview = "\(matches.count) matches · " + matches.prefix(4).map { String($0.id.prefix(8)) }.joined(separator: ", ")
            } catch { app.alert = error.localizedDescription }
        }
    }

    @ViewBuilder private var rotationFields: some View {
        ForEach(rotation, id: \.self) { ref in
            HStack {
                Label(app.config.repository(ref)?.displayName ?? ref, systemImage: "externaldrive")
                Spacer()
                Button("Remove") { rotation.removeAll { $0 == ref } }
            }
        }
        Menu("Add Rotation Destination…") {
            ForEach(app.config.repositories.filter { !allDestinations.contains($0.ref) }, id: \.ref) { repo in
                Button(repo.displayName) { rotation.append(repo.ref) }
            }
            Button("New Destination…") { addingRotation = true; repoSheet = Repo() }
        }
        if !rotation.isEmpty {
            Text("Each available destination gets its own history and reminders. Edits apply to all except Test, adoption and retention pause, which use the selected destination.").font(.caption)
        }
    }

    private var scheduleFields: some View {
        Section("Schedule") {
            ScheduleEditor(schedule: $plan.schedule)
            if plan.schedule.kind == .connected && !canConnect {
                Text("Choose a source or destination on a mounted drive.").foregroundStyle(.orange)
            }
            if plan.schedule.isCalendar {
                Toggle("Notify 5 minutes before starting", isOn: $plan.askFirst)
                    .help("Run, postpone or skip. With no answer the backup runs as scheduled.")
            }
            HStack {
                Text(plan.schedule.isCalendar ? "Warn after" : "Remind after")
                Spacer()
                TextField("", text: $overdueText, prompt: Text(plan.schedule.isCalendar ? "Automatic (\(Int(plan.schedule.expectedWindowHours)))" : "Off"))
                    .frame(width: 140).textFieldStyle(.roundedBorder)
                Text("hours").foregroundStyle(.secondary)
            }
            if !overdueText.isEmpty && !(1...876000).contains(Int(overdueText) ?? 0) {
                Text("Enter a whole number of hours from 1 to 876000.").foregroundStyle(.red)
            }
        }
    }

    private var exclusions: some View {
        Section("Exclusions") {
            Toggle("Skip folders marked as caches", isOn: $plan.excludeCaches)
                .help("Skip contents of folders with a valid CACHEDIR.TAG file.")
            Text("Some apps mark temporary files as safe to skip. Other caches can be selected below.").font(.caption).foregroundStyle(.secondary)
            if let preset = Self.homePreset {
                DisclosureGroup("Suggested exclusions (\(suggestions.count) selected)") {
                    ForEach(preset.entries, id: \.pattern) { item in
                        Toggle(isOn: Binding(get: { suggestions.contains(item.pattern) }, set: { on in
                            if on { suggestions.insert(item.pattern) } else { suggestions.remove(item.pattern) }
                        })) {
                            VStack(alignment: .leading) {
                                Text(ExcludePreset.display(item.pattern)).lineLimit(2)
                                Text(item.reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
            DisclosureGroup("Excluded files and folders (\(lines(excludesText).count))") {
                TextEditor(text: $excludesText).font(.callout.monospaced()).frame(height: 60)
                Button("Add Exclusion…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = true
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = true
                    if panel.runModal() == .OK { for url in panel.urls { exclude(url.path) } }
                }
                Text("One path or restic pattern per line.").font(.caption)
            }
            DisclosureGroup("Pattern files (\(lines(excludeFilesText).count))") {
                TextEditor(text: $excludeFilesText).font(.callout.monospaced()).frame(height: 40)
                Button("Choose File…", action: addExcludeFiles)
            }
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

    private func chooseDestinationFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose Destination"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        if let saved = app.config.repositories.first(where: { $0.uri == folder.path }) {
            plan.repositoryID = saved.ref
        } else {
            repoSheet = Repo(name: folder.lastPathComponent, uri: folder.path)
        }
    }

    private func addFolders() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = true
        p.allowsMultipleSelection = true
        guard p.runModal() == .OK else { return }
        if plan.name.isEmpty, let first = p.urls.first { plan.name = first.lastPathComponent }
        pathsText = (lines(pathsText) + p.urls.map(\.path)).joined(separator: "\n")
    }
}

@ViewBuilder func labelled<C: View>(_ title: String, _ help: String, @ViewBuilder _ content: () -> C) -> some View {
    VStack(alignment: .leading, spacing: 3) {
        Text(title).font(.subheadline.weight(.medium))
        content()
        Text(help).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

extension Repo: Identifiable {}  // `id` (empty for an unsaved repository)

/// Shared destination editor, also presented inside New Backup.
struct RepositoryEditor: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    private let isNew: Bool
    private let onSave: (Repo) -> Void
    @State private var repo: Repo
    @State private var location: RepoLocation
    @State private var flagsText: String
    @State private var reviewedScripts = false
    @State private var pwRow: EnvRow
    /// The kind's credentials (B2 account, S3 keys, …): main form. `envRows` are any other variables: Options.
    @State private var credRows: [EnvRow]
    @State private var envRows: [EnvRow]
    @State private var light = ConnectionLight()
    @State private var connectedText = "Connected"
    @State private var step: String?
    @State private var initializing = false
    @State private var optionsOpen = DemoLaunch.openOptions
    private var busy: Bool { initializing || light.state == .testing }

    init(repo: Repo, isNew: Bool, onSave: @escaping (Repo) -> Void = { _ in }) {
        self.isNew = isNew
        self.onSave = onSave
        _repo = State(initialValue: repo)
        _location = State(initialValue: RepoLocation(uri: repo.uri))
        _flagsText = State(initialValue: repo.flags.joined(separator: "\n"))
        // Stored values are never read back into the app (only macrest-run reads secrets): fields start empty,
        // and empty means keep what is saved.
        _pwRow = State(initialValue: EnvRow(key: "password", source: repo.password, storedValue: ""))
        let known = Set(RepoLocation.Backend.allCases.flatMap { $0.credentials.map(\.key) })
        _credRows = State(initialValue: repo.env.keys.sorted().filter { known.contains($0) }
            .map { EnvRow(key: $0, source: repo.env[$0]!, storedValue: "") })
        _envRows = State(initialValue: repo.env.keys.sorted().filter { !known.contains($0) }
            .map { EnvRow(key: $0, source: repo.env[$0]!, storedValue: "") })
    }

    /// The row for one of the kind's credentials, created on first use (a typed value is the default source).
    private func credRow(_ key: String) -> Binding<EnvRow> {
        if !credRows.contains(where: { $0.key == key }) {
            DispatchQueue.main.async { if !credRows.contains(where: { $0.key == key }) { credRows.append(EnvRow(key: key)) } }
        }
        return Binding(get: { credRows.first { $0.key == key } ?? EnvRow(key: key) },
                       set: { v in if let i = credRows.firstIndex(where: { $0.key == key }) { credRows[i] = v } else { credRows.append(v) } })
    }

    /// The credentials of the current kind that will be saved: required ones always, optional ones once filled in.
    private var activeCreds: [EnvRow] {
        location.backend.credentials.compactMap { c in
            guard let r = credRows.first(where: { $0.key == c.key }) else { return nil }
            return c.required || r.kind != .none && !(r.kind == .stored && r.value.isEmpty && repo.env[c.key] != .stored) ? r : nil
        }
    }

    private func configured(_ r: EnvRow) -> Bool {
        switch r.kind {
        case .none: return false
        case .stored: return !r.value.isEmpty || repo.env[r.key] == .stored  // empty keeps a saved value
        case .keychain: return !r.service.isEmpty
        case .command, .file: return !r.value.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    /// Required credentials of the kind that are not set yet (Save waits for them).
    private var missingCreds: [String] {
        location.backend.credentials.filter { c in c.required && !(credRows.first { $0.key == c.key }.map(configured) ?? false) }.map(\.label)
    }

    private func assemble() -> Repo {
        var r = repo
        if !isNew && r.id.isEmpty { r.id = repo.ref }
        if isNew && r.id.isEmpty { r.id = StableID.new() }
        r.uri = location.uri.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.name.trimmingCharacters(in: .whitespaces).isEmpty { r.name = "" }
        if r.uri != repo.uri || r.volumeID == nil {
            r.volumeID = MountedVolumes.root(r.uri) == nil ? nil : MountedVolumes.current().identity(r.uri)
        }
        r.flags = lines(flagsText)
        r.password = pwRow.source
        // Extra variables without a name or a value are dropped (an empty typed value keeps one already saved).
        let extras = envRows.filter { r in
            !r.key.trimmingCharacters(in: .whitespaces).isEmpty && (r.kind != .stored || !r.value.isEmpty || repo.env[r.key] == .stored)
                && (r.kind == .stored || configured(r))
        }
        r.env = Dictionary((activeCreds + extras).map { ($0.key, $0.source) }, uniquingKeysWith: { _, b in b })
        if reviewedScripts { r.removeLegacyHooks() }
        return r
    }

    private func stored() -> StoredSecrets {
        StoredSecrets(password: pwRow.kind == .stored && !pwRow.value.isEmpty ? pwRow.value : nil,
                      env: Dictionary((activeCreds + envRows).filter { !$0.key.isEmpty && $0.kind == .stored && !$0.value.isEmpty }.map { ($0.key, $0.value) },
                                      uniquingKeysWith: { _, b in b }))
    }

    /// Fingerprint of everything Test Connection depends on; any change makes the light untested again.
    private var inputsKey: Int {
        var h = Hasher()
        var r = assemble(); r.id = ""; r.name = ""; r.browseAhead = nil
        h.combine(r); h.combine(stored())
        return h.finalize()
    }

    private var duplicate: Repo? {
        let uri = location.uri.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = assemble().volumeID
        return app.config.repositories.first {
            $0.ref != repo.ref && $0.uri == uri && !uri.isEmpty && (id == nil || $0.volumeID == nil || $0.volumeID == id)
        }
    }
    private var valid: Bool {
        func filled(_ value: String) -> Bool { !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        switch location.backend {
        case .sftp: guard filled(location.host), filled(location.path) else { return false }
        case .s3, .b2, .rclone: guard filled(location.bucket) else { return false }
        case .rest, .other: guard filled(location.url) else { return false }
        case .local: guard filled(location.path) else { return false }
        }
        return assemble().argumentProblem == nil && missingCreds.isEmpty &&
        (!repo.hasHooks || reviewedScripts) && duplicate == nil && (!isNew || pwRow.kind == .none || configured(pwRow))
    }

    var body: some View {
        EditorSheet(light: light, step: step, connectedText: connectedText, testTitle: "Test Connection",
                    optionsCaption: "Snapshot browsing, environment variables and extra restic flags.",
                    optionsOpen: $optionsOpen, saveTitle: isNew ? "Add" : "Save", canTest: valid, canSave: valid, busy: busy,
                    width: 600, height: 620, test: test, save: {
                        let r = assemble()
                        guard app.saveRepository(r, stored: stored()) else { return false }
                        onSave(r); return true
                    }) {
            if repo.hasHooks {
                Section("Review required") {
                    Text("Backups are paused. Arrange mounting outside macrest and verify the destination below before resuming.")
                    DisclosureGroup("Previous scripts") {
                        Text([repo.setupCommand, repo.teardownCommand].filter { !$0.isEmpty }.joined(separator: "\n"))
                            .font(.caption.monospaced()).textSelection(.enabled)
                    }
                    Toggle("Remove these scripts on save and allow backups without them", isOn: $reviewedScripts)
                }
            }
            let users = app.config.plans(using: repo.ref).map(\.name)
            if !users.isEmpty {
                Section("Used by") { Text("Changes affect " + users.joined(separator: ", ")) }
            }
            Section {
                TextField("Name", text: $repo.name, prompt: Text(location.uri.isEmpty ? "e.g. NAS pool" : location.uri))
                Picker("Kind", selection: $location.backend) {
                    ForEach(RepoLocation.Backend.allCases) { kind in
                        Text(kind == .local ? "Drive, folder or mounted share" : kind == .sftp ? "Remote server (SFTP)" : kind.rawValue).tag(kind)
                    }
                }
                locationFields
            } header: {
                Text(isNew ? "New destination" : "Destination")
            } footer: {
                if let match = duplicate {
                    Text("Already saved as \(match.displayName).")
                    if isNew { Button("Use \(match.displayName)") { onSave(match); dismiss() } }
                } else if location.backend == .local {
                    Text("Choose a folder on this Mac, an external drive or a connected network share.")
                } else if !location.uri.isEmpty { Text(location.uri).font(.caption.monospaced()).textSelection(.enabled) }
            }
            Section {
                SecretSourceFields(row: $pwRow, allowNone: true, valueLabel: "Password", hasSaved: repo.password == .stored && !isNew, simple: true)
            } header: {
                Text("Backup password")
            } footer: {
                if isNew { Text("Use the existing password or choose one for new storage. Keep a copy for recovery.") }
            }
            if !location.backend.credentials.isEmpty {
                Section {
                    ForEach(location.backend.credentials, id: \.key) { c in
                        Text(c.label + (c.required ? "" : " (optional)")).font(.subheadline.weight(.semibold))
                        SecretSourceFields(row: credRow(c.key), allowNone: !c.required, valueLabel: c.label,
                                           hasSaved: repo.env[c.key] == .stored)
                    }
                } header: {
                    Text("\(location.backend.rawValue) credentials")
                } footer: {
                    if !missingCreds.isEmpty { Text("Needed before saving: " + missingCreds.joined(separator: ", ")) }
                }
            }
        } options: {
            options
        } extraButtons: {
            if light.state == .empty { Button("Create Backup Storage") { initialize() }.disabled(busy) }
        }
        .onChange(of: inputsKey) { _, k in light.inputsChanged(k) }
        .onAppear { if DemoLaunch.autoTest { DispatchQueue.main.async { test() } } }
    }

    @ViewBuilder private var locationFields: some View {
        switch location.backend {
        case .local:
            LabeledContent("Folder") {
                HStack {
                    TextField("", text: $location.path, prompt: Text("/Volumes/Backup/restic")).textFieldStyle(.roundedBorder)
                    Button("Choose…", action: chooseFolder)
                }
            }
        case .sftp:
            TextField("Host", text: $location.host, prompt: Text("nas.local, or a Host from ~/.ssh/config"))
            TextField("User", text: $location.user, prompt: Text("optional"))
            TextField("Path", text: $location.path, prompt: Text("/tank/restic"))
        case .rest:
            TextField("URL", text: $location.url, prompt: Text("https://user:pass@host:8000/repo")) // betterleaks:allow
        case .s3:
            TextField("Endpoint", text: $location.host, prompt: Text("s3.amazonaws.com"))
            TextField("Bucket", text: $location.bucket)
            TextField("Path", text: $location.path, prompt: Text("optional"))
        case .b2:
            TextField("Bucket", text: $location.bucket)
            TextField("Path", text: $location.path, prompt: Text("restic"))
        case .rclone:
            TextField("Remote", text: $location.bucket, prompt: Text("a remote from rclone config"))
            TextField("Path", text: $location.path)
        case .other:
            TextField("Destination", text: $location.url, prompt: Text("azure:container:/path, gs:bucket:/path, …"))
        }
    }

    @ViewBuilder private var options: some View {
        VStack(alignment: .leading, spacing: 12) {
            labelled("Snapshot browsing", "Loading ahead reads folder metadata in the background. Large trees can increase transfer costs. Comparing a file or restoring it downloads its contents.") {
                Picker("Load ahead", selection: $repo.browseAhead) {
                    Text("On demand").tag(Repo.BrowseAhead?.none)
                    Text("One level ahead").tag(Repo.BrowseAhead?.some(.level))
                    Text("Entire folder tree").tag(Repo.BrowseAhead?.some(.tree))
                }.labelsHidden()
            }
            labelled("Extra environment variables", "Passed to restic as well, for backends or settings the form above doesn't cover.") {
                // One compact row per variable, by id (not by index), so removing any row, saved or not, is safe.
                // Nothing here is saved until Save; Cancel drops every change.
                VStack(spacing: 0) {
                    ForEach(envRows) { row in
                        EnvVarRow(row: Binding(get: { envRows.first { $0.id == row.id } ?? row },
                                               set: { v in if let i = envRows.firstIndex(where: { $0.id == row.id }) { envRows[i] = v } }),
                                  hasSaved: repo.env[row.key] == .stored) {
                            envRows.removeAll { $0.id == row.id }
                        }
                        Divider()
                    }
                }
                Button("Add Variable") { envRows.append(EnvRow()) }
            }
            labelled("Destination arguments", "Applied to every operation, including browsing, restoring and maintenance. One argument per line, e.g. -o then sftp.args=…") {
                if let issue = assemble().argumentProblem { Text(issue).foregroundStyle(.red) }
                TextEditor(text: $flagsText).font(.callout.monospaced()).frame(height: 40)
            }
        }
        .multilineTextAlignment(.leading)
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        guard p.runModal() == .OK, let u = p.url else { return }
        location.path = u.path
    }

    private func test() {
        step = nil
        let key = inputsKey
        light.begin(key)
        let r = assemble(), s = stored()
        Task {
            switch await app.testRepository(r, s, step: { s in Task { @MainActor in step = s } }) {
            case .existing(let n?, let hosts, _):
                connectedText = "Existing destination · \(n) snapshot" + (n == 1 ? "" : "s") + (hosts > 1 ? " · \(hosts) hosts" : "")
                light.finish(key, error: nil)
            case .existing(nil, _, let err):
                // Connected and the password is right, but listing failed: say so instead of showing 0.
                connectedText = "Existing destination · couldn’t list snapshots: " + (err ?? "unknown error")
                light.finish(key, error: nil)
            case .empty: light.finishEmpty(key)
            case .failed(let m): light.finish(key, error: m)
            }
            step = nil
        }
    }

    /// Only ever on an explicit click, after Test Connection found nothing there.
    private func initialize() {
        initializing = true
        let key = inputsKey
        let r = assemble(), s = stored()
        Task {
            light.begin(key)
            do {
                try await app.initRepo(r, s)
                connectedText = "Storage created · 0 snapshots"
                light.finish(key, error: nil)
            } catch { light.finish(key, error: error.localizedDescription) }
            initializing = false
        }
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
            if new == .daily { schedule.weekdays = Set(0..<7) }
            if new == .weekly && schedule.runsEveryDay { schedule.weekdays = [Calendar.current.component(.weekday, from: Date()) - 1] }
            if new == .hourly { schedule.minute = Schedule.jitteredMinute() }
            else if old == .hourly { schedule.minute = 0 }
        }
        switch schedule.kind {
        case .hourly:
            EmptyView()
        case .manual:
            Text("Only runs when you choose Back Up Now.").font(.caption)
        case .connected:
            Picker("Minimum interval", selection: Binding(get: { schedule.minimumHours ?? 24 }, set: { schedule.minimumHours = $0 })) {
                Text("Every connection").tag(0)
                ForEach([1, 6, 12, 24, 48, 168], id: \.self) { Text("\($0) hours").tag($0) }
            }
            Text("Runs when the required drives become available.").font(.caption)
        case .daily:
            DatePicker("Time", selection: time, displayedComponents: .hourAndMinute)
        case .weekly:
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
        if schedule.isCalendar { Text(schedule.isValid ? detail : "Pick at least one day").font(.caption).foregroundStyle(.secondary) }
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
        .init(id: "all", name: "Keep everything", blurb: "Nothing is ever deleted. The destination grows without bound.",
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

/// One extra environment variable on a single line: name | source | value or item | remove.
struct EnvVarRow: View {
    @Binding var row: EnvRow
    var hasSaved = false
    let onRemove: () -> Void
    @State private var items: [(service: String, account: String)] = []

    var body: some View {
        HStack(spacing: 8) {
            TextField("", text: $row.key, prompt: Text("NAME"))
                .textFieldStyle(.roundedBorder).font(.callout.monospaced()).multilineTextAlignment(.leading).frame(width: 170)
            Picker("", selection: $row.kind) {
                ForEach(EnvRow.Kind.allCases.filter { $0 != .none }) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden().frame(width: 110)
            Group {
                switch row.kind {
                case .stored:
                    SecureField("", text: $row.value, prompt: Text(hasSaved ? "saved — type to replace" : "value"))
                case .command:
                    TextField("", text: $row.value, prompt: Text("command that prints it")).font(.callout.monospaced())
                case .file:
                    TextField("", text: $row.value, prompt: Text("/path/to/file"))
                case .keychain:
                    Menu(row.service.isEmpty ? "Choose an Item…" : KeychainLabel.label(service: row.service, account: row.account, among: items)) {
                        if items.isEmpty { Text("No passwords found in your Keychain") }
                        ForEach(Array(items.prefix(300).enumerated()), id: \.offset) { _, it in
                            Button(KeychainLabel.label(service: it.service, account: it.account, among: items)) {
                                row.service = it.service; row.account = it.account
                            }
                        }
                    }
                    .onAppear { if items.isEmpty { items = Commands.bundled().keychainItems() } }
                case .none:
                    EmptyView()
                }
            }
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity)
            Button(role: .destructive, action: onRemove) { Image(systemName: "minus.circle.fill") }
                .buttonStyle(.borderless).foregroundStyle(.red).help("Remove \(row.key.isEmpty ? "this variable" : row.key)")
                .accessibilityLabel("Remove variable")
        }
        .padding(.vertical, 6)
    }
}

/// The sheet both editors share (DECISIONS 27): the form, a collapsible Options section, and a footer with the test
/// (button, light, word, reason), Cancel and Save. Save is enabled when the fields are valid; without a passing test it
/// asks "Save without a passing test?", so a destination that is offline right now can still be saved on purpose.
struct EditorSheet<Fields: View, Options: View, Extra: View>: View {
    let light: ConnectionLight
    var step: String?
    var connectedText = "Connected"
    var testTitle = "Test"
    var optionsCaption: String?
    @Binding var optionsOpen: Bool
    var saveTitle = "Save"
    var canTest = true
    var canSave = true
    var busy = false
    var width: CGFloat = 600
    var height: CGFloat = 620
    let test: () -> Void
    /// Returns true to close the sheet.
    let save: () -> Bool
    @ViewBuilder let fields: () -> Fields
    @ViewBuilder let options: () -> Options
    @ViewBuilder let extraButtons: () -> Extra
    @Environment(\.dismiss) private var dismiss
    @State private var confirmSave = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                Form {
                    fields()
                    if let caption = optionsCaption {
                        Section {
                            DisclosureGroup("Advanced Options", isExpanded: $optionsOpen) { options().padding(.top, 6) }
                        } footer: {
                            Text(caption)
                        }
                        .id("options")
                    }
                }
                .formStyle(.grouped)
                .onAppear {
                    if DemoLaunch.openOptions {
                        optionsOpen = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { proxy.scrollTo("options", anchor: .top) }
                    }
                }
            }
            Divider()
            HStack {
                Button(testTitle, action: test).disabled(busy || !canTest)
                ConnectionLED(state: light.state, step: step, connectedText: connectedText)
                extraButtons()
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saveTitle) {
                    if light.saveNeedsConfirmation { confirmSave = true } else if save() { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave || busy)
            }
            .padding()
        }
        .frame(width: width, height: height)
        .confirmationDialog("Save without a passing test?", isPresented: $confirmSave) {
            Button("Save Anyway") { if save() { dismiss() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(light.state == .untested ? "It hasn’t been tested since the last change." : "The last test didn’t pass. You can still save, for example when the destination is offline right now.")
        }
    }
}
