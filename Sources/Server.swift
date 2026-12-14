import AppKit
import Darwin

struct LoadedModel {
    let name: String
    let bytes: Int64
}

extension Ollama {
    private func get(_ path: String, timeout: TimeInterval) async -> [String: Any]? {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.timeoutInterval = timeout
        guard let result = try? await URLSession.shared.data(for: req),
              (result.1 as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: result.0) as? [String: Any]
    }

    private func getSync(_ path: String, timeout: TimeInterval) -> [String: Any]? {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.timeoutInterval = timeout
        let sem = DispatchSemaphore(value: 0)
        var out: [String: Any]?
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let data, (resp as? HTTPURLResponse)?.statusCode == 200 {
                out = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 0.5)
        return out
    }

    private static func parseLoaded(_ obj: [String: Any]?) -> [LoadedModel] {
        ((obj?["models"] as? [[String: Any]]) ?? []).compactMap { m in
            guard let name = m["name"] as? String else { return nil }
            return LoadedModel(name: name, bytes: (m["size"] as? NSNumber)?.int64Value ?? 0)
        }
    }

    func version(timeout: TimeInterval = 1.0) async -> String? {
        guard let obj = await get("api/version", timeout: timeout) else { return nil }
        return obj["version"] as? String ?? "?"
    }

    /// Version and in-memory models, synchronously, for building the menu.
    func statusSync() -> (version: String?, loaded: [LoadedModel]) {
        guard let v = getSync("api/version", timeout: 0.8) else { return (nil, []) }
        return (v["version"] as? String ?? "?", Self.parseLoaded(getSync("api/ps", timeout: 0.8)))
    }

    /// Frees the model's memory right away instead of waiting for keep_alive to expire.
    func unload(model: String) {
        var req = URLRequest(url: base.appendingPathComponent("api/generate"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "keep_alive": 0])
        URLSession.shared.dataTask(with: req).resume()
    }
}

/// Owns an `ollama serve` child process, and can also stop one started elsewhere (a terminal).
@MainActor
final class OllamaServer {
    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Polish-ollama.log")

    var baseURL: String
    var onChange: (() -> Void)?
    private(set) var process: Process?
    private(set) var version: String?
    private var timer: Timer?

    init(baseURL: String) { self.baseURL = baseURL }

    var isRunning: Bool { version != nil }
    var ownsServer: Bool { process?.isRunning == true }
    private var port: Int { URL(string: baseURL)?.port ?? 11434 }

    static func findBinary() -> String? {
        ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama", "/Applications/Ollama.app/Contents/Resources/ollama"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func startMonitoring() {
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        Task { await refresh() }
    }

    func refresh() async {
        let v = await Ollama(baseURL).version()
        let changed = (v == nil) != (version == nil)
        version = v
        if changed { onChange?() }
    }

    /// Starts the server unless something already answers. Returns an error message on failure.
    func start() async -> String? {
        if await Ollama(baseURL).version(timeout: 0.5) != nil { await refresh(); return nil }
        if process?.isRunning == true {
            return await waitReady() ? nil : "Ollama is starting but not answering yet. See the Ollama log."
        }
        guard let bin = Self.findBinary() else {
            return "Couldn't find the ollama binary. Install it with: brew install ollama"
        }
        FileManager.default.createFile(atPath: Self.logURL.path, contents: nil)
        let log = try? FileHandle(forWritingTo: Self.logURL)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["serve"]
        var env = ProcessInfo.processInfo.environment
        if let u = URL(string: baseURL), let host = u.host, let port = u.port {
            env["OLLAMA_HOST"] = "\(host):\(port)"
        }
        p.environment = env
        p.standardOutput = log
        p.standardError = log
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            Task { @MainActor in
                Log.write("ollama serve exited status=\(status)")
                if self?.process === proc { self?.process = nil }
                await self?.refresh()
            }
        }
        do {
            try p.run()
        } catch {
            return "Couldn't start Ollama: \(error.localizedDescription)"
        }
        process = p
        Log.write("started ollama serve pid=\(p.processIdentifier) bin=\(bin)")
        return await waitReady() ? nil : "Ollama started but did not answer. See the Ollama log."
    }

    private func waitReady(timeout: TimeInterval = 15) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await Ollama(baseURL).version(timeout: 0.5) != nil { await refresh(); return true }
            if let p = process, !p.isRunning { return false }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return false
    }

    /// Stops whichever ollama listens on the port: Polish's own child or an external one.
    func stop() async {
        if let p = process, p.isRunning {
            Log.write("stopping ollama serve pid=\(p.processIdentifier) (started by Polish)")
            p.terminate()
            await waitExit(p.processIdentifier, isRunning: { p.isRunning })
        } else if let pid = Self.listenerPID(port: port), Self.isOllama(pid) {
            Log.write("stopping ollama pid=\(pid) (started outside Polish)")
            kill(pid, SIGTERM)
            await waitExit(pid, isRunning: { kill(pid, 0) == 0 })
        }
        process = nil
        await refresh()
    }

    private func waitExit(_ pid: pid_t, isRunning: () -> Bool) async {
        for _ in 0..<50 {
            if !isRunning() { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        Log.write("ollama pid=\(pid) ignored SIGTERM, sending SIGKILL")
        kill(pid, SIGKILL)
    }

    /// Synchronous stop used on quit. Only touches a server Polish started itself.
    func stopOwnedNow() {
        guard let p = process, p.isRunning else { return }
        Log.write("quit: stopping ollama serve pid=\(p.processIdentifier)")
        p.terminate()
        for _ in 0..<30 {
            if !p.isRunning { return }
            usleep(100_000)
        }
        kill(p.processIdentifier, SIGKILL)
    }

    private static func run(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func listenerPID(port: Int) -> pid_t? {
        let out = run("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"])
        return out.split(separator: "\n").first.flatMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
    }

    private static func isOllama(_ pid: pid_t) -> Bool {
        run("/bin/ps", ["-p", "\(pid)", "-o", "comm="]).lowercased().contains("ollama")
    }
}
