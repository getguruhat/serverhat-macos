import AppKit
import CryptoKit
import Darwin
import Foundation

enum ServerStatus: String, Codable {
    case stopped, starting, running, stopping, crashed, unhealthy
    case portInUse = "port-in-use"
    /// The command couldn't be started at all (not found, bad folder).
    case failed
}

struct ServerState: Equatable {
    var status: ServerStatus = .stopped
    /// A sentence for people: why it crashed, who holds the port, and so on.
    var detail: String?
    var pid: pid_t?
    var startedAt: Date?
    var exitCode: Int32?
}

struct ManagerError: LocalizedError {
    let message: String
    var status = 400
    var errorDescription: String? { message }
}

/// The last lines a server printed, kept in memory for the menu and the API, and
/// appended to ~/Library/Logs/ServerHat/<id>.log.
final class LogBuffer: ObservableObject {
    static let folder: URL = {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs", isDirectory: true)
        let url = logs.appendingPathComponent("ServerHat", isDirectory: true)
        Rename.moveOldFolder(logs.appendingPathComponent("LocalWeb", isDirectory: true), to: url)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    private static let maxLines = 5000
    private static let maxFileBytes: UInt64 = 5 * 1024 * 1024

    @Published private(set) var revision = 0
    private(set) var lines: [String] = []
    private var partial = Data()
    private var file: FileHandle?
    private var publishScheduled = false
    var onLine: ((String) -> Void)?
    let fileURL: URL

    init(id: String) {
        fileURL = LogBuffer.folder.appendingPathComponent("\(id).log")
    }

    func beginRun(_ header: String) {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: fileURL.path))?[.size] as? UInt64, size > LogBuffer.maxFileBytes {
            let old = fileURL.deletingPathExtension().appendingPathExtension("1.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: fileURL, to: old)
        }
        if !fm.fileExists(atPath: fileURL.path) { fm.createFile(atPath: fileURL.path, contents: nil) }
        file = try? FileHandle(forWritingTo: fileURL)
        _ = try? file?.seekToEnd()
        append(line: header)
    }

    func endRun(_ footer: String) {
        flushPartial()
        append(line: footer)
        try? file?.close()
        file = nil
    }

    func append(data: Data) {
        partial.append(data)
        while let newline = partial.firstIndex(of: 0x0A) {
            let lineData = partial[partial.startIndex..<newline]
            partial.removeSubrange(partial.startIndex...newline)
            append(line: String(decoding: lineData, as: UTF8.self))
        }
        // A line with no newline yet (a prompt, a progress bar) still shows up eventually.
        if partial.count > 16 * 1024 { flushPartial() }
    }

    func append(line: String) {
        let clean = line.hasSuffix("\r") ? String(line.dropLast()) : line
        lines.append(clean)
        onLine?(clean)
        if lines.count > LogBuffer.maxLines { lines.removeFirst(lines.count - LogBuffer.maxLines) }
        file?.write(Data((clean + "\n").utf8))
        schedulePublish()
    }

    func tail(_ count: Int) -> [String] { Array(lines.suffix(max(0, count))) }

    func clear() {
        lines.removeAll()
        schedulePublish()
    }

    private func flushPartial() {
        guard !partial.isEmpty else { return }
        let data = partial
        partial = Data()
        append(line: String(decoding: data, as: UTF8.self))
    }

    /// Chatty servers print thousands of lines a second; redraw at most 10 times a second.
    private func schedulePublish() {
        guard !publishScheduled else { return }
        publishScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.publishScheduled = false
            self?.revision += 1
        }
    }
}

/// Starts and stops the configured servers. Everything here runs on the main queue.
final class ServerManager: ObservableObject {
    @Published private(set) var servers: [ServerConfig] = []
    @Published private(set) var states: [String: ServerState] = [:] { didSet { openWhenRunning() } }
    @Published private(set) var configError: String?
    /// Fingerprints of what the user has allowed to run. See `needsApproval`.
    @Published private(set) var approved: Set<String> = []

    private let store = ConfigStore()
    private var logs: [String: LogBuffer] = [:]
    private var running: [String: RunningProcess] = [:]
    private var restartAfterExit = Set<String>()
    private var crashRestarts: [String: Int] = [:]
    private var automaticRestartAfterExit = Set<String>()
    private var environment: [String: String]?
    private var waitingForEnvironment: [() -> Void] = []
    private var ticker: Timer?
    private var askedForApproval = Set<String>()
    /// Servers the user started from the menu, to open in the browser once they're up.
    private var openWhenUp = Set<String>()
    /// Servers whose dependencies are being installed, including between two steps.
    private var installing = Set<String>()
    private var installAfterExit: [String: Install] = [:]
    private static let approvalsKey = "approvedCommands"
    private static let requireApprovalKey = "requireApproval"

    /// When on, servers that Claude or ChatGPT (or servers.json edits) add or change can't
    /// start until the user clicks Allow. Off by default.
    @Published var requireApproval: Bool = UserDefaults.standard.bool(forKey: "requireApproval") {
        didSet {
            UserDefaults.standard.set(requireApproval, forKey: ServerManager.requireApprovalKey)
            if requireApproval {
                // Turning it on starts from a clean slate: what's set up now counts as allowed.
                approved = Set(servers.map(ServerManager.fingerprint))
                saveApprovals()
            }
            askedForApproval.removeAll()
            askForPendingApprovals()
        }
    }

    /// The step of "Install dependencies" that's running, and what the user agreed to.
    private struct Install {
        let server: ServerConfig
        let plan: InstallPlan
        var step = 0
    }

    private final class RunningProcess {
        let pid: pid_t
        let output: FileHandle
        var exitSource: DispatchSourceProcess?
        var killTimer: DispatchWorkItem?
        var stopRequested = false
        var waitingForPort = true
        var healthCheckInFlight = false
        var applicationError: String?
        /// Set when this process installs dependencies and isn't the server itself.
        var install: Install?
        let started = Date()
        init(pid: pid_t, output: FileHandle) { self.pid = pid; self.output = output }
    }

    init() {
        let file = store.load()
        servers = file.servers
        configError = store.loadError
        store.onChange = { [weak self] file in self?.configChangedOnDisk(file) }
        store.watch()
        for server in servers { states[server.id] = ServerState() }
        if let saved = UserDefaults.standard.stringArray(forKey: ServerManager.approvalsKey) {
            approved = Set(saved)
        } else {
            // First run with approvals: everything already set up counts as allowed.
            approved = Set(servers.map(ServerManager.fingerprint))
            saveApprovals()
        }
        DispatchQueue.main.async { [weak self] in self?.askForPendingApprovals() }
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        loadEnvironment()
        whenEnvironmentReady { [weak self] in
            guard let self else { return }
            for server in self.servers where server.startAtLogin { try? self.start(server.id) }
        }
    }

    // MARK: Lookup

    func server(_ id: String) -> ServerConfig? { servers.first { $0.id == id } }
    func state(_ id: String) -> ServerState { states[id] ?? ServerState() }

    func log(_ id: String) -> LogBuffer {
        if let log = logs[id] { return log }
        let log = LogBuffer(id: id)
        logs[id] = log
        return log
    }

    var configFileURL: URL { ConfigStore.fileURL }

    // MARK: Editing

    @discardableResult
    func add(_ server: ServerConfig, approved byUser: Bool = false) throws -> ServerConfig {
        var server = server
        if server.id.isEmpty { server.id = ServerConfig.slug(server.name) }
        if let problem = server.problem { throw ManagerError(message: problem) }
        if self.server(server.id) != nil { throw ManagerError(message: "a server with id \"\(server.id)\" already exists", status: 409) }
        if let other = Self.portClash(for: server, in: servers) { throw Self.portClashError(server, other) }
        servers.append(server)
        states[server.id] = ServerState()
        if byUser { approve(server.id) }
        save()
        refreshPort(server.id)
        askForPendingApprovals()
        return server
    }

    /// Replaces a server's settings. A running server keeps its old settings until it restarts.
    @discardableResult
    func update(_ id: String, to new: ServerConfig, approved byUser: Bool = false) throws -> ServerConfig {
        guard let index = servers.firstIndex(where: { $0.id == id }) else { throw ManagerError(message: "no server \"\(id)\"", status: 404) }
        var new = new
        new.id = id
        if let problem = new.problem { throw ManagerError(message: problem) }
        if let other = Self.portClash(for: new, in: servers) { throw Self.portClashError(new, other) }
        servers[index] = new
        if byUser { approve(id) }
        save()
        askForPendingApprovals()
        return new
    }

    /// The other configured server that already uses this server's port, if any.
    /// Two entries on one port can never both run, so they aren't allowed in the list.
    static func portClash(for server: ServerConfig, in servers: [ServerConfig]) -> ServerConfig? {
        guard let port = server.port else { return nil }
        return servers.first { $0.id != server.id && $0.port == port }
    }

    private static func portClashError(_ server: ServerConfig, _ other: ServerConfig) -> ManagerError {
        ManagerError(message: "port \(server.port ?? 0) is already used by \"\(other.name)\" (\(other.id)). Pick another port or change that server first.", status: 409)
    }

    func remove(_ id: String) throws {
        guard let index = servers.firstIndex(where: { $0.id == id }) else { throw ManagerError(message: "no server \"\(id)\"", status: 404) }
        stop(id)
        servers.remove(at: index)
        if running[id] == nil { states[id] = nil }
        save()
    }

    func move(fromOffsets: IndexSet, toOffset: Int) {
        servers.move(fromOffsets: fromOffsets, toOffset: toOffset)
        save()
    }

    /// Adds every configuration in a `.claude/launch.json` that isn't already here
    /// (same folder, command and arguments). Returns the servers it added.
    func importLaunchJSON(at path: String, approved byUser: Bool = false) throws -> [ServerConfig] {
        let found: [ServerConfig]
        do { found = try LaunchJSONImporter.servers(from: path) } catch {
            throw ManagerError(message: "couldn't read launch.json: \(ConfigStore.describe(error))")
        }
        var added: [ServerConfig] = []
        for var candidate in found {
            let duplicate = servers.contains {
                $0.workingDirectory.standardized == candidate.workingDirectory.standardized
                    && $0.command == candidate.command && $0.args == candidate.args
            }
            if duplicate { continue }
            let base = candidate.id
            var n = 2
            while server(candidate.id) != nil { candidate.id = "\(base)-\(n)"; n += 1 }
            added.append(try add(candidate, approved: byUser))
        }
        return added
    }

    func importProject(at path: String, approved byUser: Bool = false) throws -> [ServerConfig] {
        let found: [ServerConfig]
        do { found = try ProjectImporter.suggestions(from: path) } catch { throw ManagerError(message: error.localizedDescription) }
        var added: [ServerConfig] = []
        for var candidate in found {
            guard !servers.contains(where: { $0.workingDirectory.standardized == candidate.workingDirectory.standardized && $0.command == candidate.command && $0.args == candidate.args }) else { continue }
            let base = candidate.id
            var n = 2
            while server(candidate.id) != nil { candidate.id = "\(base)-\(n)"; n += 1 }
            added.append(try add(candidate, approved: byUser))
        }
        return added
    }

    func reloadConfig() {
        configChangedOnDisk(store.load())
    }

    private func save() {
        store.save(ConfigFile(servers: servers))
        configError = nil
    }

    private func configChangedOnDisk(_ file: ConfigFile) {
        configError = store.loadError
        guard store.loadError == nil else { return }
        let newIDs = Set(file.servers.map(\.id))
        for old in servers where !newIDs.contains(old.id) {
            stop(old.id)
            if running[old.id] == nil { states[old.id] = nil }
        }
        servers = file.servers
        for server in servers where states[server.id] == nil {
            states[server.id] = ServerState()
            refreshPort(server.id)
        }
        askForPendingApprovals()
    }

    // MARK: Approval

    /// True when a server's folder, command, arguments or environment is something the
    /// user hasn't allowed yet: it was added or changed through the API (so by an agent)
    /// or by editing servers.json. It can't start until the user clicks Allow. Changes
    /// made in ServerHat's own windows count as allowed.
    func needsApproval(_ id: String) -> Bool {
        guard requireApproval, let server = server(id) else { return false }
        return !approved.contains(ServerManager.fingerprint(server))
    }

    var pendingApprovals: [ServerConfig] { servers.filter { needsApproval($0.id) } }

    func approve(_ id: String) {
        guard let server = server(id) else { return }
        // Forget approvals for settings no server has any more.
        let current = Set(servers.map(ServerManager.fingerprint))
        let fingerprint = ServerManager.fingerprint(server)
        approved = approved.intersection(current).union([fingerprint])
        askedForApproval.remove(fingerprint)
        saveApprovals()
    }

    /// Sends one actionable review notification for each pending command fingerprint.
    func askForApproval(_ id: String) {
        guard let server = server(id), needsApproval(id) else { return }
        let key = ServerManager.fingerprint(server)
        guard askedForApproval.insert(key).inserted else { return }
        Notifier.shared.approvalNeeded(server)
    }

    private func askForPendingApprovals() {
        let pending = Set(pendingApprovals.map(ServerManager.fingerprint))
        askedForApproval.formIntersection(pending)
        for server in pendingApprovals where !askedForApproval.contains(ServerManager.fingerprint(server)) {
            askForApproval(server.id)
        }
    }

    private func saveApprovals() {
        UserDefaults.standard.set(approved.sorted(), forKey: ServerManager.approvalsKey)
    }

    static func fingerprint(_ server: ServerConfig) -> String {
        let parts = [server.workingDirectory.standardized.path, server.command] + server.args
            + server.env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        let data = (try? JSONSerialization.data(withJSONObject: parts)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Running

    func start(_ id: String, automaticRestart: Bool = false) throws {
        if !automaticRestart { automaticRestartAfterExit.remove(id); crashRestarts[id] = 0 }
        guard let server = server(id) else { throw ManagerError(message: "no server \"\(id)\"", status: 404) }
        if needsApproval(id) {
            askForApproval(id)
            let command = ([server.command] + server.args).map(ServerManager.shellQuoted).joined(separator: " ")
            throw ManagerError(message: "Approval needed for \(server.name): \(command) in \(server.cwd). Click its ServerHat notification to review the command and Allow it, or open the ServerHat menu.", status: 403)
        }
        if installing.contains(id), running[id] == nil { return } // between two install steps
        if let process = running[id] {
            // Start while it's still stopping means "start it again once it has stopped".
            if process.stopRequested { restartAfterExit.insert(id) }
            return
        }
        guard environment != nil else {
            states[id]?.status = .starting
            states[id]?.detail = "Reading your shell's PATH…"
            whenEnvironmentReady { [weak self] in try? self?.start(id, automaticRestart: automaticRestart) }
            return
        }
        if let problem = server.problem {
            setState(id, ServerState(status: .failed, detail: problem))
            throw ManagerError(message: problem)
        }
        if let port = server.port, PortProbe.isListening(port) {
            setState(id, ServerState(status: .portInUse, detail: "Port \(port) is already in use."))
            describePortOwner(id, port: port)
            throw ManagerError(message: "port \(port) is already in use", status: 409)
        }

        let log = log(id)
        let commandLine = ([server.command] + server.args).map(ServerManager.shellQuoted).joined(separator: " ")
        log.beginRun("=== \(ServerManager.timestamp()) Starting in \(server.cwd): \(commandLine)")
        let spawned: (pid_t, FileHandle)
        do {
            spawned = try Spawner.spawn(server, environment: environment ?? [:])
        } catch {
            let message = (error as? ManagerError)?.message ?? error.localizedDescription
            log.endRun("=== Couldn't start: \(message)")
            setState(id, ServerState(status: .failed, detail: message))
            throw ManagerError(message: message)
        }

        let process = RunningProcess(pid: spawned.0, output: spawned.1)
        if automaticRestart { automaticRestartAfterExit.remove(id); crashRestarts[id, default: 0] += 1 }
        running[id] = process
        log.onLine = { [weak self, weak process] line in
            guard let self, let process, self.running[id] === process else { return }
            self.inspectApplicationOutput(line, id: id, process: process)
        }
        watch(process, id: id)

        let hasHTTPReadiness = server.openURL.map(Self.isHTTPReadinessURL) ?? false
        process.waitingForPort = server.port != nil || hasHTTPReadiness
        setState(id, ServerState(status: process.waitingForPort ? .starting : .running,
                                 detail: server.port.map { "Waiting for port \($0)…" } ?? (hasHTTPReadiness ? "Waiting for HTTP response…" : nil),
                                 pid: spawned.0, startedAt: process.started))
        reap(id) // in case it exited before the exit source was watching
    }

    /// Sends the process's output to the log and notices when it exits.
    private func watch(_ process: RunningProcess, id: String) {
        let log = log(id)
        process.output.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async { log.append(data: data) }
        }
        let source = DispatchSource.makeProcessSource(identifier: process.pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in self?.reap(id) }
        source.resume()
        process.exitSource = source
    }

    // MARK: Dependencies

    /// What "Install dependencies" would run, when this server stopped on a missing module.
    func installPlan(_ id: String) -> InstallPlan? {
        guard let server = server(id), !needsApproval(id), !installing.contains(id),
              [.crashed, .unhealthy, .failed].contains(state(id).status),
              Dependencies.isMissingModule(log(id).lines) else { return nil }
        return Dependencies.plan(for: server)
    }

    /// Runs a plan the user has just confirmed, then starts the server. Only the menu calls
    /// this: installing a package runs its code, so the API and MCP can't ask for it.
    func installDependencies(_ confirmed: ServerConfig, plan: InstallPlan) {
        let id = confirmed.id
        guard server(id) == confirmed, !needsApproval(id), !installing.contains(id), environment != nil else { return }
        let install = Install(server: confirmed, plan: plan)
        if running[id] != nil {
            stop(id)
            installing.insert(id)
            installAfterExit[id] = install
        } else {
            automaticRestartAfterExit.remove(id)
            installing.insert(id)
            run(install)
        }
    }

    private func run(_ install: Install) {
        let id = install.server.id
        // Stopped, removed or edited since the user agreed to it.
        guard installing.contains(id), server(id) == install.server else {
            if installing.remove(id) != nil { setState(id, ServerState()) }
            return
        }
        let argv = install.plan.steps[install.step]
        var command = install.server
        command.command = argv[0]
        command.args = Array(argv.dropFirst())

        let log = log(id)
        log.onLine = nil // an installer's output says nothing about the app's health
        let commandLine = argv.map(ServerManager.shellQuoted).joined(separator: " ")
        log.beginRun("=== \(ServerManager.timestamp()) Installing dependencies in \(command.cwd): \(commandLine)")
        do {
            let spawned = try Spawner.spawn(command, environment: environment ?? [:])
            let process = RunningProcess(pid: spawned.0, output: spawned.1)
            process.install = install
            process.waitingForPort = false
            running[id] = process
            watch(process, id: id)
            setState(id, ServerState(status: .starting, detail: "Installing dependencies…", pid: process.pid, startedAt: process.started))
            reap(id)
        } catch {
            let message = (error as? ManagerError)?.message ?? error.localizedDescription
            log.endRun("=== Couldn't start: \(message)")
            installing.remove(id)
            setState(id, ServerState(status: .failed, detail: message))
        }
    }

    private func finished(_ install: Install, stopped: Bool, exitCode: Int32) {
        let id = install.server.id
        guard server(id) != nil else { installing.remove(id); states[id] = nil; return }
        if stopped {
            installing.remove(id)
            setState(id, ServerState())
            if restartAfterExit.remove(id) != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in try? self?.start(id) }
            }
            return
        }
        guard exitCode == 0 else {
            installing.remove(id)
            setState(id, ServerState(status: .failed, detail: "Installing dependencies failed. See View logs for details.", exitCode: exitCode))
            return
        }
        // Let the last output arrive before the next header goes into the log.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.installing.contains(id) else { return }
            var next = install
            next.step += 1
            if next.step < next.plan.steps.count { return self.run(next) }
            self.installing.remove(id)
            guard self.server(id) == install.server else { return self.setState(id, ServerState()) }
            if let newCommand = install.plan.newCommand {
                var updated = install.server
                updated.command = newCommand
                do { try self.update(id, to: updated, approved: true) } catch {
                    return self.setState(id, ServerState(status: .failed, detail: error.localizedDescription))
                }
            }
            self.setState(id, ServerState())
            self.startAndOpen(id)
        }
    }

    func stop(_ id: String) {
        installAfterExit[id] = nil
        if installing.remove(id) != nil, running[id] == nil { states[id] = ServerState() }
        restartAfterExit.remove(id)
        automaticRestartAfterExit.remove(id)
        crashRestarts[id] = 0
        guard let process = running[id] else {
            if let status = states[id]?.status, status == .crashed || status == .failed {
                states[id] = ServerState()
                refreshPort(id)
            }
            return
        }
        guard !process.stopRequested else { return }
        process.stopRequested = true
        states[id]?.status = .stopping
        states[id]?.detail = nil
        // The server runs in its own process group, so this also reaches the
        // processes it started (npm → node → vite).
        kill(-process.pid, SIGTERM)
        let force = DispatchWorkItem { [weak self] in
            guard self?.running[id] === process else { return }
            self?.log(id).append(line: "=== Still running after 5 seconds; sending SIGKILL")
            kill(-process.pid, SIGKILL)
        }
        process.killTimer = force
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: force)
    }

    func restart(_ id: String) throws {
        guard server(id) != nil else { throw ManagerError(message: "no server \"\(id)\"", status: 404) }
        if needsApproval(id) { try start(id) } // explains, without stopping the old one
        if running[id] != nil {
            stop(id)
            restartAfterExit.insert(id)
        } else {
            if states[id]?.status != .portInUse { states[id] = ServerState() }
            try start(id)
        }
    }

    /// Starts (or, for a running server, restarts) a server for the user and opens it in
    /// the browser once it's running. Starts from the API don't open anything.
    func startAndOpen(_ id: String) {
        guard let server = server(id), server.openURL != nil else { try? start(id); return }
        openWhenUp.insert(id)
        do {
            if running[id] != nil { try restart(id) } else { try start(id) }
        } catch {
            openWhenUp.remove(id)
        }
        openWhenRunning()
    }

    private func openWhenRunning() {
        for id in openWhenUp {
            switch states[id]?.status {
            case .running:
                openWhenUp.remove(id)
                if let url = server(id)?.openURL { NSWorkspace.shared.open(url) }
            case .starting, .stopping:
                break
            default:
                // A restart passes through "stopped" on its way back up.
                if restartAfterExit.contains(id) { break }
                openWhenUp.remove(id) // crashed, failed or stopped: nothing to open
            }
        }
    }

    func startAll() {
        for server in servers where running[server.id] == nil && !needsApproval(server.id) { try? start(server.id) }
    }

    func stopAll() {
        for id in running.keys { stop(id) }
    }

    var runningCount: Int { running.count }

    /// Called when ServerHat quits: stop everything and give it a moment to exit.
    func shutdown() {
        let pids = running.values.map(\.pid)
        for pid in pids { kill(-pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, pids.contains(where: { kill($0, 0) == 0 && !ServerManager.isZombie($0) }) {
            usleep(50_000)
        }
        for pid in pids { kill(-pid, SIGKILL) }
    }

    private func reap(_ id: String) {
        guard let process = running[id] else { return }
        var status: Int32 = 0
        guard waitpid(process.pid, &status, WNOHANG) == process.pid else { return }
        process.exitSource?.cancel()
        process.killTimer?.cancel()
        // Children the server left behind would otherwise keep the port busy.
        kill(-process.pid, SIGTERM)
        running[id] = nil

        let exited = (status & 0x7f) == 0
        let code = exited ? (status >> 8) & 0xff : 0
        let signal = exited ? 0 : status & 0x7f
        let log = log(id)
        // Let the last output arrive before writing the footer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            let how = exited ? "exit code \(code)" : "signal \(signal) (\(String(cString: strsignal(signal))))"
            log.endRun("=== \(ServerManager.timestamp()) Exited with \(how)")
        }

        if let install = process.install {
            finished(install, stopped: process.stopRequested, exitCode: exited ? code : 128 + signal)
            return
        }

        guard server(id) != nil else { states[id] = nil; return }
        if let install = installAfterExit.removeValue(forKey: id) {
            setState(id, ServerState())
            run(install)
            return
        }
        if process.stopRequested {
            setState(id, ServerState())
        } else if exited && code == 0 {
            setState(id, ServerState(status: .stopped, detail: "Exited on its own.", exitCode: 0))
        } else {
            let lastLine = log.lines.last { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix("===") }
            var detail = exited ? "Crashed with exit code \(code)." : "Killed by signal \(signal)."
            if let lastLine { detail += " " + String(lastLine.prefix(160)) }
            setState(id, ServerState(status: .crashed, detail: detail, exitCode: exited ? code : 128 + signal))
            if let server = server(id) { Notifier.shared.crashed(server, detail: detail) }
        }
        if restartAfterExit.remove(id) != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in try? self?.start(id) }
        } else if let config = server(id), config.restartOnCrash, exited, code != 0,
                  crashRestarts[id, default: 0] < config.restartLimit {
            automaticRestartAfterExit.insert(id)
            let attempt = crashRestarts[id, default: 0] + 1
            log.append(line: "=== Restarting after crash (attempt \(attempt) of \(config.restartLimit))")
            let delay = min(30.0, pow(2.0, Double(attempt - 1)))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.automaticRestartAfterExit.contains(id), self.server(id) != nil else { return }
                try? self.start(id, automaticRestart: true)
            }
        } else {
            if let config = server(id), config.restartOnCrash, crashRestarts[id, default: 0] >= config.restartLimit {
                states[id]?.detail = (states[id]?.detail ?? "Crashed.") + " Automatic restart limit reached."
                crashRestarts[id] = 0
            }
            refreshPort(id)
        }
    }

    private func tick() {
        for (id, process) in running {
            reap(id)
            guard running[id] === process, process.waitingForPort, !process.stopRequested,
                  let config = server(id) else { continue }
            if let port = config.port, !PortProbe.isListening(port) {
                if Date().timeIntervalSince(process.started) > 90 {
                    process.waitingForPort = false
                    setState(id, ServerState(status: .unhealthy,
                                             detail: "The process is alive, but nothing is listening on port \(port).",
                                             pid: process.pid, startedAt: process.started))
                }
                continue
            }
            if let url = config.openURL, Self.isHTTPReadinessURL(url) {
                checkHTTPReadiness(id, process: process, url: url)
                continue
            }
            guard let port = config.port else { continue }
            if PortProbe.isListening(port) {
                process.waitingForPort = false
                setHealthyState(id, process: process)
            } else if Date().timeIntervalSince(process.started) > 90 {
                process.waitingForPort = false
                states[id]?.status = .unhealthy
                states[id]?.detail = "The process is alive, but nothing is listening on port \(port)."
            }
        }
        // Every few seconds, notice ports that something outside ServerHat opened or closed.
        if Int(Date().timeIntervalSince1970) % 3 == 0 {
            for server in servers where running[server.id] == nil { refreshPort(server.id) }
        }
    }

    private func checkHTTPReadiness(_ id: String, process: RunningProcess, url: URL) {
        guard !process.healthCheckInFlight else { return }
        process.healthCheckInFlight = true
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        request.httpMethod = "GET"
        URLSession.shared.dataTask(with: request) { [weak self, weak process] data, response, error in
            DispatchQueue.main.async {
                guard let self, let process, self.running[id] === process else { return }
                process.healthCheckInFlight = false
                guard process.waitingForPort, !process.stopRequested else { return }
                if let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) {
                    let body = String(decoding: (data ?? Data()).prefix(1_000_000), as: UTF8.self)
                    if let expected = self.server(id)?.healthContains, !body.contains(expected) {
                        let message = "HTTP responds, but the configured readiness text was not found."
                        if Date().timeIntervalSince(process.started) > 90 {
                            process.waitingForPort = false
                            self.setState(id, ServerState(status: .unhealthy, detail: message, pid: process.pid, startedAt: process.started))
                        } else {
                            self.states[id]?.detail = message
                        }
                        return
                    }
                    process.waitingForPort = false
                    self.setHealthyState(id, process: process)
                } else if Date().timeIntervalSince(process.started) > 90 {
                    process.waitingForPort = false
                    let reason = (response as? HTTPURLResponse).map { "HTTP returned \($0.statusCode)." }
                        ?? error.map { "HTTP readiness check failed: \($0.localizedDescription)" }
                        ?? "No HTTP response."
                    self.setState(id, ServerState(status: .unhealthy, detail: reason, pid: process.pid, startedAt: process.started))
                }
            }
        }.resume()
    }

    private static func isHTTPReadinessURL(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
        let host = (url.host ?? "").lowercased()
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    private func inspectApplicationOutput(_ line: String, id: String, process: RunningProcess) {
        let signatures = ["Uncaught app execution", "Traceback (most recent call last):", "ModuleNotFoundError:", "ImportError:"]
        guard signatures.contains(where: line.contains) else { return }
        let summary: String
        if line.contains("Uncaught app execution") || line.contains("Traceback (most recent call last):") {
            summary = "The app reported an uncaught exception. See View logs for the traceback."
        } else {
            summary = String(line.trimmingCharacters(in: .whitespaces).prefix(220))
        }
        process.applicationError = summary
        process.waitingForPort = false
        setState(id, ServerState(status: .unhealthy, detail: summary, pid: process.pid, startedAt: process.started))
    }

    private func setHealthyState(_ id: String, process: RunningProcess) {
        if let appError = process.applicationError {
            setState(id, ServerState(status: .unhealthy, detail: appError, pid: process.pid, startedAt: process.started))
        } else {
            setState(id, ServerState(status: .running, pid: process.pid, startedAt: process.started))
        }
    }

    private func refreshPort(_ id: String) {
        guard running[id] == nil, let server = server(id), let state = states[id] else { return }
        guard let port = server.port else { return }
        let busy = PortProbe.isListening(port)
        if busy && (state.status == .stopped) {
            setState(id, ServerState(status: .portInUse, detail: "Port \(port) is already in use."))
            describePortOwner(id, port: port)
        } else if !busy && state.status == .portInUse {
            setState(id, ServerState())
        }
    }

    private func describePortOwner(_ id: String, port: Int) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let owner = PortProbe.owner(of: port) else { return }
            DispatchQueue.main.async {
                guard let self, self.states[id]?.status == .portInUse else { return }
                self.states[id]?.detail = "Port \(port) is in use by \(owner.command) (pid \(owner.pid))."
                self.states[id]?.pid = owner.pid
            }
        }
    }

    private func setState(_ id: String, _ state: ServerState) {
        if states[id] != state { states[id] = state }
    }

    // MARK: Environment

    /// Apps opened from Finder get a bare PATH, so read the one the login shell sets
    /// up (Homebrew, nvm, and so on) once, the way Terminal would see it.
    private func loadEnvironment() {
        DispatchQueue.global(qos: .userInitiated).async {
            var env = ProcessInfo.processInfo.environment
            let fallback = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            let path = ServerManager.loginShellPath() ?? ((env["PATH"].map { [$0] } ?? []) + fallback).joined(separator: ":")
            env["PATH"] = path
            DispatchQueue.main.async {
                self.environment = env
                let waiting = self.waitingForEnvironment
                self.waitingForEnvironment = []
                waiting.forEach { $0() }
            }
        }
    }

    private func whenEnvironmentReady(_ work: @escaping () -> Void) {
        if environment != nil { work() } else { waitingForEnvironment.append(work) }
    }

    private static func loginShellPath() -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-i", "-c", "printf '__SERVERHAT__%s__SERVERHAT__' \"$PATH\""]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()
        let text = String(decoding: data, as: UTF8.self)
        let parts = text.components(separatedBy: "__SERVERHAT__")
        guard parts.count >= 3, !parts[1].isEmpty else { return nil }
        return parts[1]
    }

    // MARK: Helpers

    static func shellQuoted(_ arg: String) -> String {
        if !arg.isEmpty, arg.allSatisfy({ $0.isLetter || $0.isNumber || "-_./=:@%+,".contains($0) }) { return arg }
        return "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: Date())
    }

    private static func isZombie(_ pid: pid_t) -> Bool {
        var status: Int32 = 0
        return waitpid(pid, &status, WNOHANG) == pid
    }
}

/// Starts a server with posix_spawn so it gets its own process group (which lets
/// Stop reach everything it started) and inherits no file descriptors except its output pipe.
enum Spawner {
    static func spawn(_ server: ServerConfig, environment: [String: String]) throws -> (pid_t, FileHandle) {
        let cwd = server.workingDirectory
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd.path, isDirectory: &isDir), isDir.boolValue else {
            throw ManagerError(message: "The folder \(server.cwd) doesn't exist.")
        }
        var env = environment
        for (key, value) in server.env { env[key] = value }
        guard let executable = resolve(server.command, in: cwd, path: env["PATH"] ?? "") else {
            throw ManagerError(message: "Couldn't find \"\(server.command)\" on your PATH.")
        }

        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw ManagerError(message: "Couldn't create a pipe: \(String(cString: strerror(errno)))") }
        let (readFD, writeFD) = (fds[0], fds[1])

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 1)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 2)
        posix_spawn_file_actions_addchdir_np(&actions, cwd.path)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setpgroup(&attributes, 0)
        var noSignals = sigset_t(), allSignals = sigset_t()
        sigemptyset(&noSignals)
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK
                                                    | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let argv = ([executable] + server.args).map { strdup($0) } + [nil]
        let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        close(writeFD)
        guard result == 0 else {
            close(readFD)
            throw ManagerError(message: "Couldn't start \(executable): \(String(cString: strerror(result)))")
        }
        return (pid, FileHandle(fileDescriptor: readFD, closeOnDealloc: true))
    }

    static func resolve(_ command: String, in cwd: URL, path: String) -> String? {
        let fm = FileManager.default
        if command.contains("/") {
            let expanded = (command as NSString).expandingTildeInPath
            let full = expanded.hasPrefix("/") ? expanded : cwd.appendingPathComponent(expanded).standardized.path
            return fm.isExecutableFile(atPath: full) ? full : nil
        }
        for dir in path.split(separator: ":") {
            let candidate = (String(dir) as NSString).appendingPathComponent(command)
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}

enum PortProbe {
    /// True when something accepts connections on the port at 127.0.0.1 or ::1.
    static func isListening(_ port: Int) -> Bool {
        connects(family: AF_INET, port: port) || connects(family: AF_INET6, port: port)
    }

    private static func connects(family: Int32, port: Int) -> Bool {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        if family == AF_INET {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(port).bigEndian)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
            }
        } else {
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(UInt16(port).bigEndian)
            addr.sin6_addr = in6addr_loopback
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0 }
            }
        }
    }

    /// The process listening on a port, from lsof.
    static func owner(of port: Int) -> (pid: pid_t, command: String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpc"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        var pid: pid_t?
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if line.hasPrefix("p") { pid = pid_t(line.dropFirst()) }
            if line.hasPrefix("c"), let pid { return (pid, String(line.dropFirst())) }
        }
        return nil
    }
}
