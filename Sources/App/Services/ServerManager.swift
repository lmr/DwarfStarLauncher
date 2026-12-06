import Foundation
import SwiftUI
import Network
import HuggingFaceDownloader

/// Buffers arbitrary pipe chunks until complete UTF-8-safe log lines are
/// available. It is intentionally small and synchronous so each pipe can own
/// one instance on the server pipe queue.
final class ServerLogLineAccumulator {
    private var buffer = Data()

    func append(_ data: Data) -> [String] {
        buffer.append(data)
        return drainCompleteLines()
    }

    func finish() -> [String] {
        guard !buffer.isEmpty else { return [] }
        let line = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll(keepingCapacity: false)
        return line.isEmpty ? [] : [line.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))]
    }

    private func drainCompleteLines() -> [String] {
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            var lineData = Data(buffer[..<newline])
            if lineData.last == 0x0D {
                lineData.removeLast()
            }
            lines.append(String(decoding: lineData, as: UTF8.self))
            buffer.removeSubrange(...newline)
        }
        return lines
    }
}

@Observable
final class ServerManager {
    var status: ServerStatus = .stopped
    var config: ServerConfig = ServerConfig()
    private(set) var logLines: [LogLine] = []
    let statusMonitor: StatusMonitor
    let configStore: ConfigStore
    private let serverBinaryResolver: ((ServerConfig) -> URL?)?

    /// AppDelegate connects this to the shared inline error banner.
    var onError: ((String) -> Void)?

    private var process: Process?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var stopTimeoutTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    private var readinessProbeTimer: Timer?
    private var readinessConnection: NWConnection?
    private var isStopping = false
    private let pipeQueue = DispatchQueue(label: "com.dwarfstarlauncher.server-pipes")


    /// Maximum number of log lines retained in memory. Prevents an unbounded
    /// `logLines` array from leaking memory on long-running servers.
    private static let logLineLimit = 10_000

    init(
        statusMonitor: StatusMonitor,
        configStore: ConfigStore = ConfigStore(),
        serverBinaryResolver: ((ServerConfig) -> URL?)? = nil
    ) {
        self.statusMonitor = statusMonitor
        self.configStore = configStore
        self.serverBinaryResolver = serverBinaryResolver
        loadConfig()
    }

    /// Appends a log line and trims the oldest entries once the cap is exceeded.
    /// Internal (not private) so tests can exercise the cap without spawning a process.
    func appendLogLine(_ line: LogLine) {
        logLines.append(line)
        if logLines.count > Self.logLineLimit {
            logLines.removeFirst(logLines.count - Self.logLineLimit)
        }
    }

    func loadConfig() {
        if let decoded = configStore.load(ServerConfig.self) {
            config = decoded
        }
    }

    /// Persists the current model-path selections with a field merge, leaving
    /// every other key in the file untouched. Used when paths change outside
    /// Settings (e.g. a finished download auto-wires the model): a full
    /// `save(config)` here could clobber fields owned by other writers
    /// (hfToken, importPath) that are newer on disk than this in-memory copy.
    func persistModelPaths() {
        let config = self.config
        do {
            try configStore.updateJSONObject { object in
                object["modelPath"] = config.modelPath
                object["mtpModelPath"] = config.mtpModelPath
                if let visionEncoderPath = config.visionEncoderPath {
                    object["visionEncoderPath"] = visionEncoderPath
                } else {
                    object.removeValue(forKey: "visionEncoderPath")
                }
            }
        } catch {
            onError?("Failed to save model selection: \(error.localizedDescription)")
        }
    }

    /// Persists the fields owned by Settings without replacing fields owned by
    /// other services (for example, ProjectImportManager's importPath) or
    /// unknown keys written by a newer app version.
    func persistSettings(_ settings: ServerConfig) throws {
        try configStore.updateJSONObject { object in
            object["modelPath"] = settings.modelPath
            if let visionEncoderPath = settings.visionEncoderPath {
                object["visionEncoderPath"] = visionEncoderPath
            } else {
                object.removeValue(forKey: "visionEncoderPath")
            }
            object["enableVision"] = settings.enableVision
            if let hfToken = settings.hfToken {
                object["hfToken"] = hfToken
            } else {
                object.removeValue(forKey: "hfToken")
            }
            object["mtpModelPath"] = settings.mtpModelPath
            object["enableMtp"] = settings.enableMtp
            object["useEmbeddedMtp"] = settings.useEmbeddedMtp
            object["contextSize"] = settings.contextSize
            object["power"] = settings.power
            object["host"] = settings.host
            object["port"] = settings.port
            object["kvSpace"] = settings.kvSpace
            object["ssdStreaming"] = settings.ssdStreaming
            if let kvDiskPath = settings.kvDiskPath {
                object["kvDiskPath"] = kvDiskPath
            } else {
                object.removeValue(forKey: "kvDiskPath")
            }
        }
        config = settings
    }

    func spawn(config: ServerConfig) {
        guard process == nil else { return }
        restartTask?.cancel()
        restartTask = nil

        guard let executableURL = resolveServerBinary(for: config) else {
            let message = "Could not find ds4-server. Import a DS4 build, place an executable at \(PathResolver.serverBinary.path), or set a custom binary path/on PATH."
            reportLaunchError(message)
            return
        }

        var launchConfig = config
        let modelPath = (launchConfig.modelPath.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
            .expandingTildeInPath
        guard !modelPath.isEmpty, FileManager.default.isReadableFile(atPath: modelPath) else {
            reportLaunchError("No model selected or model file is unreadable at \(modelPath.isEmpty ? "(empty path)" : modelPath).")
            return
        }
        launchConfig.modelPath = modelPath

        if launchConfig.ssdStreaming {
            let kvPath = launchConfig.kvDiskPath.map { rawPath in
                let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
                return (trimmed as NSString).expandingTildeInPath
            }
            launchConfig.kvDiskPath = kvPath?.isEmpty == false ? kvPath : nil
        }

        if launchConfig.enableMtp && !launchConfig.useEmbeddedMtp {
            let mtpPath = (launchConfig.mtpModelPath.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
                .expandingTildeInPath
            if !FileManager.default.isReadableFile(atPath: mtpPath) {
                let warning = "Warning: MTP model not found at \(mtpPath); starting without MTP."
                appendLogLine(LogLine(timestamp: Date(), text: warning, level: .warning))
                launchConfig.enableMtp = false
            } else {
                launchConfig.mtpModelPath = mtpPath
            }
        }

        if launchConfig.enableVision {
            guard let rawVisionPath = launchConfig.visionEncoderPath else {
                reportLaunchError(
                    "Vision is enabled but no vision encoder is selected. " +
                    "Choose a valid DeepSeek/GLM vision encoder GGUF in Settings."
                )
                return
            }
            let trimmedVisionPath = rawVisionPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedVisionPath.isEmpty else {
                reportLaunchError(
                    "Vision is enabled but no vision encoder is selected. " +
                    "Choose a valid DeepSeek/GLM vision encoder GGUF in Settings."
                )
                return
            }

            let visionPath = (trimmedVisionPath as NSString).expandingTildeInPath
            guard FileManager.default.isReadableFile(atPath: visionPath) else {
                reportLaunchError(
                    "Vision encoder not found or unreadable at \(visionPath). " +
                    "Choose a valid DeepSeek/GLM vision encoder GGUF in Settings."
                )
                return
            }
            // NSOpenPanel stores absolute paths, but normalize manually
            // entered `~` paths before handing them to Process.
            launchConfig.visionEncoderPath = visionPath
        } else {
            // Keep a disabled path in the persisted config so re-enabling the
            // feature does not require selecting the encoder again.
            launchConfig.visionEncoderPath = nil
        }

        self.config = launchConfig
        statusMonitor.reset()
        statusMonitor.maxContext = launchConfig.contextSize
        statusMonitor.startTimer()
        status = .starting
        isStopping = false

        let proc = Process()
        proc.executableURL = executableURL
        let procArgs = launchConfig.buildArguments()
        proc.arguments = procArgs
        proc.currentDirectoryURL = PathResolver.dataRoot
        let processCmdLine = "\(executableURL.lastPathComponent) \(procArgs.joined(separator: " "))"
        appendLogLine(LogLine(timestamp: Date(), text: processCmdLine, level: .info))

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        stdoutHandle = stdoutPipe.fileHandleForReading
        stderrHandle = stderrPipe.fileHandleForReading

        installReadabilityHandler(on: stdoutHandle)
        installReadabilityHandler(on: stderrHandle)

        proc.terminationHandler = { [weak self] terminatedProcess in
            DispatchQueue.main.async {
                self?.handleTermination(of: terminatedProcess)
            }
        }

        do {
            try proc.run()
            process = proc
            startReadinessProbe(for: launchConfig)
        } catch {
            clearProcessIO()
            statusMonitor.stopTimer()
            process = nil
            reportLaunchError("Failed to launch ds4-server: \(error.localizedDescription)")
        }
    }

    func stop() {
        stop(cancelRestart: true)
    }

    private func stop(cancelRestart: Bool) {
        guard let proc = process else {
            if cancelRestart {
                restartTask?.cancel()
                restartTask = nil
            }
            statusMonitor.stopTimer()
            stopReadinessProbe()
            return
        }

        if cancelRestart {
            restartTask?.cancel()
            restartTask = nil
        }
        stopTimeoutTask?.cancel()
        stopTimeoutTask = nil
        isStopping = true
        statusMonitor.stopTimer()
        stopReadinessProbe()
        proc.terminate()

        let pid = proc.processIdentifier
        let processForTimeout = proc
        stopTimeoutTask = Task { @MainActor [weak self, processForTimeout] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            guard let self, self.process === processForTimeout, processForTimeout.isRunning else { return }
            kill(pid, SIGKILL)
        }
    }

    /// Used during application termination. The wait is deliberately confined
    /// to this synchronous shutdown path; normal Stop never blocks the UI.
    func stopSynchronously() {
        stopTimeoutTask?.cancel()
        stopTimeoutTask = nil
        restartTask?.cancel()
        restartTask = nil
        statusMonitor.stopTimer()
        stopReadinessProbe()

        guard let proc = process else {
            clearProcessIO()
            return
        }

        isStopping = true
        proc.terminate()
        let deadline = DispatchTime.now() + .seconds(5)
        while proc.isRunning && DispatchTime.now() < deadline {
            usleep(50_000)
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
        clearProcessIO()
        process = nil
        isStopping = false
    }

    func restart() {
        let currentConfig = config
        restartTask?.cancel()
        restartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Keep the task reference so a user Stop can cancel a pending
            // restart, while avoiding self-cancellation here.
            self.stop(cancelRestart: false)
            // Poll only the main-actor-owned process reference. This handles a
            // slow graceful shutdown without racing a new spawn against it.
            defer { self.restartTask = nil }
            for _ in 0..<160 {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                if self.process == nil {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled else { return }
                    self.spawn(config: currentConfig)
                    return
                }
            }
            self.reportLaunchError("Restart timed out while waiting for ds4-server to exit.")
        }
    }

    func clearLogs() {
        logLines.removeAll()
    }

    // MARK: - Process setup and output

    private func resolveServerBinary(for config: ServerConfig) -> URL? {
        if let serverBinaryResolver {
            return serverBinaryResolver(config)
        }
        let fm = FileManager.default
        if let customPath = config.serverBinaryPath, !customPath.isEmpty {
            let customURL = URL(fileURLWithPath: (customPath as NSString).expandingTildeInPath)
            if fm.isExecutableFile(atPath: customURL.path) { return customURL }
        }

        if fm.isExecutableFile(atPath: PathResolver.serverBinary.path) {
            return PathResolver.serverBinary
        }

        let pathEntries = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        for entry in pathEntries {
            let candidate = URL(fileURLWithPath: entry).appendingPathComponent("ds4-server")
            if fm.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private func installReadabilityHandler(on handle: FileHandle?) {
        let accumulator = ServerLogLineAccumulator()
        handle?.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                self?.pipeQueue.async {
                    let lines = accumulator.finish()
                    guard !lines.isEmpty else { return }
                    DispatchQueue.main.async {
                        for line in lines {
                            self?.processLogLine(line)
                        }
                    }
                }
                return
            }

            self?.pipeQueue.async {
                let lines = accumulator.append(data)
                guard !lines.isEmpty else { return }
                DispatchQueue.main.async {
                    for line in lines {
                        self?.processLogLine(line)
                    }
                }
            }
        }
    }

    private func processLogLine(_ line: String) {
        appendLogLine(LogLine(timestamp: Date(), text: line, level: classify(line)))
        statusMonitor.parse(line)

        if process != nil && line.localizedCaseInsensitiveContains("listening on http") {
            status = .running
            stopReadinessProbe()
        }
        if line.localizedCaseInsensitiveContains("shutdown requested") {
            status = .stopped
        }
    }

    private func handleTermination(of terminatedProcess: Process) {
        guard process === terminatedProcess || process == nil else { return }
        stopTimeoutTask?.cancel()
        stopTimeoutTask = nil
        stopReadinessProbe()
        statusMonitor.stopTimer()
        clearProcessIO()
        process = nil

        if isStopping || terminatedProcess.terminationStatus == 0 {
            status = .stopped
        } else {
            status = .error(exitCode: terminatedProcess.terminationStatus)
        }
        isStopping = false
    }

    private func clearProcessIO() {
        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil
        try? stdoutHandle?.close()
        try? stderrHandle?.close()
        stdoutHandle = nil
        stderrHandle = nil
    }

    private func reportLaunchError(_ message: String) {
        status = .error(exitCode: 127)
        appendLogLine(LogLine(timestamp: Date(), text: message, level: .error))
        onError?(message)
    }

    // MARK: - Readiness probe

    private func startReadinessProbe(for config: ServerConfig) {
        stopReadinessProbe()
        let host = config.host == "0.0.0.0" || config.host == "::" ? "127.0.0.1" : config.host
        guard !config.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (1...65535).contains(config.port),
              let port = NWEndpoint.Port(rawValue: UInt16(config.port)) else { return }

        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.status == .starting, self.process != nil else { return }
            guard self.readinessConnection == nil else { return }

            let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
            self.readinessConnection = connection
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self else { return }
                if state == .ready {
                    DispatchQueue.main.async {
                        guard self.process != nil else { return }
                        self.status = .running
                        self.stopReadinessProbe()
                    }
                } else if case .failed = state {
                    connection?.cancel()
                    DispatchQueue.main.async {
                        if self.readinessConnection === connection {
                            self.readinessConnection = nil
                        }
                    }
                } else if case .waiting = state {
                    connection?.cancel()
                    DispatchQueue.main.async {
                        if self.readinessConnection === connection {
                            self.readinessConnection = nil
                        }
                    }
                } else if state == .cancelled {
                    DispatchQueue.main.async {
                        if self.readinessConnection === connection {
                            self.readinessConnection = nil
                        }
                    }
                }
            }
            connection.start(queue: .main)
        }
        readinessProbeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopReadinessProbe() {
        readinessProbeTimer?.invalidate()
        readinessProbeTimer = nil
        readinessConnection?.cancel()
        readinessConnection = nil
    }

    // MARK: - Log classification

    func classify(_ text: String) -> LogLine.LogLevel {
        if text.localizedCaseInsensitiveContains("t/s") { return .timing }
        if text.localizedCaseInsensitiveContains("gen=") { return .generation }
        if text.localizedCaseInsensitiveContains("prefill") { return .prefill }
        if text.localizedCaseInsensitiveContains("kv cache") { return .kvcache }
        if text.localizedCaseInsensitiveContains("tool calls") { return .tool }
        if text.localizedCaseInsensitiveContains("warning") { return .warning }
        if text.localizedCaseInsensitiveContains("failed") || text.localizedCaseInsensitiveContains("error") {
            return .error
        }
        return .info
    }
}
