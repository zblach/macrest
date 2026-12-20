import AppKit
import SwiftUI
import MacrestCore

enum Selection: Hashable {
    case plan(String), repository(String), activity
}

struct ContentView: View {
    @EnvironmentObject var app: AppState
    @State private var selection: Selection?
    @State private var editing: Plan?
    @State private var editingRepo: Repo?
    @State private var deletingPlan: Plan?
    @State private var deletingRepo: Repo?

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section {
                    ForEach(app.config.plans) { p in
                        let h = app.health(of: p)
                        // HStack, not Label: Label pins the icon to the first text line, so it looks small and
                        // off-centre next to a two-line row. Centre it on the whole row instead.
                        HStack(spacing: 10) {
                            StatusSymbol(name: p.enabled ? h.symbol : Tone.paused.symbol, spinning: p.enabled && h.spins)
                                .font(.system(size: 19))
                                .foregroundStyle(p.enabled ? h.color : Tone.paused.color)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.id)
                                Text(app.live[p.id]?.step ?? (p.enabled ? p.schedule.summary : "Paused"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .tag(Selection.plan(p.id))
                        .contextMenu {
                            Button("Edit…") { editing = p }
                            if app.cleanup[p.id] != nil { Button("Clean Up Now") { app.cleanUpNow(p.repo) } }
                            Divider()
                            Button("Delete Backup…", role: .destructive) { deletingPlan = p }
                        }
                    }
                } header: {
                    HStack {
                        Text("Backups")
                        Spacer()
                        LegendButton()
                    }
                }
                .collapsible(false)
                // Where backups go, listed on their own (also ones no backup uses yet): not mixed in with backups.
                Section("Repositories") {
                    ForEach(app.config.repositories, id: \.ref) { r in
                        HStack(spacing: 10) {
                            Image(systemName: RepositoryView.symbol(for: r)).font(.system(size: 17)).foregroundStyle(.secondary).frame(width: 24)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(r.displayName).lineLimit(1)
                                Text(RepositoryView.usage(of: r, in: app.config)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .tag(Selection.repository(r.ref))
                        .contextMenu {
                            Button("Edit…") { editingRepo = r }
                            Divider()
                            Button("Delete Repository…", role: .destructive) { deletingRepo = r }
                        }
                    }
                }
                .collapsible(false)
                Section {
                    Label("Activity", systemImage: "list.bullet.rectangle").tag(Selection.activity)
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 240)
            .onDeleteCommand {  // ⌫ on the selected row, always with a confirmation
                switch selection {
                case .plan(let id): deletingPlan = app.config.plans.first { $0.id == id }
                case .repository(let ref): deletingRepo = app.config.repository(ref)
                default: break
                }
            }
            .toolbar {
                ToolbarItem {
                    Menu {
                        Button("New Backup…") { editing = Plan() }
                        Button("New Repository…") { editingRepo = Repo() }
                    } label: { Label("Add", systemImage: "plus") }
                }
            }
        } detail: {
            VStack(spacing: 0) {
                banners
                detail
            }
        }
        .sheet(item: $editing) { PlanEditor(plan: $0).environmentObject(app) }
        .sheet(item: $editingRepo) { RepositoryEditor(repo: $0).environmentObject(app) }
        .confirmationDialog("Delete backup “\(deletingPlan?.id ?? "")”?", isPresented: Binding(get: { deletingPlan != nil }, set: { if !$0 { deletingPlan = nil } }),
                            presenting: deletingPlan) { p in
            Button("Delete Backup", role: .destructive) {
                if selection == .plan(p.id) { selection = nil }
                app.deletePlan(p)
            }
        } message: { _ in
            Text("Its schedule is removed. The repository, the snapshots in it and this backup’s history all stay.")
        }
        .confirmationDialog(deleteRepoTitle, isPresented: Binding(get: { deletingRepo != nil }, set: { if !$0 { deletingRepo = nil } }),
                            presenting: deletingRepo) { r in
            let users = app.config.plans(using: r.ref)
            Button(users.isEmpty ? "Delete Repository" : "Delete Repository and \(users.count) Backup\(users.count == 1 ? "" : "s")", role: .destructive) {
                if selection == .repository(r.ref) || users.contains(where: { selection == .plan($0.id) }) { selection = nil }
                app.deleteRepository(r, cascade: true)
            }
        } message: { r in
            let users = app.config.plans(using: r.ref).map(\.id)
            Text((users.isEmpty ? "" : "Used by " + users.joined(separator: ", ") + ", which will be deleted too. ")
                 + "This only removes it from macrest, with any values you typed into macrest for it. Nothing in the repository itself is touched (no snapshots or files are deleted), and Keychain items you picked are left alone.")
        }
        .onAppear {
            if selection == nil { selection = DemoLaunch.selection }
            if editing == nil, let id = DemoLaunch.editPlan { editing = app.config.plans.first { $0.id == id } }
            if editingRepo == nil, let r = DemoLaunch.editRepo { editingRepo = r == "new" ? Repo() : app.config.repository(r) }
            if let d = DemoLaunch.ask, let p = app.config.plans.first, let a = Privacy.ask(d, plan: p.id) {
                app.privacyAsk = AppState.PrivacyAsk(plan: p, ask: a, then: .test)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notifier.openPlan)) { n in
            if let id = n.object as? String, app.config.plans.contains(where: { $0.id == id }) { selection = .plan(id) }
        }
        .sheet(item: $app.privacyAsk) { PrivacyAskSheet(request: $0).environmentObject(app) }
        .alert("macrest", isPresented: Binding(get: { app.alert != nil }, set: { if !$0 { app.alert = nil } })) {
            Button("OK") {}
        } message: { Text(app.alert ?? "") }
    }

    @ViewBuilder private var banners: some View {
        if app.resticMissing {
            Banner(text: "restic not found. Run `brew install restic`, or set its path in Settings.", color: .orange)
        }
        // README shots of demo data leave out the "demo data" banner (MACREST_CLEAN=1).
        ForEach(DemoLaunch.clean ? [] : app.syncErrors, id: \.self) { Banner(text: $0, color: .red) }
        if app.syncErrors.isEmpty, case .off(let why) = app.scheduler {
            // The switch is the user's (System Settings › Login Items): say so, and offer the way back.
            HStack {
                Text("Scheduled backups are off: \(why). Back Up Now still works.").font(.callout)
                Spacer()
                Button(why == "not set up" ? "Turn On Scheduled Backups" : "Open Login Items") {
                    if why == "not set up" { app.turnOnScheduling() } else { app.openLoginItems() }
                }.controlSize(.small)
            }
            .padding(8).background(Color.orange.opacity(0.18))
        }
    }

    @ViewBuilder private var detail: some View {
        switch selection {
        case .plan(let id):
            if let p = app.config.plans.first(where: { $0.id == id }) {
                PlanView(plan: p) { editing = p }.id(p.id)
            } else { placeholder }
        case .repository(let ref):
            if let r = app.config.repository(ref) {
                RepositoryView(repo: r, edit: { editingRepo = r }, delete: { deletingRepo = r }).id(r.ref)
            } else { placeholder }
        case .activity:
            OperationList(records: app.history)
        case nil:
            placeholder
        }
    }

    private var deleteRepoTitle: String {
        guard let r = deletingRepo else { return "" }
        return "Delete repository “\(r.displayName)”?"
    }

    private var placeholder: some View {
        ContentUnavailableView("Select a backup", systemImage: "externaldrive.badge.timemachine",
                               description: Text("Add one with +: choose what to back up, where to, and when."))
    }
}

struct Banner: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(color.opacity(0.18))
    }
}

struct PlanView: View {
    @EnvironmentObject var app: AppState
    let plan: Plan
    let edit: () -> Void
    @State private var confirmDelete = false
    @State private var tab: Int
    @State private var logRecord: OperationRecord?

    init(plan: Plan, edit: @escaping () -> Void) {
        self.plan = plan
        self.edit = edit
        _tab = State(initialValue: 0)
    }

    private var runningThis: Bool { app.isBackingUp(plan) }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text("Overview").tag(0)
                Text("Snapshots").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 260)
            .padding(8)
            if tab == 0 { overview } else { SnapshotsView(plan: plan) }
        }
        .sheet(item: $logRecord) { LogSheet(record: $0) }
        .navigationTitle(plan.id)
        .toolbar {
            ToolbarItemGroup {
                if runningThis {
                    Button("Stop", systemImage: "stop.fill") { app.stop(plan) }
                        .disabled(app.live[plan.id]?.stopping == true)
                        .help("Stop this backup")
                } else {
                    Button("Back Up Now", systemImage: "play.fill") { app.backupNow(plan) }
                        .help("Back up now")
                }
                Button("Check", systemImage: "checkmark.shield") { app.runCheck(plan) }
                    .help("Check the repository for errors (restic check)")
                Button("Edit", systemImage: "pencil", action: edit)
                    .help("Edit this backup")
                Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
                    .help("Delete this backup")
            }
        }
        .confirmationDialog("Delete backup “\(plan.id)”?", isPresented: $confirmDelete) {
            Button("Delete Backup", role: .destructive) { app.deletePlan(plan) }
        } message: { Text("Its schedule is removed. The repository, the snapshots in it and this backup’s history all stay.") }
    }

    private var overview: some View {
        Form {
            Section { StatusCard(plan: plan) }
            Section("Details") {
                LabeledContent("Repository", value: plan.repo.displayName)
                if plan.repo.displayName != plan.repo.uri { LabeledContent("Location", value: plan.repo.uri) }
                LabeledContent("Snapshots", value: app.snapshotSummary(plan) ?? "Not checked yet · open Snapshots to look")
                LabeledContent("Paths") {
                    VStack(alignment: .trailing) {
                        ForEach(plan.paths, id: \.self) { Text($0).font(.callout.monospaced()) }
                    }
                }
                if !plan.excludeFiles.isEmpty {
                    LabeledContent("Exclude files") {
                        VStack(alignment: .trailing) {
                            ForEach(plan.excludeFiles, id: \.self) { Text($0).font(.callout.monospaced()) }
                        }
                    }
                }
                if !plan.excludes.isEmpty {
                    LabeledContent("Excludes") {
                        VStack(alignment: .trailing) {
                            ForEach(plan.excludes, id: \.self) { Text($0).font(.callout.monospaced()) }
                        }
                    }
                }
                LabeledContent("Schedule", value: plan.enabled ? plan.schedule.summary : "Paused")
                LabeledContent("Retention", value: plan.retention.summary)
                LabeledContent("Overdue after", value: "\(Int(plan.freshnessHours)) h without a snapshot")
            }
            Section("Runs") {
                let runs = app.history.filter { $0.planID == plan.id || $0.repoID == plan.repo.key }
                if runs.isEmpty {
                    Text("No runs yet").foregroundStyle(.secondary)
                }
                ForEach(runs.prefix(50)) { r in
                    RunRow(r: r, showLog: r.kind == .backup && r.status != .running) { logRecord = r }
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct SnapshotsView: View {
    @EnvironmentObject var app: AppState
    let plan: Plan
    /// A repository's own page: every snapshot, no "this backup" filter.
    var wholeRepository = false
    @State private var snapshots: [Snapshot] = []
    @State private var selected: Snapshot.ID?
    @State private var loading = false
    @State private var error: String?
    enum Scope: Hashable { case mine, all }
    @State private var scope: Scope = .mine

    /// Snapshots that count as this plan's: this install's host names and the plan's tags (the same rule freshness uses).
    private var mine: [Snapshot] { snapshots.filter { FreshnessCheck.matches(plan, $0, hosts: app.identity.all) } }
    /// "This backup" matched nothing although the repository has snapshots: show everything, and say so.
    private var fellBack: Bool { !wholeRepository && scope == .mine && mine.isEmpty && !snapshots.isEmpty }
    private var shown: [Snapshot] { wholeRepository || scope == .all || fellBack ? snapshots : mine }

    var body: some View {
        VSplitView {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(plan.repo.uri).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    if !wholeRepository {
                        Picker("", selection: $scope) {
                            Text("This backup").tag(Scope.mine)
                            Text("Everything in repository").tag(Scope.all)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 320)
                    }
                    if loading { ProgressView().controlSize(.small) }
                }
                .padding([.horizontal, .top], 10)
                if let e = error {
                    Text(e).font(.callout).foregroundStyle(.red).textSelection(.enabled).padding(.horizontal, 10)
                }
                if fellBack {
                    Text("No snapshots match this backup’s host and tags. Showing everything in the repository.")
                        .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 10)
                }
                Table(shown, selection: $selected) {
                    TableColumn("Time") { Text($0.time.formatted(date: .abbreviated, time: .shortened)) }
                    TableColumn("Host") { Text($0.hostname) }
                    TableColumn("Paths") { Text($0.paths.joined(separator: ", ")).lineLimit(1) }
                    TableColumn("Tags") { Text(($0.tags ?? []).joined(separator: ", ")).lineLimit(1) }
                    TableColumn("ID") { Text($0.shortId).font(.callout.monospaced()) }
                }
            }
            .frame(minHeight: 180)

            if let s = snapshots.first(where: { $0.id == selected }) {
                SnapshotBrowser(plan: plan, snapshot: s).id(s.id)
            } else {
                ContentUnavailableView("Select a snapshot to browse its files", systemImage: "folder")
            }
        }
        .task(id: plan.id) { await load() }
        .onChange(of: app.live.count) { _, _ in Task { await load() } }
        .onChange(of: app.run.isIdle) { _, idle in if idle { Task { await load() } } }
        .toolbar {
            ToolbarItem { Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } } }
        }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do { snapshots = try await app.snapshots(plan) } catch {
            self.error = error.localizedDescription
            snapshots = []
        }
        selected = nil
    }
}

/// A repository's page: what it is, which backups use it, what it last showed, and its snapshots (browse, restore,
/// check). Snapshots are listed live only when this page is opened (DECISIONS 26).
struct RepositoryView: View {
    @EnvironmentObject var app: AppState
    let repo: Repo
    let edit: () -> Void
    let delete: () -> Void
    @State private var tab = 0

    static func symbol(for r: Repo) -> String {
        switch RepoLocation(uri: r.uri).backend {
        case .local: return r.uri.hasPrefix("/Volumes/") ? "externaldrive" : "internaldrive"
        case .sftp, .rest: return "server.rack"
        case .s3, .b2, .rclone, .other: return "cloud"
        }
    }

    static func usage(of r: Repo, in config: Config) -> String {
        let n = config.plans(using: r.ref).count
        return n == 0 ? "Not used by a backup" : "Used by \(n) backup\(n == 1 ? "" : "s")"
    }

    /// The repository as a plan-shaped value for the snapshot browser (its filter is off on this page).
    private var browsing: Plan { Plan(id: repo.displayName, repo: repo) }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text("Overview").tag(0)
                Text("Snapshots").tag(1)
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 260).padding(8)
            if tab == 0 { overview } else { SnapshotsView(plan: browsing, wholeRepository: true) }
        }
        .navigationTitle(repo.displayName)
        .toolbar {
            ToolbarItemGroup {
                Button("Check", systemImage: "checkmark.shield") { app.runCheck(browsing) }
                    .help("Check the repository for errors (restic check)")
                Button("Clean Up Now", systemImage: "sparkles") { app.cleanUpNow(repo) }
                    .help("Run the retention cleanup (forget/prune) now, for backups whose cleanup is pending")
                Button("Edit", systemImage: "pencil", action: edit).help("Edit this repository")
                Button("Delete", systemImage: "trash", role: .destructive, action: delete).help("Remove this repository from macrest")
            }
        }
    }

    private var overview: some View {
        Form {
            Section("Repository") {
                LabeledContent("Kind", value: RepoLocation(uri: repo.uri).backend.rawValue)
                LabeledContent("Location") { Text(repo.uri).font(.callout.monospaced()).textSelection(.enabled) }
                LabeledContent("Snapshots", value: app.repositorySummary(repo) ?? "Not listed yet · open Snapshots to look")
                if repo.hasHooks {
                    LabeledContent("Setup", value: repo.setupCommand.isEmpty ? "None" : repo.setupCommand)
                    LabeledContent("Teardown", value: repo.teardownCommand.isEmpty ? "None" : repo.teardownCommand)
                }
            }
            Section("Used by") {
                let users = app.config.plans(using: repo.ref)
                if users.isEmpty {
                    Text("No backup writes here. You can still browse and restore its snapshots.").foregroundStyle(.secondary)
                }
                ForEach(users) { p in
                    LabeledContent(p.id, value: p.enabled ? p.schedule.summary : "Paused")
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct SnapshotBrowser: View {
    @EnvironmentObject var app: AppState
    let plan: Plan
    let snapshot: Snapshot
    @State private var path = "/"
    @State private var nodes: [Node] = []
    @State private var selection = Set<String>()
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { path = (path as NSString).deletingLastPathComponent; selection = [] } label: {
                    Image(systemName: "chevron.up")
                }
                .disabled(path == "/")
                Text(path).font(.callout.monospaced()).lineLimit(1).truncationMode(.head)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("Restore…", action: restore)
            }
            .padding(8)
            Divider()
            if let e = error { Text(e).font(.callout).foregroundStyle(.red).padding(8) }
            List(nodes, selection: $selection) { n in
                HStack {
                    Image(systemName: n.isDir ? "folder.fill" : "doc")
                        .foregroundStyle(n.isDir ? Color.blue : Color.secondary)
                    Text(n.name)
                    Spacer()
                    if let s = n.size, !n.isDir {
                        Text(ByteCountFormatter.string(fromByteCount: s, countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let m = n.mtime {
                        Text(m.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { if n.isDir { path = n.path; selection = [] } }
            }
        }
        .task(id: path) { await load() }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do { nodes = try await app.ls(plan, snapshot: snapshot.id, path: path) } catch {
            self.error = error.localizedDescription
            nodes = []
        }
    }

    private func restore() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Restore Here"
        panel.message = "Choose where to restore to"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let includes = selection.isEmpty ? (path == "/" ? [] : [path]) : Array(selection)
        app.restore(plan: plan, snapshot: snapshot, includes: includes, target: url.path)
    }
}

/// ⓘ that opens the colour key.
struct LegendButton: View {
    @State private var shown = false
    var body: some View {
        Button { shown.toggle() } label: { Image(systemName: "info.circle") }
            .buttonStyle(.plain)
            .help("What the colours mean")
            .popover(isPresented: $shown, arrowEdge: .trailing) { LegendView() }
            .onAppear { if DemoLaunch.showLegend { shown = true } }
    }
}

/// Demo-only launch state for scripted screenshots (scripts/screenshots.sh). Ignored unless MACREST_HOME is set,
/// so a normal launch can never be steered by the environment.
/// MACREST_SELECT=<plan id>|activity preselects a sidebar row; MACREST_LEGEND=1 opens the colour key;
/// MACREST_APPEARANCE=light|dark overrides the system appearance.
enum DemoLaunch {
    private static let env = ProcessInfo.processInfo.environment
    private static var demo: Bool { !(env["MACREST_HOME"] ?? "").isEmpty }
    static var selection: Selection? {
        guard demo, let s = env["MACREST_SELECT"], !s.isEmpty else { return nil }
        if s == "activity" { return .activity }
        if s.hasPrefix("repo:") { return .repository(String(s.dropFirst(5))) }
        return .plan(s)
    }
    static var showLegend: Bool { demo && env["MACREST_LEGEND"] == "1" }
    static var clean: Bool { demo && env["MACREST_CLEAN"] == "1" }
    /// MACREST_ASK=folders|fda opens the up-front privacy sheet (for the first plan) as if it needed that grant.
    static var ask: Privacy.Decision? {
        guard demo else { return nil }
        switch env["MACREST_ASK"] {
        case "folders": return .needsFolders(["Documents"])
        case "fda": return .needsFullDiskAccess
        default: return nil
        }
    }
    /// MACREST_EDIT=<plan id> opens its editor; MACREST_EDIT_TEST=1 also presses Test Connection.
    static var editPlan: String? { demo ? env["MACREST_EDIT"].flatMap { $0.isEmpty ? nil : $0 } : nil }
    static var autoTest: Bool { demo && env["MACREST_EDIT_TEST"] == "1" }
    /// MACREST_EDIT_REPO=<repository id>|new opens the repository editor (MACREST_EDIT_TEST=1 also tests it).
    /// MACREST_OPTIONS=1 opens the repository sheet's Options.
    static var openOptions: Bool { demo && env["MACREST_OPTIONS"] == "1" }
    static var editRepo: String? { demo ? env["MACREST_EDIT_REPO"].flatMap { $0.isEmpty ? nil : $0 } : nil }
    static var appearance: NSAppearance.Name? {
        guard demo else { return nil }
        switch env["MACREST_APPEARANCE"] {
        case "dark": return .darkAqua
        case "light": return .aqua
        default: return nil
        }
    }
}

/// The plan's state at a glance, in colour: scheduled, running, complete, failed, halted, overdue, paused.
struct StatusCard: View {
    @EnvironmentObject var app: AppState
    let plan: Plan
    /// Click a running card to see restic's recent lines (new and modified files, errors) live.
    @State private var expanded = false

    private var lastSuccess: OperationRecord? {
        app.history.first { $0.planID == plan.id && $0.kind == .backup && $0.status == .success }
    }
    private var next: String? {
        app.nextRun(for: plan).map { "Next run " + $0.formatted(date: .abbreviated, time: .shortened) }
    }

    /// Orange second line: what didn't finish after a successful backup (full text on hover).
    private var warningLine: String? {
        switch app.health(of: plan) {
        case .okWithWarnings(_, _, let w): return w.joined(separator: " · ")
        case .cleanupStuck(_, let reason): return "Cleanup keeps failing" + (reason.isEmpty ? "" : ": " + reason) + " · the repository keeps growing"
        default: return nil
        }
    }

    private var content: (title: String, detail: String, symbol: String, color: Color) {
        let rel = RelativeDateTimeFormatter()
        switch app.health(of: plan) {
        case .running, .queued:
            let since = app.live[plan.id].map { "Started " + rel.localizedString(for: $0.start, relativeTo: Date()) } ?? "Starting"
            // State + status: what macrest (preflight, parent, retention) or restic is doing right now.
            if let step = app.live[plan.id]?.step { return ("Running", step + " · " + since, "arrow.triangle.2.circlepath", Tone.busy.color) }
            guard let p = app.liveProgress(plan) else { return ("Running", since, "arrow.triangle.2.circlepath", Tone.busy.color) }
            let activity = ProgressText.activity(p)
            return ("Running", ProgressText.headline(p) + (activity.isEmpty ? "" : "\n" + activity) + "\n" + since,
                    "arrow.triangle.2.circlepath", Tone.busy.color)
        case .stopping:
            return ("Stopping…", "Waiting for restic to exit", "stop.circle", Tone.busy.color)
        case .okWithWarnings(let d, let summary, _):
            return ("Backed up", [rel.localizedString(for: d, relativeTo: Date()), summary, next].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                    Tone.headsUp.symbol, Tone.headsUp.color)
        case .cleanupStuck(let since, _):
            return ("Retention hasn’t run since " + since.formatted(date: .abbreviated, time: .shortened),
                    [RunMessage.split(lastSuccess?.message ?? "").summary, next].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                    Tone.needsYou.symbol, Tone.needsYou.color)
        case .ok(let d):
            let msg = RunMessage.split(lastSuccess?.message ?? "").summary
            return ("Complete", [rel.localizedString(for: d, relativeTo: Date()), msg, next].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                    Tone.ok.symbol, Tone.ok.color)
        case .failed(let d, let msg):
            let first = msg.split(separator: "\n").first.map(String.init) ?? msg
            return ("Failed", rel.localizedString(for: d, relativeTo: Date()) + " · " + first, Tone.headsUp.symbol, Tone.headsUp.color)
        case .couldntStart(let d, let msg):
            let first = msg.split(separator: "\n").first.map(String.init) ?? msg
            return ("Couldn’t start", rel.localizedString(for: d, relativeTo: Date()) + " · " + first, Tone.headsUp.symbol, Tone.headsUp.color)
        case .halted(let d, let msg, let n):
            let first = msg.split(separator: "\n").first.map(String.init) ?? msg
            return ("Halted after \(n) runs failed or couldn’t start",
                    "Last " + rel.localizedString(for: d, relativeTo: Date()) + " · " + first + " · resumes on its own when a run succeeds",
                    Tone.needsYou.symbol, Tone.needsYou.color)
        case .cancelled(let d):
            return ("Cancelled", rel.localizedString(for: d, relativeTo: Date()), Tone.cancelled.symbol, Tone.cancelled.color)
        case .skipped(let d):
            return ("Skipped", rel.localizedString(for: d, relativeTo: Date()), Tone.skipped.symbol, Tone.skipped.color)
        case .overdue(let d):
            return ("Overdue", d.map { "No snapshot since " + rel.localizedString(for: $0, relativeTo: Date()) } ?? "No snapshot found", Tone.needsYou.symbol, Tone.needsYou.color)
        case .neverRun:
            return plan.enabled ? ("Scheduled", next ?? plan.schedule.summary, Tone.scheduled.symbol, Tone.scheduled.color)
                                : ("Paused", "Not scheduled. Back up manually, or enable the plan.", Tone.paused.symbol, Tone.paused.color)
        }
    }

    var body: some View {
        let c = content
        HStack(spacing: 12) {
            StatusSymbol(name: c.symbol, spinning: app.health(of: plan).spins).font(.system(size: 26)).foregroundStyle(c.color)
            VStack(alignment: .leading, spacing: 4) {
                Text(c.title).font(.headline)
                Text(c.detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(app.liveProgress(plan) == nil ? 1 : 4)
                    .truncationMode(.tail).help(c.detail)
                if let w = warningLine {
                    Text(w).font(.callout).foregroundStyle(.orange).lineLimit(1).truncationMode(.tail).help(w).textSelection(.enabled)
                }
                if let p = app.liveProgress(plan), app.live[plan.id]?.step == nil {
                    if let f = ProgressText.fraction(p) { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                    if let file = p.currentFile {
                        Text(file).font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                    }
                    if expanded {
                        VStack(alignment: .leading, spacing: 1) {
                            if let parent = p.parent { Text("compared against " + parent).font(.caption).foregroundStyle(.secondary) }
                            ForEach(Array((p.recent ?? []).enumerated()), id: \.offset) { _, line in
                                Text(line).font(.caption.monospaced()).foregroundStyle(line.hasPrefix("!") ? Color.orange : .secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            if (p.recent ?? []).isEmpty { Text("No new or changed files yet.").font(.caption).foregroundStyle(.tertiary) }
                        }
                        .textSelection(.enabled)
                        .padding(.top, 2)
                    }
                }
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .onTapGesture { if app.liveProgress(plan) != nil { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } }
        .padding(14)
        .background(c.color.opacity(0.13), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(c.color.opacity(0.35)))
    }
}

/// One run: coloured status, summary, when and how long, and a Log link.
struct RunRow: View {
    let r: OperationRecord
    var showLog = false
    var onLog: () -> Void = {}

    private var duration: String? {
        guard let e = r.end else { return nil }
        let f = DateComponentsFormatter()
        f.allowedUnits = [.hour, .minute, .second]
        f.unitsStyle = .abbreviated
        return f.string(from: max(1, e.timeIntervalSince(r.start)))
    }

    private var icon: (String, Color) {
        switch r.status {
        case .success:
            return RunMessage.split(r.message).warnings.isEmpty ? (Tone.ok.symbol, Tone.ok.color) : (Tone.headsUp.symbol, Tone.headsUp.color)
        case .failed, .couldntStart: return (Tone.headsUp.symbol, Tone.headsUp.color)
        case .cancelled: return (Tone.cancelled.symbol, Tone.cancelled.color)
        case .skipped: return (Tone.skipped.symbol, Tone.skipped.color)
        case .running: return ("arrow.triangle.2.circlepath", Tone.busy.color)
        }
    }

    var body: some View {
        HStack(alignment: .top) {
            StatusSymbol(name: icon.0, spinning: r.status == .running).foregroundStyle(icon.1)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(r.kind.rawValue.capitalized) · \(r.title)").fontWeight(.medium)
                let parts = RunMessage.split(r.message)
                Text(r.status == .couldntStart ? "Couldn’t start · " + parts.summary : parts.summary)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2)
                if !parts.warnings.isEmpty {
                    Text(parts.warnings.joined(separator: " · ")).font(.caption).foregroundStyle(.orange).lineLimit(1)
                        .help(parts.warnings.joined(separator: "\n")).textSelection(.enabled)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(r.start.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                if let d = duration { Text(d).font(.caption2).foregroundStyle(.tertiary) }
            }
            if showLog { Button("Log", action: onLog).buttonStyle(.link).font(.caption) }
        }
    }
}

struct OperationList: View {
    let records: [OperationRecord]

    var body: some View {
        if records.isEmpty {
            ContentUnavailableView("No activity yet", systemImage: "clock")
        } else {
            List(records) { RunRow(r: $0) }
        }
    }
}

/// One run's stored log, read from the history database.
struct LogSheet: View {
    let record: OperationRecord
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(record.title) · \(record.start.formatted(date: .abbreviated, time: .standard))").font(.headline)
            if let r = record.restic { Text("restic " + r).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            ScrollView {
                Text(text.isEmpty ? "No log was recorded for this run." : text)
                    .font(.callout.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .disabled(text.isEmpty)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 640, height: 420)
        .task { text = History.log(for: record.id) ?? "" }
    }
}

struct SettingsView: View {
    @EnvironmentObject var app: AppState
    @State private var path = ""
    @State private var hostName = ""

    var body: some View {
        Form {
            TextField("restic binary", text: $path, prompt: Text(Commands.bundled().resticLocation() ?? "not found"))
                .onSubmit { app.setResticPath(path) }
            Button("Choose…") {
                let p = NSOpenPanel()
                p.canChooseFiles = true
                p.canChooseDirectories = false
                if p.runModal() == .OK, let u = p.url { path = u.path; app.setResticPath(u.path) }
            }
            Text("Leave empty to auto-detect (bundled copy, Homebrew, PATH). restic 0.16 or newer is required.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Snapshot host name", text: $hostName)
                .onSubmit { app.renameHost(hostName); hostName = app.identity.name }
            Text(app.identity.knownHosts.isEmpty
                 ? "Recorded on every snapshot. Fixed for this install; network hostname changes don't affect it."
                 : "Recorded on every snapshot. Snapshots from \(app.identity.knownHosts.joined(separator: ", ")) also count as this Mac’s.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .onAppear { path = app.config.resticPath ?? ""; hostName = app.identity.name }
        .frame(width: 480, height: 280)
    }
}

/// "macOS will ask…": shown before the first Test or Back Up Now that needs a privacy grant, so the prompt comes while
/// someone is watching, never in the middle of a scheduled transfer.
struct PrivacyAskSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    let request: AppState.PrivacyAsk
    @State private var testing: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(request.ask.title, systemImage: "lock.shield").font(.headline)
            Text(request.ask.body).fixedSize(horizontal: false, vertical: true)
            if let t = testing { HStack { ProgressView().controlSize(.small); Text(t).foregroundStyle(.secondary) } }
            HStack {
                Button("Open Settings…") {
                    NSWorkspace.shared.open(request.ask.fullDiskAccess ? Privacy.settingsURL : Privacy.filesAndFoldersURL)
                    if request.ask.fullDiskAccess { NSWorkspace.shared.activateFileViewerSelecting([app.runnerURL]) }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(request.ask.fullDiskAccess ? "Test" : "Continue") { proceed() }
                    .keyboardShortcut(.defaultAction).disabled(testing != nil)
            }
        }
        .padding(20).frame(width: 460)
    }

    private func proceed() {
        if request.then == .backup && !request.ask.fullDiskAccess {
            dismiss(); app.backupNow(request.plan, confirmed: true)  // Back Up Now is watched: its preflight asks
            return
        }
        testing = "Testing…"
        Task {
            let problem = await app.testPlan(request.plan, step: { s in Task { @MainActor in testing = s } })
            app.reloadHistory()
            testing = nil
            dismiss()
            if let p = problem { app.alert = "“\(request.plan.id)”: \(p)" }
            else if request.then == .backup { app.backupNow(request.plan, confirmed: true) }
        }
    }
}
