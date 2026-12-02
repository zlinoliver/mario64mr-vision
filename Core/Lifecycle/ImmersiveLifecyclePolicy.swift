import Foundation

/// Pure-Swift mirror of `CompositorServices.LayerRenderer.State` for unit-testable lifecycle transitions.
public enum LayerRunState: String, Equatable, Sendable {
    case paused
    case running
    case invalidated
}

/// Action emitted by `LayerLifecycleTracker` when `LayerRenderer.State` changes.
public enum LayerStateAction: Equatable, Sendable {
    case none
    case resetAndPause
    case resumeAndResetTiming
}

/// Edge-triggered state tracker for `LayerRenderer.State` in `PortalCompositor.renderLoop()`.
/// - `running -> paused` (or initial `paused`): emits `.resetAndPause` once.
/// - consecutive `.paused`: emits `.none` (no duplicate reset/pause).
/// - `paused -> running`: emits `.resumeAndResetTiming` once.
/// - `-> invalidated`: emits `.none` (delegated to the dedicated `.invalidated` teardown path).
public struct LayerLifecycleTracker: Sendable {
    public private(set) var lastState: LayerRunState?

    public init() {
        self.lastState = nil
    }

    public mutating func transition(to newState: LayerRunState) -> LayerStateAction {
        guard newState != lastState else { return .none }
        let previous = lastState
        lastState = newState
        switch newState {
        case .paused:
            return .resetAndPause
        case .running:
            return (previous == .paused) ? .resumeAndResetTiming : .none
        case .invalidated:
            return .none
        }
    }
}

/// Pure-Swift mirror of SwiftUI `ScenePhase` for the launcher window.
public enum LauncherPhase: String, Equatable, Sendable {
    case active
    case inactive
    case background
}

/// Action emitted by `LauncherLifecyclePolicy` for launcher window `scenePhase` changes.
public enum LauncherPhaseAction: Equatable, Sendable {
    case ignoreBackgroundWhileImmersive
    case resetAndPause
    case resume
    case none
}

/// Governs how the launcher window's `scenePhase` affects `GameLoop`.
/// On visionOS, closing the launcher window while the ImmersiveSpace is still open moves only
/// the launcher window to `.background` — the game must keep running untouched.
public enum LauncherLifecyclePolicy {
    public static func action(for phase: LauncherPhase, isImmersiveOpen: Bool) -> LauncherPhaseAction {
        switch phase {
        case .background:
            return isImmersiveOpen ? .ignoreBackgroundWhileImmersive : .resetAndPause
        case .active:
            return isImmersiveOpen ? .resume : .none
        case .inactive:
            return .none
        }
    }
}
