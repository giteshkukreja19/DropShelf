import Foundation

// Integration of the separately BSD-licensed MediaRemote adapter supplied with DynamicNotch.
// No private framework is loaded inside DropShelf itself. The adapter is optional at runtime.
@MainActor final class IslandSystemMedia {
    private var process: Process?
    private var output: Pipe?
    private var generation = UUID()
    private var buffer = IslandLineBuffer()
    private var commandTask: Task<Void, Never>?
    private(set) var running = false
    var onMedia: ((IslandMediaSnapshot?) -> Void)?
    var onStatus: ((String) -> Void)?
    private static func arguments(_ commands: [String]) -> [String]? {
        guard let resources = Bundle.main.resourceURL, let frameworks = Bundle.main.privateFrameworksURL else { return nil }
        let script = resources.appendingPathComponent("MediaRemoteAdapter/mediaremote-adapter.pl")
        let framework = frameworks.appendingPathComponent("MediaRemoteAdapter.framework")
        guard FileManager.default.fileExists(atPath: script.path), FileManager.default.fileExists(atPath: framework.appendingPathComponent("MediaRemoteAdapter").path) else { return nil }
        return [script.path, framework.path] + commands
    }
    func start() {
        guard !running else { return }
        guard let args = Self.arguments(["stream", "--no-diff", "--debounce=100", "--micros"]) else { onStatus?("System media adapter missing. Rebuild DropShelf."); return }
        generation = UUID(); let token = generation
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl"); p.arguments = args
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        process = p; output = pipe; buffer = IslandLineBuffer()
        // Decode and frame chunks in order on main queue. Only event-driven updates, no browser polling.
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                for line in self.buffer.append(data) {
                    if case .snapshot(let value) = IslandMediaSnapshot.decode(line) { self.onMedia?(value) }
                }
            }
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.stop(); self.onStatus?("System media service ended. Retry in Dynamic Island settings. Local media remains available.")
            }
        }
        do { try p.run(); running = true; onStatus?("System media service running; waiting for Now Playing events.") }
        catch { stop(); onStatus?("System media could not start: \(error.localizedDescription)") }
    }
    func stop() {
        generation = UUID(); running = false
        output?.fileHandleForReading.readabilityHandler = nil
        // Closing the read end also stops writers that would otherwise linger.
        try? output?.fileHandleForReading.close()
        process?.terminationHandler = nil
        if let process, process.isRunning { process.terminate() }
        process = nil; output = nil; buffer = IslandLineBuffer()
        commandTask?.cancel(); commandTask = nil
        onMedia?(nil)
    }
    func send(_ command: [String]) {
        guard running, commandTask == nil, let args = Self.arguments(command) else { return }
        let token = generation
        commandTask = Task { [weak self] in
            let ok = await Task.detached(priority: .userInitiated) { Self.runCommand(args) }.value
            guard let self, self.generation == token else { return }
            self.commandTask = nil
            if !ok { self.onStatus?("Media command was not accepted by the system adapter.") }
        }
    }
    nonisolated private static func runCommand(_ args: [String]) -> Bool {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/perl"); p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        let deadline = Date().addingTimeInterval(4)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { p.terminate(); return false }
        return p.terminationStatus == 0
    }
}
