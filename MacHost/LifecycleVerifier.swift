import Foundation

/// Stage 4 Patch 2 Mac Verification (`MacHost --verify-lifecycle`):
/// Verifies `LayerLifecycleTracker` and `LauncherLifecyclePolicy` state transitions:
/// 1. `running -> paused -> running`: emits `.none`, `.resetAndPause` (once), `.resumeAndResetTiming` (once).
/// 2. Consecutive `.paused`: does not emit duplicate `.resetAndPause`.
/// 3. `running -> invalidated`: emits `.none` (does not double-reset; delegated to `.invalidated` handler).
/// 4. Launcher `scenePhase == .background` with `isImmersiveOpen == true` -> `.ignoreBackgroundWhileImmersive`.
/// 5. Launcher `scenePhase == .background` with `isImmersiveOpen == false` -> `.resetAndPause`.
enum LifecycleVerifier {
    static func run() -> Int32 {
        var failures = 0
        func check(_ cond: Bool, _ msg: String) {
            if cond {
                print("  [PASS] \(msg)")
            } else {
                print("  [FAIL] \(msg)")
                failures += 1
            }
        }

        // 1. running -> paused -> running
        var t1 = LayerLifecycleTracker()
        let a1 = t1.transition(to: .running)
        let a2 = t1.transition(to: .paused)
        let a3 = t1.transition(to: .running)
        check(a1 == .none && a2 == .resetAndPause && a3 == .resumeAndResetTiming,
              "running -> paused -> running produced [\(a1), \(a2), \(a3)] (1 reset+pause, 1 resume)")

        // 2. consecutive paused does not repeat
        var t2 = LayerLifecycleTracker()
        _ = t2.transition(to: .running)
        let p1 = t2.transition(to: .paused)
        let p2 = t2.transition(to: .paused)
        let p3 = t2.transition(to: .paused)
        check(p1 == .resetAndPause && p2 == .none && p3 == .none,
              "consecutive paused produced [\(p1), \(p2), \(p3)] (no duplicate reset/pause)")

        // 3. running -> invalidated does not emit resetAndPause (delegated to existing .invalidated teardown)
        var t3 = LayerLifecycleTracker()
        _ = t3.transition(to: .running)
        let inv = t3.transition(to: .invalidated)
        check(inv == .none,
              "running -> invalidated produced \(inv) (no duplicate reset; handled by .invalidated)")

        // 4. Launcher scenePhase policy
        let bgOpen = LauncherLifecyclePolicy.action(for: .background, isImmersiveOpen: true)
        let bgClosed = LauncherLifecyclePolicy.action(for: .background, isImmersiveOpen: false)
        let actOpen = LauncherLifecyclePolicy.action(for: .active, isImmersiveOpen: true)
        let actClosed = LauncherLifecyclePolicy.action(for: .active, isImmersiveOpen: false)
        check(bgOpen == .ignoreBackgroundWhileImmersive,
              "launcher .background with isImmersiveOpen=true -> \(bgOpen) (does not pause/reset)")
        check(bgClosed == .resetAndPause,
              "launcher .background with isImmersiveOpen=false -> \(bgClosed) (resets and pauses)")
        check(actOpen == .resume && actClosed == .none,
              "launcher .active -> open:\(actOpen), closed:\(actClosed)")

        print("verify_lifecycle: \(failures == 0 ? "PASSED" : "FAILED") (\(failures) failures)")
        return failures == 0 ? 0 : 1
    }
}
