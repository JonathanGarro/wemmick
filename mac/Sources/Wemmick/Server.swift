import AppKit
import CryptoKit

// the python server holds all of the app's logic. the app starts its own copy of the code,
// in Contents/Resources/server, with the python environment make_app.py installs, or uses a
// server already running, such as one started by hand with uv run app.py.
final class Server {
    static let shared = Server()

    let baseURL: URL
    // the server's code: the copy in the app, or the project folder under swift run
    let serverDir: URL
    // the python that runs it: the app's environment, or the project folder's .venv under swift run
    let python: URL
    private var process: Process?
    // told when the server this app started stops without being asked to, as when it crashes
    var onExit: (@Sendable (Int32) -> Void)?
    private var stopping = false
    // a secret made each launch and given to the server it starts, which refuses requests
    // without it, so a web page open in a browser can't reach the library through the port
    let token: String
    // every request to the server goes through this, which sends the token
    let session: URLSession

    static let appSupport = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Wemmick")
    // the app was called heron, and boswell before that, with its library, log and bundle id
    // under those names. newest first
    private static let oldNames = ["Heron", "Boswell"]

    private init() {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        // a server started by hand for working on the app shares its token through
        // WEMMICK_TOKEN. the installed app never has it set, so it makes its own
        token = ProcessInfo.processInfo.environment["WEMMICK_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }
            ?? bytes.map { String(format: "%02x", $0) }.joined()
        let config = URLSessionConfiguration.default
        config.httpAdditionalHeaders = ["X-Wemmick-Token": token]
        session = URLSession(configuration: config)
        let env = ProcessInfo.processInfo.environment
        baseURL = URL(string: env["WEMMICK_URL"] ?? "http://127.0.0.1:8765")!
        if let bundled = Bundle.main.resourceURL?.appending(path: "server"),
           FileManager.default.fileExists(atPath: bundled.appending(path: "app.py").path) {
            serverDir = bundled
            python = Self.appSupport.appending(path: "env/bin/python")
        } else {
            if let dir = env["WEMMICK_PROJECT_DIR"] {
                serverDir = URL(fileURLWithPath: dir)
            } else {
                // swift run, from mac/Sources/Wemmick/Server.swift up to the project folder
                var dir = URL(fileURLWithPath: #filePath)
                for _ in 0..<4 { dir.deleteLastPathComponent() }
                serverDir = dir
            }
            python = serverDir.appending(path: ".venv/bin/python")
        }
    }

    static let logURL = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Wemmick.log")

    // where node version managers keep node and what npm installs globally, such as the plaud
    // cli, which a shell finds through its profile but an app doesn't. the newest node first
    static var nodeBins: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        func versions(_ folder: String, bin: String) -> [String] {
            let dir = home.appending(path: folder)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            return names.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                .map { dir.appending(path: $0).appending(path: bin).path }
        }
        let fixed = [".volta/bin", ".npm-global/bin", ".asdf/shims", ".local/share/mise/shims", ".local/bin"]
            .map { home.appending(path: $0).path }
        return (versions(".nvm/versions/node", bin: "bin") + versions(".local/share/fnm/node-versions", bin: "installation/bin") + fixed)
            .filter { FileManager.default.fileExists(atPath: $0) }
    }
    var logFile: URL { Self.logURL }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    // a line from the app itself in the log, stamped like the server's, for working out what
    // went wrong on someone else's mac
    static func log(_ message: String) {
        let fd = open(logURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let line = Array("\(stamp.string(from: Date())) app: \(message)\n".utf8)
        _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    func isUp() async -> Bool { await answer() == 200 }

    // the status the server answers with, or nil when nothing is listening. 401 is a server
    // started by another launch, which doesn't know this one's token. token overrides the
    // header, "" for none
    private func answer(token other: String? = nil) async -> Int? {
        var request = URLRequest(url: baseURL.appending(path: "api/state"))
        request.timeoutInterval = 1
        if let other { request.setValue(other, forHTTPHeaderField: "X-Wemmick-Token") }
        guard let (_, response) = try? await session.data(for: request) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode
    }

    // whether the server answering holds this launch's token: it takes ours and turns away
    // one made up just now. anything else listening on the port answering 200 to every
    // request would otherwise be sent the library
    private func holdsToken() async -> Bool {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let wrong = bytes.map { String(format: "%02x", $0) }.joined()
        let other = await answer(token: wrong)
        let ours = await answer()
        return other == 401 && ours == 200
    }

    // the installed app only uses a server it started. one started by hand, with no token,
    // is for working on the app, under swift run or with WEMMICK_URL set
    private var adoptsOthers: Bool {
        Bundle.main.resourceURL.map { !FileManager.default.fileExists(atPath: $0.appending(path: "server/app.py").path) } ?? true
            || ProcessInfo.processInfo.environment["WEMMICK_URL"] != nil
    }

    // status is told what's happening while the python packages are installed, the first time
    // or after an update changes them
    func start(status: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        try await adoptOldLibrary()
        // one this app started that is still loading, as when starting was interrupted
        if let process, process.isRunning { return try await waitUntilUp(process) }
        // one left by a launch that crashed stops itself within a couple of seconds
        var code = await answer()
        for _ in 0..<20 where code == 401 {
            try await Task.sleep(for: .milliseconds(500))
            code = await answer()
        }
        if code == 200, adoptsOthers { return }
        if code != nil {
            throw ServerError("Something else is using port \(baseURL.port ?? 8765), where Wemmick's server runs. Quit it and try again.")
        }
        try await installPython(status: status)
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            throw ServerError("Wemmick's Python environment isn't installed at \(python.path).")
        }
        // a long log starts over, keeping the one before
        if let size = try? FileManager.default.attributesOfItem(atPath: logFile.path)[.size] as? Int, size > 5_000_000 {
            let old = logFile.deletingLastPathComponent().appending(path: "Wemmick.old.log")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: logFile, to: old)
        }
        if !FileManager.default.fileExists(atPath: logFile.path) {
            FileManager.default.createFile(atPath: logFile.path, contents: nil)
        }
        // appending, so the server's lines and the app's own don't write over each other
        let fd = open(logFile.path, O_WRONLY | O_APPEND)
        guard fd >= 0 else { throw ServerError("Couldn't open \(logFile.path)") }
        let log = FileHandle(fileDescriptor: fd, closeOnDealloc: true)

        let p = Process()
        p.executableURL = python
        p.arguments = ["app.py"]
        p.currentDirectoryURL = serverDir
        // the app's own ffmpeg and ffprobe come first. apps opened from finder get a bare PATH, so
        // homebrew's are added after, for swift run, then node's, for the plaud cli
        var env = ProcessInfo.processInfo.environment
        let helpers = Bundle.main.executableURL?.deletingLastPathComponent().path ?? ""
        // the system's folders come before ones the user can write to, so nothing put in
        // those can stand in for a system tool, and the app's own folder is signed
        env["PATH"] = ([helpers, "/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"]
                       + Self.nodeBins + [env["PATH"] ?? ""])
            .filter { !$0.isEmpty }.joined(separator: ":")
        // each line reaches the log as it's printed, rather than when a buffer fills
        env["PYTHONUNBUFFERED"] = "1"
        // the packages are compiled when they're installed, so nothing is written while it
        // runs: not inside the app, which would break its signature, nor to a cache folder
        // that could be given compiled code that doesn't match the source
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env.removeValue(forKey: "PYTHONPYCACHEPREFIX")
        // the server stops itself when this process goes away
        env["WEMMICK_APP_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        env["WEMMICK_TOKEN"] = token
        p.environment = env
        p.standardOutput = log
        p.standardError = log
        p.terminationHandler = { [weak self] p in
            guard let self, !self.stopping else { return }
            let status = p.terminationStatus
            Self.log("the server stopped (\(p.terminationReason == .uncaughtSignal ? "signal" : "status") \(status))")
            self.onExit?(status)
        }
        stopping = false
        try p.run()
        process = p
        try await waitUntilUp(p)
    }

    private func waitUntilUp(_ p: Process) async throws {
        // loading the models' libraries takes a few seconds
        for _ in 0..<300 {
            if await isUp() {
                guard await holdsToken() else {
                    throw ServerError("Something else is answering on port \(baseURL.port ?? 8765), where Wemmick's server runs. Quit it and try again.")
                }
                return
            }
            if !p.isRunning { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw ServerError("The server did not start. See \(logFile.path).")
    }

    // the library folder of the app under an old name becomes wemmick's the first time wemmick
    // opens. the old app runs from that folder and its server answers on the same port, so it's
    // asked to quit first, and nothing moves while it's still open. it's a rename, so nothing
    // is copied
    private func adoptOldLibrary() async throws {
        // only the installed app takes it over, never a copy run from the project folder
        let files = FileManager.default
        let home = files.homeDirectoryForCurrentUser
        guard Bundle.main.resourceURL.map({ files.fileExists(atPath: $0.appending(path: "server/app.py").path) }) == true,
              !files.fileExists(atPath: Self.appSupport.path),
              let old = Self.oldNames.first(where: { files.fileExists(atPath: home.appending(path: "Library/Application Support/\($0)").path) })
        else { return }
        let running = {
            Self.oldNames.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: "io.github.jonathangarro.\($0.lowercased())") }
        }
        running().forEach { $0.terminate() }
        // quitting waits on the old app's own question when work is running, then its server stops
        for _ in 0..<150 {
            if running().isEmpty, !(await isUp()) { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        guard running().isEmpty, !(await isUp()) else {
            throw ServerError("Quit \(old), then open Wemmick again. Wemmick takes over \(old)'s meetings and settings once it's closed.")
        }
        try files.moveItem(at: home.appending(path: "Library/Application Support/\(old)"), to: Self.appSupport)
        let oldLog = home.appending(path: "Library/Logs/\(old).log")
        if !files.fileExists(atPath: logFile.path) { try? files.moveItem(at: oldLog, to: logFile) }
    }

    // python and the server's packages, installed by the uv inside the app from the app's
    // uv.lock into application support. a marker keeps the lock it was installed from, so it's
    // only done the first time and when an update changes the packages. under swift run the
    // project folder's .venv is used as it is
    private func installPython(status: @escaping @Sendable (String) -> Void) async throws {
        guard let uv = Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "uv"),
              FileManager.default.isExecutableFile(atPath: uv.path),
              let lock = try? Data(contentsOf: serverDir.appending(path: "uv.lock")) else { return }
        let envDir = Self.appSupport.appending(path: "env")
        let marker = envDir.appending(path: ".wemmick-lock")
        // "compiled" is for installs from before the packages were compiled as they went in,
        // which are synced once more to compile them
        let wanted = SHA256.hash(data: lock).map { String(format: "%02x", $0) }.joined() + " compiled"
        if FileManager.default.isExecutableFile(atPath: python.path),
           (try? String(contentsOf: marker, encoding: .utf8)) == wanted {
            return
        }
        status("Installing Wemmick's Python packages")
        try FileManager.default.createDirectory(at: Self.appSupport, withIntermediateDirectories: true)
        // python and the packages come to about 1.5 GB, with as much again downloading
        let fresh = !FileManager.default.isExecutableFile(atPath: python.path)
        if fresh, let free = Self.freeSpace(), free < 3_000_000_000 {
            throw ServerError(Self.diskFull(free))
        }
        let cache = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/Wemmick/uv")

        let p = Process()
        p.executableURL = uv
        p.arguments = ["sync", "--frozen", "--no-install-project", "--project", serverDir.path]
        // uv's own files stay out of the signed app, and it runs from application support
        p.currentDirectoryURL = Self.appSupport
        var env = ProcessInfo.processInfo.environment
        env["UV_PROJECT_ENVIRONMENT"] = envDir.path
        // its own python, never homebrew's or the system's
        env["UV_PYTHON_PREFERENCE"] = "only-managed"
        // downloads kept with the app's other caches, and the packages compiled as they're
        // installed, since the server writes no compiled files of its own
        env["UV_CACHE_DIR"] = cache.path
        env["UV_COMPILE_BYTECODE"] = "1"
        env["NO_COLOR"] = "1"
        p.environment = env
        let output = Pipe()
        p.standardOutput = output
        p.standardError = output
        let lines = LineBuffer()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty {
                lines.append(line)
                status(line)
            }
        }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            p.terminationHandler = { _ in done.resume() }
            do { try p.run() } catch { done.resume(throwing: error) }
        }
        output.fileHandleForReading.readabilityHandler = nil
        guard p.terminationStatus == 0 else {
            let output = lines.last(4)
            if output.localizedCaseInsensitiveContains("no space left") || (Self.freeSpace() ?? .max) < 500_000_000 {
                throw ServerError(Self.diskFull(Self.freeSpace()) + "\n\n\(output)")
            }
            throw ServerError("Couldn't install Wemmick's Python packages. Check the internet connection and try again.\n\n\(output)")
        }
        try wanted.write(to: marker, atomically: true, encoding: .utf8)
        // the downloads that went into the environment aren't needed again until an update
        // changes them, so only what's still in use stays
        let prune = Process()
        prune.executableURL = uv
        prune.arguments = ["cache", "prune"]
        prune.environment = env
        prune.standardOutput = FileHandle.nullDevice
        prune.standardError = FileHandle.nullDevice
        try? prune.run()
        // compiled files from before, which the server no longer reads
        try? FileManager.default.removeItem(at: FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/Wemmick/pycache"))
    }

    // the space free for the library, or nil when it can't be told
    private static func freeSpace() -> Int64? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }

    private static func diskFull(_ free: Int64?) -> String {
        let left = free.map { " Only \(Int64($0).formatted(.byteCount(style: .file))) is free." } ?? ""
        return "There isn't enough room on the disk to install Wemmick's Python packages, which need about 3 GB.\(left) Free up some space and try again."
    }

    // only stops a server this app started. it's asked to stop, and killed if it hasn't within
    // a few seconds, so quitting never hangs on it
    func stop() {
        guard let p = process, p.isRunning else { return }
        stopping = true
        p.terminate()
        let deadline = Date().addingTimeInterval(3)
        while p.isRunning, Date() < deadline { usleep(50_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }
}

// the last lines a process wrote, from the thread its output arrives on
final class LineBuffer: @unchecked Sendable {
    private var lines: [String] = []
    private let lock = NSLock()

    func append(_ line: String) {
        lock.lock()
        lines = Array((lines + [line]).suffix(20))
        lock.unlock()
    }

    func last(_ n: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        return lines.suffix(n).joined(separator: "\n")
    }
}

struct ServerError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
