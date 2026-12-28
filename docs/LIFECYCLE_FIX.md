# Lifecycle / hang / black-screen fix

> **AI-generated security research.** Owner device + Apple shipped firmware; coordinated
> disclosure. Targets: iPhone 16e (`iPhone17,5`), iOS 27.0 RC `24A435` and iPhone 13 Pro Max
> (`iPhone14,3`), iOS 27.0.1 `24A446`.

## Symptoms

After backgrounding/minimizing lara or triggering lara's Respring, reopening the app could
hang or show a black screen while the system itself stayed alive (no kernel panic). If the
app was killed while the socket-carrier KRW was active, the kernel could also panic in
`sbflush` when the carrier socket was closed with the fake mbuf still installed.

## Root causes

1. **Stuck respring overlay.** `laramgr.respring()` set `showrespring = true` and nothing
   ever reset it. `lara.swift` renders a full-screen `respringview` WKWebView with
   `.brightness(-1.0)` over the whole app; `updateUIView` also reloaded the HTML on every
   SwiftUI update. After SpringBoard respawned, the black overlay remained over the app.
2. **No lifecycle teardown.** `handleScenePhase` only called `mgr.rcdestroy()` when
   `rcready`, and `rcdestroy` ran asynchronously. It never closed the socket-carrier KRW,
   never restored the carrier socket queue/page, and never cleaned up when the app was
   terminated. A suspended/killed app could leave the carrier active and/or leave
   RemoteCall exception state (synthetic thread, original-thread exception actions,
   JOP-disable bit, `task_exc_guard`) attached to SpringBoard, wedging the target UI.
3. **Logger capture interaction.** In autorun modes stdout was redirected to
   `lara_autorun.log`; `Logger.stopcapture()` later restored the original stdout, hiding
   lifecycle diagnostics. The lifecycle test mode now bypasses Logger capture so the
   receipt log stays complete.
4. **RemoteCall init message-ordering race.** During synthetic-thread creation,
   `thread_resume` can make the synthetic thread's guard trap arrive before the original
   thread's return fault at `FAKE_LR`. The old call path assumed the first message was the
   original return fault and misclassified the guard, leaving a broken fallback session.
   `rc_term_resume_synthetic()` now collects both messages by exception type/PC before
   switching threads.

## Fixes

- `laramgr.respring()` now tears down KRW/RemoteCall first, shows the one-shot overlay,
  and auto-clears it after 2 s (also cleared on foreground). `respringview` loads the
  respring HTML only once via a Coordinator.
- Current fork lifecycle (`iPhone14,3 / 24A446`): background/inactive **keeps** exploit
  and RemoteCall state alive — it does not tear down/re-init on every foreground. On
  `scenePhase` `.inactive`/`.background`, `handlebg` parks the socket carrier in an empty,
  kernel-consistent state (`krw_socket_idle`: restores the six `so_rcv` queue words, sees
  `EAGAIN` on peek) so suspension/SIGKILL cannot close a corrupted `sbuf`. On foreground,
  `handleSceneBecameActive` calls `krw_socket_rearm` to reinstall the fake mbuf before any
  tweak runs. The earlier black/unresponsive reopen came from tearing down KRW/RemoteCall
  on background and auto-reinitializing `ds_run()` on foreground.
- Explicit Respring and `UIApplication.willTerminateNotification` still run the full
  synchronous `teardownForLifecycle`/`terminateForLifecycle` path: RemoteCall destroy,
  `ds_fini` → `krw_fini` → `SOCKET_CARRIER DEINIT`, ANE model unload.
- `libkrw.m` keeps `atexit(krw_atexit_cleanup)` and fatal-signal cleanup handlers
  (`SIGSEGV/SIGBUS/SIGILL/SIGTRAP/SIGABRT/SIGTERM/SIGINT`) that restore the socket
  carrier before exit. Removing atexit caused `sbflush` panics when a suspended carrier
  was force-killed; parking it on background closes the remaining SIGKILL path.
- `ds_request_cancel()` / `krw_request_cancel()` cancel an in-flight exploit init loop;
  lifecycle teardown is deferred until `ds_run` exits, preventing carrier/init races.
- `libkrw.m` installs fatal-signal cleanup handlers (`SIGSEGV/SIGBUS/SIGILL/SIGTRAP/
  SIGABRT/SIGTERM/SIGINT`) that call `krw_socket_close()` before `_exit`.
- `ytProc` is created lazily only when the YouTube tweak is invoked (no RemoteCall init at
  app launch).
- RemoteCall destroy keeps target-alive checks (`procbypid` + `proc_task`) before writing
  `task_exc_guard`/thread flags, so a respawned/dead target is never touched.

## Device validation (`slopius/phase27/receipts/`)

- `-lifetest -lifetesttweaks -lifeteststay` background/foreground cycles on 24A446:
  `scene inactive` → `handlebg ... state kept` → `SOCKET_CARRIER IDLE` → `scene active` →
  `SOCKET_CARRIER REARM`; RemoteCall/SpringBoard stayed alive. After backgrounding again,
  SIGKILL (`process terminate --kill`) of lara exited cleanly with device still connected
  and no new panic log (previous build panicked in `sbflush` with `cc 8 mbcnt 0`).
- Respring test path: `mgr.respring()` runs synchronous teardown before showing the
  one-shot overlay; overlay auto-clears after 2 s and on foreground.
- Float dock toggle: enable presents floating dock; disable dismisses/hides window, shows
  stock dock, restores original support IMPs stored in SpringBoard associations (works
  across separate lara launches); screenshots confirm enabled capsule vs stock dock.
- Final device state: iOS 27.0.1 (24A446), booted/unlocked; no new kernel panic after the
  lifecycle fixes (latest panic remains `panic-full-2026-12-27-115128`).
- RemoteCall Customizer respring: SpringBoard crash logs at 12:19–12:21 were
  `EXC_CRASH SIGABRT` in `libobjc getClassFromNamedClassTable` with fake LR `0x401`.
  Opening `RemoteView` ran `icon_labels_hidden` and `floating_dock_enabled` on two
  concurrent global-queue tasks against RemoteCall's single synthetic target thread.
  `rc_term_session_call` is now serialized with a mutex; `-rctparallel` (two pthreads ×
  20 calls each) completed `labels_ok=20 dock_ok=20` with no new SpringBoard crash.
- `-lifetest` background/foreground cycles: `scene inactive` → `perform teardown begin` →
  `cleanupQueue: destroy remote call done` → `ds_fini` → `SOCKET_CARRIER DEINIT PASS
  queue_restored=1` → `scene active` → `SLIDE_CACHE HIT/VERIFIED` → `SOCKET_CARRIER ACTIVE`
  → RemoteCall synthetic switch success. SpringBoard pid stayed stable (`37`).
- Respring test path: `mgr.respring()` runs the same synchronous teardown before showing
  the overlay; overlay is one-shot and auto-cleared.
- Final device state after reboot: iOS 27.0 (24A435), booted/unlocked, no new kernel
  panic (panic count 52; latest is the earlier temporary diagnostic panic 52).


## Additional carrier hardening

- The socket carrier is now guarded by a recursive mutex. Carrier setup,
  teardown, reads and writes cannot interleave, so lifecycle suspension on the
  cleanup queue cannot close fds/unmap the shared page while exploit
  initialization or a RemoteCall worker is still using it.
- Background suspension also sets a carrier-suspended flag. A concurrent
  `krw_init` that reaches socket setup while backgrounded is refused and
  continues on the ANE backend instead of activating a carrier the system may
  kill. Foreground clears the flag; if exploit init finished on ANE or setup
  was skipped, the carrier is restored once (via the `SceneResume` grant) after
  the app is active.
- Status-port session identity now reads the shared CHRemote session's pid and
  monotonic process generation, so a same-SpringBoard background/foreground
  handoff preserves valid identity and a respawn invalidates stale pointers.
- Graceful termination (`willTerminate`) requests cancellation and waits up to
  two seconds for an in-flight `ds_run()` to exit before `ds_fini()`/`krw_fini()`
  runs on the cleanup queue, avoiding an ANE teardown race.
