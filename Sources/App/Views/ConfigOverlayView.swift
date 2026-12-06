import SwiftUI
import AppKit
import UniformTypeIdentifiers
import HuggingFaceDownloader

// MARK: - Settings Groups

enum SettingsGroup: String, CaseIterable, Identifiable {
    case model, vision, mtp, qwen, server, advanced, ds4, interface

    var id: Self { self }

    var label: String {
        switch self {
        case .model: return "Model"
        case .vision: return "Vision"
        case .mtp: return "MTP"
        case .qwen: return "Qwen3.8"
        case .server: return "Server"
        case .advanced: return "Advanced"
        case .ds4: return "DS4 Build"
        case .interface: return "Interface"
        }
    }

    var systemImage: String {
        switch self {
        case .model: return "cpu"
        case .vision: return "eye"
        case .mtp: return "bolt.fill"
        case .qwen: return "tablecells"
        case .server: return "network"
        case .advanced: return "slider.horizontal.3"
        case .ds4: return "shippingbox"
        case .interface: return "textformat"
        }
    }
}

struct ConfigOverlayView: View {
    @Environment(ServerManager.self) private var serverManager
    @Environment(ModelManager.self) private var modelManager
    @Environment(ProjectImportManager.self) private var projectImportManager
    @Environment(ConfigTokenStore.self) private var configTokenStore

    @State private var selectedGroup: SettingsGroup = .model
    @State private var persistTask: Task<Void, Never>? = nil
    @State private var savedStatusTask: Task<Void, Never>? = nil
    @State private var saveError: String?
    @State private var showSaved = false
    @State private var hostCustomMode = false
    @State private var didLoadConfig = false
    @State private var hasPendingConfigChanges = false

    // Local config mirror for editing
    @State private var localModelPath = ""
    @State private var localVisionEncoderPath: String? = nil
    @State private var localEnableVision = false
    @State private var localHfToken: String? = nil
    @State private var localMtpModelPath = ""
    @State private var localEnableMtp = true
    @State private var localUseEmbeddedMtp = false
    @State private var localContextSize = 262144
    @State private var localPower = 100.0
    @State private var localHost = "127.0.0.1"
    @State private var localPort = 1234
    @State private var localKvSpace = 8192
    @State private var localSsdStreaming = false
    @State private var localKvDiskPath: String? = nil

    // Interface group preferences (Log view font) — UI prefs, not ServerConfig
    @AppStorage("logFontFamily") private var logFontFamily = ""
    @AppStorage("logFontSize") private var logFontSize = 12
    @AppStorage("customModelsDirectory") private var customModelsDirectory = ""

    private func loadConfigIfNeeded() {
        guard !didLoadConfig else { return }
        didLoadConfig = true
        let config = serverManager.config
        localModelPath = config.modelPath
        localVisionEncoderPath = config.visionEncoderPath
        localEnableVision = config.enableVision
        localHfToken = config.hfToken
        localMtpModelPath = config.mtpModelPath
        localEnableMtp = config.enableMtp
        localUseEmbeddedMtp = config.useEmbeddedMtp
        localContextSize = config.contextSize
        localPower = Double(config.power)
        localHost = config.host
        localPort = config.port
        localKvSpace = config.kvSpace
        localSsdStreaming = config.ssdStreaming
        localKvDiskPath = config.kvDiskPath
        hostCustomMode = config.host != "127.0.0.1"
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selectedGroup) {
                ForEach(SettingsGroup.allCases) { group in
                    Label(group.label, systemImage: group.systemImage)
                        .tag(group)
                }
            }
            .padding(.all, 4)
            .navigationSplitViewColumnWidth(min: 200, ideal: 250)
        } detail: {
            Form {
                switch selectedGroup {
                case .model:
                    modelSection
                case .vision:
                    visionSection
                case .mtp:
                    mtpSection
                case .qwen:
                    qwenSection
                case .server:
                    serverSection
                case .advanced:
                    advancedSection
                case .ds4:
                    ds4Section
                case .interface:
                    interfaceSection
                }

                if saveError != nil || showSaved {
                    Section {
                        if let error = saveError {
                            Text(error)
                                .foregroundStyle(.red)
                        } else if showSaved {
                            Label("Saved", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(minWidth: 680, minHeight: 480)
        .onAppear {
            loadConfigIfNeeded()
        }
        .onChange(of: serverManager.config) { _, newConfig in
            syncLocalConfigIfNeeded(from: newConfig)
        }
        .onDisappear {
            persistTask?.cancel()
            savedStatusTask?.cancel()
            if hasPendingConfigChanges {
                persistConfig()
            }
            persistTask = nil
            savedStatusTask = nil
        }
        .alert(
            "Import Error",
            isPresented: Binding(
                get: { projectImportManager.alertMessage != nil },
                set: { if !$0 { projectImportManager.alertMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(projectImportManager.alertMessage ?? "")
        }
    }

    // MARK: - Sections

    private var modelSection: some View {
        Section {
            ModelPickerView(path: $localModelPath)
                .environment(modelManager)
                .onChange(of: localModelPath) { debouncedPersist() }

            LabeledContent {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Button(action: openModelsDirectoryPicker) {
                        if PathResolver.hasCustomModelsDirectory {
                            Text(PathResolver.modelsDir.path)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text("~/.ds4-launcher/models (default)")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .help("Click to change the base directory containing GGUF model files")

                    if PathResolver.hasCustomModelsDirectory {
                        Button("Reset to Default") {
                            PathResolver.resetModelsDirectory()
                            customModelsDirectory = ""
                            modelManager.refresh()
                            debouncedPersist()
                        }
                        .controlSize(.small)
                        .foregroundStyle(.secondary)
                    }
                }
            } label: {
                rowLabel("Models Directory", caption: "Parent location containing main, mtp, and vision subdirectories")
            }

            LabeledContent {
                SecureField("Token", text: Binding(
                    get: { localHfToken ?? "" },
                    set: { localHfToken = $0.isEmpty ? nil : $0 }
                ))
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 240)
                .onChange(of: localHfToken) { debouncedPersist() }
            } label: {
                rowLabel("HuggingFace Token", caption: "Required for gated models")
            }
        } header: {
            Text("Model")
        }
    }

    private var visionSection: some View {
        Section {
            VisionModelPickerView(path: $localVisionEncoderPath)
                .environment(modelManager)
                .onChange(of: localVisionEncoderPath) { debouncedPersist() }

            HStack(spacing: DesignTokens.Spacing.s2) {
                Button("Browse…", action: chooseVisionEncoder)
                    .controlSize(.small)

                if localVisionEncoderPath != nil {
                    Button("Clear") {
                        localVisionEncoderPath = nil
                        modelManager.clearVisionModelSelection()
                        debouncedPersist()
                    }
                    .controlSize(.small)
                }
            }

            LabeledContent {
                Text(PathResolver.visionModelsDir.path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            } label: {
                rowLabel("Vision Model Location", caption: "Vision encoders are stored in the vision subdirectory")
            }

            LabeledContent {
                Toggle("", isOn: $localEnableVision)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .onChange(of: localEnableVision) { debouncedPersist() }
            } label: {
                rowLabel("Enable Vision", caption: "Use the selected encoder with a matching Vision-Exp model")
            }

        } header: {
            Text("Vision Encoder")
        }
    }

    private var mtpSection: some View {
        Section {
            MtpModelPickerView(path: $localMtpModelPath)
                .environment(modelManager)
                .onChange(of: localMtpModelPath) { debouncedPersist() }

            LabeledContent {
                Text(PathResolver.mtpModelsDir.path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            } label: {
                rowLabel("MTP Model Location", caption: "MTP models are stored in the mtp subdirectory")
            }

            LabeledContent {
                Toggle("", isOn: $localEnableMtp)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .onChange(of: localEnableMtp) { debouncedPersist() }
            } label: {
                rowLabel("Enable External MTP", caption: "Use an external MTP support GGUF for DeepSeek/DSpark")
            }
        } header: {
            Text("External MTP (Multi-Token Predict)")
        }
    }

    private var qwenSection: some View {
        Section {
            LabeledContent {
                Toggle("", isOn: $localUseEmbeddedMtp)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .onChange(of: localUseEmbeddedMtp) { debouncedPersist() }
            } label: {
                rowLabel("Embedded MTP", caption: "Pass --mtp for Qwen3.8 models with MTP weights in the main GGUF")
            }
        } header: {
            Text("Qwen3.8-Flash-Next")
        }
    }

    private var serverSection: some View {
        Section {
            LabeledContent {
                TextField("Context", value: $localContextSize, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 120)
                    .onChange(of: localContextSize) {
                        localContextSize = max(localContextSize, 512)
                        debouncedPersist()
                    }
            } label: {
                rowLabel("Context Size", caption: "Maximum context length (tokens)")
            }

            LabeledContent {
                HStack {
                    if hostCustomMode {
                        TextField("Custom host", text: $localHost)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 150)
                            .onChange(of: localHost) { debouncedPersist() }
                    } else {
                        Text("127.0.0.1")
                            .foregroundStyle(DesignTokens.typeSecondary)
                    }

                    Button {
                        hostCustomMode.toggle()
                        if !hostCustomMode {
                            localHost = "127.0.0.1"
                            debouncedPersist()
                        }
                    } label: {
                        Image(systemName: hostCustomMode ? "checkmark" : "pencil")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(DesignTokens.typeSecondary)
                }
            } label: {
                rowLabel("Host", caption: "Local-only by default; enter a custom address for LAN access")
            }

            LabeledContent {
                TextField("Port", value: $localPort, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                    .onChange(of: localPort) {
                        localPort = clampPort(localPort)
                        debouncedPersist()
                    }
            } label: {
                rowLabel("Port", caption: "Server port (1–65535)")
            }
        } header: {
            Text("Server")
        }
    }

    private var advancedSection: some View {
        Section {
            LabeledContent {
                HStack {
                    Slider(value: $localPower, in: 0...100)
                        .frame(maxWidth: 200)
                        .onChange(of: localPower) { debouncedPersist() }
                    Text("\(Int(localPower))%")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.typeSecondary)
                        .frame(width: 40, alignment: .trailing)
                }
            } label: {
                rowLabel("Power", caption: "Compute power (0–100%)")
            }

            LabeledContent {
                Toggle("", isOn: $localSsdStreaming)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .onChange(of: localSsdStreaming) { debouncedPersist() }
            } label: {
                rowLabel("SSD Streaming", caption: "Enable SSD-based KV cache offloading")
            }

            if localSsdStreaming {
                LabeledContent {
                    TextField("KV disk path", text: Binding(get: { localKvDiskPath ?? "" }, set: { localKvDiskPath = $0.isEmpty ? nil : $0 }))
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 300)
                        .onChange(of: localKvDiskPath) { debouncedPersist() }
                } label: {
                    rowLabel("KV Disk Path", caption: "Directory for KV disk offload")
                }

                LabeledContent {
                    TextField("Space", value: $localKvSpace, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                        .onChange(of: localKvSpace) {
                            localKvSpace = max(localKvSpace, 0)
                            debouncedPersist()
                        }
                } label: {
                    rowLabel("KV Disk Space (MB)", caption: "KV disk space allocation")
                }
            }
        } header: {
            Text("Advanced")
        }
    }

    private var ds4Section: some View {
        Section {
            ImportStatusView(manager: projectImportManager) {
                openProjectDirectoryPicker()
            }
        } header: {
            Text("DS4 Build")
        }
    }

    private var interfaceSection: some View {
        Section {
            LabeledContent {
                Picker("Log font family", selection: $logFontFamily) {
                    Text("System Monospace").tag("")
                    ForEach(Self.monospacedFontFamilies, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 260)
            } label: {
                rowLabel("Font Family", caption: "Monospace font for the Log view")
            }

            LabeledContent {
                Stepper(value: $logFontSize, in: 9...20) {
                    Text("\(logFontSize) pt")
                }
            } label: {
                rowLabel("Font Size", caption: "Log view font size (9–20pt)")
            }
        } header: {
            Text("Interface")
        }
    }

    private static let monospacedFontFamilies: [String] = {
        NSFontManager.shared.availableFontFamilies.filter { family in
            guard let font = NSFont(name: family, size: 12) else { return false }
            return font.fontDescriptor.symbolicTraits.contains(.monoSpace)
        }
    }()

    private func rowLabel(_ title: String, caption: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func openModelsDirectoryPicker() {
        let panel = NSOpenPanel()
        panel.title = "Select Models Directory"
        panel.message = "Choose the parent directory containing your model folders"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        customModelsDirectory = url.path
        PathResolver.setCustomModelsDirectory(url)
        modelManager.refresh()
        debouncedPersist()
    }

    private func openProjectDirectoryPicker() {
        let panel = NSOpenPanel()
        panel.title = "Select DS4 Project"
        panel.message = "Select the DS4 project root directory"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        projectImportManager.importFrom(url: url)
    }

    private func chooseVisionEncoder() {
        let panel = NSOpenPanel()
        panel.title = "Select Vision Encoder"
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let ggufType = UTType(filenameExtension: "gguf") {
            panel.allowedContentTypes = [ggufType]
        }

        guard panel.runModal() == .OK, let url = panel.url else { return }
        localVisionEncoderPath = url.path
        debouncedPersist()
    }

    // MARK: - Actions

    private func localSettingsConfig() -> ServerConfig {
        var config = serverManager.config
        config.modelPath = localModelPath
        config.visionEncoderPath = localVisionEncoderPath
        config.enableVision = localEnableVision
        config.hfToken = localHfToken
        config.mtpModelPath = localMtpModelPath
        config.enableMtp = localEnableMtp
        config.useEmbeddedMtp = localUseEmbeddedMtp
        config.contextSize = max(localContextSize, 512)
        config.power = Int(localPower)
        config.host = localHost
        config.port = clampPort(localPort)
        config.kvSpace = max(localKvSpace, 0)
        config.ssdStreaming = localSsdStreaming
        config.kvDiskPath = localKvDiskPath
        return config
    }

    private func syncLocalConfigIfNeeded(from config: ServerConfig) {
        guard !hasPendingConfigChanges else { return }
        localModelPath = config.modelPath
        localVisionEncoderPath = config.visionEncoderPath
        localEnableVision = config.enableVision
        localHfToken = config.hfToken
        localMtpModelPath = config.mtpModelPath
        localEnableMtp = config.enableMtp
        localUseEmbeddedMtp = config.useEmbeddedMtp
        localContextSize = config.contextSize
        localPower = Double(config.power)
        localHost = config.host
        localPort = config.port
        localKvSpace = config.kvSpace
        localSsdStreaming = config.ssdStreaming
        localKvDiskPath = config.kvDiskPath
        hostCustomMode = config.host != "127.0.0.1"
    }

    private func persistConfig() {
        saveError = nil
        let config = localSettingsConfig()

        do {
            // Write all Settings-owned fields in one read-modify-write so
            // ProjectImportManager's importPath and unknown config keys stay
            // intact. Refresh the token cache after the shared write rather
            // than performing a second write through ConfigTokenStore.
            try serverManager.persistSettings(config)
            configTokenStore.reload()
            hasPendingConfigChanges = false
            showSaved = true
            savedStatusTask?.cancel()
            savedStatusTask = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    try Task.checkCancellation()
                    withAnimation(.easeOut(duration: 0.3)) {
                            showSaved = false
                    }
                } catch {
                    return
                }
            }
        } catch {
            saveError = "Failed to save config: \(error.localizedDescription)"
        }
    }

    private func debouncedPersist() {
        guard localSettingsConfig() != serverManager.config else { return }
        hasPendingConfigChanges = true
        persistTask?.cancel()
        persistTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 500_000_000) // 500ms debounce
                try Task.checkCancellation()
                persistConfig()
            } catch {
                return
            }
        }
    }

    private func clampPort(_ value: Int) -> Int {
        return min(max(value, 1), 65535)
    }
}

// MARK: - DS4 Build Import Status

private struct ImportStatusView: View {
    let manager: ProjectImportManager
    let onImport: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.s3) {
            if let path = manager.importPath {
                LabeledContent {
                    Text(path)
                        .font(.caption)
                        .foregroundStyle(DesignTokens.typeSecondary)
                        .lineLimit(1)
                } label: {
                    Text("Project Path")
                }

                if let date = manager.lastImportDate {
                    Text("Last imported: \(date, style: .date) \(date, style: .time)")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.typeSecondary)
                }
            }

            Group {
                if manager.isImporting {
                    HStack(spacing: DesignTokens.Spacing.s2) {
                        ProgressView()
                            .scaleEffect(0.8)
                        if let msg = manager.statusMessage {
                            Text(msg)
                                .font(.caption)
                                .foregroundStyle(DesignTokens.typeSecondary)
                        }
                    }
                } else if let msg = manager.statusMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(DesignTokens.typeSecondary)
                }
            }
            .animation(.easeInOut(duration: 0.3), value: manager.statusMessage)

            HStack(spacing: DesignTokens.Spacing.s2) {
                if manager.importPath != nil {
                    Button("Refresh") {
                        manager.refresh()
                    }
                    .controlSize(.regular)
                    .disabled(manager.isImporting)

                    Button("Change") {
                        onImport()
                    }
                    .controlSize(.regular)
                    .disabled(manager.isImporting)
                } else {
                    Button("Import Build") {
                        onImport()
                    }
                    .controlSize(.regular)
                    .disabled(manager.isImporting)
                }
            }
        }
    }
}
