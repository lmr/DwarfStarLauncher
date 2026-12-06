import SwiftUI
import AppKit
import HuggingFaceDownloader

// MARK: - Environment Injection

extension View {
    func injectAppEnvironment(
        serverManager: ServerManager,
        statusMonitor: StatusMonitor,
        modelManager: ModelManager,
        modelDownloader: ModelDownloader,
        projectImportManager: ProjectImportManager,
        appErrorManager: AppErrorManager,
        configTokenStore: ConfigTokenStore
    ) -> some View {
        self
            .environment(serverManager)
            .environment(statusMonitor)
            .environment(modelManager)
            .environment(modelDownloader)
            .environment(projectImportManager)
            .environment(appErrorManager)
            .environment(configTokenStore)
    }
}

// MARK: - Main App

@main
struct DwarfStarLauncherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup("DwarfStarLauncher", id: "main") {
            rootContent(ContentView())
                .frame(minWidth: 800, minHeight: 600)
        }
        .windowResizability(.contentMinSize)

        Settings {
            rootContent(ConfigOverlayView())
                .frame(minWidth: 680, minHeight: 480)
        }

        MenuBarExtra {
            rootContent(TrayMenu())
        } label: {
            rootContent(TrayTitleLabel())
        }
    }

    @ViewBuilder
    private func rootContent<V: View>(_ content: V) -> some View {
        content.injectAppEnvironment(
            serverManager: AppDelegate.sharedServerManager,
            statusMonitor: AppDelegate.sharedStatusMonitor,
            modelManager: AppDelegate.sharedModelManager,
            modelDownloader: AppDelegate.sharedModelDownloader,
            projectImportManager: AppDelegate.sharedProjectImportManager,
            appErrorManager: AppDelegate.sharedAppErrorManager,
            configTokenStore: AppDelegate.sharedTokenStore
        )
    }
}

// MARK: - App Delegate

class AppDelegate: NSObject, NSApplicationDelegate {
    static let sharedConfigStore = ConfigStore()
    static let sharedTokenStore = ConfigTokenStore(configStore: sharedConfigStore)
    static let sharedStatusMonitor = StatusMonitor()
    static let sharedServerManager = ServerManager(
        statusMonitor: sharedStatusMonitor,
        configStore: sharedConfigStore
    )
    static let sharedModelManager = ModelManager()
    static let sharedModelDownloader = ModelDownloader(
        huggingFaceClient: DefaultHuggingFaceClient(tokenStore: sharedTokenStore),
        tokenStore: sharedTokenStore
    )
    static let sharedProjectImportManager = ProjectImportManager(configStore: sharedConfigStore)
    static let sharedAppErrorManager = AppErrorManager()

    override init() {
        super.init()
        Self.sharedServerManager.onError = { message in
            Self.sharedAppErrorManager.errorMessage = message
        }
        configureDownloadCallbacks()
        // Warm the in-memory token cache so downloads don't trigger a disk read
        // while a request is being built.
        _ = Self.sharedTokenStore.load()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Populate the tray menu before the first render, including selections
        // restored from the persisted server configuration.
        Self.sharedModelManager.refresh()
        let config = Self.sharedServerManager.config
        Self.sharedModelManager.selectModel(byPath: config.modelPath)
        Self.sharedModelManager.selectMtpModel(byPath: config.mtpModelPath)
        if let visionPath = config.visionEncoderPath {
            Self.sharedModelManager.selectVisionModel(byPath: visionPath)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.sharedServerManager.stopSynchronously()
        Self.sharedStatusMonitor.stopTimer()
        Self.sharedStatusMonitor.flushLifetimeMetrics()
        Self.sharedModelDownloader.cancel()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    private func configureDownloadCallbacks() {
        Self.sharedModelDownloader.onDownloadComplete = { [weak self] target in
            guard let self else { return }
            DispatchQueue.main.async {
                self.handleDownloadCompletion(of: target)
            }
        }

        Self.sharedModelDownloader.onDownloadError = { [weak self] message in
            guard let self else { return }
            DispatchQueue.main.async {
                self.handleDownloadError(message)
            }
        }
    }

    /// Coordinates download-completion effects. Each effect is an explicit,
    /// separable step that mutates exactly one manager — no single closure
    /// reaches into `ModelManager`, `ServerManager.config`, and
    /// `AppErrorManager` at once.
    private func handleDownloadCompletion(of target: DownloadTarget) {
        // Effect 1 — refresh the model list so the completed file appears.
        Self.sharedModelManager.refresh()

        // Effect 2 — wire a completed single-file download into the matching
        // picker and server config. Shard/split targets are not single paths.
        guard let modelPath = Self.selectableModelPath(for: target) else { return }
        switch target.storageKind {
        case .main:
            Self.sharedServerManager.config.modelPath = modelPath
            Self.sharedModelManager.selectModel(byPath: modelPath)
        case .mtp:
            Self.sharedServerManager.config.mtpModelPath = modelPath
            Self.sharedModelManager.selectMtpModel(byPath: modelPath)
        case .vision:
            Self.sharedServerManager.config.visionEncoderPath = modelPath
            Self.sharedModelManager.selectVisionModel(byPath: modelPath)
        }
        // Effect 3 — persist the wired paths with a field merge so unrelated
        // keys owned by other writers (token, import path) survive.
        Self.sharedServerManager.persistModelPaths()
    }

    private func handleDownloadError(_ message: String) {
        Self.sharedAppErrorManager.errorMessage = message
    }

    /// Side-effect-free decision: the model path a completed download maps to,
    /// or `nil` when the download is not a selectable single model file inside
    /// the models directory. Explicit and testable, not a silent guard inside
    /// a fan-out closure.
    private static func selectableModelPath(for target: DownloadTarget) -> String? {
        guard let firstFile = target.files.first else { return nil }

        switch target {
        case .proQ4Split, .glmUnslothQ4:
            // Multi-shard bundles are not a single selectable model path.
            return nil
        default:
            break
        }

        let resolvedURL = PathResolver.modelsDirectory(for: target.storageKind)
            .appendingPathComponent(firstFile.localName)
        let canonicalResolvedURL = resolvedURL.resolvingSymlinksInPath()
        let canonicalModelsDir = PathResolver.modelsDirectory(for: target.storageKind)
            .resolvingSymlinksInPath()
        guard canonicalResolvedURL.path.hasPrefix(canonicalModelsDir.path + "/") else {
            return nil
        }
        return resolvedURL.path
    }
}
