// Switchboard: start, stop and watch the local apps on this Mac.
//
// An app has one or more services. A service is either a process (a dev server, run in its
// own process group so Stop ends its whole tree) or a set of containers (podman compose).
// Apps live in ~/Library/Application Support/Switchboard/apps.json.
//
// Every 2 seconds Switchboard reads every listening TCP port on the Mac (one lsof call) and
// works out which service each port belongs to: containers by port number, processes by the
// folder the listening process runs in. So servers started from a terminal show up too, and
// three apps that all want port 3000 are told apart.

import AppKit
import SwiftUI

// MARK: - Config

struct PortSpec: Codable, Hashable {
    var port: Int
    var label: String
    var http: Bool = true
    var path: String = "/"
}

enum ServiceKind: String, Codable { case process, containers }

struct Service: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var kind: ServiceKind = .process
    /// Runs in a login shell (zsh -lc) inside the app folder, or `dir` inside it.
    var command: String
    /// For containers: the command that stops them.
    var stopCommand: String?
    var dir: String?
    var ports: [PortSpec] = []
    var env: [String: String] = [:]
    /// TERM (default) or INT, for tools that clean up on Ctrl+C.
    var stopSignal: String?
    /// How long to wait for the first port before reporting a problem.
    var readySeconds: Int?
    /// Whether each git worktree runs its own copy. Default: processes do, containers are shared.
    var perWorktree: Bool?

    var runsPerWorktree: Bool { perWorktree ?? (kind == .process) }
}

struct AppEntry: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var folder: String
    var notes: String = ""
    /// The port "Open" goes to.
    var openPort: Int?
    var services: [Service]
    /// Whether Switchboard lists the folder's git worktrees under it. Default: yes.
    var worktrees: Bool?
    /// Set only on a worktree, which Switchboard finds by itself and never saves.
    var parentId: String?
    var branch: String?

    var isWorktree: Bool { parentId != nil }
    var expandedFolder: String { (folder as NSString).expandingTildeInPath }
    func workDir(_ s: Service) -> String {
        guard let d = s.dir, !d.isEmpty else { return expandedFolder }
        return (expandedFolder as NSString).appendingPathComponent(d)
    }
    func logURL(_ s: Service) -> URL { Store.logsDir.appendingPathComponent("\(id)--\(s.id).log") }
    var openURL: URL? {
        let all = services.flatMap(\.ports).filter(\.http)
        guard let p = all.first(where: { $0.port == openPort }) ?? all.first else { return nil }
        return url(p)
    }
}

func url(_ p: PortSpec) -> URL { URL(string: "http://localhost:\(p.port)\(p.path.hasPrefix("/") ? p.path : "/" + p.path)")! }

enum Store {
    static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Switchboard")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    static let logsDir: URL = {
        let d = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/Switchboard")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    static let file = dir.appendingPathComponent("apps.json")

    static let seed: [AppEntry] = []

    static func load() -> [AppEntry] {
        if let data = try? Data(contentsOf: file), let apps = try? JSONDecoder().decode([AppEntry].self, from: data) { return apps }
        // First run, or the file is from version 1: keep a copy and start from the seed.
        if FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("apps.v1.json"))
            try? FileManager.default.moveItem(at: file, to: dir.appendingPathComponent("apps.v1.json"))
        }
        save(seed)
        return seed
    }

    static func encode<T: Encodable>(_ v: T) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? enc.encode(v)) ?? Data(), as: UTF8.self)
    }

    static func save(_ apps: [AppEntry]) {
        try? encode(apps).write(to: file, atomically: true, encoding: .utf8)
    }
}

// MARK: - Reading the system

struct Listener { let pid: Int32; let command: String; let port: Int }

struct Snapshot {
    var listeners: [Listener] = []
    var pgid: [Int32: Int32] = [:]
    var etime: [Int32: TimeInterval] = [:]
    var cwd: [Int32: String] = [:]
}

func run(_ path: String, _ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

/// "2-03:04:05", "03:04:05" or "04:05" to seconds.
func parseEtime(_ s: String) -> TimeInterval {
    var days = 0.0, rest = Substring(s)
    if let dash = s.firstIndex(of: "-") { days = Double(s[..<dash]) ?? 0; rest = s[s.index(after: dash)...] }
    let parts = rest.split(separator: ":").compactMap { Double($0) }
    var secs = 0.0
    for p in parts { secs = secs * 60 + p }
    return days * 86400 + secs
}

func takeSnapshot() -> Snapshot {
    var snap = Snapshot()
    var pid: Int32 = 0, cmd = ""
    for line in run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcn"]).split(separator: "\n") {
        guard let tag = line.first else { continue }
        let value = String(line.dropFirst())
        switch tag {
        case "p": pid = Int32(value) ?? 0
        case "c": cmd = value
        case "n":
            if let colon = value.lastIndex(of: ":"), let port = Int(value[value.index(after: colon)...]) {
                snap.listeners.append(Listener(pid: pid, command: cmd, port: port))
            }
        default: break
        }
    }
    for line in run("/bin/ps", ["-A", "-o", "pid=,pgid=,etime="]).split(separator: "\n") {
        let f = line.split(separator: " ", omittingEmptySubsequences: true)
        guard f.count >= 3, let p = Int32(f[0]), let g = Int32(f[1]) else { continue }
        snap.pgid[p] = g
        snap.etime[p] = parseEtime(String(f[2]))
    }
    let pids = Set(snap.listeners.map(\.pid))
    if !pids.isEmpty {
        var cur: Int32 = 0
        for line in run("/usr/sbin/lsof", ["-a", "-d", "cwd", "-p", pids.map(String.init).joined(separator: ","), "-F", "pn"]).split(separator: "\n") {
            if line.hasPrefix("p") { cur = Int32(line.dropFirst()) ?? 0 }
            else if line.hasPrefix("n") { snap.cwd[cur] = String(line.dropFirst()) }
        }
    }
    return snap
}

func inside(_ path: String?, _ folder: String) -> Bool {
    guard let path else { return false }
    return path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
}

func groupAlive(_ pgid: Int32) -> Bool { pgid > 1 && kill(-pgid, 0) == 0 }
func alive(_ pid: Int32) -> Bool { pid > 1 && kill(pid, 0) == 0 }

/// Switchboard's own process group, which it never signals.
let selfGroup = getpgrp()

// MARK: - Worktrees

/// The other git worktrees of an app's folder, each as an app of its own that runs the services
/// marked per-worktree. Their ports are not declared: a worktree may move them (Hub's HUB_SLOT
/// adds 10 per slot), so they are found from what listens inside the worktree's folder.
/// A git that runs without asking for anything. /usr/bin/git is only a stub until the developer
/// tools are installed, and calling it then opens an install prompt, so it is used only when
/// xcode-select finds them. No git at all is fine: there are simply no worktrees.
let gitPath: String? = {
    let fm = FileManager.default
    for p in ["/opt/homebrew/bin/git", "/usr/local/bin/git"] where fm.isExecutableFile(atPath: p) { return p }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    p.arguments = ["-p"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    p.waitUntilExit()
    return p.terminationStatus == 0 ? "/usr/bin/git" : nil
}()

/// Whether the folder is inside a git checkout: it, or a folder above it, has a .git.
func inGitCheckout(_ folder: String) -> Bool {
    var dir = folder
    while dir.count > 1 {
        if FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent(".git")) { return true }
        dir = (dir as NSString).deletingLastPathComponent
    }
    return false
}

func findWorktrees(_ a: AppEntry) -> [AppEntry] {
    guard a.worktrees != false, !a.isWorktree else { return [] }
    let folder = a.expandedFolder
    guard FileManager.default.fileExists(atPath: folder), inGitCheckout(folder), let git = gitPath else { return [] }
    var out: [AppEntry] = []
    var path: String?, branch: String?, root: String?
    func flush() {
        defer { path = nil; branch = nil }
        guard let top = path else { return }
        // The first entry is the main checkout. The app's folder may sit below its top.
        guard let r = root else { root = top; return }
        guard inside(folder, r) else { return }
        let p = top + String(folder.dropFirst(r.count))
        guard p != folder, FileManager.default.fileExists(atPath: p) else { return }
        let services = a.services.filter(\.runsPerWorktree).map { s -> Service in
            var s = s
            s.ports = []
            return s
        }
        guard !services.isEmpty else { return }
        let dirName = (p as NSString).lastPathComponent
        out.append(AppEntry(id: "\(a.id)@\(dirName)", name: a.name, folder: p, notes: "", openPort: nil,
                            services: services, worktrees: false, parentId: a.id, branch: branch ?? dirName))
    }
    for line in run(git, ["-C", folder, "worktree", "list", "--porcelain"]).split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix("worktree ") { flush(); path = String(line.dropFirst(9)) }
        else if line.hasPrefix("branch ") { branch = String(line.dropFirst(7)).replacingOccurrences(of: "refs/heads/", with: "") }
        else if line == "prunable" || line.hasPrefix("prunable ") { path = nil }
    }
    flush()
    return out.sorted { $0.branch ?? "" < $1.branch ?? "" }
}

/// Labels a worktree's live ports from the main checkout's declared ports, by the one offset
/// that explains the most of them (Hub slot 1: 3010 is Web, 4010 is API).
func guessPorts(live: [Int], declared: [PortSpec]) -> [PortSpec] {
    guard !declared.isEmpty else { return live.map { PortSpec(port: $0, label: "found") } }
    var votes: [Int: Int] = [:]
    for p in live { for d in declared { votes[p - d.port, default: 0] += 1 } }
    let best = votes.filter { $0.value > 1 || live.count == 1 }.max { ($0.value, -abs($0.key)) < ($1.value, -abs($1.key)) }?.key
    return live.map { p in
        if let off = best, let d = declared.first(where: { $0.port + off == p }) {
            var s = d
            s.port = p
            return s
        }
        return PortSpec(port: p, label: "found")
    }
}

// MARK: - Spawning

/// Starts `zsh -lc command` in a new process group with stdout and stderr appended to a log.
/// Returns the pid, which is also the process group id.
func spawnGroup(command: String, dir: String, env: [String: String], log: URL) throws -> Int32 {
    var attr: posix_spawnattr_t? = nil
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    posix_spawnattr_setpgroup(&attr, 0)

    var fa: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&fa)
    defer { posix_spawn_file_actions_destroy(&fa) }
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&fa, 1, log.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
    posix_spawn_file_actions_adddup2(&fa, 1, 2)
    posix_spawn_file_actions_addchdir_np(&fa, dir)

    let args = ["/bin/zsh", "-lc", command]
    let argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { argv.forEach { free($0) }; envp.forEach { free($0) } }

    var pid: pid_t = 0
    let rc = posix_spawn(&pid, "/bin/zsh", &fa, &attr, argv, envp)
    if rc != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(rc), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(rc))]) }
    return pid
}

/// Runs a command to completion with output appended to a log. Returns the exit code.
func runToLog(command: String, dir: String, env: [String: String], log: URL) -> Int32 {
    guard let pid = try? spawnGroup(command: command, dir: dir, env: env, log: log) else { return -1 }
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    return (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
}

func appendLog(_ url: URL, _ text: String) {
    if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
    guard let h = try? FileHandle(forWritingTo: url) else { return }
    h.seekToEndOfFile()
    h.write(text.data(using: .utf8)!)
    try? h.close()
}

func baseEnv(_ s: Service) -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["NO_COLOR"] = "1"
    env["FORCE_COLOR"] = "0"
    for (k, v) in s.env { env[k] = v }
    return env
}

// MARK: - Runtime state

enum Phase: Equatable { case stopped, starting, running, stopping }

struct ServiceState {
    var phase: Phase = .stopped
    var ports: [Int] = []          // every port this service listens on right now
    var pids: [Int32] = []
    var groups: [Int32] = []       // process groups that belong to it
    /// Processes that belong to it inside a group shared with something else (a script that
    /// started servers in several folders, say). Stop ends these one by one, never the group.
    var loose: [Int32] = []
    var uptime: TimeInterval?
    var startedHere = false
    var error: String?
    var conflicts: [String] = []   // "Port 3000 is in use by Hub (node)."
    var conflictPorts: [Int] = []  // the ports behind those lines
}

// MARK: - Controller

@MainActor
final class Controller: ObservableObject {
    @Published var apps: [AppEntry] = Store.load()
    @Published var states: [String: ServiceState] = [:]
    @Published var selection: String?
    /// Each app's git worktrees, found on every refresh. Keyed by the app's id.
    @Published var worktrees: [String: [AppEntry]] = [:]
    private var owned: [String: Int32] = [:]     // service key -> pgid we started
    private var busy: Set<String> = []
    private var timer: Timer?
    private var refreshing = false
    private var lastTreeScan = Date.distantPast

    init() {
        selection = apps.first?.id
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    nonisolated static func key(_ a: AppEntry, _ s: Service) -> String { "\(a.id)/\(s.id)" }
    func state(_ a: AppEntry, _ s: Service) -> ServiceState { states[Self.key(a, s)] ?? ServiceState() }

    func summary(_ a: AppEntry) -> (running: Int, total: Int, busy: Bool, error: Bool) {
        let st = a.services.map { state(a, $0) }
        return (st.filter { $0.phase == .running }.count, st.count,
                st.contains { $0.phase == .starting || $0.phase == .stopping },
                st.contains { $0.error != nil })
    }
    var runningApps: Int { entries.filter { summary($0).running > 0 }.count }

    /// Every app followed by its worktrees.
    var entries: [AppEntry] { apps.flatMap { [$0] + (worktrees[$0.id] ?? []) } }
    func entry(_ id: String?) -> AppEntry? { entries.first { $0.id == id } }
    func parent(of a: AppEntry) -> AppEntry? { a.parentId.flatMap { p in apps.first { $0.id == p } } }

    /// The page to open: the declared one, or for a worktree the lowest live port of its services.
    func openURL(_ a: AppEntry) -> URL? {
        if let u = a.openURL { return u }
        guard a.isWorktree else { return nil }
        let live = a.services.flatMap { state(a, $0).ports }
        return live.min().map { url(PortSpec(port: $0, label: "")) }
    }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        let apps = self.apps, owned = self.owned
        // Worktrees change rarely: look again every 10 seconds, or at once after an edit.
        let rescan = Date().timeIntervalSince(lastTreeScan) >= 10
        if rescan { lastTreeScan = Date() }
        let known = self.worktrees
        Task.detached {
            let trees = rescan
                ? Dictionary(uniqueKeysWithValues: apps.map { ($0.id, findWorktrees($0)) }.filter { !$0.1.isEmpty })
                : known.filter { k, _ in apps.contains { $0.id == k } }
            let all = apps.flatMap { [$0] + (trees[$0.id] ?? []) }
            let snap = takeSnapshot()
            let result = Controller.attribute(apps: all, owned: owned, snap: snap)
            await MainActor.run {
                self.refreshing = false
                if self.worktrees != trees { self.worktrees = trees }
                for (key, s) in result {
                    var cur = self.states[key] ?? ServiceState()
                    cur.ports = s.ports
                    cur.pids = s.pids
                    cur.groups = s.groups
                    cur.loose = s.loose
                    cur.uptime = s.uptime
                    cur.conflicts = s.conflicts
                    cur.conflictPorts = s.conflictPorts
                    if !self.busy.contains(key) {
                        cur.phase = s.phase
                        if s.phase == .stopped { cur.startedHere = false }
                    }
                    self.states[key] = cur
                }
                for (key, g) in self.owned where !groupAlive(g) { self.owned[key] = nil }
            }
        }
    }

    nonisolated static func attribute(apps: [AppEntry], owned: [String: Int32], snap: Snapshot) -> [String: ServiceState] {
        var out: [String: ServiceState] = [:]
        let byPort = Dictionary(grouping: snap.listeners, by: \.port)
        // The app whose folder holds a path most closely, so a worktree nested in its main
        // checkout (say .claude/worktrees/x) belongs to the worktree, not the main app.
        func owner(_ path: String?) -> AppEntry? {
            apps.filter { inside(path, $0.expandedFolder) }.max { $0.expandedFolder.count < $1.expandedFolder.count }
        }
        func appName(for cwd: String?) -> String? {
            owner(cwd).map { o in o.branch.map { "\(o.name) on \($0)" } ?? o.name }
        }

        for a in apps {
            func ours(_ cwd: String?) -> Bool { owner(cwd)?.id == a.id }
            // Processes are also found by folder: every process group listening from inside this
            // app's folder (and not a worktree's) belongs to it, on whatever port, whether it was
            // started here or typed in a terminal. A worktree has no declared ports, so this is
            // how its servers are found at all. Each group goes to the service it most likely is.
            var found: [String: Set<Int32>] = [:]
            var looseFound: [String: Set<Int32>] = [:]
            do {
                let procs = a.services.filter { $0.kind == .process }
                // One decision per process group, so a dev server with several ports (turbo's
                // web, api and browser) stays in one service.
                let mine = Dictionary(grouping: snap.listeners.filter { ours(snap.cwd[$0.pid]) }) { snap.pgid[$0.pid] ?? 0 }
                for (g, ls) in mine where g > 1 {
                    let ports = Set(ls.map(\.port))
                    let s = procs.first { owned[key(a, $0)] == g }
                        ?? procs.first { $0.ports.contains { ports.contains($0.port) } }
                        ?? procs.first { s in (s.dir ?? "").isEmpty == false && ls.contains { l in inside(snap.cwd[l.pid], a.workDir(s)) } }
                        ?? procs.first
                    guard let s else { continue }
                    // A group whose listeners all run from here is this app's. One that also has
                    // listeners elsewhere (or is Switchboard's own) is not: take only our processes.
                    let shared = g == selfGroup || snap.listeners.contains { snap.pgid[$0.pid] == g && !ours(snap.cwd[$0.pid]) }
                    if shared { looseFound[s.id, default: []].formUnion(ls.map(\.pid)) }
                    else { found[s.id, default: []].insert(g) }
                }
            }
            for s in a.services {
                let key = key(a, s)
                var st = ServiceState()
                let declared = s.ports.map(\.port)
                if s.kind == .containers {
                    st.ports = declared.filter { byPort[$0] != nil }
                    st.phase = st.ports.isEmpty ? .stopped : .running
                    out[key] = st
                    continue
                }
                var groups = found[s.id] ?? []
                let loose = looseFound[s.id] ?? []
                if let g = owned[key], groupAlive(g) { groups.insert(g) }
                var foreign: [(Int, String)] = []
                for port in declared {
                    for l in byPort[port] ?? [] {
                        if groups.contains(snap.pgid[l.pid] ?? -1) || loose.contains(l.pid) { continue }
                        if ours(snap.cwd[l.pid]) {
                            if let g = snap.pgid[l.pid], g > 1, g != selfGroup { groups.insert(g) }
                        } else {
                            let who = appName(for: snap.cwd[l.pid]).map { "\($0) (\(l.command))" } ?? "\(l.command), PID \(l.pid)"
                            foreign.append((port, "Port \(port) is in use by \(who)."))
                        }
                    }
                }
                let pidSet = Set(snap.pgid.filter { groups.contains($0.value) }.map(\.key)).union(loose)
                st.groups = Array(groups).sorted()
                st.loose = Array(loose).sorted()
                st.pids = Array(pidSet).sorted()
                st.ports = Array(Set(snap.listeners.filter { pidSet.contains($0.pid) }.map(\.port))).sorted()
                st.uptime = st.groups.compactMap { snap.etime[$0] }.max() ?? st.pids.compactMap { snap.etime[$0] }.max()
                st.phase = pidSet.isEmpty ? .stopped : .running
                // A port held by someone else matters only if this service does not hold it too.
                let blocking = foreign.filter { !st.ports.contains($0.0) }
                st.conflicts = blocking.map(\.1)
                st.conflictPorts = Array(Set(blocking.map(\.0))).sorted()
                out[key] = st
            }
        }
        return out
    }

    private func set(_ key: String, _ change: (inout ServiceState) -> Void) {
        var s = states[key] ?? ServiceState()
        change(&s)
        states[key] = s
    }

    // MARK: Start and stop

    /// Starts one service and waits until one of its ports listens. Returns whether it is up.
    @discardableResult
    func start(_ a: AppEntry, _ s: Service) async -> Bool {
        let key = Self.key(a, s)
        let cur = state(a, s)
        if cur.phase == .running { return true }
        guard !busy.contains(key) else { return false }
        let dir = a.workDir(s)
        guard FileManager.default.fileExists(atPath: dir) else {
            set(key) { $0.error = "The folder \(dir) does not exist." }
            return false
        }
        if s.kind == .process, let c = cur.conflicts.first {
            set(key) { $0.error = c + " Stop it first." }
            return false
        }
        busy.insert(key)
        set(key) { $0.phase = .starting; $0.error = nil }
        let log = a.logURL(s)
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .medium)
        appendLog(log, "\n== \(stamp)  Starting: \(s.command)\n   in \(dir)\n\n")
        let env = baseEnv(s), ports = s.ports.map(\.port), wait = TimeInterval(s.readySeconds ?? 60)
        let command = s.command
        let byFolder = a.isWorktree && s.kind == .process

        var error: String?
        var pgid: Int32?
        if s.kind == .containers {
            let code = await Task.detached { runToLog(command: command, dir: dir, env: env, log: log) }.value
            if code != 0 { error = "The start command exited with code \(code). See the log." }
        } else {
            do {
                let g = try spawnGroup(command: command, dir: dir, env: env, log: log)
                pgid = g
                owned[key] = g
                Task.detached {
                    var status: Int32 = 0
                    waitpid(g, &status, 0)
                    let code = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
                    appendLog(log, "\n== Exited with code \(code)\n")
                    await MainActor.run {
                        if self.states[key]?.phase != .stopping && code != 0 && !groupAlive(g) {
                            self.set(key) { $0.error = "It stopped with exit code \(code). See the log." }
                        }
                        self.refresh()
                    }
                }
            } catch {
                busy.remove(key)
                set(key) { $0.phase = .stopped; $0.error = "Could not start: \(error.localizedDescription)" }
                return false
            }
        }

        var up = false
        if error == nil {
            let g = pgid
            up = await Task.detached { () -> Bool in
                let deadline = Date().addingTimeInterval(wait)
                while Date() < deadline {
                    let snap = takeSnapshot()
                    if snap.listeners.contains(where: { ports.contains($0.port) }) { return true }
                    // A worktree has no declared ports: it is up once something listens from its folder.
                    if byFolder, snap.listeners.contains(where: { inside(snap.cwd[$0.pid], dir) }) { return true }
                    if let g {
                        if !groupAlive(g) { return false }
                        if ports.isEmpty && !byFolder { return true }
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                return false
            }.value
            if !up {
                if let g, !groupAlive(g) { error = "It stopped before it was ready. See the log." }
                else if byFolder { error = "Nothing listens from this worktree after \(Int(wait)) seconds. It may still be starting. See the log." }
                else { error = "Nothing listens on port \(ports.map(String.init).joined(separator: ", ")) after \(Int(wait)) seconds. It may still be starting. See the log." }
            }
        }
        busy.remove(key)
        let stillAlive = pgid.map(groupAlive) ?? false
        set(key) {
            $0.phase = up ? .running : (stillAlive ? .running : .stopped)
            $0.error = error
            $0.startedHere = up || stillAlive
        }
        refresh()
        return up
    }

    func stop(_ a: AppEntry, _ s: Service) async {
        let key = Self.key(a, s)
        guard !busy.contains(key) else { return }
        busy.insert(key)
        set(key) { $0.phase = .stopping; $0.error = nil }
        let log = a.logURL(s)
        appendLog(log, "\n== \(DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .medium))  Stopping\n")
        if s.kind == .containers {
            let cmd = s.stopCommand ?? "podman compose stop", dir = a.workDir(s), env = baseEnv(s)
            let code = await Task.detached { runToLog(command: cmd, dir: dir, env: env, log: log) }.value
            if code != 0 { set(key) { $0.error = "The stop command exited with code \(code). See the log." } }
        } else {
            var groups = Set(state(a, s).groups)
            if let g = owned[key] { groups.insert(g) }
            let targets = groups.filter { $0 > 1 && $0 != selfGroup }
            let loose = state(a, s).loose.filter { $0 > 1 && $0 != getpid() }
            let sig = s.stopSignal?.uppercased() == "INT" ? SIGINT : SIGTERM
            await Task.detached {
                for g in targets { kill(-g, sig) }
                for p in loose { kill(p, sig) }
                let deadline = Date().addingTimeInterval(sig == SIGINT ? 15 : 6)
                while Date() < deadline, targets.contains(where: groupAlive) || loose.contains(where: alive) {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                for g in targets where groupAlive(g) { kill(-g, SIGKILL) }
                for p in loose where alive(p) { kill(p, SIGKILL) }
            }.value
            owned[key] = nil
        }
        busy.remove(key)
        set(key) { $0.phase = .stopped; $0.startedHere = false }
        refresh()
    }

    func restart(_ a: AppEntry, _ s: Service) async {
        await stop(a, s)
        await start(a, s)
    }

    func startAll(_ a: AppEntry, open: Bool = true) async {
        for s in a.services {
            if !(await start(a, s)) { return }
        }
        if open {
            if a.isWorktree { refresh(); try? await Task.sleep(nanoseconds: 1_500_000_000) }
            if let u = openURL(a) { NSWorkspace.shared.open(u) }
        }
    }

    func stopAll(_ a: AppEntry) async {
        for s in a.services.reversed() where state(a, s).phase != .stopped { await stop(a, s) }
    }

    func stopEverything() async { for a in entries { await stopAll(a) } }

    /// The service that holds a port right now, if Switchboard knows it.
    func holder(of port: Int) -> (app: AppEntry, service: Service)? {
        for a in entries { for s in a.services where state(a, s).ports.contains(port) { return (a, s) } }
        return nil
    }

    /// Stops whatever holds this service's ports, then starts it.
    func freeAndStart(_ a: AppEntry, _ s: Service) async {
        for port in state(a, s).conflictPorts {
            if let h = holder(of: port) { await stop(h.app, h.service) }
        }
        refresh()
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        set(Self.key(a, s)) { $0.conflicts = []; $0.conflictPorts = [] }
        await start(a, s)
    }

    // MARK: Editing

    func replace(_ old: AppEntry?, with new: AppEntry) {
        if let old, let i = apps.firstIndex(where: { $0.id == old.id }) { apps[i] = new } else { apps.append(new) }
        Store.save(apps)
        selection = new.id
        lastTreeScan = .distantPast
        refresh()
    }

    func remove(_ a: AppEntry) {
        apps.removeAll { $0.id == a.id }
        Store.save(apps)
        selection = apps.first?.id
    }
}

// MARK: - Views

func shortPath(_ p: String) -> String { p.replacingOccurrences(of: NSHomeDirectory(), with: "~") }

func durationText(_ t: TimeInterval) -> String {
    let f = DateComponentsFormatter()
    f.allowedUnits = t >= 3600 ? [.day, .hour, .minute] : [.minute, .second]
    f.unitsStyle = .abbreviated
    f.maximumUnitCount = 2
    return f.string(from: t) ?? ""
}

struct Dot: View {
    let color: Color
    var body: some View { Circle().fill(color).frame(width: 9, height: 9) }
}

func color(_ s: ServiceState) -> Color {
    switch s.phase {
    case .starting, .stopping: return .orange
    case .running: return s.error == nil ? .green : .orange
    case .stopped: return s.error != nil ? .red : Color.secondary.opacity(0.35)
    }
}

struct EditTarget: Identifiable { let id = UUID(); let app: AppEntry? }

struct ContentView: View {
    @EnvironmentObject var c: Controller
    @State private var editing: EditTarget?

    var body: some View {
        NavigationSplitView {
            List(selection: $c.selection) {
                ForEach(c.apps) { a in
                    let sum = c.summary(a)
                    HStack(spacing: 10) {
                        Dot(color: sum.busy ? .orange : sum.running == sum.total ? .green : sum.running > 0 ? .yellow : sum.error ? .red : Color.secondary.opacity(0.35))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(a.name).font(.body.weight(.medium))
                            Text(sum.running == 0 ? "Stopped" : sum.total == 1 ? "Running" : "\(sum.running) of \(sum.total) running")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 3)
                    .tag(a.id)
                    .contextMenu {
                        Button("Start all") { Task { await c.startAll(a) } }
                        Button("Stop all") { Task { await c.stopAll(a) } }
                        Button("Edit…") { editing = EditTarget(app: a) }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 230)
            .toolbar {
                ToolbarItem {
                    Button { editing = EditTarget(app: nil) } label: { Label("Add an app", systemImage: "plus") }
                }
            }
        } detail: {
            if let id = c.selection, let a = c.apps.first(where: { $0.id == id }) {
                AppDetail(app: a, edit: { editing = EditTarget(app: a) }).id(a.id)
            } else {
                Text("Add an app with the + button.").foregroundStyle(.secondary)
            }
        }
        .sheet(item: $editing) { t in EditView(original: t.app) }
        .frame(minWidth: 860, minHeight: 420)
    }
}

struct AppDetail: View {
    @EnvironmentObject var c: Controller
    let app: AppEntry
    let edit: () -> Void
    @State private var logService: String = ""

    var body: some View {
        let sum = c.summary(app)
        GeometryReader { geo in
        ScrollView {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(app.name).font(.title2.weight(.semibold))
                    Text(shortPath(app.expandedFolder)).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app.expandedFolder)]) } label: { Label("Finder", systemImage: "folder") }
                Button {
                    NSWorkspace.shared.open([URL(fileURLWithPath: app.expandedFolder)], withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"), configuration: NSWorkspace.OpenConfiguration())
                } label: { Label("Terminal", systemImage: "terminal") }
                Button("Edit…", action: edit)
            }
            if !app.notes.isEmpty { Text(app.notes).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }

            HStack(spacing: 8) {
                if sum.running < sum.total {
                    Button { Task { await c.startAll(app) } } label: { Label(sum.running == 0 ? "Start" : "Start the rest", systemImage: "play.fill") }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
                }
                if sum.running > 0 {
                    Button { Task { await c.stopAll(app) } } label: { Label(sum.total == 1 ? "Stop" : "Stop all", systemImage: "stop.fill") }
                        .keyboardShortcut(".", modifiers: .command)
                    Button { Task { await c.stopAll(app); await c.startAll(app, open: false) } } label: { Label("Restart", systemImage: "arrow.clockwise") }
                }
                if sum.running > 0, let u = app.openURL {
                    Button { NSWorkspace.shared.open(u) } label: { Label("Open localhost:" + String(u.port ?? 0), systemImage: "safari") }
                        .keyboardShortcut("o", modifiers: .command)
                }
            }
            .controlSize(.large)
            .disabled(sum.busy)

            VStack(spacing: 8) {
                ForEach(app.services) { s in ServiceRow(app: app, service: s, showLog: { logService = s.id }) }
            }

            LogPanel(app: app, selected: $logService)
                .frame(minHeight: 220, maxHeight: .infinity)
        }
        .padding(20)
        // Fill the window when there is room, so the log takes the rest; scroll when there is not.
        .frame(minHeight: geo.size.height, alignment: .top)
        }
        }
        .onAppear { if logService.isEmpty { logService = app.services.last?.id ?? "" } }
    }
}

struct ServiceRow: View {
    @EnvironmentObject var c: Controller
    let app: AppEntry
    let service: Service
    let showLog: () -> Void

    var body: some View {
        let st = c.state(app, service)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Dot(color: color(st))
                Text(service.name).font(.headline)
                Text(service.kind == .containers ? "containers" : "process")
                    .font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                Text(statusLine(st)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Log", action: showLog).controlSize(.small)
                switch st.phase {
                case .running:
                    Button("Restart") { Task { await c.restart(app, service) } }.controlSize(.small)
                    Button("Stop") { Task { await c.stop(app, service) } }.controlSize(.small)
                case .stopped:
                    Button("Start") { Task { await c.start(app, service) } }.controlSize(.small)
                case .starting, .stopping:
                    ProgressView().controlSize(.small)
                }
            }
            PortChips(declared: service.ports, live: st.ports)
            Text(service.command).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(1)
            ForEach(st.conflicts, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange) }
            if let e = st.error { Label(e, systemImage: "exclamationmark.octagon").font(.callout).foregroundStyle(.red) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(nsColor: .separatorColor)))
    }

    func statusLine(_ st: ServiceState) -> String {
        switch st.phase {
        case .starting: return "Starting…"
        case .stopping: return "Stopping…"
        case .stopped: return "Stopped"
        case .running:
            var parts: [String] = []
            if service.kind == .process, let g = st.groups.first { parts.append("PID \(g)" + (st.pids.count > 1 ? " +\(st.pids.count - 1)" : "")) }
            if let u = st.uptime { parts.append("up \(durationText(u))") }
            if service.kind == .process && !st.startedHere { parts.append("started outside Switchboard") }
            return parts.joined(separator: " · ")
        }
    }
}

struct PortChips: View {
    let declared: [PortSpec]
    let live: [Int]

    var body: some View {
        let extra = live.filter { p in !declared.contains { $0.port == p } }
        HStack(spacing: 6) {
            ForEach(declared, id: \.port) { p in chip(p, on: live.contains(p.port)) }
            ForEach(extra, id: \.self) { p in chip(PortSpec(port: p, label: "found"), on: true) }
        }
    }

    func chip(_ p: PortSpec, on: Bool) -> some View {
        Button {
            if p.http { NSWorkspace.shared.open(url(p)) }
            else {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("localhost:\(p.port)", forType: .string)
            }
        } label: {
            HStack(spacing: 5) {
                Circle().fill(on ? Color.green : Color.secondary.opacity(0.35)).frame(width: 6, height: 6)
                Text(p.label).foregroundStyle(.primary)
                Text(":" + String(p.port)).font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                Image(systemName: p.http ? "arrow.up.right" : "doc.on.doc").font(.caption2).foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(on ? Color.green.opacity(0.10) : Color.secondary.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(p.http ? "Open \(url(p).absoluteString)" : "Copy localhost:\(p.port)")
        .disabled(!on && p.http)
    }
}

let ansi = try! NSRegularExpression(pattern: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]|\u{1B}\\][^\u{07}]*\u{07}|\r")

struct LogPanel: View {
    let app: AppEntry
    @Binding var selected: String
    @State private var text = ""
    let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var service: Service? { app.services.first { $0.id == selected } ?? app.services.first }

    func load() {
        guard let s = service, let h = try? FileHandle(forReadingFrom: app.logURL(s)) else { text = ""; return }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > 96_000 ? size - 96_000 : 0)
        let raw = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
        let clean = ansi.stringByReplacingMatches(in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: "")
        if clean != text { text = clean }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Output").font(.headline)
                if app.services.count > 1 {
                    Picker("", selection: $selected) {
                        ForEach(app.services) { Text($0.name).tag($0.id) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                Spacer()
                if let s = service {
                    Button("Open log file") { NSWorkspace.shared.open(app.logURL(s)) }.controlSize(.small)
                    Button("Clear") { try? Data().write(to: app.logURL(s)); load() }.controlSize(.small)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(text.isEmpty ? "No output yet. Output appears here for services started from Switchboard." : text)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(text.isEmpty ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                    Color.clear.frame(height: 1).id("end")
                }
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)))
                .onChange(of: text) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: selected) { _, _ in load() }
            }
        }
        .onAppear(perform: load)
        .onReceive(tick) { _ in load() }
    }
}

/// Apps are edited as JSON: one app, with all its services and ports.
struct EditView: View {
    @EnvironmentObject var c: Controller
    @Environment(\.dismiss) var dismiss
    let original: AppEntry?
    @State private var text = ""
    @State private var problem: String?
    @State private var confirmRemove = false

    static let template = AppEntry(id: "my-app", name: "My app", folder: "~/coding/my-app", notes: "", openPort: 3000, services: [
        Service(id: "dev", name: "Dev server", command: "exec pnpm dev", ports: [PortSpec(port: 3000, label: "Web")]),
    ])

    func parse() -> AppEntry? {
        do {
            let a = try JSONDecoder().decode(AppEntry.self, from: Data(text.utf8))
            if a.services.isEmpty { problem = "Add at least one service."; return nil }
            if Set(a.services.map(\.id)).count != a.services.count { problem = "Each service needs its own id."; return nil }
            if c.apps.contains(where: { $0.id == a.id && $0.id != original?.id }) { problem = "Another app already has the id \(a.id)."; return nil }
            if !FileManager.default.fileExists(atPath: a.expandedFolder) { problem = "The folder \(a.folder) does not exist."; return nil }
            problem = nil
            return a
        } catch let DecodingError.keyNotFound(k, _) {
            problem = "Missing \"\(k.stringValue)\"."
        } catch let DecodingError.typeMismatch(_, ctx) {
            problem = "Wrong value at \(ctx.codingPath.map(\.stringValue).joined(separator: "."))."
        } catch let DecodingError.valueNotFound(_, ctx) {
            problem = "Missing value at \(ctx.codingPath.map(\.stringValue).joined(separator: "."))."
        } catch {
            problem = "This is not valid JSON."
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(original == nil ? "Add an app" : "Edit \(original!.name)").font(.title3.weight(.semibold))
            Text("One app as JSON. Each service has a command that runs in a login shell inside the folder (or its \"dir\"), its ports, and \"kind\": \"process\" or \"containers\". Start commands with exec so Stop reaches the server.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)))
                .onChange(of: text) { _, _ in _ = parse() }
            HStack {
                if original != nil { Button("Remove from Switchboard", role: .destructive) { confirmRemove = true } }
                Spacer()
                if let p = problem { Text(p).font(.callout).foregroundStyle(.red) }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(original == nil ? "Add" : "Save") {
                    if let a = parse() { c.replace(original, with: a); dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil)
            }
        }
        .padding(20)
        .frame(width: 640, height: 560)
        .onAppear { text = Store.encode(original ?? Self.template); _ = parse() }
        .confirmationDialog("Remove \(original?.name ?? "") from Switchboard?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { if let o = original { c.remove(o) }; dismiss() }
        } message: { Text("Its folder and files stay where they are.") }
    }
}

struct MenuContent: View {
    @EnvironmentObject var c: Controller
    @Environment(\.openWindow) var openWindow

    var body: some View {
        ForEach(c.apps) { a in
            let sum = c.summary(a)
            Menu {
                if sum.running < sum.total { Button(sum.running == 0 ? "Start" : "Start the rest") { Task { await c.startAll(a) } } }
                if sum.running > 0 { Button("Stop all") { Task { await c.stopAll(a) } } }
                let live = a.services.flatMap { s in s.ports.filter { $0.http && c.state(a, s).ports.contains($0.port) } }
                if !live.isEmpty {
                    Divider()
                    ForEach(live, id: \.port) { p in Button("Open \(p.label)  :" + String(p.port)) { NSWorkspace.shared.open(url(p)) } }
                }
            } label: {
                Text("\(sum.running == 0 ? "○" : sum.running == sum.total ? "●" : "◐")  \(a.name)")
            }
        }
        Divider()
        Button("Open Switchboard") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        Button("Stop everything") { Task { await c.stopEverything() } }.disabled(c.runningApps == 0)
        Divider()
        Button("Quit Switchboard") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

#if !HEADLESS_TEST
@main
struct SwitchboardApp: App {
    @StateObject private var c = Controller()

    var body: some Scene {
        Window("Switchboard", id: "main") {
            ContentView().environmentObject(c)
        }
        .defaultSize(width: 980, height: 720)

        MenuBarExtra {
            MenuContent().environmentObject(c)
        } label: {
            Image(systemName: c.runningApps > 0 ? "server.rack" : "square.stack.3d.up")
        }
    }
}
#endif
