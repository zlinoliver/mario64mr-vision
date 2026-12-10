import CompositorServices
import Foundation
import GameController
import SwiftUI
import UniformTypeIdentifiers

/// Started from the Home View, the app's log goes nowhere a Mac can read later, so keep the last two sessions in
/// Library/Caches/logs. Started by a console launch, stderr already leads to the Mac.
enum SessionLog {
    static func start() {
        var out = stat(), null = stat()
        guard fstat(STDERR_FILENO, &out) != 0 || (stat("/dev/null", &null) == 0 && out.st_rdev == null.st_rdev && out.st_ino == null.st_ino),
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let dir = caches.appendingPathComponent("logs"), now = dir.appendingPathComponent("session.log"), old = dir.appendingPathComponent("previous.log")
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = rename(now.path, old.path)
        if freopen(now.path, "w", stderr) != nil { setvbuf(stderr, nil, _IOLBF, 0) }
        if freopen(now.path, "a", stdout) != nil { setvbuf(stdout, nil, _IOLBF, 0) }
    }
}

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

    @Published var controllerName: String?
    @Published var parkourStatus = ""
    @Published var parkourBuilding = false
    @Published var swapAB = false {
        didSet { if swapAB != oldValue { inputManager.swapAB = swapAB } }
    }

    /// The game window's picture: flat (default, easier on the stomach) or with depth.
    @Published var window3D = UserDefaults.standard.bool(forKey: "MarioWindow3D") {
        didSet {
            guard window3D != oldValue else { return }
            UserDefaults.standard.set(window3D, forKey: "MarioWindow3D")
            compositor?.setWindow3D(window3D)
        }
    }

    let inputManager = InputManager()
    let audioOutput = AudioOutput()
    private(set) var optionsManager: SM64OptionsManager?
    private(set) var bridge: SM64Bridge?
    private(set) var gameLoop: GameLoop?
    private(set) var baseZipURL: URL?
    private var compositor: PortalCompositor?
    private var started = false

    init() {
        SessionLog.start()
        swapAB = inputManager.swapAB
        inputManager.onControllerChanged = { [weak self] name in self?.controllerName = name }
    }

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
        comp.onParkour = { [weak self] status, building, events in
            DispatchQueue.main.async {
                guard let self else { return }
                // The running clock is on the panel in the room; here only follow the state.
                if self.parkourBuilding != building || !events.isEmpty || !(status.first?.isNumber ?? false) {
                    if self.parkourStatus != status { self.parkourStatus = status }
                    self.parkourBuilding = building
                }
            }
        }
        comp.setDisplayMode(displayMode)
        comp.setWindow3D(window3D)
        // While the cartridge is closed the game stays paused; stretching it open resumes it.
        if !comp.holdsGamePaused { gameLoop.resume() }
        comp.start()
    }

    func handleImmersiveDismissed() {
        compositor = nil
        parkourBuilding = false
        parkourStatus = ""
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

    func parkour(_ a: PortalCompositor.ParkourAction) { compositor?.perform(a) }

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

                if session.displayMode == .portal {
                    Toggle("3D Window", isOn: $session.window3D)
                        .font(.caption)
                        .fixedSize()
                }

                if session.isImmersiveOpen && session.displayMode == .portal {
                    VStack(spacing: 8) {
                        Text(session.parkourStatus.isEmpty ? "Room Parkour" : "Room Parkour: \(session.parkourStatus)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Button(session.parkourBuilding ? "Done" : "Build") { session.parkour(.toggleBuilding) }
                            Menu("Game levels") {
                                ForEach(ParkourLevel.all, id: \.id) { level in
                                    Button("\(level.id). \(level.name)  (\(String(format: "%.1f x %.1f m", level.size.x, level.size.y)))") { session.parkour(.level(level.id)) }
                                }
                            }
                            Button("Clear", role: .destructive) { session.parkour(.clear) }
                        }
                        .buttonStyle(.bordered)
                        Button("Restart") { session.parkour(.restart) }
                            .buttonStyle(.bordered)
                    }
                }

                HStack(spacing: 12) {
                    Label(session.controllerName ?? "No controller connected", systemImage: "gamecontroller")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Toggle("Swap A/B", isOn: $session.swapAB)
                        .font(.caption)
                        .fixedSize()
                }
            }
        }
        .padding(24)
        // visionOS turns a gamepad's buttons into pinches on whatever the user looks at unless a view claims
        // them; without this the sticks and A of an Xbox / DualSense / Switch controller never reach the game.
        .handlesGameControllerEvents(matching: .gamepad)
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
        .defaultSize(width: 480, height: 540)

        ImmersiveSpace(id: "MarioPortal") {
            CompositorLayer(configuration: PortalLayerConfiguration(optionsManager: session.optionsManager)) { layerRenderer in
                session.attachCompositor(layerRenderer)
            }
        }
        .immersionStyle(selection: .constant(.mixed), in: .mixed)
    }
}
