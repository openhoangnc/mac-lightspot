import AppKit

// MARK: - Clean Dev Mac (cdm) Provider
//
// cdm's scan-and-clean, inside Lightspot: the "Clean Dev Mac" search row, and the state
// behind the cleaner overlay. A scan loads cdm's rules, expands their patterns and measures
// every match like `du`, and with it cdm's two notes (what a restart would free, Claude
// Code's history); then the repo scan, which follows every cache scan as it does in every
// interactive cdm run, adds one row per code repo; a clean deletes what the user ticked, each
// path through cdm's safety gate, and writes cdm's log as it goes (`CleanDevMacRun`). All of it
// runs on a background queue and publishes snapshots, so `search()` and the overlay only ever
// read memory (invariant 0).

final class CleanDevMacProvider: @unchecked Sendable {
    static let shared = CleanDevMacProvider()

    // MARK: Search row

    static let resultID = "action-clean-dev-mac"
    /// The row's action. A sentinel, like `internal:copy-ip`: `SearchAction` is Codable and
    /// persisted in search history, and the view model opens the cleaner on it.
    static let openScript = "internal:clean-dev-mac"
    static let title = "Clean Dev Mac"
    /// Stored in search history in place of the live subtitle, whose sizes go stale.
    static let fixedSubtitle = "Reclaim disk from dev caches & build artifacts (cdm)"
    static let symbol = "sparkles"

    static let keywords = [
        "cdm", "cleandevmac", "clean mac", "cleanup", "clean up", "cleaner", "disk cleanup",
        "reclaim disk", "reclaim space", "free up space", "free up disk", "dev caches",
        "developer caches", "build caches", "clear cache", "clear caches", "cache cleaner",
        "derived data", "deriveddata", "xcode cache", "npm cache", "gradle cache", "junk",
    ]
    private static let lowercaseTitle = title.lowercased()

    /// The whole cdm, for what only it can clean (Docker / Podman, Rust toolchains,
    /// orphaned app data, and project junk on a Mac without git): run the way its README
    /// runs it, straight from the latest release, with nothing installed.
    static let terminalCommand = "curl -fsSL https://github.com/cleandevmac/cdm/releases/latest/download/cdm | bash"

    static func openInTerminal() {
        TerminalLauncher.run(terminalCommand)
    }

    func search(_ query: SearchQuery) -> [SearchResult] {
        guard !query.isEmpty else { return [] }
        var best = FuzzyMatcher.score(query: query, targetLower: Self.lowercaseTitle, targetTokens: [], targetInitials: nil)
        for keyword in Self.keywords {
            if let score = FuzzyMatcher.score(query: query, targetLower: keyword, targetTokens: [], targetInitials: nil) {
                best = max(best ?? 0, score * 0.95)
            }
        }
        guard let score = best else { return [] }
        return [SearchResult(
            id: Self.resultID,
            title: Self.title,
            subtitle: Self.subtitle(for: snapshot),
            iconType: .systemSymbol(name: Self.symbol),
            category: .quickActions,
            score: score,
            action: .runQuickAction(script: Self.openScript, usesOsascript: false)
        )]
    }

    static func subtitle(for snapshot: Snapshot) -> String {
        switch snapshot.phase {
        case .idle, .failed:
            return "Find dev caches & build junk to reclaim (cdm) · ↵ Scan · ⌘↵ cdm in Terminal"
        case .loadingRules:
            return "Loading cdm's rules…"
        case .measuring(let done, let total):
            return "Measuring reclaimable space… \(done) of \(total)"
        case .scanningRepos(let done, let total):
            return total == 0 ? "Looking for code repos…" : "Scanning code repos… \(done) of \(total)"
        case .ready:
            guard !snapshot.entries.isEmpty else { return "Nothing to reclaim · ↵ Rescan · ⌘↵ cdm in Terminal" }
            let count = snapshot.entries.count
            return "\(CleanDevMacEngine.humanKB(uniqueKB(snapshot.entries))) reclaimable in \(count) \(count == 1 ? "category" : "categories") · ↵ Review · ⌘↵ cdm in Terminal"
        case .cleaning(let done, let total):
            return "Cleaning… \(done) of \(total)"
        case .finished:
            return "Freed \(CleanDevMacEngine.humanKB(snapshot.receipt?.freedKB ?? 0)) · ↵ Rescan"
        }
    }

    // MARK: State

    /// One category the scan found something for.
    struct Entry: Sendable, Equatable, Identifiable {
        /// The rule's position in its rule set, or `projectIDBase` + n for a repo's row;
        /// stable for one scan.
        let id: Int
        let rule: CleanDevMacRule
        let paths: [String]
        /// KiB per path, aligned with `paths`, as one `du -sk` over all of them prints it:
        /// a file hard-linked into two of them counts in the first.
        let sizes: [Int]
        /// What happens to each path, aligned with `paths`: the rule's method, except in a
        /// repo's row, where regenerable folders are deleted and other ignored files go to
        /// the Trash.
        let methods: [CleanDevMacRule.Method]
        /// When the scan that found it began. An archived Claude session with a transcript that was
        /// written to since stays: in a row that doesn't say, every one that has a transcript.
        let scannedAt: Date

        init(id: Int, rule: CleanDevMacRule, paths: [String], sizes: [Int], methods: [CleanDevMacRule.Method]? = nil, scannedAt: Date = .distantPast) {
            self.id = id
            self.rule = rule
            self.paths = paths
            self.sizes = sizes
            self.methods = methods ?? Array(repeating: rule.method, count: paths.count)
            self.scannedAt = scannedAt
        }

        var sizeKB: Int { sizes.reduce(0, +) }
    }

    /// Where repo rows' IDs start, far above any rule's position.
    static let projectIDBase = 100_000

    enum Phase: Sendable, Equatable {
        case idle
        case loadingRules
        case measuring(done: Int, total: Int)
        /// Listing repos with git; `total` is 0 while the home folder is still being walked.
        case scanningRepos(done: Int, total: Int)
        case ready
        case cleaning(done: Int, total: Int)
        case finished
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .loadingRules, .measuring, .scanningRepos, .cleaning: return true
            case .idle, .ready, .finished, .failed: return false
            }
        }
    }

    /// cdm's project scan, from the cleaner's side. It runs after every cache scan, as every
    /// interactive cdm run does.
    enum RepoScan: Sendable, Equatable {
        /// No repo rows: no project rules, no git to prove anything with, or the repo scan
        /// hasn't finished (`phase` says which).
        case unavailable
        /// Done, with the number of repos found.
        case scanned(repos: Int)
    }

    struct Receipt: Sendable, Equatable {
        /// Measured size of what was deleted or moved to the Trash.
        let freedKB: Int
        let removedCount: Int
        let movedToTrash: Bool
        /// One line per path that was refused or could not be removed, and per count of archived
        /// Claude sessions that stayed.
        let problems: [String]
        let diskBefore: CleanDevMacEngine.DiskStats?
        let diskAfter: CleanDevMacEngine.DiskStats?
        /// The folder in the Trash the archived Claude sessions went to; the log has the command
        /// that puts them back.
        var sessionsFolder: String? = nil
    }

    struct Snapshot: Sendable, Equatable {
        var phase: Phase = .idle
        /// Biggest first.
        var entries: [Entry] = []
        /// Categories only cdm cleans; the overlay names them next to ⌘↵.
        var terminalOnly: [String] = []
        var source: CleanDevMacRuleSet.Source?
        var disk: CleanDevMacEngine.DiskStats?
        var scannedAt: Date?
        var receipt: Receipt?
        /// What a restart would free, measured with each scan (cdm's restart estimate).
        var restart: CleanDevMacEngine.RestartEstimate?
        /// Claude Code's session history, when it holds transcripts past Claude Code's own
        /// age limit and nothing has Claude Code age Desktop sessions out.
        var claudeHistory: CleanDevMacEngine.ClaudeHistory?
        var repos: RepoScan = .unavailable
        /// Bumped by every completed scan, so the overlay resets its ticks to the defaults.
        /// The repo scan only adds rows, so it leaves this, and the ticks, alone.
        var generation = 0
    }

    struct Environment: Sendable {
        var home: String
        var bundledRules: URL?
        var processEnvironment: [String: String]
        var fetchRemoteRules: @Sendable (@escaping @Sendable (CleanDevMacRuleSet?) -> Void) -> Void
        var moveToTrash: @Sendable (URL) throws -> Void
        /// The git that proves repo junk ignored; without one the repo scan is cdm's alone.
        var git: String? = CleanDevMacProjects.gitExecutable()
        /// cdm's restart estimate, measured with each scan; nil leaves it out. It reads the
        /// whole machine, not the home folder, so only the live environment measures it.
        var restartEstimate: @Sendable () -> CleanDevMacEngine.RestartEstimate? = { nil }
        /// This user's own temp folders (cdm's `USER_FOLDER`), the one place off the home
        /// folder the safety gate lets a rule reach; nil keeps every rule at home.
        var userFolder: String? = nil
        /// This user's running app processes, which the clone kind keeps the copies of; with
        /// none it offers nothing.
        var appProcesses: @Sendable () -> [CleanDevMacEngine.AppProcess] = { [] }
        /// Moves one file or folder of an archived Claude session to its place in the Trash, or
        /// back. It refuses unless an environment says how, so what only reads never moves one.
        var moveSessionFile: @Sendable (_ path: String, _ destination: String) throws -> Void = { _, _ in
            throw CocoaError(.featureUnsupported)
        }

        static var live: Environment {
            let home = NSHomeDirectory()
            return Environment(
                home: home,
                bundledRules: CleanDevMacRules.bundledDirectory,
                processEnvironment: ProcessInfo.processInfo.environment,
                fetchRemoteRules: { CleanDevMacRules.fetchRemote(completion: $0) },
                moveToTrash: { try CleanDevMacEngine.moveToTrash($0) },
                restartEstimate: { CleanDevMacEngine.restartEstimate(home: home) },
                userFolder: CleanDevMacEngine.userFolder(),
                appProcesses: { CleanDevMacEngine.runningAppProcesses() },
                moveSessionFile: { try CleanDevMacEngine.move($0, to: $1) }
            )
        }
    }

    /// A finished scan stands this long before opening the cleaner measures again.
    static let rescanAfter: TimeInterval = 5 * 60
    /// Rules fetched from GitHub are reused this long.
    static let remoteRulesLifetime: TimeInterval = 60 * 60

    let environment: Environment
    private let lock = NSLock()
    private var state = Snapshot()
    private var remoteRules: (rules: CleanDevMacRuleSet, fetchedAt: Date)?
    /// The rules of the last scan, which `heldRules` hands to Mac Tweaks.
    private var scannedRules: CleanDevMacRuleSet?
    private var observer: (@Sendable () -> Void)?
    private var lastProgressReport = Date.distantPast
    private let queue = DispatchQueue(label: "com.lightspot.cleandevmac", qos: .userInitiated)
    /// The clean in progress, one at a time.
    private let run: CleanDevMacRun

    init(environment: Environment = .live) {
        self.environment = environment
        run = CleanDevMacRun(log: CleanDevMacEngine.logURL(home: environment.home))
    }

    /// Non-blocking: the latest state, for `search()` and the overlay.
    var snapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    /// The rules the cleaner holds now, loading nothing: the last scan's, else the ones it
    /// fetched from GitHub. Mac Tweaks reads them to leave these caches to the cleaner.
    var heldRules: CleanDevMacRuleSet? {
        lock.lock()
        defer { lock.unlock() }
        return scannedRules ?? remoteRules?.rules
    }

    /// Called on the main queue after each change of `snapshot`.
    func setObserver(_ observer: (@Sendable () -> Void)?) {
        lock.lock()
        self.observer = observer
        lock.unlock()
    }

    private func notify() {
        lock.lock()
        let observer = self.observer
        lock.unlock()
        if let observer { DispatchQueue.main.async(execute: observer) }
    }

    private func update(_ change: (inout Snapshot) -> Void) {
        lock.lock()
        change(&state)
        lock.unlock()
        notify()
    }

    /// Progress is reported at most ten times a second: a scan measures a few hundred
    /// paths, and every report is a SwiftUI pass.
    private func reportProgress(_ phase: Phase) {
        lock.lock()
        state.phase = phase
        let now = Date()
        let due = now.timeIntervalSince(lastProgressReport) >= 0.1
        if due { lastProgressReport = now }
        lock.unlock()
        if due { notify() }
    }

    /// Size of `entries` with a path that two categories share counted once.
    static func uniqueKB(_ entries: [Entry]) -> Int {
        var seen = Set<String>()
        var total = 0
        for entry in entries {
            for (path, size) in zip(entry.paths, entry.sizes) where seen.insert(path).inserted {
                total += size
            }
        }
        return total
    }

    // MARK: Scanning

    /// Starts a scan unless one is running, or (without `force`) a recent one stands.
    func startScan(force: Bool = false) {
        lock.lock()
        let fresh = state.phase == .ready && state.scannedAt.map { Date().timeIntervalSince($0) < Self.rescanAfter } == true
        guard !state.phase.isBusy, force || !fresh else {
            lock.unlock()
            return
        }
        state.phase = .loadingRules
        lock.unlock()
        notify()

        resolveRules { [self] result in
            queue.async { [self] in
                switch result {
                case .success(let rules):
                    // cdm's notes beside its disk line, measured while the caches are: lsof
                    // alone can take seconds.
                    let notes = Notes()
                    let measuringNotes = DispatchGroup()
                    DispatchQueue.global(qos: .userInitiated).async(group: measuringNotes) { [environment] in
                        notes.restart = environment.restartEstimate()
                        notes.claudeHistory = CleanDevMacEngine.claudeHistory(
                            folder: CleanDevMacEngine.claudeFolder(home: environment.home, environment: environment.processEnvironment),
                            now: Int(Date().timeIntervalSince1970)
                        )
                    }
                    let scan = scanEntries(rules) { done, total in
                        self.reportProgress(.measuring(done: done, total: total))
                    }
                    measuringNotes.wait()
                    let disk = CleanDevMacEngine.diskStats(path: environment.home)
                    let git = rules.projects.isEmpty ? nil : environment.git
                    lock.lock()
                    scannedRules = rules
                    lock.unlock()
                    // The cache rows publish with the phase still busy, so the list appears
                    // once, with the repo rows, and no ↵ can open a plan without them. This
                    // publish resets the ticks (generation); the repo scan's keeps them.
                    update { state in
                        state.phase = git == nil ? .ready : .scanningRepos(done: 0, total: 0)
                        state.entries = scan.entries
                        state.terminalOnly = scan.terminalOnly
                        state.source = rules.source
                        state.disk = disk
                        state.restart = notes.restart
                        state.claudeHistory = notes.claudeHistory
                        state.scannedAt = Date()
                        state.receipt = nil
                        state.repos = .unavailable
                        state.generation += 1
                    }
                    if let git { scanRepos(rules, git: git) }
                case .failure(let message):
                    update { $0.phase = .failed(message.text) }
                }
            }
        }
    }

    struct LoadFailure: Error {
        let text: String
    }

    /// Carries the notes out of the block that measures them; read only after it is done.
    private final class Notes: @unchecked Sendable {
        var restart: CleanDevMacEngine.RestartEstimate?
        var claudeHistory: CleanDevMacEngine.ClaudeHistory?
    }

    /// cdm's order: its local rules folder if there is one, then GitHub, then — unlike
    /// piped cdm, which has no copy of its own — the rules shipped in the app. A local
    /// folder that cannot be read is an error, not a reason to go online: the user wrote
    /// those rules, possibly to keep something out of reach.
    func resolveRules(completion: @escaping @Sendable (Result<CleanDevMacRuleSet, LoadFailure>) -> Void) {
        queue.async { [self] in
            let local = CleanDevMacRules.localDirectory(home: environment.home)
            if FileManager.default.fileExists(atPath: local.appendingPathComponent(CleanDevMacRules.indexFileName).path) {
                if let rules = CleanDevMacRules.load(directory: local, source: .local) {
                    completion(.success(rules))
                } else {
                    completion(.failure(LoadFailure(text: "The rules in ~/.cleandevmac/rules could not be read.")))
                }
                return
            }
            lock.lock()
            let cached = remoteRules.flatMap { Date().timeIntervalSince($0.fetchedAt) < Self.remoteRulesLifetime ? $0.rules : nil }
            lock.unlock()
            if let cached {
                completion(.success(cached))
                return
            }
            environment.fetchRemoteRules { [self] fetched in
                if let fetched {
                    lock.lock()
                    remoteRules = (fetched, Date())
                    lock.unlock()
                    completion(.success(fetched))
                } else if let bundled = environment.bundledRules.flatMap({ CleanDevMacRules.load(directory: $0, source: .bundled) }) {
                    completion(.success(bundled))
                } else {
                    completion(.failure(LoadFailure(text: "cdm's rules could not be loaded from GitHub.")))
                }
            }
        }
    }

    /// Where the IDs of a rule's rows start when it offers one row per item (an idle
    /// AVD's image): above every rule's position, below `projectIDBase`.
    static let itemIDBase = 50_000

    /// Blocking: what `rules` find under the home folder, biggest first, plus the names of
    /// the categories left to cdm (its own terminal-only ones, and any whose every pattern
    /// lies in a folder Lightspot does not read).
    func scanEntries(_ rules: CleanDevMacRuleSet, now: Date = Date(),
                     progress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil) -> (entries: [Entry], terminalOnly: [String]) {
        let home = environment.home
        let physicalHome = CleanDevMacEngine.physicalPath(home)
        let userFolder = environment.userFolder
        let seconds = Int(now.timeIntervalSince1970)
        let processes = rules.rules.contains { $0.kind == .codeSignClones } ? environment.appProcesses() : []
        let avdUsers = rules.rules.contains { $0.kind == .androidImages || $0.kind == .androidIdleImages }
            ? CleanDevMacEngine.avdImageUsers(home: home, environment: environment.processEnvironment)
            : []
        let imagesInUse = avdUsers.map(\.ref)
        // Before any row: the old transcripts' leaves out what the archived sessions' offers,
        // whichever rule comes first, so that a transcript is offered and counted once.
        let archived = rules.rules.map { $0.kind == .claudeArchived ? archivedSessions($0, physicalHome: physicalHome) : [] }
        let archivedPaths = Set(archived.joined().flatMap(\.paths))
        var terminalOnly = rules.terminalOnly
        if !rules.projects.isEmpty && environment.git == nil {
            // Nothing can be proven ignored without git, so the repo scan stays with cdm.
            terminalOnly += rules.projects.categoryNames
        }
        var candidates: [(id: Int, rule: CleanDevMacRule, paths: [String])] = []
        // Rows that come sized: du would count a clone's shared blocks once per copy.
        var sized: [Entry] = []
        var nextItemID = Self.itemIDBase
        for (id, rule) in rules.rules.enumerated() {
            if rule.patterns.allSatisfy({ CleanDevMacEngine.isOutOfScope(CleanDevMacEngine.expandTilde($0, home: home), home: home) }) {
                terminalOnly.append(rule.name)
                continue
            }
            switch rule.kind {
            case .androidIdleImages:
                guard let days = rule.idleDays else { continue }
                for image in CleanDevMacEngine.idleImages(patterns: rule.patterns, users: avdUsers, days: days, now: seconds,
                                                          home: home, physicalHome: physicalHome) {
                    candidates.append((nextItemID, Self.idleImageRule(rule, image), [image.path]))
                    nextItemID += 1
                }
            case .claudeTranscripts:
                guard let days = rule.idleDays else { continue }
                let old = CleanDevMacEngine.oldTranscripts(patterns: rule.patterns, days: days, now: seconds,
                                                           home: home, physicalHome: physicalHome, offered: archivedPaths)
                if old.sessions > 0 { candidates.append((id, Self.sessionsRule(rule, sessions: old.sessions), old.paths)) }
            case .claudeArchived:
                let sessions = archived[id].reduce(0) { $0 + $1.sessions }
                if sessions > 0 { candidates.append((id, Self.sessionsRule(rule, sessions: sessions), archived[id].flatMap(\.paths))) }
            case .olderVersions:
                let paths = CleanDevMacEngine.olderVersionPaths(patterns: rule.patterns, home: home, physicalHome: physicalHome)
                if !paths.isEmpty { candidates.append((id, rule, paths)) }
            case .codeSignClones:
                let clones = CleanDevMacEngine.codeSignClones(patterns: rule.patterns, processes: processes, now: seconds,
                                                              home: home, physicalHome: physicalHome, userFolder: userFolder)
                if !clones.paths.isEmpty {
                    sized.append(Entry(id: id, rule: Self.clonesRule(rule, copies: clones.paths.count), paths: clones.paths, sizes: clones.sizes))
                }
            case .paths, .androidImages, .project:
                var paths = CleanDevMacEngine.matchedPaths(
                    patterns: rule.patterns, home: home, physicalHome: physicalHome, userFolder: userFolder,
                    skip: rule.kind == .androidImages ? imagesInUse : []
                )
                if rule.method == .emptytrash {
                    paths = paths.filter { $0 == CleanDevMacEngine.trashPath(home: home) }
                }
                if !paths.isEmpty { candidates.append((id, rule, paths)) }
            }
        }

        let measured = Self.measure(candidates.map(\.paths), progress: progress)
        let entries = candidates.enumerated()
            .map { Entry(id: $0.element.id, rule: $0.element.rule, paths: $0.element.paths, sizes: measured[$0.offset], scannedAt: now) }
        return (Self.biggestFirst(entries + sized), terminalOnly)
    }

    /// The leftover copies' row, saying how many it holds, as cdm's row does.
    static func clonesRule(_ rule: CleanDevMacRule, copies: Int) -> CleanDevMacRule {
        CleanDevMacRule(
            kind: rule.kind, icon: rule.icon, name: rule.name,
            desc: "\(copies) \(copies == 1 ? "copy" : "copies"). \(rule.desc)",
            method: rule.method, isDefault: rule.isDefault, patterns: rule.patterns, procs: rule.procs, idleDays: rule.idleDays
        )
    }

    /// One idle image's row, as cdm writes it: named after the image, and saying which
    /// AVDs would no longer boot and how to reinstall it.
    static func idleImageRule(_ rule: CleanDevMacRule, _ image: CleanDevMacEngine.IdleImage) -> CleanDevMacRule {
        let relative = image.path.range(of: "/system-images/").map { String(image.path[$0.upperBound...]) }
            ?? (image.path as NSString).lastPathComponent
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let since = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(image.lastStarted)))
        let package = "system-images;" + relative.replacingOccurrences(of: "/", with: ";")
        return CleanDevMacRule(
            kind: rule.kind, icon: rule.icon, name: "\(rule.name): \(relative)",
            desc: "Booted only by \(image.avds.joined(separator: ", ")), last started \(since). \(rule.desc) Reinstall: sdkmanager \"\(package)\"",
            method: rule.method, isDefault: rule.isDefault, patterns: rule.patterns, procs: rule.procs, idleDays: rule.idleDays
        )
    }

    /// The archived sessions `rule` offers now: at the scan, and again at the clean, which
    /// passes the paths it is about to move (`CleanDevMacEngine.archivedSessions`).
    private func archivedSessions(_ rule: CleanDevMacRule, physicalHome: String,
                                  planned: (paths: Set<String>, since: Date)? = nil) -> [CleanDevMacEngine.ArchivedUnit] {
        let home = environment.home
        let claudeFolder = CleanDevMacEngine.claudeFolder(home: home, environment: environment.processEnvironment)
        return CleanDevMacEngine.archivedSessions(patterns: rule.patterns, claudeFolder: claudeFolder,
                                                  home: home, physicalHome: physicalHome, planned: planned)
    }

    /// The row of the old transcripts or the archived sessions, saying how many sessions it
    /// holds, as cdm's rows do.
    static func sessionsRule(_ rule: CleanDevMacRule, sessions: Int) -> CleanDevMacRule {
        CleanDevMacRule(
            kind: rule.kind, icon: rule.icon, name: rule.name,
            desc: "\(sessions) \(sessions == 1 ? "session" : "sessions"). \(rule.desc)",
            method: rule.method, isDefault: rule.isDefault, patterns: rule.patterns, procs: rule.procs, idleDays: rule.idleDays
        )
    }

    /// Measures every path, several at a time: it is file-system walking, and the big
    /// caches (DerivedData, Gradle, node_modules) dominate however it is ordered. Each list
    /// is sized as cdm sizes a row, with one `du` over all its paths, so a file hard-linked
    /// into two of them counts once (`CleanDevMacEngine.allocatedKB(_:)`). Sizes come back
    /// aligned with `pathLists`.
    static func measure(_ pathLists: [[String]], progress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil) -> [[Int]] {
        let jobs = pathLists.enumerated().flatMap { list in
            list.element.enumerated().map { (list: list.offset, index: $0.offset, path: $0.element) }
        }
        let sizes = Measurements(pathLists.map(\.count))
        progress?(0, jobs.count)
        DispatchQueue.concurrentPerform(iterations: jobs.count) { index in
            let job = jobs[index]
            let done = sizes.record(CleanDevMacEngine.usage(job.path) ?? CleanDevMacEngine.Usage(), list: job.list, path: job.index)
            progress?(done, jobs.count)
        }
        return sizes.all
    }

    /// Entries with something in them, biggest first; equal sizes keep rule order.
    static func biggestFirst(_ entries: [Entry]) -> [Entry] {
        entries.filter { $0.sizeKB > 0 }.sorted { $0.sizeKB != $1.sizeKB ? $0.sizeKB > $1.sizeKB : $0.id < $1.id }
    }

    // MARK: Repo scan

    /// Blocking, on `queue`: cdm's repo scan, run after every cache scan. Adds one row per
    /// repo (or group root) to the list, unticked, and keeps the ticks the cache scan set:
    /// it never bumps `generation`.
    private func scanRepos(_ rules: CleanDevMacRuleSet, git: String) {
        let found = CleanDevMacProjects.scan(rules.projects, home: environment.home, git: git) { done, total in
            self.reportProgress(.scanningRepos(done: done, total: total))
        }
        let rows = projectEntries(found.projects) { done, total in
            self.reportProgress(.measuring(done: done, total: total))
        }
        let disk = CleanDevMacEngine.diskStats(path: environment.home)
        update { state in
            state.phase = .ready
            state.entries = Self.biggestFirst(state.entries + rows)
            state.repos = .scanned(repos: found.repoCount)
            state.disk = disk ?? state.disk
        }
    }

    /// Blocking: measured rows for `projects`, named after each repo, as cdm names them.
    func projectEntries(_ projects: [CleanDevMacProjects.Project],
                        progress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil) -> [Entry] {
        let home = environment.home
        let measured = Self.measure(projects.map(\.paths), progress: progress)
        return projects.enumerated().map { index, project in
            let shown = CleanDevMacEngine.displayPath(project.key, home: home)
            let rule = CleanDevMacRule(
                kind: .project,
                icon: "📁",
                name: shown,
                desc: "Project junk in \(shown): \(project.summary). Everything here is git-ignored: regenerable build/dependency dirs are deleted; other ignored items (e.g. local config, logs) go to the Trash (recoverable); .env* files and .claude/settings.local.json are always left alone.",
                method: .rm,
                isDefault: false,
                patterns: [],
                procs: []
            )
            return Entry(id: Self.projectIDBase + index, rule: rule, paths: project.paths, sizes: measured[index], methods: project.methods)
        }
    }

    private final class Measurements: @unchecked Sendable {
        private let lock = NSLock()
        private var sizes: [[Int]]
        /// Each list's walks until its last path is in; then the list is sized and they go.
        private var walks: [[CleanDevMacEngine.Usage]]
        private var pending: [Int]
        private var done = 0

        init(_ counts: [Int]) {
            sizes = counts.map { [Int](repeating: 0, count: $0) }
            walks = counts.map { [CleanDevMacEngine.Usage](repeating: CleanDevMacEngine.Usage(), count: $0) }
            pending = counts
        }

        /// Stores one path's walk, sizes its list once the list is complete, and returns
        /// how many paths are measured in all.
        func record(_ walk: CleanDevMacEngine.Usage, list: Int, path: Int) -> Int {
            lock.lock()
            defer { lock.unlock() }
            walks[list][path] = walk
            pending[list] -= 1
            if pending[list] == 0 {
                sizes[list] = CleanDevMacEngine.allocatedKB(walks[list])
                walks[list] = []
            }
            done += 1
            return done
        }

        var all: [[Int]] {
            lock.lock()
            defer { lock.unlock() }
            return sizes
        }
    }

    // MARK: Cleaning

    /// Cleans the entries of the current scan whose IDs are given. Only from `.ready`:
    /// the overlay confirms the plan first, and a second clean of the same scan would act
    /// on sizes that no longer exist.
    func clean(_ ids: Set<Int>) {
        lock.lock()
        let selected = state.entries.filter { ids.contains($0.id) }
        guard state.phase == .ready, !selected.isEmpty else {
            lock.unlock()
            return
        }
        let total = selected.reduce(0) { $0 + $1.paths.count }
        state.phase = .cleaning(done: 0, total: total)
        lock.unlock()
        notify()

        queue.async { [self] in
            _ = termination
            let receipt = performClean(selected) { done in
                self.reportProgress(.cleaning(done: done, total: total))
            }
            update { state in
                state.phase = .finished
                state.receipt = receipt
                state.entries = []
                state.disk = receipt.diskAfter ?? state.disk
            }
        }
    }

    /// Stops a running clean because the app is quitting, and lets no other begin. An archived
    /// session on its way gets there first, with the rest of the log, which takes milliseconds;
    /// anything else stops where it is, as the log then says. Called on the main thread, and kept
    /// under the 5 s a newer build gives this one to go (`SingleInstanceGuard.claim`).
    func stopCleaning(within limit: TimeInterval = 4) {
        run.stop(within: limit)
    }

    /// Whether the app is quitting.
    var isStopping: Bool { run.isStopping }

    /// SIGTERM ends a program where it stands, and is how install.sh stops the copy that runs
    /// (`pkill`). From the first clean on it is a quit as well.
    private lazy var termination: DispatchSourceSignal = {
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
        // A handler and not SIG_IGN, which child processes would inherit; and none before the
        // source hears the signal, or one could be lost.
        source.setRegistrationHandler { signal(SIGTERM) { _ in } }
        source.setEventHandler { [self] in
            stopCleaning()
            signal(SIGTERM, SIG_DFL)
            kill(getpid(), SIGTERM)
        }
        source.resume()
        return source
    }()

    /// cdm's `clean_order`: the rows as listed, but the one that empties the Trash first. After
    /// a row that moves things there it would erase them for good, in the run that calls them
    /// recoverable.
    static func cleanOrder(_ entries: [Entry]) -> [Entry] {
        entries.filter { $0.rule.method == .emptytrash } + entries.filter { $0.rule.method != .emptytrash }
    }

    /// What the log says of a step that a quit cut short.
    private static func cutNote(_ method: CleanDevMacRule.Method, _ shown: String) -> String {
        switch method {
        case .emptytrash: return "  stopped while emptying the Trash\n"
        case .trash: return "  stopped while moving to the Trash: \(shown)\n"
        case .rm, .rmforce: return "  stopped while deleting: \(shown)\n"
        }
    }

    /// Blocking: removes every path of `entries` (in `cleanOrder`) with its category's method,
    /// each through the safety gate, and writes cdm's log as it goes. A path two categories
    /// share is removed, and counted, once. A quit ends it early (`stopCleaning`).
    func performClean(_ entries: [Entry], now: Date = Date(), progress: ((Int) -> Void)? = nil) -> Receipt {
        let home = environment.home
        let physicalHome = CleanDevMacEngine.physicalPath(home)
        let diskBefore = CleanDevMacEngine.diskStats(path: home)
        var freed = 0
        var removed = 0
        var movedToTrash = false
        var problems: [String] = []
        var sessionsFolder: String?
        var done = 0
        run.start(now: now)
        rows: for entry in Self.cleanOrder(entries) {
            guard run.begin() else { break }
            run.log("▸ \(entry.rule.name)\n")
            if entry.rule.kind == .claudeArchived {
                let sessions = trashArchivedSessions(entry, physicalHome: physicalHome, now: now) { progress?(done + $0) }
                done += entry.paths.count
                problems += sessions.problems
                removed += sessions.moved.count
                freed += zip(entry.paths, entry.sizes).reduce(0) { sessions.moved.contains($1.0) ? $0 + $1.1 : $0 }
                if let folder = sessions.folder {
                    movedToTrash = true
                    sessionsFolder = folder
                }
                continue
            }
            // One line for a clone row's copies, as cdm writes it: a test script can leave
            // a thousand.
            let oneLine = entry.rule.kind == .codeSignClones
            var copies = 0
            for (index, path) in entry.paths.enumerated() {
                let size = entry.sizes[index]
                let method = entry.methods[index]
                let shown = CleanDevMacEngine.displayPath(path, home: home)
                guard run.begin(ifCut: oneLine ? "  deleted: \(copies) copies\n" : Self.cutNote(method, shown)) else { break rows }
                let outcome = CleanDevMacEngine.delete(path, method: method, home: home, physicalHome: physicalHome,
                                                       userFolder: environment.userFolder, trash: environment.moveToTrash)
                switch outcome {
                case .alreadyGone:
                    break
                case .deleted where oneLine:
                    copies += 1
                case .deleted:
                    switch method {
                    case .emptytrash: run.log("  Trash emptied.\n")
                    case .rmforce: run.log("  cleared: \(shown)\n")
                    case .rm, .trash: run.log("  deleted: \(shown)\n")
                    }
                case .trashed:
                    run.log("  trashed: \(shown)\n")
                    movedToTrash = true
                case .unsafe:
                    run.log("  skip (unsafe): \(path)\n")
                    problems.append("Skipped (unsafe): \(shown)")
                case .failed(let reason):
                    let verb = method == .trash ? "trash" : "delete"
                    run.log("  failed to \(verb): \(shown) (\(reason))\n")
                    problems.append("Could not \(verb) \(shown): \(reason)")
                }
                if outcome.removed {
                    freed += size
                    removed += 1
                }
                done += 1
                progress?(done)
            }
            if oneLine { run.log("  deleted: \(copies) copies\n") }
        }
        run.finish()
        return Receipt(
            freedKB: freed,
            removedCount: removed,
            movedToTrash: movedToTrash,
            problems: problems,
            diskBefore: diskBefore,
            diskAfter: CleanDevMacEngine.diskStats(path: home),
            sessionsFolder: sessionsFolder
        )
    }

    /// What cleaning the archived sessions' row did.
    private struct ArchivedResult {
        var moved = Set<String>()
        var problems: [String] = []
        /// The folder in the Trash, once something is in it.
        var folder: String?
    }

    /// Blocking: cdm's `run_session_trash`. The records are read again, since a session can be
    /// unarchived, resumed or gone on with while the list is open, and only what both reads offer
    /// moves: each session whole, its record last, and those that share a transcript together.
    /// When one of the files won't move, the ones before it come back and all of them stay.
    /// Everything goes to one folder in the Trash that keeps the paths below the home folder, so
    /// that one command, which the log gives before the first of them moves, puts it all back.
    private func trashArchivedSessions(_ entry: Entry, physicalHome: String, now: Date, progress: (Int) -> Void) -> ArchivedResult {
        let home = environment.home
        let all = entry.paths.filter(CleanDevMacEngine.isSessionRecord).count
        var result = ArchivedResult()
        // Nothing has moved while the records are read, so a quit needn't wait for that.
        guard run.begin(ifCut: "  stopped: \(all) still in place\n") else { return result }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "Archived Claude sessions \(formatter.string(from: now))"
        let folder = CleanDevMacEngine.trashPath(home: home) + "/" + name
        let units = archivedSessions(entry.rule, physicalHome: physicalHome, planned: (Set(entry.paths), entry.scannedAt))
        var gone = 0
        var kept = 0
        var done = 0
        var isStopped = false
        for unit in units {
            guard run.beginSession() else {
                isStopped = true
                break
            }
            if done == 0 {
                // Now, and not once they are gone: whatever ends the app, the log has the way back.
                // -k: never over a file that is there again. ditto would, and stops at a symlink.
                let back = "&& pax -rwk -pe . ~"
                run.log("  to undo, with Claude quit: cd ~/.Trash/\"\(name)\" \(back)\n")
                // macOS lets only the app that filed something in the Trash read it there, or one
                // with Full Disk Access.
                run.log("  if that says \"Operation not permitted\", drag that folder from the Trash to your home folder in Finder, then: cd ~/\"\(name)\" \(back)\n")
            }
            var moved: [(path: String, destination: String)] = []
            var isStuck = false
            for path in unit.paths where !isStuck {
                let destination = CleanDevMacEngine.destination(of: path, in: folder, physicalHome: physicalHome)
                let outcome = CleanDevMacEngine.delete(path, method: .trash, home: home, physicalHome: physicalHome) { _ in
                    try environment.moveSessionFile(path, destination)
                }
                switch outcome {
                case .trashed:
                    moved.append((path, destination))
                case .alreadyGone, .deleted:
                    break
                case .unsafe, .failed:
                    var reason = "unsafe"
                    if case .failed(let text) = outcome { reason = text }
                    let shown = CleanDevMacEngine.displayPath(path, home: home)
                    run.log("  failed to trash: \(shown) (\(reason))\n")
                    result.problems.append("Could not trash \(shown): \(reason)")
                    isStuck = true
                    CleanDevMacEngine.removeEmptyFolders(from: (destination as NSString).deletingLastPathComponent, upTo: folder)
                }
            }
            if isStuck {
                for file in moved.reversed() {
                    do { try environment.moveSessionFile(file.destination, file.path) } catch {
                        // Claude, still running, can have written a new one in its place.
                        let shown = CleanDevMacEngine.displayPath(file.path, home: home)
                        run.log("  failed to put back: \(shown) (\(error.localizedDescription))\n")
                        result.problems.append("Could not put back \(shown): it is in the Trash")
                        result.folder = name
                    }
                    CleanDevMacEngine.removeEmptyFolders(from: (file.destination as NSString).deletingLastPathComponent, upTo: folder)
                }
                kept += unit.sessions
            } else {
                result.moved.formUnion(moved.map(\.path))
                if !moved.isEmpty { result.folder = name }
                gone += unit.sessions
            }
            done += unit.paths.count
            progress(done)
        }
        progress(entry.paths.count)
        let rest = all - gone - kept
        if gone > 0 { run.log("  trashed: \(gone) of \(all) sessions, in ~/.Trash/\(name)\n") }
        if kept > 0 {
            run.log("  kept: \(kept) with a file that would not move\n")
            result.problems.append("Kept \(kept) archived \(kept == 1 ? "session" : "sessions") with a file that would not move")
        }
        if isStopped {
            run.log("  stopped: \(rest) still in place\n")
        } else if rest > 0 {
            run.log("  left alone: \(rest) that changed since the scan\n")
            result.problems.append("Left \(rest) archived \(rest == 1 ? "session" : "sessions") that changed since the scan")
        }
        if done > 0, result.folder == nil { run.log("  nothing to undo: no file stayed in the Trash\n") }
        return result
    }

    /// The `procs` of `entries` that are running now: apps that would rewrite the caches
    /// they own while they are cleared. Each named once, in rule order. `running` holds only
    /// this account's processes (see `CleanDevMacEngine.runningProcessNames`).
    static func runningApps(for entries: [Entry], running: Set<String> = CleanDevMacEngine.runningProcessNames()) -> [String] {
        var names: [String] = []
        for name in entries.flatMap(\.rule.procs) where running.contains(name) && !names.contains(name) {
            names.append(name)
        }
        return names
    }
}
