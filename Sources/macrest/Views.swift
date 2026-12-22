import AppKit
import SwiftUI
import MacrestCore

enum Selection: Hashable {
    case plan(String), destinations, repository(String), activity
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
                        let state = app.state(p)
                        let h = state.health
                        // HStack, not Label: Label pins the icon to the first text line, so it looks small and
                        // off-centre next to a two-line row. Centre it on the whole row instead.
                        HStack(spacing: 10) {
                            if let live = state.activeRun {
                                StageIcon(live.stage, size: 21).frame(width: 24)
                            } else {
                                StatusSymbol(name: state.symbol, spinning: !state.paused && h.spins)
                                    .font(.system(size: 19)).foregroundStyle(state.color).frame(width: 24)
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name)
                                Text(sidebarDetail(p))
                                    .lineLimit(1)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .tag(Selection.plan(p.id))
                        .contextMenu {
                            Button("Edit…") { editing = p }
                            ScheduleButton(plan: p)
                            if state.canClean { Button("Clean Up Now") { app.cleanUpNow(p.repo) } }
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
                Section {
                    Label("Activity", systemImage: "list.bullet.rectangle").tag(Selection.activity)
                    Label("Destinations", systemImage: "externaldrive.2")
                        .badge(app.config.repositories.count).tag(Selection.destinations)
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
            .safeAreaInset(edge: .bottom) {
                Button { editing = Plan() } label: {
                    Label("New Backup", systemImage: "plus").frame(maxWidth: .infinity)
                }
                .keyboardShortcut("n").controlSize(.large).buttonStyle(.borderedProminent).padding(12)
            }
        } detail: {
            VStack(spacing: 0) {
                banners
                detail
            }
        }
        .disabled(app.preparingSample)
        .onChange(of: app.config.plans.map(\.id)) { old, new in
            if let added = new.first(where: { !old.contains($0) }) { selection = .plan(added) }
        }
        .sheet(item: $editing) { PlanEditor(plan: $0).environmentObject(app) }
        .sheet(item: $editingRepo) { RepositoryEditor(repo: $0, isNew: $0.uri.isEmpty).environmentObject(app) }
        .confirmationDialog("Delete backup “\(deletingPlan?.displayTitle ?? "")”?", isPresented: Binding(get: { deletingPlan != nil }, set: { if !$0 { deletingPlan = nil } }),
                            presenting: deletingPlan) { p in
            Button("Delete Backup", role: .destructive) {
                if selection == .plan(p.id) { selection = nil }
                app.deletePlan(p)
            }
        } message: { _ in
            Text("Its schedule is removed. The destination, the snapshots in it and this backup’s history all stay.")
        }
        .confirmationDialog(deleteRepoTitle, isPresented: Binding(get: { deletingRepo != nil }, set: { if !$0 { deletingRepo = nil } }),
                            presenting: deletingRepo) { r in
            if app.config.plans(using: r.ref).isEmpty && !app.cleaning.contains(r.key) {
                Button("Remove Destination", role: .destructive) {
                    app.deleteRepository(r, cascade: false)
                    selection = .destinations
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { r in
            let users = app.config.plans(using: r.ref).map(\.name)
            Text(app.cleaning.contains(r.key) ? "Wait for cleanup to finish before removing this destination." : users.isEmpty ? "Removes this connection and its saved credentials from macrest. All snapshots stay where they are."
                 : "Choose another destination for these backups first: " + users.joined(separator: ", "))
        }
        .onAppear {
            if selection == nil { selection = DemoLaunch.selection(in: app.config) }
            if editing == nil, let id = DemoLaunch.editPlan { editing = app.config.plan(matching: id) }
            if editingRepo == nil, let r = DemoLaunch.editRepo { editingRepo = r == "new" ? Repo() : app.config.repository(matching: r) }
            if let d = DemoLaunch.ask, let p = app.config.plans.first, let a = Privacy.ask(d, plan: p.name) {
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

    private func sidebarDetail(_ p: Plan) -> String {
        let status = app.state(p).sidebarStatus
        return p.rotationID == nil ? status + " · " + p.repo.displayName : p.repo.displayName + " · " + status
    }

    @ViewBuilder private var banners: some View {
        if app.resticMissing {
            Banner(text: "restic not found. Run `brew install restic`, or set its path in Settings.", color: .orange)
        }
        // README shots of demo data leave out the "demo data" banner (MACREST_CLEAN=1).
        if SampleSession.active {
            Banner(text: app.preparingSample ? "Demo · Preparing a sample snapshot…" : "Demo · Temporary data, schedules off. Restores write to the folder you choose.", color: .blue)
        } else {
            ForEach(DemoLaunch.clean ? [] : app.syncErrors, id: \.self) { Banner(text: $0, color: .red) }
        }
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
                PlanView(plan: p, edit: { editing = p }, review: { editingRepo = p.repo }).id(p.id)
            } else { placeholder }
        case .destinations:
            destinations
        case .repository(let ref):
            if let r = app.config.repository(ref) {
                RepositoryView(repo: r, edit: { editingRepo = r }, delete: { deletingRepo = r }).id(r.ref)
                    .toolbar {
                        ToolbarItem(placement: .navigation) {
                            Button("Destinations", systemImage: "chevron.left") { selection = .destinations }
                        }
                    }
            } else { destinations }
        case .activity:
            OperationList(records: Array(app.history.prefix(20)))
        case nil:
            placeholder
        }
    }

    private var deleteRepoTitle: String {
        guard let r = deletingRepo else { return "" }
        return "Remove destination “\(r.displayName)”?"
    }

    private var placeholder: some View {
        ContentUnavailableView {
            Label(app.config.plans.isEmpty ? "Create your first backup" : "Select a backup", systemImage: "externaldrive.badge.timemachine")
        } description: {
            Text("Choose folders, a destination and a schedule.")
        } actions: {
            Button("New Backup…") { editing = Plan() }.buttonStyle(.borderedProminent)
            if app.config.plans.isEmpty {
                Button("Open Demo") { SampleSession.open() }.disabled(SampleSession.active)
            }
        }
    }

    private var destinations: some View {
        List(app.config.repositories, id: \.ref) { r in
            Button {
                selection = .repository(r.ref)
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: RepositoryView.symbol(for: r)).font(.title2).foregroundStyle(.secondary).frame(width: 32)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(r.displayName).font(.headline)
                        if r.displayName != r.uri { Text(r.uri).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary) }
                        Text(RepositoryView.usage(of: r, in: app.config)).font(.callout)
                    }
                    Spacer()
                    if r.hasHooks { Label("Review required", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    else if app.cleaning.contains(r.key) { Text("Cleaning up…") }
                    else if let summary = app.repositorySummary(r) { Text(summary).foregroundStyle(.secondary).font(.caption) }
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }.contentShape(Rectangle()).padding(.vertical, 9)
            }.buttonStyle(.plain)
        }
        .overlay {
            if app.config.repositories.isEmpty {
                ContentUnavailableView("No destinations yet", systemImage: "externaldrive",
                                       description: Text("Add a destination to browse existing snapshots or share it across backups."))
            }
        }
        .navigationTitle("Destinations")
        .toolbar {
            Button("Add Destination", systemImage: "plus") { editingRepo = Repo() }
        }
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

private struct ScheduleButton: View {
    @EnvironmentObject var app: AppState
    let plan: Plan

    var body: some View {
        let paused = app.state(plan).schedulePaused
        Button(paused ? "Resume Schedule" : "Pause Schedule", systemImage: paused ? "play.circle" : "pause.circle") {
            app.setPaused(!paused, for: plan)
        }
        .help(paused ? "Resume scheduled backups" : "Pause scheduled backups. Back Up Now remains available.")
    }
}

struct PlanView: View {
    @EnvironmentObject var app: AppState
    let plan: Plan
    let edit: () -> Void
    let review: () -> Void
    @State private var confirmDelete = false
    @State private var tab: Int
    @State private var logRecord: OperationRecord?
    @State private var reviewing: RetentionPreview?
    @State private var previewing = false

    init(plan: Plan, edit: @escaping () -> Void, review: @escaping () -> Void) {
        self.review = review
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
        .sheet(isPresented: $previewing) { BackupPreview(plan: plan, commands: app.commands) }
        .sheet(item: $reviewing) { RetentionSheet(plan: plan, preview: $0).environmentObject(app) }
        .onAppear { if DemoLaunch.review { reviewing = app.state(plan).hold } }
        .navigationTitle(plan.displayTitle)
        .toolbar {
            ToolbarItemGroup {
                if runningThis {
                    Button("Stop", systemImage: "stop.fill") { app.stop(plan) }
                        .disabled(!app.state(plan).canStop)
                        .help("Stop this backup")
                } else {
                    Button("Preview Backup…", systemImage: "doc.text.magnifyingglass") { previewing = true }
                        .disabled(!app.state(plan).canStart)
                        .help("Preview this backup without saving a snapshot")
                    Button("Back Up Now", systemImage: "play.fill") { app.backupNow(plan) }
                        .disabled(!app.state(plan).canStart).help("Back up now")
                }
                ScheduleButton(plan: plan)
                Button("Verify Destination", systemImage: "checkmark.shield") { app.runCheck(plan) }
                    .disabled(!app.inputs.canVerify(plan.repo))
                    .help("Verify the integrity of the entire destination, including all backups")
                Button("Edit", systemImage: "pencil", action: edit)
                    .help("Edit this backup")
                Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
                    .help("Delete this backup")
            }
        }
        .confirmationDialog("Delete backup “\(plan.displayTitle)”?", isPresented: $confirmDelete) {
            Button("Delete Backup", role: .destructive) { app.deletePlan(plan) }
        } message: { Text("Its schedule is removed. The destination, the snapshots in it and this backup’s history all stay.") }
    }

    private var overview: some View {
        Form {
            Section {
                StatusCard(plan: plan)
                if plan.repo.hasHooks { Button("Review Destination…", action: review) }
                if let h = app.state(plan).hold {
                    LabeledContent("\(h.remove.count) of \(h.total) snapshots are waiting to be removed") { Button("Review…") { reviewing = h } }
                }
            }
            Section("Details") {
                LabeledContent("Destination", value: plan.repo.displayName)
                if plan.repo.displayName != plan.repo.uri { LabeledContent("Location", value: plan.repo.uri) }
                LabeledContent("Snapshots", value: app.snapshotSummary(plan) ?? "Not checked yet · open Snapshots to look")
                let protection = app.state(plan).protection
                if let due = app.state(plan).obligation.dueSince {
                    LabeledContent("Outstanding backup", value: due.formatted(date: .abbreviated, time: .shortened))
                }
                if let date = protection.lastSuccess {
                    LabeledContent("Last successful backup", value: date.formatted(date: .abbreviated, time: .shortened))
                }
                if let date = protection.lastListed {
                    LabeledContent("Last successful check", value: date.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent("Last observed snapshot", value: protection.latestSnapshot?.formatted(date: .abbreviated, time: .shortened) ?? "None found")
                }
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
                LabeledContent("Schedule", value: app.state(plan).scheduleLabel)
                LabeledContent("Retention", value: plan.retentionSummary)
                if plan.monitorsAge {
                    LabeledContent("Overdue after", value: "\(Int(plan.freshnessHours)) h without a snapshot")
                }
                if let selected = plan.selectedExclusions, !selected.isEmpty {
                    LabeledContent("Suggested exclusions", value: "\(selected.count) selected")
                }
                if plan.excludeCaches { Text("Skips folders marked as caches") }
            }
            Section("Recent runs") {
                let runs = app.history.lazy.filter { $0.planID == plan.id || ($0.planID == nil && $0.repoID == plan.repo.ident) }
                if runs.isEmpty {
                    Text("No runs yet").foregroundStyle(.secondary)
                }
                ForEach(Array(runs.prefix(20))) { r in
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
    @State private var folders = SnapshotFolders()
    @State private var snapshots: [Snapshot] = []
    @State private var refresh = 0
    private struct Listing: Equatable {
        let planID: String
        let repo: Repo
        let busy: Bool
        let refresh: Int
    }
    private var listing: Listing {
        Listing(planID: plan.id, repo: plan.repo, busy: app.inputs.busy(plan.repo), refresh: refresh)
    }
    @State private var selected: Snapshot.ID?
    @State private var loading = false
    @State private var error: String?
    enum Scope: Hashable { case mine, all }
    @State private var scope: Scope = .mine

    /// Snapshots that count as this plan's: this install's host names and the plan's tags (the same rule freshness uses).
    private var mine: [Snapshot] { snapshots.filter { FreshnessCheck.matches(plan, $0, hosts: app.identity.all) } }
    /// "This backup" matched nothing although the destination has snapshots: show everything, and say so.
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
                            Text("All snapshots").tag(Scope.all)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 320)
                    }
                    if listing.busy { Text("Waiting for the destination…").foregroundStyle(.secondary) }
                    if loading { ProgressView().controlSize(.small) }
                }
                .padding([.horizontal, .top], 10)
                if let e = error {
                    Text(e).font(.callout).foregroundStyle(.red).textSelection(.enabled).padding(.horizontal, 10)
                }
                if fellBack {
                    Text("No snapshots match this backup’s host and tags. Showing everything in the destination.")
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

            if let s = shown.first(where: { $0.id == selected }) {
                SnapshotBrowser(plan: plan, snapshot: s, folders: folders,
                                local: !wholeRepository && FreshnessCheck.matches(plan, s, hosts: app.identity.all)).id(s.id)
            } else {
                // Let the pane expand independently of the prompt's intrinsic width.
                ContentUnavailableView("Select a snapshot to browse its files", systemImage: "folder")
                    .frame(maxWidth: .infinity)
            }
        }
        .task(id: listing) { await load() }
        .toolbar {
            ToolbarItem { Button("Refresh", systemImage: "arrow.clockwise") { refresh += 1 }.disabled(listing.busy) }
        }
    }

    private func load() async {
        loading = false
        selected = nil
        folders = SnapshotFolders()
        snapshots = []
        guard !plan.repo.hasHooks else { error = Repo.reviewMessage; return }
        guard !listing.busy else { error = nil; return }
        loading = true
        error = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            let result = try await app.snapshots(plan)
            try Task.checkCancellation()
            snapshots = result
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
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
    private var browsing: Plan { Plan(id: repo.ident, name: repo.displayName, repo: repo) }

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
                Button("Verify Destination", systemImage: "checkmark.shield") { app.runCheck(browsing) }
                    .disabled(!app.inputs.canVerify(repo))
                    .help("Check the destination for errors (restic check)")
                Button("Clean Up Now", systemImage: "sparkles") { app.cleanUpNow(repo) }
                    .disabled(!app.inputs.canClean(repo))
                    .help("Run the retention cleanup (forget/prune) now, for backups whose cleanup is pending")
                Button("Edit", systemImage: "pencil", action: edit).help("Edit this destination")
                Button("Remove", systemImage: "trash", role: .destructive, action: delete).help("Remove this destination from macrest")
            }
        }
    }

    private var overview: some View {
        Form {
            Section("Destination") {
                LabeledContent("Kind", value: RepoLocation(uri: repo.uri).backend.rawValue)
                LabeledContent("Location") { Text(repo.uri).font(.callout.monospaced()).textSelection(.enabled) }
                LabeledContent("Snapshots", value: app.repositorySummary(repo) ?? "Not listed yet · open Snapshots to look")
                if repo.hasHooks {
                    Text(Repo.reviewMessage).foregroundStyle(.orange)
                    Button("Review Destination…", action: edit)
                } else if app.cleaning.contains(repo.key) {
                    Label("Cleaning up snapshots…", systemImage: "sparkles")
                }
            }
            Section("Used by") {
                let users = app.config.plans(using: repo.ref)
                if users.isEmpty {
                    Text("No backup writes here. You can still browse and restore its snapshots.").foregroundStyle(.secondary)
                }
                ForEach(users) { p in
                    LabeledContent(p.name, value: app.state(p).scheduleLabel)
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Immutable snapshot contents, scoped to one listing. Refresh drops the entire cache.
private final class SnapshotFolders {
    private final class Folder {
        let nodes: [Node]
        init(_ nodes: [Node]) { self.nodes = nodes }
    }
    private let cache = NSCache<NSString, Folder>()
    init() {
        cache.totalCostLimit = 100_000
    }

    subscript(snapshot: String, path: String) -> [Node]? {
        get { cache.object(forKey: (snapshot + ":" + path) as NSString)?.nodes }
        set {
            if let nodes = newValue {
                cache.setObject(Folder(nodes), forKey: (snapshot + ":" + path) as NSString, cost: max(nodes.count, 1))
            }
        }
    }
}

private struct SnapshotBrowser: View {
    @EnvironmentObject var app: AppState
    let plan: Plan
    let snapshot: Snapshot
    let folders: SnapshotFolders
    let local: Bool
    @State private var path: String
    @State private var rows: [BrowserEntry] = []
    @State private var selection = Set<String>()
    @State private var error: String?
    @State private var loading = true
    @State private var comparing = false
    @State private var compared = false
    @State private var ahead: [String] = []

    init(plan: Plan, snapshot: Snapshot, folders: SnapshotFolders, local: Bool) {
        self.plan = plan
        self.snapshot = snapshot
        self.folders = folders
        self.local = local
        let source = snapshot.paths.count == 1 ? snapshot.paths[0] : "/"
        _path = State(initialValue: source.hasPrefix("/") ? ParentSelection.normalize(source) : "/")
    }

    private var canCompare: Bool {
        local && CurrentFile.source(for: path, in: plan.paths) != nil &&
            CurrentFile.source(for: path, in: snapshot.paths) != nil
    }

    private var canRestore: Bool {
        !loading && (error == nil || !rows.isEmpty) &&
            (selection.isEmpty || rows.filter { selection.contains($0.id) && $0.saved != nil }.count == selection.count)
    }

    private func navigate(_ folder: String) {
        selection = []
        if plan.repo.browseAhead == .level { ahead = [] }
        loading = true
        path = folder
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { navigate((path as NSString).deletingLastPathComponent) } label: {
                    Image(systemName: "chevron.up")
                }
                .disabled(path == "/").help("Enclosing folder")
                Text(path).font(.callout.monospaced()).lineLimit(1).truncationMode(.head).help(path)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                if canCompare {
                    Toggle("Compare with Mac", isOn: $comparing).toggleStyle(.button)
                        .help("Compare names, sizes and modification dates in this folder, including excluded files. File contents are not read.")
                }
                Button("Restore…", action: restore).disabled(!canRestore)
            }
            .padding(8)
            if let error {
                Text(error).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).padding(.horizontal, 8)
            }
            Divider()
            Group {
                if compared {
                    Table(rows, selection: $selection) {
                        TableColumn("Name") { row in fileName(row) }
                        TableColumn("Snapshot") { row in
                            metadata(row.saved?.size, row.saved?.mtime, present: row.saved != nil)
                        }
                        TableColumn("This Mac") { row in
                            metadata(row.current?.size, row.current?.modified, present: row.current != nil)
                        }
                        TableColumn("Difference") { row in Text(row.difference).help(row.difference) }
                    }
                } else {
                    Table(rows, selection: $selection) {
                        TableColumn("Name") { row in fileName(row) }
                        TableColumn("Date Modified") { row in
                            if let time = row.saved?.mtime { Text(time.formatted(date: .abbreviated, time: .shortened)) }
                        }
                        TableColumn("Size") { row in
                            if let size = row.saved?.size { Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
                        }
                    }
                }
            }
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                if ids.count == 1, let folder = rows.first(where: { ids.contains($0.id) })?.saved, folder.isDir {
                    navigate(folder.path)
                }
            }
        }
        .onChange(of: comparing) { selection = [] }
        .task(id: Request(path: path, comparing: comparing)) { await load() }
        .task(id: ahead) { await prefetch(ahead) }
    }

    private struct Request: Equatable {
        let path: String
        let comparing: Bool
    }

    private func fileName(_ row: BrowserEntry) -> some View {
        Label(row.name, systemImage: row.isDirectory ? "folder.fill" : "doc")
            .lineLimit(1).truncationMode(.middle).help(row.name)
    }

    private func metadata(_ size: Int64?, _ date: Date?, present: Bool) -> some View {
        let bytes = size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let time = date?.formatted(date: .numeric, time: .shortened)
        let label = [bytes, time].compactMap { $0 }.joined(separator: " · ")
        return Text(present ? label : "—").lineLimit(1).help(label)
    }

    private func load() async {
        loading = true
        error = nil
        compared = false
        rows = []
        defer { if !Task.isCancelled { loading = false } }
        do {
            let nodes: [Node]
            if let cached = folders[snapshot.id, path] {
                nodes = cached
            } else {
                nodes = try await app.ls(plan, snapshot: snapshot.id, path: path)
                try Task.checkCancellation()
                folders[snapshot.id, path] = nodes
            }
            rows = BrowserEntry.rows(nodes, current: nil, path: path)
            if let mode = plan.repo.browseAhead, ahead.isEmpty {
                // Batch one level in a single ls. Limit argv and leave the rest on demand.
                var missing = [String]()
                var bytes = 0
                for node in nodes where node.isDir && folders[snapshot.id, node.path] == nil {
                    bytes += node.path.utf8.count + 1
                    guard bytes <= 64 * 1024 else { break }
                    missing.append(node.path)
                }
                if !missing.isEmpty { ahead = mode == .tree ? [path] : missing }
            }
            if comparing && canCompare {
                do {
                    let live = try await app.commands.currentFiles(planID: plan.id, path: path)
                    try Task.checkCancellation()
                    rows = BrowserEntry.rows(nodes, current: live, path: path)
                    compared = true
                } catch {
                    if !Task.isCancelled { self.error = "Current folder unavailable. Showing the snapshot only." }
                }
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func prefetch(_ paths: [String]) async {
        guard !paths.isEmpty else { return }
        // Speculative reads are optional. Never cache partial results or replace a visible error.
        guard let result = try? await app.commands.readAhead(plan.repo, snapshot: snapshot.id, paths: paths,
                                                           resticPath: app.config.resticPath), !Task.isCancelled else { return }
        for (folder, nodes) in result { folders[snapshot.id, folder] = nodes }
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
    static func selection(in config: Config) -> Selection? {
        if SampleSession.active { return config.plan(matching: "demo-notes").map { .plan($0.id) } }
        guard demo, let s = env["MACREST_SELECT"], !s.isEmpty else { return nil }
        if s == "activity" { return .activity }
        if s == "destinations" { return .destinations }
        if s.hasPrefix("repo:") { return config.repository(matching: String(s.dropFirst(5))).map { .repository($0.ref) } }
        return config.plan(matching: s).map { .plan($0.id) }
    }
    static var showLegend: Bool { demo && env["MACREST_LEGEND"] == "1" }
    static var clean: Bool { demo && env["MACREST_CLEAN"] == "1" }
    /// MACREST_REVIEW=1 opens the selected plan's held removal.
    static var review: Bool { demo && env["MACREST_REVIEW"] == "1" }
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
    /// MACREST_EDIT_REPO=<repository id>|new opens the destination editor (MACREST_EDIT_TEST=1 also tests it).
    /// MACREST_OPTIONS=1 opens the destination sheet's Options.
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
        app.state(plan).lastSuccess
    }
    private var next: String? {
        app.state(plan).nextAction.detail
    }

    /// Orange second line: what didn't finish after a successful backup (full text on hover).
    private var warningLine: String? {
        if app.state(plan).paused { return nil }
        if app.health(of: plan).isOverdue, let waiting = app.waiting(plan) { return waiting }
        switch app.health(of: plan) {
        case .okWithWarnings(_, _, let w): return w.joined(separator: " · ")
        case .cleanupStuck(_, let reason): return "Cleanup keeps failing" + (reason.isEmpty ? "" : ": " + reason) + " · the destination keeps growing"
        default: return nil
        }
    }

    private var content: (title: String, detail: String, symbol: String, color: Color) {
        let rel = RelativeDateTimeFormatter()
        let state = app.state(plan)
        if state.paused {
            return (state.text, "Use Back Up Now or resume the schedule.", state.symbol, state.tone.color)
        }
        switch state.health {
        case .waiting(let name):
            let due = app.state(plan).obligation.dueSince.map { "Due " + rel.localizedString(for: $0, relativeTo: Date()) }
            return (PlanHealth.waiting(name).text, due ?? "Runs when connected", "hourglass", .secondary)
        case .reviewDestination:
            return ("Review destination", "Open Destinations to review legacy scripts.", Tone.needsYou.symbol, Tone.needsYou.color)
        case .cleaning:
            return ("Cleaning up", "Your next backup will wait for cleanup to finish.", Tone.busy.symbol, Tone.busy.color)
        case .running, .queued:
            let since = state.execution.map { "Started " + rel.localizedString(for: $0.start, relativeTo: Date()) } ?? "Starting"
            guard let live = state.execution else { return ("Preparing backup", since, "hourglass", .blue) }
            let stage = live.stage
            var detail = live.operation.replacingOccurrences(of: "\n", with: " · ")
            if let p = live.progress, stage == .transfer {
                let activity = ProgressText.activity(p)
                detail = ProgressText.headline(p) + (activity.isEmpty ? "" : "\n" + activity)
            }
            return (live.progress?.phase?.waiting == true ? "Waiting" : stage.title, detail + " · " + since, stage.symbol, stage.color)
        case .stopping:
            return ("Stopping…", "Waiting for restic to exit", "stop.circle", Tone.busy.color)
        case .okWithWarnings(let d, let summary, _):
            return ("Backed up", [rel.localizedString(for: d, relativeTo: Date()), summary, next].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                    Tone.headsUp.symbol, Tone.headsUp.color)
        case .cleanupStuck(let since, _):
            return ("Retention hasn’t run since " + since.formatted(date: .abbreviated, time: .shortened),
                    [lastSuccess?.parts.summary ?? "", next].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                    Tone.needsYou.symbol, Tone.needsYou.color)
        case .repeatedPartial:
            return (app.state(plan).text, lastSuccess?.parts.warnings.first ?? "Check the backup log for unreadable files.",
                    Tone.needsYou.symbol, Tone.needsYou.color)
        case .ok(let d):
            let msg = lastSuccess?.parts.summary ?? ""
            return ("Complete", [rel.localizedString(for: d, relativeTo: Date()), msg, next].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                    Tone.ok.symbol, Tone.ok.color)
        case .failed(let d, let msg):
            let first = msg.split(separator: "\n").first.map(String.init) ?? msg
            return ("Failed", [rel.localizedString(for: d, relativeTo: Date()), next, first].compactMap { $0 }.joined(separator: " · "), Tone.headsUp.symbol, Tone.headsUp.color)
        case .couldntStart(let d, let msg):
            let first = msg.split(separator: "\n").first.map(String.init) ?? msg
            return ("Couldn’t start", [rel.localizedString(for: d, relativeTo: Date()), next, first].compactMap { $0 }.joined(separator: " · "), Tone.headsUp.symbol, Tone.headsUp.color)
        case .halted(let d, let msg, let n):
            let first = msg.split(separator: "\n").first.map(String.init) ?? msg
            return ("Halted after \(n) runs failed or couldn’t start",
                    "Last " + [rel.localizedString(for: d, relativeTo: Date()), next, first].compactMap { $0 }.joined(separator: " · ") + " · resumes on its own when a run succeeds",
                    Tone.needsYou.symbol, Tone.needsYou.color)
        case .cancelled(let runtime):
            return ("Cancelled", PlanHealth.cancellationDetail(runtime), Tone.cancelled.symbol, Tone.cancelled.color)
        case .skipped(let d):
            return ("Skipped", rel.localizedString(for: d, relativeTo: Date()), Tone.skipped.symbol, Tone.skipped.color)
        case .overdue(let d):
            return ("Overdue", d.map { "No snapshot since " + rel.localizedString(for: $0, relativeTo: Date()) } ?? "No snapshot found", state.symbol, state.color)
        case .neverRun:
            return (next == nil ? "Ready" : "Scheduled", next ?? plan.schedule.summary, state.symbol, state.tone.color)
        }
    }

    var body: some View {
        let c = content
        HStack(spacing: 12) {
            if let run = app.state(plan).activeRun {
                StageIcon(run.stage, size: 32)
            } else {
                StatusSymbol(name: c.symbol, spinning: app.health(of: plan).spins).font(.system(size: 26)).foregroundStyle(c.color)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(c.title).font(.headline)
                if let run = app.state(plan).activeRun {
                    HStack(spacing: 6) {
                        ForEach(BackupStage.allCases, id: \.rawValue) { stage in
                            if stage != .prepare { Divider().frame(width: 14, height: 1).background(.secondary) }
                            Label(stage.label, systemImage: stage.rawValue < run.stage.rawValue ? "checkmark.circle.fill" : stage == run.stage ? "circle.inset.filled" : "circle")
                                .foregroundStyle(stage.rawValue < run.stage.rawValue ? Color.green : stage == run.stage ? Color.primary : Color.secondary)
                        }
                    }.font(.caption.weight(.medium))
                }
                Text(c.detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(app.liveProgress(plan) == nil ? 1 : 4)
                    .truncationMode(.tail).help(c.detail)
                if let w = warningLine {
                    Text(w).font(.callout).foregroundStyle(.orange).lineLimit(1).truncationMode(.tail).help(w).textSelection(.enabled)
                }
                if let p = app.liveProgress(plan), p.stage == .transfer {
                    if let f = ProgressText.fraction(p) { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                    if let file = p.currentFile {
                        Text(file).font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                    }
                    if expanded {
                        VStack(alignment: .leading, spacing: 1) {
                            if let parent = p.parent { Text("compared against " + parent).font(.caption).foregroundStyle(.secondary) }
                            ForEach(Array((p.recent ?? []).enumerated()), id: \.offset) { _, line in
                                Text(line.text).font(.caption.monospaced()).foregroundStyle(line.isError ? Color.orange : .secondary)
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
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator))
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
            return r.parts.warnings.isEmpty ? (Tone.ok.symbol, Tone.ok.color) : (Tone.headsUp.symbol, Tone.headsUp.color)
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
                let parts = r.parts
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
                .navigationTitle("Recent Activity")
        }
    }
}

/// One run's stored log, read from the history database.
/// What retention is waiting to remove (DECISIONS 38). Nothing is removed unless someone confirms this list.
struct RetentionSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    let plan: Plan
    let preview: RetentionPreview

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Remove \(preview.remove.count) of \(preview.total) snapshots?").font(.headline)
            Text((preview.reason == .regrouped
                  ? "This is the first cleanup since “\(plan.name)” can be renamed. Its snapshots now count as one group, so your keep rules cover fewer of them. "
                  : preview.reason == .changed ? "The removal list changed. Review the updated list before continuing. "
                  : "That is more than a normal cleanup removes. Check the keep rules if you didn’t expect it. ")
                 + "Rules: \(plan.retention.summary). Removed snapshots can’t be brought back.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Table(preview.remove) {
                TableColumn("Date") { Text($0.time.formatted(date: .abbreviated, time: .shortened)) }.width(150)
                TableColumn("Snapshot") { Text($0.shortID).monospaced() }.width(75)
                TableColumn("Host") { Text($0.host) }.width(90)
                TableColumn("Tags") { Text($0.tags.filter { !$0.hasPrefix("plan-id:") }.joined(separator: ", ")).help($0.tags.joined(separator: "\n")) }
            }
            HStack {
                Button("Keep All and Pause Retention") { app.decideRetention(preview, .keep); dismiss() }
                    .help("Nothing is removed until you turn retention back on in this backup’s Keep section.")
                Spacer()
                Button("Decide Later", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Remove \(preview.remove.count) Snapshots", role: .destructive) { app.decideRetention(preview, .confirm); dismiss() }
            }
        }
        .padding(16)
        .frame(width: 620, height: 420)
    }
}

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
            Text("Leave empty to auto-detect (bundled copy, Homebrew, PATH). restic 0.17.1 or newer is required.")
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
            if let p = problem { app.alert = "“\(request.plan.name)”: \(p)" }
            else if request.then == .backup { app.backupNow(request.plan, confirmed: true) }
        }
    }
}
