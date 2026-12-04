import CompositorServices
import Foundation
import SwiftUI
import UniformTypeIdentifiers

final class VisionGameSession: ObservableObject {
    @Published var errorMessage: String?
    @Published var importMessage: String?
    @Published var isImmersiveOpen = false
    @Published var showFileImporter = false
    @Published var needsImport = false
    @Published var isUsingEmbeddedData = false
    @Published var statusText = "Initializing..."
    @Published var roomStatusText: String?
    @Published var foveationNotice: String?
    @Published var displayMode: PortalDisplayMode = .portal

    let inputManager = InputManager()
    let audioOutput = AudioOutput()
    private(set) var optionsManager: SM64OptionsManager?
    private(set) var bridge: SM64Bridge?
    private(set) var gameLoop: GameLoop?
    private(set) var baseZipURL: URL?
    private var compositor: PortalCompositor?
    private var started = false

    func startIfNeeded() {
        guard !started else { return }

        do {
            let saveDir = try SM64DataManager.defaultSaveDirectory()
            guard let resolved = SM64DataManager.resolveBaseZipURL(saveDirectory: saveDir) else {
                needsImport = true
                isUsingEmbeddedData = false
                errorMessage = nil
                statusText = "No game data imported. Import base.zip to start."
                NSLog("[vision] No base.zip found (neither embedded nor imported)")
                return
            }

            try SM64DataManager.validateBaseZip(at: resolved.url)
            self.baseZipURL = resolved.url
            self.isUsingEmbeddedData = resolved.isEmbedded
            self.needsImport = false

            let savePath = try SM64DataManager.prepareData(baseZipURL: resolved.url, saveDirectory: saveDir)

            let optsManager: SM64OptionsManager? = PortalRuntimeFlags.disableOptions
                ? nil
                : SM64OptionsManager(saveDirectory: saveDir)
            optsManager?.onFoveationRestartNoteChanged = { [weak self] pending in
                DispatchQueue.main.async {
                    self?.foveationNotice = pending
                        ? "Foveation change will take effect next time you enter Immersive Space."
                        : nil
                }
            }
            self.optionsManager = optsManager

            let bridge = SM64Bridge()
            guard bridge.initialize(savePath: savePath), bridge.error == 0 else {
                let msg = "sm64unity_init failed (err=\(bridge.error))"
                NSLog("[vision] %@", msg)
                errorMessage = msg
                statusText = msg
                return
            }
            bridge.setMRGeometry(enabled: true)

            let loop = GameLoop(
                bridge: bridge,
                input: inputManager,
                audio: audioOutput,
                refreshRate: 90.0,
                optionsManager: optsManager
            )
            self.bridge = bridge
            self.gameLoop = loop
            self.started = true
            loop.start()
            // Start paused until the user enters Immersive Space so audio & CPU stay idle in the launcher.
            loop.pause()
            errorMessage = nil
            statusText = resolved.isEmbedded
                ? "Ready (dev embedded base.zip, N=\(loop.subframesPerTick))"
                : "Ready (imported base.zip, N=\(loop.subframesPerTick))"
            NSLog("[vision] Game session initialized (embedded=%d, N=%d, saveDir=%@)",
                  resolved.isEmbedded ? 1 : 0, loop.subframesPerTick, savePath)
        } catch {
            NSLog("[vision] Launch error: \(error)")
            errorMessage = "\(error)"
            statusText = "Error: \(error)"
        }
    }

    func importBaseZip(from sourceURL: URL) {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
        }

        do {
            let saveDir = try SM64DataManager.defaultSaveDirectory()
            let importedURL = try SM64DataManager.importBaseZip(from: sourceURL, toSaveDirectory: saveDir)
            NSLog("[vision] Imported valid base.zip -> %@", importedURL.path)
            importMessage = started
                ? "Re-imported base.zip successfully. Restart app to reload new assets."
                : "Imported base.zip successfully."
            errorMessage = nil
            if !started {
                startIfNeeded()
            }
        } catch {
            NSLog("[vision] Import failed: \(error)")
            importMessage = "Import failed: \(error)"
        }
    }

    func attachCompositor(_ layerRenderer: LayerRenderer) {
        startIfNeeded()
        guard let gameLoop else {
            NSLog("[vision] Cannot start compositor: gameLoop not initialized")
            return
        }
        guard let comp = PortalCompositor(
            layerRenderer: layerRenderer,
            gameLoop: gameLoop,
            baseZipURL: baseZipURL,
            onRoomStatus: { [weak self] msg in
                DispatchQueue.main.async {
                    self?.roomStatusText = msg
                }
            },
            onInvalidated: { [weak self] in
                DispatchQueue.main.async {
                    self?.handleImmersiveDismissed()
                }
            }
        ) else {
            NSLog("[vision] Failed to initialize PortalCompositor")
            return
        }
        self.compositor = comp
        comp.setDisplayMode(displayMode)
        // While the cartridge is closed the game stays paused; stretching it open resumes it.
        if !comp.holdsGamePaused { gameLoop.resume() }
        comp.start()
    }

    func handleImmersiveDismissed() {
        compositor = nil
        gameLoop?.enqueueInteractionReset(reason: "immersive_dismissed")
        gameLoop?.pause()
        isImmersiveOpen = false
        statusText = "Paused (re-enter Immersive Space to resume)"
        NSLog("[vision] Immersive space dismissed; reset interaction state and paused GameLoop/audio")
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        let launcherPhase: LauncherPhase
        switch phase {
        case .active: launcherPhase = .active
        case .inactive: launcherPhase = .inactive
        case .background: launcherPhase = .background
        @unknown default: return
        }

        switch LauncherLifecyclePolicy.action(for: launcherPhase, isImmersiveOpen: isImmersiveOpen) {
        case .ignoreBackgroundWhileImmersive:
            NSLog("[vision] Launcher window backgrounded while immersive open; ignoring")
        case .resetAndPause:
            gameLoop?.enqueueInteractionReset(reason: "app_background")
            gameLoop?.pause()
            NSLog("[vision] App entered background; reset interaction state and paused GameLoop/audio")
        case .resume:
            gameLoop?.resume()
            NSLog("[vision] App became active in immersive space; resumed GameLoop")
        case .none:
            break
        }
    }

    func toggleDisplayMode() {
        let next: PortalDisplayMode = (displayMode == .portal) ? .diorama : .portal
        displayMode = next
        compositor?.setDisplayMode(next)
    }
}

struct VisionLauncherView: View {
    @ObservedObject var session: VisionGameSession
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 14) {
            Text("Mario 64 MR Vision")
                .font(.title2.bold())
            Text(session.errorMessage ?? session.statusText)
                .font(.callout)
                .foregroundStyle(session.errorMessage != nil ? .red : .secondary)
                .multilineTextAlignment(.center)

            if let importMsg = session.importMessage {
                Text(importMsg)
                    .font(.caption)
                    .foregroundStyle(importMsg.hasPrefix("Import failed") ? .red : .green)
                    .multilineTextAlignment(.center)
            }

            if let roomStatus = session.roomStatusText {
                Text(roomStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            if let foveationNote = session.foveationNotice {
                Text(foveationNote)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }

            if session.needsImport {
                Button("Import Game Data (base.zip)") {
                    session.showFileImporter = true
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button(session.isImmersiveOpen ? "Exit Immersive Space" : "Enter Immersive Space") {
                    Task {
                        if session.isImmersiveOpen {
                            await dismissImmersiveSpace()
                            session.handleImmersiveDismissed()
                        } else {
                            let result = await openImmersiveSpace(id: "MarioPortal")
                            switch result {
                            case .opened:
                                session.isImmersiveOpen = true
                                session.statusText = "Immersive portal active (.mixed)"
                            case .userCancelled:
                                session.statusText = "Cancelled by user"
                            case .error:
                                session.statusText = "Failed to open immersive space"
                            @unknown default:
                                break
                            }
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(session.errorMessage != nil)

                HStack(spacing: 12) {
                    Button(session.displayMode == .portal ? "Tabletop Mode" : "Window Mode") {
                        session.toggleDisplayMode()
                    }
                    .buttonStyle(.bordered)
                    .disabled(session.errorMessage != nil)

                    Button("Re-import Data") {
                        session.showFileImporter = true
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(24)
        .fileImporter(
            isPresented: $session.showFileImporter,
            allowedContentTypes: [.zip],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let first = urls.first {
                    session.importBaseZip(from: first)
                }
            case .failure(let error):
                session.importMessage = "Import failed: \(error.localizedDescription)"
            }
        }
        .onOpenURL { url in
            session.importBaseZip(from: url)
        }
        .onChange(of: scenePhase) { _, newPhase in
            session.handleScenePhaseChange(newPhase)
        }
        .onAppear {
            session.startIfNeeded()
            let autoOpen = ProcessInfo.processInfo.arguments.contains("--auto-immersive")
                || ProcessInfo.processInfo.environment["MARIO_AUTO_IMMERSIVE"] == "1"
            if autoOpen && !session.isImmersiveOpen && !session.needsImport && session.errorMessage == nil {
                Task {
                    let result = await openImmersiveSpace(id: "MarioPortal")
                    if case .opened = result {
                        session.isImmersiveOpen = true
                        session.statusText = "Immersive portal active (.mixed)"
                    }
                }
            }
        }
    }
}

@main
struct VisionHostApp: App {
    @StateObject private var session = VisionGameSession()

    var body: some Scene {
        WindowGroup {
            VisionLauncherView(session: session)
        }
        .defaultSize(width: 440, height: 300)

        ImmersiveSpace(id: "MarioPortal") {
            CompositorLayer(configuration: PortalLayerConfiguration(optionsManager: session.optionsManager)) { layerRenderer in
                session.attachCompositor(layerRenderer)
            }
        }
        .immersionStyle(selection: .constant(.mixed), in: .mixed)
    }
}
