import XCTest
import Foundation
@testable import App

final class StatusMonitorTests: XCTestCase {

    override func tearDown() {
        appCleanupTempDirectories()
        super.tearDown()
    }

    private func makeMetricsStore() -> LifetimeMetricsStore {
        let directory = appMakeTempDirectory()
        return LifetimeMetricsStore(fileURL: directory.appendingPathComponent("lifetime_metrics.json"))
    }

    func testParsesPrefillThroughput() {
        let monitor = StatusMonitor()
        monitor.parse("prefill chunk=12.34 t/s avg=56.78 t/s")
        XCTAssertEqual(monitor.prefillTokensPerSecond, 56.78)
        XCTAssertEqual(monitor.generationTokensPerSecond, 0)
    }

    func testParsesGenerationThroughput() {
        let monitor = StatusMonitor()
        monitor.parse("decoding chunk=1.23 t/s avg=45.67 t/s")
        XCTAssertEqual(monitor.generationTokensPerSecond, 45.67)
        XCTAssertEqual(monitor.prefillTokensPerSecond, 0)
    }

    func testRecordsCompletedPrefillTokensAndPersistsThem() {
        let store = makeMetricsStore()
        let monitor = StatusMonitor(lifetimeMetricsStore: store)

        monitor.parse("chat ctx=0..100:100 prompt start")
        monitor.parse("chat ctx=0..100:100 prefill chunk 0/100 (0.0%) chunk=0.00 t/s avg=0.00 t/s 0.000s")
        monitor.parse("chat ctx=0..100:100 prefill chunk 100/100 (100.0%) chunk=50.00 t/s avg=50.00 t/s 2.000s")
        monitor.flushLifetimeMetrics()

        XCTAssertEqual(monitor.lifetimeMetrics.prefilledTokenCount, 100)
        XCTAssertEqual(monitor.lifetimeMetrics.averagePrefillTokensPerSecond ?? 0, 50, accuracy: 0.001)
        XCTAssertEqual(store.load(), monitor.lifetimeMetrics)
    }

    func testRecordsCumulativeGenerationTokensOnlyOnce() {
        let monitor = StatusMonitor(lifetimeMetricsStore: makeMetricsStore())

        monitor.parse("chat ctx=0..100:100 prompt start")
        monitor.parse("chat ctx=100..110:10 gen=10 decoding chunk=10.00 t/s avg=10.00 t/s 1.000s")
        monitor.parse("chat ctx=100..130:30 gen=30 decoding chunk=20.00 t/s avg=15.00 t/s 2.000s")
        monitor.parse("chat ctx=100..130:30 gen=30 decoding chunk=20.00 t/s avg=15.00 t/s 2.000s")

        XCTAssertEqual(monitor.lifetimeMetrics.generatedTokenCount, 30)
        XCTAssertEqual(monitor.lifetimeMetrics.averageGenerationTokensPerSecond ?? 0, 15, accuracy: 0.001)
    }

    func testGenerationWithoutElapsedUsesPositiveSpeedDuration() {
        let monitor = StatusMonitor(lifetimeMetricsStore: makeMetricsStore())

        monitor.parse("gen=5 decoding chunk=10.00 t/s avg=10.00 t/s")

        XCTAssertEqual(monitor.lifetimeMetrics.generatedTokenCount, 5)
        XCTAssertEqual(monitor.lifetimeMetrics.timedGeneratedTokenCount, 5)
        XCTAssertEqual(monitor.lifetimeMetrics.generationDurationSeconds, 0.5, accuracy: 0.001)
        XCTAssertEqual(monitor.lifetimeMetrics.averageGenerationTokensPerSecond ?? 0, 10, accuracy: 0.001)
    }

    func testZeroGenerationSpeedDoesNotCreateInfiniteDurationOrBreakPersistence() throws {
        let store = makeMetricsStore()
        let monitor = StatusMonitor(lifetimeMetricsStore: store)

        monitor.parse("gen=5 decoding chunk=0.00 t/s avg=0.00 t/s")
        monitor.flushLifetimeMetrics()

        XCTAssertEqual(monitor.lifetimeMetrics.generatedTokenCount, 5)
        XCTAssertEqual(monitor.lifetimeMetrics.timedGeneratedTokenCount, 0)
        XCTAssertEqual(monitor.lifetimeMetrics.generationDurationSeconds, 0)
        XCTAssertNil(monitor.lifetimeMetrics.averageGenerationTokensPerSecond)
        XCTAssertNoThrow(try JSONEncoder().encode(monitor.lifetimeMetrics))
        XCTAssertEqual(store.load(), monitor.lifetimeMetrics)
    }

    func testLifetimeMetricsLoadAcrossMonitorInstances() {
        let store = makeMetricsStore()
        let firstMonitor = StatusMonitor(lifetimeMetricsStore: store)
        firstMonitor.parse("chat ctx=0..50:50 prompt start")
        firstMonitor.parse("chat ctx=0..50:50 prefill chunk 50/50 (100.0%) chunk=25.00 t/s avg=25.00 t/s 2.000s")
        firstMonitor.flushLifetimeMetrics()

        let secondMonitor = StatusMonitor(lifetimeMetricsStore: store)

        XCTAssertEqual(secondMonitor.lifetimeMetrics.prefilledTokenCount, 50)
        XCTAssertEqual(secondMonitor.lifetimeMetrics.averagePrefillTokensPerSecond ?? 0, 25, accuracy: 0.001)
    }

    func testAverageSpeedIsWeightedByTokenProcessingTime() {
        let monitor = StatusMonitor(lifetimeMetricsStore: makeMetricsStore())

        monitor.parse("chat ctx=0..100:100 prompt start")
        monitor.parse("chat ctx=0..100:100 prefill chunk 100/100 (100.0%) chunk=50.00 t/s avg=50.00 t/s 2.000s")
        monitor.parse("chat ctx=100..200:100 prompt start")
        monitor.parse("chat ctx=100..200:100 prefill chunk 200/200 (100.0%) chunk=100.00 t/s avg=100.00 t/s 1.000s")

        XCTAssertEqual(monitor.lifetimeMetrics.prefilledTokenCount, 200)
        XCTAssertEqual(monitor.lifetimeMetrics.averagePrefillTokensPerSecond ?? 0, 200.0 / 3.0, accuracy: 0.001)
    }

    func testUntimedTokensDoNotAffectLifetimeAverages() {
        var metrics = LifetimeMetrics()

        metrics.addGeneration(tokens: 10, duration: nil)
        metrics.addGeneration(tokens: 20, duration: 2)

        XCTAssertEqual(metrics.generatedTokenCount, 30)
        XCTAssertEqual(metrics.timedGeneratedTokenCount, 20)
        XCTAssertEqual(metrics.generationDurationSeconds, 2)
        XCTAssertEqual(metrics.averageGenerationTokensPerSecond ?? 0, 10, accuracy: 0.001)
    }

    func testLifetimeMetricsDecodeRejectsNegativeAndNonFiniteValues() throws {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "infinity",
            negativeInfinity: "-infinity",
            nan: "nan"
        )
        let data = Data(#"{"prefilledTokenCount":-10,"generatedTokenCount":5,"timedGeneratedTokenCount":99,"prefillDurationSeconds":"infinity","generationDurationSeconds":"-infinity"}"#.utf8)

        let metrics = try decoder.decode(LifetimeMetrics.self, from: data)

        XCTAssertEqual(metrics.prefilledTokenCount, 0)
        XCTAssertEqual(metrics.generatedTokenCount, 5)
        XCTAssertEqual(metrics.timedGeneratedTokenCount, 0)
        XCTAssertEqual(metrics.prefillDurationSeconds, 0)
        XCTAssertEqual(metrics.generationDurationSeconds, 0)
        XCTAssertNil(metrics.averagePrefillTokensPerSecond)
        XCTAssertNil(metrics.averageGenerationTokensPerSecond)
    }

    func testResetClearsLiveMetricsButKeepsLifetimeMetrics() {
        let monitor = StatusMonitor(lifetimeMetricsStore: makeMetricsStore())
        monitor.parse("chat ctx=0..50:50 prompt start")
        monitor.parse("chat ctx=0..50:50 prefill chunk 50/50 (100.0%) chunk=25.00 t/s avg=25.00 t/s 2.000s")

        monitor.reset()

        XCTAssertTrue(monitor.history.isEmpty)
        XCTAssertEqual(monitor.lifetimeMetrics.prefilledTokenCount, 50)
    }

    func testParsesContextUsage() {
        let monitor = StatusMonitor()
        monitor.parse("ctx=0..2048:1024")
        // parse() sets contextUsed to the END value of the ctx range.
        XCTAssertEqual(monitor.contextUsed, 2048)
        XCTAssertEqual(monitor.contextTotal, 262144) // default maxContext
    }

    func testContextPercent() {
        let monitor = StatusMonitor()
        monitor.maxContext = 1000
        monitor.parse("ctx=0..250:250")
        XCTAssertEqual(monitor.contextPercent ?? -1, 25.0)
    }

    func testContextPercentNilWhenNoContext() {
        let monitor = StatusMonitor()
        XCTAssertNil(monitor.contextPercent)
    }

    func testHistoryCapsAt1000() {
        let monitor = StatusMonitor()
        for i in 1...2000 {
            monitor.parse("ctx=0..\(i):\(i)")
        }
        XCTAssertEqual(monitor.history.count, 1000)
    }

    func testHistoryDoesNotDuplicateIdenticalSnapshots() {
        let monitor = StatusMonitor()
        monitor.parse("ctx=0..100:50")
        monitor.parse("ctx=0..100:50")
        XCTAssertEqual(monitor.history.count, 1)
    }

    func testParsingFiftyThousandLinesKeepsAConstantSizeHistory() {
        let monitor = StatusMonitor()
        for i in 1...50_000 {
            monitor.parse("ctx=0..\(i):\(i)")
        }
        XCTAssertEqual(monitor.history.count, 1000)
        XCTAssertEqual(monitor.history.last?.contextUsed, 50_000)
    }

    func testResetClearsState() {
        let monitor = StatusMonitor()
        monitor.parse("decoding chunk=1.23 t/s avg=45.67 t/s")
        monitor.reset()
        XCTAssertEqual(monitor.generationTokensPerSecond, 0)
        XCTAssertNil(monitor.contextUsed)
        XCTAssertTrue(monitor.history.isEmpty)
    }
}

final class ServerManagerTests: XCTestCase {

    private let manager = ServerManager(statusMonitor: StatusMonitor())

    override func tearDown() {
        appCleanupTempDirectories()
        super.tearDown()
    }

    func testClassifyTiming() {
        XCTAssertEqual(manager.classify("generation tokens 12.3 t/s"), .timing)
    }

    func testClassifyGeneration() {
        XCTAssertEqual(manager.classify("gen=1.2"), .generation)
    }

    func testClassifyPrefill() {
        XCTAssertEqual(manager.classify("prefill phase"), .prefill)
    }

    func testClassifyKvCache() {
        XCTAssertEqual(manager.classify("kv cache full"), .kvcache)
    }

    func testClassifyTool() {
        XCTAssertEqual(manager.classify("tool calls: 2"), .tool)
    }

    func testClassifyWarning() {
        XCTAssertEqual(manager.classify("warning: low memory"), .warning)
    }

    func testClassifyError() {
        XCTAssertEqual(manager.classify("failed to load model"), .error)
        XCTAssertEqual(manager.classify("error: oom"), .error)
    }

    func testClassifyInfoFallback() {
        XCTAssertEqual(manager.classify("server listening on port 1234"), .info)
    }

    func testLogLinesAreCappedAtLimit() {
        let manager = ServerManager(statusMonitor: StatusMonitor())
        for i in 0..<12_000 {
            manager.appendLogLine(LogLine(timestamp: Date(), text: "line \(i)", level: .info))
        }
        XCTAssertEqual(manager.logLines.count, 10_000)
        XCTAssertEqual(manager.logLines.last?.text, "line 11999")
        // The oldest lines were trimmed away, keeping the most recent 10k.
        XCTAssertEqual(manager.logLines.first?.text, "line 2000")
    }

    func testPipeAccumulatorReassemblesSplitLinesAndUTF8() {
        let accumulator = ServerLogLineAccumulator()
        XCTAssertEqual(accumulator.append(Data("prefill chunk".utf8)), [])
        XCTAssertEqual(accumulator.append(Data("=1.0 t/s\nnext ".utf8)), ["prefill chunk=1.0 t/s"])

        let emoji = Array("🙂".utf8)
        XCTAssertEqual(accumulator.append(Data(emoji.prefix(2))), [])
        XCTAssertEqual(accumulator.append(Data(emoji.dropFirst(2)) + Data(" done\n".utf8)), ["next 🙂 done"])
    }

    func testPersistModelPathsMergesWithoutClobberingOtherKeys() throws {
        let configURL = appMakeTempDirectory().appendingPathComponent("config.json")
        let store = ConfigStore(fileURL: configURL)
        // Initial file, as written by a previous full Settings save.
        try store.updateJSONObject { object in
            object["modelPath"] = "/models/old.gguf"
            object["hfToken"] = "token-old"
            object["importPath"] = "/tmp/ds4"
            object["port"] = 9999
        }

        let manager = ServerManager(
            statusMonitor: StatusMonitor(),
            configStore: store
        )
        // Another owner (token store) writes a newer token to disk that this
        // in-memory copy never sees — the stale-copy hazard a blind full
        // save would turn into silent token loss.
        try store.updateJSONObject { object in
            object["hfToken"] = "token-new"
        }

        manager.config.modelPath = "/models/main.gguf"
        manager.config.mtpModelPath = "/models/mtp.gguf"
        manager.config.visionEncoderPath = "/models/mmproj.gguf"

        var reportedMessage: String?
        manager.onError = { reportedMessage = $0 }
        manager.persistModelPaths()

        XCTAssertNil(reportedMessage)
        let reloaded = store.load(ServerConfig.self)
        XCTAssertEqual(reloaded?.modelPath, "/models/main.gguf")
        XCTAssertEqual(reloaded?.mtpModelPath, "/models/mtp.gguf")
        XCTAssertEqual(reloaded?.visionEncoderPath, "/models/mmproj.gguf")
        // Other owners' fields survive the merge — especially the newer token.
        XCTAssertEqual(reloaded?.hfToken, "token-new")
        XCTAssertEqual(reloaded?.importPath, "/tmp/ds4")
        XCTAssertEqual(reloaded?.port, 9999)

        // Clearing the vision path removes its key without touching the rest.
        manager.config.visionEncoderPath = nil
        manager.persistModelPaths()

        XCTAssertNil(reportedMessage)
        let raw = try JSONSerialization.jsonObject(
            with: Data(contentsOf: configURL)
        ) as? [String: Any]
        XCTAssertNil(raw?["visionEncoderPath"])
        XCTAssertEqual(raw?["hfToken"] as? String, "token-new")
        XCTAssertEqual(store.load(ServerConfig.self)?.modelPath, "/models/main.gguf")
    }

    func testPersistSettingsPreservesImportPathAndUnknownKeys() throws {
        let configURL = appMakeTempDirectory().appendingPathComponent("config.json")
        let store = ConfigStore(fileURL: configURL)
        try store.updateJSONObject { object in
            object["importPath"] = "/tmp/imported-ds4"
            object["serverBinaryPath"] = "/tmp/ds4-server"
            object["futureSetting"] = "keep-me"
        }

        let manager = ServerManager(statusMonitor: StatusMonitor(), configStore: store)
        var settings = manager.config
        settings.port = 4321
        settings.hfToken = "token"
        try manager.persistSettings(settings)

        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as! [String: Any]
        XCTAssertEqual(raw["importPath"] as? String, "/tmp/imported-ds4")
        XCTAssertEqual(raw["serverBinaryPath"] as? String, "/tmp/ds4-server")
        XCTAssertEqual(raw["futureSetting"] as? String, "keep-me")
        XCTAssertEqual(raw["port"] as? Int, 4321)
    }

    func testMissingBinaryProducesActionableError() {        let configURL = appMakeTempDirectory().appendingPathComponent("config.json")
        let manager = ServerManager(
            statusMonitor: StatusMonitor(),
            configStore: ConfigStore(fileURL: configURL),
            serverBinaryResolver: { _ in nil }
        )
        var config = ServerConfig()
        config.serverBinaryPath = appMakeTempDirectory().appendingPathComponent("does-not-exist").path

        var reportedMessage: String?
        manager.onError = { reportedMessage = $0 }
        manager.spawn(config: config)

        XCTAssertEqual(manager.status, .error(exitCode: 127))
        XCTAssertTrue(reportedMessage?.contains("Could not find ds4-server") == true)
        XCTAssertTrue(manager.logLines.last?.text.contains("Import a DS4 build") == true)
    }

    func testMissingVisionEncoderPreventsLaunch() {
        let configURL = appMakeTempDirectory().appendingPathComponent("config.json")
        let manager = ServerManager(
            statusMonitor: StatusMonitor(),
            configStore: ConfigStore(fileURL: configURL),
            serverBinaryResolver: { _ in URL(fileURLWithPath: "/bin/sh") }
        )
        var config = ServerConfig()
        config.modelPath = configURL.deletingLastPathComponent().appendingPathComponent("model.gguf").path
        try? Data("GGUF".utf8).write(to: URL(fileURLWithPath: config.modelPath))
        config.enableVision = true
        config.visionEncoderPath = "/tmp/does-not-exist-vision-encoder.gguf"
        config.enableMtp = false

        var reportedMessage: String?
        manager.onError = { reportedMessage = $0 }
        manager.spawn(config: config)

        XCTAssertEqual(manager.status, .error(exitCode: 127))
        XCTAssertTrue(reportedMessage?.contains("Vision encoder not found") == true)
        XCTAssertTrue(manager.logLines.last?.text.contains("vision encoder") == true)
    }

    func testRestartWaitsForTheOldProcessToExit() throws {
        let directory = appMakeTempDirectory()
        let script = directory.appendingPathComponent("slow-ds4-server")
        let contents = "#!/bin/sh\ntrap 'sleep 1; exit 0' TERM\nwhile true; do sleep 1; done\n"
        try Data(contents.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let manager = ServerManager(
            statusMonitor: StatusMonitor(),
            configStore: ConfigStore(fileURL: directory.appendingPathComponent("config.json"))
        )
        var config = ServerConfig()
        config.serverBinaryPath = script.path
        config.modelPath = directory.appendingPathComponent("model.gguf").path
        try Data("GGUF".utf8).write(to: URL(fileURLWithPath: config.modelPath))
        config.enableMtp = false
        defer { manager.stopSynchronously() }

        manager.spawn(config: config)
        manager.restart()

        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            let launches = manager.logLines.filter { $0.text.hasPrefix("slow-ds4-server ") }.count
            if launches >= 2 { break }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        let launches = manager.logLines.filter { $0.text.hasPrefix("slow-ds4-server ") }.count
        XCTAssertGreaterThanOrEqual(launches, 2)
    }
}
