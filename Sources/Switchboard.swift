// Switchboard: start, stop and watch the small local apps (servers) on this Mac.
// Apps are listed in ~/Library/Application Support/Switchboard/apps.json.
// An app counts as running when something listens on its port, so apps started
// elsewhere (a terminal, start.command) show up too and can be stopped from here.

import AppKit
import SwiftUI

// MARK: - Model

struct AppEntry: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var name: String
    var folder: String
    var command: String
    var port: Int
    var path: String = "/"
    var env: [String: String] = [:]
    var notes: String = ""

    var url: URL { URL(string: "http://localhost:\(port)\(path.hasPrefix("/") ? path : "/" + path)")! }
    var logURL: URL { Store.logsDir.appendingPathComponent("\(id).log") }
}

struct RunState {
    var pids: [Int32] = []
    var startedAt: Date?
    var startedHere = false
    var busy: String?       // "Starting" or "Stopping"
    var error: String?
    var running: Bool { !pids.isEmpty }
}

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
        guard let data = try? Data(contentsOf: file), let apps = try? JSONDecoder().decode([AppEntry].self, from: data) else {
            save(seed)
            return seed
        }
        return apps
    }

    static func save(_ apps: [AppEntry]) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(apps).write(to: file, options: .atomic)
    }
}

// MARK: - Shell helpers

/// PIDs of processes listening on a TCP port.
func listeners(on port: Int) -> [Int32] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
    p.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return [] }
    p.waitUntilExit()
    let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return Array(Set(text.split(separator: "\n").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) })).sorted()
}

/// When a process started, read from ps.
func startTime(of pid: Int32) -> Date? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = ["-o", "lstart=", "-p", "\(pid)"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    p.waitUntilExit()
    let text = (String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "  ", with: " ")
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "EEE MMM d HH:mm:ss yyyy"
    return f.date(from: text)
}

// MARK: - Controller

@MainActor
final class Controller: ObservableObject {
    @Published var apps: [AppEntry] = Store.load()
    @Published var states: [String: RunState] = [:]
    @Published var selection: String?
    private var timer: Timer?

    init() {
        selection = apps.first?.id
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    var runningCount: Int { states.values.filter(\.running).count }

    func state(_ app: AppEntry) -> RunState { states[app.id] ?? RunState() }

    func refresh() {
        let ports = apps.map { ($0.id, $0.port) }
        Task.detached {
            var found: [String: [Int32]] = [:]
            var times: [Int32: Date] = [:]
            for (id, port) in ports {
                let pids = listeners(on: port)
                found[id] = pids
                if let first = pids.first, let t = startTime(of: first) { times[first] = t }
            }
            let foundNow = found, timesNow = times
            await MainActor.run {
                for (id, pids) in foundNow {
                    var s = self.states[id] ?? RunState()
                    let wasRunning = s.running
                    s.pids = pids
                    if pids.isEmpty {
                        s.startedAt = nil
                        if wasRunning { s.startedHere = false }
                    } else if let first = pids.first {
                        s.startedAt = timesNow[first] ?? s.startedAt
                    }
                    self.states[id] = s
                }
            }
        }
    }

    func update(_ id: String, _ change: (inout RunState) -> Void) {
        var s = states[id] ?? RunState()
        change(&s)
        states[id] = s
    }

    func start(_ app: AppEntry, openWhenReady: Bool = true) {
        guard !state(app).running, state(app).busy == nil else { return }
        guard FileManager.default.fileExists(atPath: app.folder) else {
            update(app.id) { $0.error = "The folder \(app.folder) does not exist." }
            return
        }
        update(app.id) { $0.busy = "Starting"; $0.error = nil }

        FileManager.default.createFile(atPath: app.logURL.path, contents: nil)
        guard let log = try? FileHandle(forWritingTo: app.logURL) else {
            update(app.id) { $0.busy = nil; $0.error = "Could not open the log file." }
            return
        }
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .medium)
        log.write("== Started by Switchboard at \(stamp): \(app.command)\n\n".data(using: .utf8)!)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", app.command]
        p.currentDirectoryURL = URL(fileURLWithPath: app.folder)
        var env = ProcessInfo.processInfo.environment
        env["NO_OPEN"] = "1"
        env["FORCE_COLOR"] = "0"
        for (k, v) in app.env { env[k] = v }
        p.environment = env
        p.standardOutput = log
        p.standardError = log
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch {
            update(app.id) { $0.busy = nil; $0.error = "Could not start: \(error.localizedDescription)" }
            return
        }

        let id = app.id, port = app.port, url = app.url, pid = p.processIdentifier
        Task.detached {
            let deadline = Date().addingTimeInterval(20)
            var pids: [Int32] = []
            while Date() < deadline {
                pids = listeners(on: port)
                if !pids.isEmpty { break }
                if !p.isRunning { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            let ok = !pids.isEmpty
            let exited = !p.isRunning
            let pidsNow = pids
            await MainActor.run {
                self.update(id) {
                    $0.busy = nil
                    $0.pids = pidsNow
                    $0.startedHere = ok
                    $0.startedAt = ok ? Date() : nil
                    if !ok {
                        $0.error = exited
                            ? "It stopped right after starting. Check the log below."
                            : "It started (PID \(pid)) but nothing listens on port \(port) after 20 seconds. Check the log."
                    }
                }
                if ok && openWhenReady { NSWorkspace.shared.open(url) }
            }
        }
    }

    func stop(_ app: AppEntry, then: (() -> Void)? = nil) {
        let pids = state(app).pids
        guard !pids.isEmpty else { then?(); return }
        update(app.id) { $0.busy = "Stopping"; $0.error = nil }
        let id = app.id, port = app.port
        Task.detached {
            for pid in pids { kill(pid, SIGTERM) }
            let deadline = Date().addingTimeInterval(4)
            while Date() < deadline, !listeners(on: port).isEmpty {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            let left = listeners(on: port)
            for pid in left { kill(pid, SIGKILL) }
            await MainActor.run {
                self.update(id) { $0.busy = nil; $0.pids = []; $0.startedAt = nil; $0.startedHere = false }
                then?()
            }
        }
    }

    func restart(_ app: AppEntry) {
        stop(app) { [weak self] in self?.start(app, openWhenReady: false) }
    }

    func stopAll() { for a in apps where state(a).running { stop(a) } }

    func save(_ app: AppEntry) {
        if let i = apps.firstIndex(where: { $0.id == app.id }) { apps[i] = app } else { apps.append(app) }
        Store.save(apps)
        selection = app.id
        refresh()
    }

    func remove(_ app: AppEntry) {
        apps.removeAll { $0.id == app.id }
        states[app.id] = nil
        Store.save(apps)
        selection = apps.first?.id
    }

    func openInTerminal(_ app: AppEntry) {
        NSWorkspace.shared.open([URL(fileURLWithPath: app.folder)],
                                withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }
}

// MARK: - Views

struct StatusDot: View {
    let state: RunState
    var color: Color { state.busy != nil ? .orange : state.running ? .green : state.error != nil ? .red : .secondary.opacity(0.4) }
    var body: some View { Circle().fill(color).frame(width: 9, height: 9) }
}

func statusText(_ s: RunState, _ app: AppEntry) -> String {
    if let b = s.busy { return "\(b)…" }
    if s.running {
        var parts = ["Running on port \(app.port)", "PID \(s.pids.map(String.init).joined(separator: ", "))"]
        if let t = s.startedAt {
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .full
            parts.append("started \(f.localizedString(for: t, relativeTo: Date()))")
        }
        if !s.startedHere { parts.append("started outside Switchboard") }
        return parts.joined(separator: " · ")
    }
    return "Stopped"
}

struct ContentView: View {
    @EnvironmentObject var c: Controller
    @State private var editing: AppEntry?

    var body: some View {
        NavigationSplitView {
            List(selection: $c.selection) {
                ForEach(c.apps) { app in
                    HStack(spacing: 10) {
                        StatusDot(state: c.state(app))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name).font(.body.weight(.medium))
                            Text(c.state(app).running ? "localhost:" + String(app.port) : "stopped")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 3)
                    .tag(app.id)
                    .contextMenu {
                        if c.state(app).running { Button("Stop") { c.stop(app) } } else { Button("Start") { c.start(app) } }
                        Button("Edit…") { editing = app }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
            .toolbar {
                ToolbarItem {
                    Button { editing = AppEntry(name: "", folder: NSHomeDirectory() + "/coding/", command: "", port: 3000) } label: {
                        Label("Add an app", systemImage: "plus")
                    }
                }
            }
        } detail: {
            if let id = c.selection, let app = c.apps.first(where: { $0.id == id }) {
                DetailView(app: app, edit: { editing = app }).id(app.id)
            } else {
                Text("Add an app with the + button.").foregroundStyle(.secondary)
            }
        }
        .sheet(item: $editing) { app in
            EditView(app: app, isNew: !c.apps.contains { $0.id == app.id })
        }
        .frame(minWidth: 760, minHeight: 480)
    }
}

struct DetailView: View {
    @EnvironmentObject var c: Controller
    let app: AppEntry
    let edit: () -> Void

    var body: some View {
        let s = c.state(app)
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(app.name).font(.title2.weight(.semibold))
                    HStack(spacing: 6) {
                        StatusDot(state: s)
                        Text(statusText(s, app)).font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Edit…", action: edit)
            }
            if !app.notes.isEmpty { Text(app.notes).foregroundStyle(.secondary) }

            HStack(spacing: 8) {
                if s.running {
                    Button { c.stop(app) } label: { Label("Stop", systemImage: "stop.fill") }
                        .keyboardShortcut(".", modifiers: .command)
                    Button { c.restart(app) } label: { Label("Restart", systemImage: "arrow.clockwise") }
                        .keyboardShortcut("r", modifiers: .command)
                    Button { NSWorkspace.shared.open(app.url) } label: { Label("Open in browser", systemImage: "safari") }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut("o", modifiers: .command)
                } else {
                    Button { c.start(app) } label: { Label("Start", systemImage: "play.fill") }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                }
                Spacer()
                Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app.folder)]) } label: { Label("Finder", systemImage: "folder") }
                Button { c.openInTerminal(app) } label: { Label("Terminal", systemImage: "terminal") }
            }
            .disabled(s.busy != nil)
            .controlSize(.large)

            if let e = s.error {
                Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                GridRow { Text("Folder").foregroundStyle(.secondary); Text(app.folder).textSelection(.enabled) }
                GridRow { Text("Command").foregroundStyle(.secondary); Text(app.command).font(.system(.body, design: .monospaced)).textSelection(.enabled) }
                GridRow { Text("Address").foregroundStyle(.secondary); Text(app.url.absoluteString).textSelection(.enabled) }
            }
            .font(.callout)

            LogView(app: app, startedOutside: s.running && !s.startedHere)
        }
        .padding(20)
    }
}

struct LogView: View {
    let app: AppEntry
    let startedOutside: Bool
    @State private var text = ""
    let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    func load() {
        guard let h = try? FileHandle(forReadingFrom: app.logURL) else { text = ""; return }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let from = size > 64_000 ? size - 64_000 : 0
        try? h.seek(toOffset: from)
        let data = (try? h.readToEnd()) ?? Data()
        text = String(decoding: data, as: UTF8.self)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Output").font(.headline)
                if startedOutside {
                    Text("This copy was started outside Switchboard, so its output goes elsewhere. Restart it here to see it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Open log file") { NSWorkspace.shared.open(app.logURL) }.controlSize(.small)
                Button("Clear") { try? Data().write(to: app.logURL); load() }.controlSize(.small)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(text.isEmpty ? "No output yet." : text)
                        .font(.system(size: 12, design: .monospaced))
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
            }
        }
        .onAppear(perform: load)
        .onReceive(tick) { _ in load() }
    }
}

struct EditView: View {
    @EnvironmentObject var c: Controller
    @Environment(\.dismiss) var dismiss
    @State var app: AppEntry
    let isNew: Bool
    @State private var envText = ""
    @State private var confirmRemove = false

    init(app: AppEntry, isNew: Bool) {
        _app = State(initialValue: app)
        self.isNew = isNew
        _envText = State(initialValue: app.env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n"))
    }

    var problem: String? {
        if app.name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give it a name." }
        if !FileManager.default.fileExists(atPath: app.folder) { return "That folder does not exist." }
        if app.command.trimmingCharacters(in: .whitespaces).isEmpty { return "Add the command that starts it." }
        if !(1...65535).contains(app.port) { return "The port must be between 1 and 65535." }
        if c.apps.contains(where: { $0.port == app.port && $0.id != app.id }) { return "Another app already uses port \(app.port)." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isNew ? "Add an app" : "Edit \(app.name)").font(.title3.weight(.semibold))
            Form {
                TextField("Name", text: $app.name)
                HStack {
                    TextField("Folder", text: $app.folder)
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.directoryURL = URL(fileURLWithPath: app.folder)
                        if panel.runModal() == .OK, let u = panel.url { app.folder = u.path }
                    }
                }
                TextField("Command", text: $app.command, prompt: Text("exec pnpm dev"))
                    .font(.system(.body, design: .monospaced))
                TextField("Port", value: $app.port, format: .number.grouping(.never))
                TextField("Path to open", text: $app.path, prompt: Text("/"))
                VStack(alignment: .leading) {
                    Text("Environment, one KEY=value per line").font(.callout)
                    TextEditor(text: $envText).font(.system(.body, design: .monospaced)).frame(height: 60)
                }
                TextField("Notes", text: $app.notes)
            }
            Text("The command runs in a login shell inside the folder. Start it with exec so Stop reaches the server directly.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if !isNew {
                    Button("Remove from Switchboard", role: .destructive) { confirmRemove = true }
                }
                Spacer()
                if let p = problem { Text(p).font(.callout).foregroundStyle(.red) }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    var env: [String: String] = [:]
                    for line in envText.split(separator: "\n") {
                        let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                        if parts.count == 2, !parts[0].isEmpty { env[parts[0]] = parts[1] }
                    }
                    app.env = env
                    c.save(app)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil)
            }
        }
        .padding(20)
        .frame(width: 520)
        .confirmationDialog("Remove \(app.name) from Switchboard?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { c.remove(app); dismiss() }
        } message: {
            Text("Its folder and files stay where they are.")
        }
    }
}

struct MenuContent: View {
    @EnvironmentObject var c: Controller
    @Environment(\.openWindow) var openWindow

    var body: some View {
        ForEach(c.apps) { app in
            let s = c.state(app)
            Menu {
                if s.running {
                    Button("Open in browser") { NSWorkspace.shared.open(app.url) }
                    Button("Restart") { c.restart(app) }
                    Button("Stop") { c.stop(app) }
                } else {
                    Button("Start") { c.start(app) }
                }
            } label: {
                Text("\(s.running ? "●" : "○")  \(app.name)")
            }
        }
        Divider()
        Button("Open Switchboard") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Stop all") { c.stopAll() }.disabled(c.runningCount == 0)
        Divider()
        Button("Quit Switchboard") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

@main
struct SwitchboardApp: App {
    @StateObject private var c = Controller()

    var body: some Scene {
        Window("Switchboard", id: "main") {
            ContentView().environmentObject(c)
        }
        .defaultSize(width: 900, height: 600)

        MenuBarExtra {
            MenuContent().environmentObject(c)
        } label: {
            Image(systemName: c.runningCount > 0 ? "server.rack" : "square.stack.3d.up")
        }
    }
}
