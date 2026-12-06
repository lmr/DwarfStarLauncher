import XCTest
import Foundation
@testable import App

// MARK: - Shared helpers for filesystem-based App tests

var appTempCounter = 0
var appTempDirectories: [URL] = []

func appMakeTempDirectory() -> URL {
    appTempCounter += 1
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("DwarfStarAppTests-\(ProcessInfo.processInfo.processIdentifier)-\(appTempCounter)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    appTempDirectories.append(dir)
    return dir
}

func appCleanupTempDirectories() {
    for directory in appTempDirectories {
        try? FileManager.default.removeItem(at: directory)
    }
    appTempDirectories.removeAll()
}

@discardableResult
func appWriteFile(named name: String, size: Int, in dir: URL) -> URL {
    let url = dir.appendingPathComponent(name)
    try! Data(repeating: 0x41, count: size).write(to: url)
    return url
}

// MARK: - ModelManager

final class ModelManagerTests: XCTestCase {

    private var tempDir: URL!
    private var originalModelsDirectory: String?

    override func setUp() {
        super.setUp()
        originalModelsDirectory = UserDefaults.standard.string(forKey: "customModelsDirectory")
        tempDir = appMakeTempDirectory()
        PathResolver.setCustomModelsDirectory(tempDir)
    }

    override func tearDown() {
        if let originalModelsDirectory {
            UserDefaults.standard.set(originalModelsDirectory, forKey: "customModelsDirectory")
        } else {
            UserDefaults.standard.removeObject(forKey: "customModelsDirectory")
        }
        try? FileManager.default.removeItem(at: tempDir)
        appCleanupTempDirectories()
        super.tearDown()
    }

    private func seedFiles() {
        appWriteFile(named: "Model-A.gguf", size: 10, in: tempDir)
        appWriteFile(named: "Model-B.gguf", size: 20, in: tempDir)
        appWriteFile(named: "MTP-Model.gguf", size: 30, in: tempDir)
        appWriteFile(named: "DSPARK-Model.gguf", size: 40, in: tempDir)
        appWriteFile(named: "DeepSeek-V4-Flash-Vision-Encoder.gguf", size: 50, in: tempDir)
        appWriteFile(named: "DeepSeek-V4-Flash-Vision-Exp.gguf", size: 60, in: tempDir)
        appWriteFile(named: "not-a-model.txt", size: 5, in: tempDir)
    }

    func testRefreshSeparatesMtpAndMainModels() {
        seedFiles()
        let manager = ModelManager()
        manager.refresh()

        XCTAssertEqual(manager.models.count, 3)
        XCTAssertEqual(manager.mtpModels.count, 2)
        XCTAssertEqual(manager.visionModels.count, 1)

        // Sorted by size descending.
        XCTAssertEqual(manager.models.map(\.name), ["DeepSeek-V4-Flash-Vision-Exp.gguf", "Model-B.gguf", "Model-A.gguf"])
        XCTAssertEqual(manager.mtpModels.map(\.name), ["DSPARK-Model.gguf", "MTP-Model.gguf"])
        XCTAssertEqual(manager.visionModels.map(\.name), ["DeepSeek-V4-Flash-Vision-Encoder.gguf"])
    }

    func testRefreshDiscoversDedicatedModelDirectories() {
        appWriteFile(named: "main-model.gguf", size: 10, in: PathResolver.mainModelsDir)
        appWriteFile(named: "mtp-model.gguf", size: 20, in: PathResolver.mtpModelsDir)
        appWriteFile(named: "encoder.gguf", size: 30, in: PathResolver.visionModelsDir)

        let manager = ModelManager()
        manager.refresh()

        XCTAssertEqual(manager.models.map(\.name), ["main-model.gguf"])
        XCTAssertEqual(manager.mtpModels.map(\.name), ["mtp-model.gguf"])
        XCTAssertEqual(manager.visionModels.map(\.name), ["encoder.gguf"])
    }

    func testRefreshIgnoresNonGgufFiles() {
        seedFiles()
        let manager = ModelManager()
        manager.refresh()
        XCTAssertFalse(manager.models.contains { $0.name == "not-a-model.txt" })
    }

    func testRefreshReturnsEmptyWhenDirHasNoModels() {
        let manager = ModelManager()
        manager.refresh()
        XCTAssertEqual(manager.models.count, 0)
        XCTAssertEqual(manager.mtpModels.count, 0)
        XCTAssertEqual(manager.visionModels.count, 0)
    }

    func testSelectModelByPath() {
        seedFiles()
        let manager = ModelManager()
        manager.refresh()

        let target = tempDir.appendingPathComponent("Model-A.gguf").path
        manager.selectModel(byPath: target)

        XCTAssertEqual(manager.selectedModel?.name, "Model-A.gguf")
        XCTAssertTrue(manager.models.first { $0.name == "Model-A.gguf" }?.isSelected == true)
        XCTAssertFalse(manager.models.first { $0.name == "Model-B.gguf" }?.isSelected == true)
    }

    func testSelectMtpModelByPathIgnoresMissingPath() {
        seedFiles()
        let manager = ModelManager()
        manager.refresh()
        manager.selectMtpModel(byPath: "/does/not/exist.gguf")
        XCTAssertNil(manager.selectedMtpModel)
    }

    func testSelectVisionModelByPath() {
        seedFiles()
        let manager = ModelManager()
        manager.refresh()

        let target = tempDir.appendingPathComponent("DeepSeek-V4-Flash-Vision-Encoder.gguf").path
        manager.selectVisionModel(byPath: target)

        XCTAssertEqual(manager.selectedVisionModel?.name, "DeepSeek-V4-Flash-Vision-Encoder.gguf")
        XCTAssertTrue(manager.visionModels.first?.isSelected == true)
    }

    func testSelectVisionModelByPathIgnoresMissingPath() {
        seedFiles()
        let manager = ModelManager()
        manager.refresh()
        manager.selectVisionModel(byPath: "/does/not/exist-vision.gguf")
        XCTAssertNil(manager.selectedVisionModel)
    }
}

// MARK: - PathResolver

final class PathResolverTests: XCTestCase {

    private var originalModelsDirectory: String?

    override func setUp() {
        super.setUp()
        originalModelsDirectory = UserDefaults.standard.string(forKey: "customModelsDirectory")
    }

    override func tearDown() {
        if let originalModelsDirectory {
            UserDefaults.standard.set(originalModelsDirectory, forKey: "customModelsDirectory")
        } else {
            UserDefaults.standard.removeObject(forKey: "customModelsDirectory")
        }
        appCleanupTempDirectories()
        super.tearDown()
    }

    func testDefaultPathsComposeFromHome() {
        PathResolver.resetModelsDirectory()
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertEqual(PathResolver.dataRoot, home.appendingPathComponent(".ds4-launcher", isDirectory: true))
        XCTAssertEqual(PathResolver.binDir, home.appendingPathComponent(".ds4-launcher/bin", isDirectory: true))
        XCTAssertEqual(PathResolver.configFile, home.appendingPathComponent(".config/ds4-launcher/config.json"))
        XCTAssertEqual(PathResolver.serverBinary, home.appendingPathComponent(".ds4-launcher/bin/ds4-server"))
        XCTAssertEqual(PathResolver.modelsDir, home.appendingPathComponent(".ds4-launcher/models", isDirectory: true))
    }

    func testSetCustomModelsDirectoryAndReset() {
        PathResolver.resetModelsDirectory()
        XCTAssertFalse(PathResolver.hasCustomModelsDirectory)

        let custom = appMakeTempDirectory()
        PathResolver.setCustomModelsDirectory(custom)
        XCTAssertTrue(PathResolver.hasCustomModelsDirectory)
        XCTAssertEqual(PathResolver.modelsDir.path, custom.path)

        PathResolver.resetModelsDirectory()
        XCTAssertFalse(PathResolver.hasCustomModelsDirectory)
        XCTAssertEqual(PathResolver.modelsDir, FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ds4-launcher/models", isDirectory: true))
    }

    func testPartFileURLUsesModelsDir() {
        PathResolver.resetModelsDirectory()
        let url = PathResolver.partFileURL(for: "model.gguf")
        XCTAssertEqual(url.lastPathComponent, "model.gguf.part")
        XCTAssertEqual(url.deletingLastPathComponent().path, PathResolver.mainModelsDir.path)
    }

    func testModelDirectoriesAreNestedUnderModelsDir() {
        PathResolver.resetModelsDirectory()
        XCTAssertEqual(PathResolver.mainModelsDir.deletingLastPathComponent(), PathResolver.modelsDir)
        XCTAssertEqual(PathResolver.mtpModelsDir.deletingLastPathComponent(), PathResolver.modelsDir)
        XCTAssertEqual(PathResolver.visionModelsDir.deletingLastPathComponent(), PathResolver.modelsDir)
    }
}
