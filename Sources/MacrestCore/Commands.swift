import Foundation

/// Everything a front end can ask for (DECISIONS 35). Whatever needs a secret, a file or the Keychain goes through
/// macrest-run, as its own responsible process (DECISIONS 24, 28): a front end only renders `Status` and calls these.
public struct Commands: Sendable {
    public let runner: String
    /// Demo or test data (`MACREST_HOME`), passed to every macrest-run started from here.
    public let home: String?

    public init(runner: String, home: String?) { self.runner = runner; self.home = home }

    /// The macrest-run bundled next to this executable, with this process's data home.
    public static func bundled() -> Commands {
        let main = Bundle.main.bundleURL
        let runner = main.pathExtension == "app" ? main.appendingPathComponent("Contents/MacOS/macrest-run").path
            : (Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("macrest-run").path ?? "macrest-run")
        return Commands(runner: runner, home: ProcessInfo.processInfo.environment["MACREST_HOME"].flatMap { $0.isEmpty ? nil : $0 })
    }

    public var hasRunner: Bool { FileManager.default.isExecutableFile(atPath: runner) }

    private var env: [String: String] {
        var e = ProcessInfo.processInfo.environment
        if let h = home { e["MACREST_HOME"] = h }
        return e
    }

    // MARK: the log (macrest-run is its only writer, DECISIONS 33)

    /// Creates or converts the log; returns when it is ready to read.
    public func prepareHistory() async {
        guard let p = try? SpawnedProcess.launch(runner, ["record"], env: env, input: Data("[]".utf8)) else { return }
        _ = await p.wait()
    }

    /// Hands facts the front end learned (a restore it ran, a listing it saw, an answer) to macrest-run to record.
    public func record(_ events: [History.Event]) {
        guard let data = try? JSONEncoder().encode(events) else { return }
        _ = try? SpawnedProcess.launch(runner, ["record"], env: env, input: data)
    }

    // MARK: backups

    /// Back Up Now: macrest-run, started directly, in its own process group (quitting the front end doesn't end it).
    public func backupNow(_ planID: String) throws {
        ManualRun.request(planID)
        do {
            _ = try SpawnedProcess.launch(runner, ["run", planID], env: env, newProcessGroup: true,
                                          outputFile: AppPaths.logs.appendingPathComponent(planID + ".log").path)
        } catch {
            ManualRun.cancel(planID)
            throw error
        }
    }

    /// "Clean Up Now": the repository's pending retention, ignoring the backoff.
    public func cleanUpNow(_ repo: Repo) throws {
        _ = try SpawnedProcess.launch(runner, ["cleanup", repo.ref, "--now"], env: env, newProcessGroup: true,
                                      outputFile: AppPaths.logs.appendingPathComponent("cleanup.log").path)
    }

    /// Stop: the runner ends restic's whole process group and records the run as cancelled.
    public func stop(_ run: RunStatus) { kill(run.pid, SIGTERM) }

    // MARK: tests (macrest-run, with its own access)

    /// Runs macrest-run, feeding each stdout line to `line` on the caller's actor. Returns the exit status.
    public func runRunner(_ args: [String], env extra: [String: String], line: (String) -> Void) async throws -> Int32 {
        guard hasRunner else { throw ResticError(message: "macrest-run is not bundled with this build") }
        var e = env
        for (k, v) in extra { e[k] = v }
        let sp = try SpawnedProcess.launch(runner, args, env: e)
        let lines = Locked<[String]>([])
        async let drained: Void = PipeLines.read(sp.stdout) { l in lines.with { $0.append(l) } }
        async let errDrained: Void = PipeLines.read(sp.stderr) { _ in }
        var delivered = 0
        while true {
            let batch = lines.with { Array($0[delivered...]) }
            batch.forEach(line); delivered += batch.count
            if sp.hasExited { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        await drained; await errDrained
        lines.with { Array($0[delivered...]) }.forEach(line)
        return await sp.wait()
    }

    /// A plan's Test: `macrest-run preflight -` on the plan as edited. nil when it would start.
    public func testPlan(_ plan: Plan, step: (String) -> Void, headsUp: (HeadsUp.Item) -> Void = { _ in }) async -> String? {
        guard let json = try? JSONEncoder().encode(plan) else { return "Could not encode the plan" }
        var last = ""
        let status: Int32
        do {
            status = try await runRunner(["preflight", "-"], env: ["MACREST_PLAN_JSON": String(decoding: json, as: UTF8.self)]) { line in
                if let item = HeadsUp.decode(line) { headsUp(item); return }
                last = line
                if line.hasPrefix("Preflight · ") { step(line + "…") }
            }
        } catch { return error.localizedDescription }
        if status == 0 { return nil }
        for prefix in ["Couldn’t start · ", "Invalid: "] where last.hasPrefix(prefix) { return String(last.dropFirst(prefix.count)) }
        return last.isEmpty ? "Preflight failed (exit \(status))" : last
    }

    /// A repository's Test Connection (saved or not): macrest-run `test-repo`. Never initializes.
    public func testRepository(_ repo: Repo, _ stored: StoredSecrets, step: (String) -> Void) async -> RepositoryTest.Result {
        var result: RepositoryTest.Result?
        do {
            let e = try ResticBroker.request(repo: repo, stored: stored, base: [:])
            let status = try await runRunner(["test-repo", "-"], env: e) { line in
                if let r = RepositoryTest.decode(line) { result = r } else if line.hasPrefix("Preflight · ") { step(line + "…") }
            }
            return result ?? .failed("Test ended without a result (exit \(status))")
        } catch { return .failed(error.localizedDescription) }
    }

    /// Creates the repository (macrest-run `init-repo`), with its setup run first.
    public func initRepository(_ repo: Repo, _ stored: StoredSecrets) async throws {
        var last = ""
        let e = try ResticBroker.request(repo: repo, stored: stored, base: [:])
        let status = try await runRunner(["init-repo", "-"], env: e) { last = $0 }
        if status != 0 { throw ResticError(message: last.isEmpty ? "Initialize failed (exit \(status))" : last) }
    }

    // MARK: config edits (the same rules for every front end)

    /// Saves a repository: typed secrets go to its Keychain slots (an empty field keeps what is stored), slots no
    /// repository uses any more are dropped, every plan using it picks up the change, and the config is written.
    public func saveRepository(_ repo: Repo, stored: StoredSecrets, in config: inout Config) throws {
        if repo.password == .stored, let pw = stored.password, !pw.isEmpty { try secret("set", repo.key + "/password", value: pw) }
        for (k, src) in repo.env where src == .stored {
            if let v = stored.env[k], !v.isEmpty { try secret("set", repo.key + "/env/" + k, value: v) }
        }
        let old = config.repository(repo.ref)
        config.upsert(repo)
        if let old = old {
            let inUse = config.repositories.reduce(into: Set<String>()) { $0.formUnion($1.storedSlots) }
            for slot in old.storedSlots.subtracting(inUse) { try? secret("delete", slot) }
        }
        ConfigStore.save(config)
    }

    /// Adds or replaces a plan. Returns whether it is new.
    @discardableResult
    public func savePlan(_ plan: Plan, in config: inout Config) -> Bool {
        let isNew = !config.plans.contains { $0.id == plan.id }
        if let i = config.plans.firstIndex(where: { $0.id == plan.id }) { config.plans[i] = plan } else { config.plans.append(plan) }
        ConfigStore.save(config)
        return isNew
    }

    /// Removes a plan; its repository stays, and so does its history (the log is append-only).
    public func deletePlan(_ id: String, in config: inout Config) {
        config.deletePlan(id)
        ConfigStore.save(config)
    }

    /// Removes a repository from macrest (refused while plans use it, unless `cascade`). Only macrest's own Keychain
    /// values for it are deleted; picked Keychain items and the repository's contents are never touched. Returns the
    /// plans removed with it.
    public func deleteRepository(_ ref: String, cascade: Bool, in config: inout Config) throws -> [String] {
        let (removed, slots) = try config.deleteRepository(ref, cascade: cascade)
        for slot in slots { try? secret("delete", slot) }
        ConfigStore.save(config)
        return removed
    }

    // MARK: the Keychain (values only ever through macrest-run)

    /// Writes or deletes one of macrest's own Keychain slots through macrest-run (the value over stdin).
    public func secret(_ verb: String, _ account: String, value: String? = nil) throws {
        guard hasRunner else {  // a bare `swift run`: no runner bundled
            if let v = value { try Keychain.saveValue(v, account: account) } else { Keychain.deleteValue(account: account) }
            return
        }
        let p = try SpawnedProcess.launch(runner, ["secret", verb, account], env: env, input: Data((value ?? "").utf8))
        let sem = DispatchSemaphore(value: 0)
        let code = Locked<Int32>(-1)
        Task.detached { let c = await p.wait(); code.with { $0 = c }; sem.signal() }
        sem.wait()
        guard code.with({ $0 }) == 0 else { throw ResticError(message: "Could not update the Keychain (\(account))") }
    }

    /// Keychain items to pick from: service and account only; values are never read.
    public func keychainItems() -> [(service: String, account: String)] { Keychain.existingItems() }

    // MARK: the repository (restic through macrest-run's broker)

    public func resticAvailable(_ path: String?) -> Bool { Restic.locate(override: path) != nil }
    /// Where restic would be found (for Settings' placeholder).
    public func resticLocation(_ path: String? = nil) -> String? { Restic.locate(override: path)?.path }

    /// restic, brokered: macrest-run resolves the secrets, the front end never reads one (DECISIONS 24).
    public func restic(_ path: String?) throws -> Restic {
        guard let url = Restic.locate(override: path) else {
            throw ResticError(message: "restic not found. Run `brew install restic` or set its path in Settings.")
        }
        return Restic(binary: url, broker: hasRunner ? URL(fileURLWithPath: runner) : nil)
    }

    public func snapshots(_ repo: Repo, resticPath: String?) async throws -> [Snapshot] {
        try await restic(resticPath).snapshots(repo: repo)
    }

    /// Lists a repository's snapshots and records what it showed, for each plan on it and for the repository as a
    /// whole, so health and counts come from the log afterwards (DECISIONS 26).
    public func listSnapshots(_ repo: Repo, config: Config, hosts: [String]) async throws -> [Snapshot] {
        let s = try await snapshots(repo, resticPath: config.resticPath)
        var facts = config.plans.filter { $0.repo.key == repo.key }.map { FreshnessCheck.observation($0, snapshots: s, hosts: hosts) }
        facts.append(SnapshotObservation(planID: Status.repoObservationKey(repo), repoKey: repo.key, at: Date(),
                                         count: s.count, newest: s.map(\.time).max()))
        facts.forEach(History.observe)
        return s
    }

    public func setResticPath(_ path: String, in config: inout Config) {
        config.resticPath = path.isEmpty ? nil : path
        ConfigStore.save(config)
    }
    public func ls(_ repo: Repo, snapshot: String, path: String, resticPath: String?) async throws -> [Node] {
        try await restic(resticPath).ls(snapshot: snapshot, path: path, repo: repo)
    }
    public func probe(_ repo: Repo, _ stored: StoredSecrets, resticPath: String?) async -> ProbeResult {
        guard let r = try? restic(resticPath) else { return .failed("restic not found") }
        return await r.probe(repo: repo, stored: stored)
    }
    public func check(_ repo: Repo, resticPath: String?, job: ResticJob) async throws {
        try await restic(resticPath).check(repo: repo, job: job)
    }
    public func restore(_ repo: Repo, snapshot: String, includes: [String], target: String, resticPath: String?, job: ResticJob) async throws {
        try await restic(resticPath).restore(snapshot: snapshot, includes: includes, target: target, repo: repo, job: job)
    }
}
