# FineTune Split Output (AirPods Auto-Switching Fix)

Upstream: FineTune v1.9.0 (commit `06b34ec`, `github.com/ronitsingh10/FineTune`, GPL v3). Patched so that per-app volume control and AirPods automatic switching (Mac ↔ iPad) work at the same time on macOS.

## Problem (measured in the system log)
- macOS gives every app an *implicit* audio session (audiomxd). FineTune's tap aggregate IOProc reads the process tap
  (input) and plays to the device (output) in one process, so audiomxd logged
  `implicit_category":"PlayAndRecord","input_running":true,"output_running":true`, then
  `Bumping the mode to Voice chat for session as session started recording` → AirPods smart-routing score **501**.
- Media is 301. audioaccessoryd refused the iPad: `localAudioCategory 501 incomingAudioCategory 301` →
  `Hijacking is not allowed ... reason LowerPriority`. With FineTune quit the same app scored 301 and switching worked.
- Setting AVAudioSession categories through the ObjC runtime (the class exists on macOS) changed nothing: audiomxd
  keeps using the implicit category derived from which IO directions run.
- Harness (scratch tapprobe.m): input-only process → `Record`, score 200; output-only → `MediaPlayback`, score 201.

## Fix
- FineTune keeps its taps, aggregates and DSP. For a single, non-aggregate output device it switches the tap
  aggregate IOProc's **output streams off** (kAudioDevicePropertyIOProcStreamUsage) and renders into a scratch buffer
  list with the device's output layout, which `SplitSlot.render` appends to a shared-memory ring
  (`FineTune/Audio/Engine/SplitOutput.swift`). FineTune's process is now input-only → `Record`, 200.
- `FineTuneOutputHelper` (this folder, C) is spawned by FineTune (`Contents/Helpers/`), maps the same memory and
  plays each ring with an output-only IOProc per device (mixing all rings of a device) → `MediaPlayback`, 201.
  A device runs only while one of its rings had audible audio in the last 1.5 s (tracked per device), so an idle Mac
  does not hold the AirPods. It exits when FineTune exits; FineTune respawns it if it dies.
- The tapped app keeps its own session/score (media 301), so routing decisions are the same as without FineTune.
- Same clock on both sides: the tap aggregate's clock device is still the output device (a tap-only aggregate ran
  on the host clock, 48000.0 Hz vs the AirPods' clock, so it would drift — not used).
- `AudioProcessMonitor` never taps FineTune's own helper (first test: it did, muting the helper — feedback loop).
- Multi-device output, user aggregates, missing helper, or `defaults write com.finetuneapp.FineTune
  SplitOutputDisabled -bool YES` → FineTune's original direct output path.
- Automatic update checks are forced off (`UpdateManager.swift`): an official update would replace this build.

## Reviews and fixes (2026-11-10)
- Opus 5.5 (max), 14 findings: helper idle-test underflow (the 21:47:35 output restart), helper running input streams
  on mic devices (USB headset → 501 again), no fallback when the helper stops consuming, fixed shm name/size,
  latency drift, start without slots, busy retries, onset loss, spawn attributes, prime size, rate checks.
- Codex (Sol 6.1, xhigh), 9 + 2 findings: slot reuse while the helper may still read it (→ RETIRING state, the helper
  frees a slot after two IOProc cycles of every running device), crossfade finishing before the helper plays the new
  device (→ FineTune waits for the helper's reader-generation echo, ≤700 ms, else direct output), strict input-stream
  check, bypass only when the outputs are really back on, stall detection that also catches short sounds, block-size
  guards, overwrite-while-copying check, per-loop rate checks (also before a device is started), setup/fallback race
  (→ configureOutput and enableDirectOutput serialized; a fallback requested during setup is applied there),
  silent hold after audio stops 1.5 s (Apple WWDC23: < 2 s).
- Each fix rebuilt; tested on the Mac: page-rounded shm size (8,409,088 → 8,421,376 bytes, was a real failure),
  helper kill -9 → respawn in 0.3 s, helper SIGSTOP → heartbeat kill + respawn after 2 s, classification unchanged.

## 2026-11-11: review hardening, two upstream bugs, Zoom
Multiple independent code-review passes caught race conditions, fallback edge cases, and two upstream bugs fixed below.

Shared memory v4 (`/ftsplit4.`, Helper/ft_split_shm.h):
- BUSYSINCE (header 32): the helper's main loop marks its work phase (every HAL call; a Bluetooth AudioDeviceStart/Stop
  can block for seconds), re-stamped per device start/stop, cleared after a fresh heartbeat. FineTune's watchdog reads
  the mark first, then the heartbeat; it excuses a stale heartbeat for up to 8 s of one phase and calls the helper
  healthy only while no phase is older than 300 ms. (An earlier heartbeat thread made a stuck main loop look healthy.)
- PRESTART (slot 360) is a hold set and cleared by FineTune: the helper keeps a device running before audio arrives
  only while it is set (switch target of a tap that was audible within 1.5 s), at most 6 s per generation, so a silent
  device never files an uncontested routing request for long. Restores do not use it.
- ACCEPTEDGEN (slot 364): generation the helper's main loop accepted (rate and layout match). A restore waits for it
  (≤300 ms) and then switches the tap's outputs off; the device starts on audible audio as usual.
- GENSTART (slot 368): write position where a generation starts; a reader seeing a new generation starts there. The
  write position never moves backwards, so an older backlog is never played into a new generation (fallback and
  restore both start a new generation).

Watchdog (SplitOutput.swift), every 0.5 s: supervises from the first spawn attempt (mapping retried, a helper that has
not created the shared memory or reported within 3 s is killed and counted), kill after 4 s of stale heartbeat outside a
HAL phase, failures forgiven after 60 s healthy, give-up after 6 failures (all taps direct) and a retry 10 minutes later.
A ring with sound that nobody has read for 7 s plays directly whatever the helper's state; a ring the healthy helper
does not consume for 1.5 s too. Taps on direct output come back to the helper once it has been healthy for 5 s and the
tap was silent for 1 s (backoff 5 s … 5 min per fallback, forgiven after 10 min on the split path). A tap whose device format
differs from the tap aggregate starts direct and is restored the same way.

Switching (ProcessTapController.swift): a crossfade to a tap that was audible waits for the new tap's first write (2 s,
Bluetooth 3.5 s; not if the app has gone silent) and the helper's echo (700 ms, up to 2 s while the helper is busy).
A new tap that never starts while the old one still plays keeps the old output (`SplitSwitchDeferred`, no destructive
rebuild); no echo → direct output. A destructive switch of an audible tap goes direct if the helper has not played the
new ring after the same wait. Failed destructive switches restore the old callback ID and channel pair (upstream bug:
the old tap was left silent).

Two upstream bugs found through Zoom on 2026-11-11:
- AudioEngine.handleDeviceConnected: when a newly connected device is the highest priority and macOS had already made it
  the default (Bluetooth does; the default change was deferred as "unknown device"), nothing moved the apps that follow
  the default. Their device-stream taps stayed on the old device while the apps moved, so Zoom played on the AirPods
  neither muted nor volume-adjusted (10:25). Now that case routes them (two reconnects measured). A follow-default switch
  that fails no longer leaves the routing table claiming it happened (retried once after 2 s).
- Detection: macOS sent no kAudioProcessPropertyIsRunning (nor IsRunningInput/Output) notification when Zoom started or
  stopped IO (13 listener variants; a 20 ms poll saw every change), so FineTune caught Zoom only at its 10 s periodic
  refresh and a muted Zoom was audible for 8–10 s. kAudioProcessPropertyDevices does notify (Input/Output scopes only,
  registered with the wildcard scope): AudioProcessMonitor listens to both (coalesced 15 ms, FineTune and helper
  excluded). Measured at the 12:00 class: Zoom's IO 11:58:03.835 → FineTune's muted tap active at 11:58:03.894. The 10 s
  periodic refresh of upstream remains the fallback (polling every process at 5 Hz was measured at +6 % of one core in
  coreaudiod, so no faster poll was kept).
- The tap health check now also covers muted apps (upstream skipped them, so a muted app whose tap died was never
  re-tapped) but only apps whose output is running (an input-only app has no tap callbacks).

Zoom on this Mac: FineTune's tap mute does not reach OBS's application capture (the class recording kept about −23 dB
per minute while Zoom was muted). A process using the AirPods microphone is a call for macOS (501) and keeps the AirPods
on the Mac by design, so Zoom is set to the MacBook speaker and microphone, and pinned to the MacBook speaker in FineTune
(a pinned app gets a stereo-mixdown tap that follows the app on any device).

Build: coverage instrumentation off (the project builds Release with ENABLE_CODE_COVERAGE; counters were in every
function, real-time paths included); the script stops if `__llvm_profile` symbols remain or the signature check fails.

## Limits (by design)
- macOS keeps one audio session per process: while any tap uses FineTune's direct output (multi-device output, a user
  aggregate, no free slot, a fallback not restored yet), FineTune's whole process is PlayAndRecord again and AirPods
  switching suffers. Fallbacks come back automatically (see the watchdog); multi-device and aggregate outputs, and taps
  created while the split path could not be set up at all (no ring), stay direct until the tap is recreated. The log
  says so ("Split output not used for …", "… plays directly").
- The first mapping of the shared memory waits on the main thread (normally milliseconds; up to 1 s when the helper
  fails to start, three times at most).
- The helper starts a device when sound arrives (so an idle Mac does not hold the AirPods): the first tens of ms of a
  sound after silence can be cut on Bluetooth (start time minus the ~27 ms jitter buffer). Keeping them would mean up to
  ~100 ms extra latency until the next quiet moment; not done.
- A process tap catches the app's audio only from its creation: the first few tens of ms of an app's sound play
  unprocessed (Zoom: ~60 ms measured). A permanently muted app could be held by a reader-less `.muted` tap instead
  (CATapMuted) — not tried yet.
- Volume-feedback pops (NSSound) play inside FineTune's process; harmless here because the system setting
  "Play feedback when volume is changed" is off on this Mac.
- A manual "Check for Updates" in FineTune would install the official build over this one.

## Results (2026-11-10, AirPods 5 + iPad Pro 13)
- With the patch: FineTune session `Record` 200, helper `MediaPlayback` 201, smart-routing snapshot shows the playing
  app (WebKit/YT Music) at 301. Mac → iPad and iPad → Mac switching both worked, twice in a row.
- Known noise: when FineTune's tap aggregate (re)starts IO it also files a routing request at 200 that is rejected
  while the iPad plays; the app's own 301 request still wins.

## Build / install
`scripts/build-split.sh` builds and stages the app in `~/Library/Caches/finetune-split/stage/FineTune.app`, and `scripts/build-split.sh install` installs it into `/Applications/FineTune.app` (keeping a backup of the official build once at `~/Library/Caches/finetune-split/FineTune-original.app`).
By default, the build uses ad-hoc signing (`CODESIGN_IDENTITY=-`). To preserve macOS Screen & System Audio Recording permission across rebuilds, pass a local self-signed identity via `CODESIGN_IDENTITY` (and optionally `CODESIGN_KEYCHAIN`).

## Rolling back
Quit FineTune, put the official app back (`ditto ~/Library/Caches/finetune-split/FineTune-original.app
/Applications/FineTune.app`, or download v1.9.0 from GitHub), approve audio capture again for it, and give update
checks back to Sparkle: `defaults delete com.finetuneapp.FineTune SUEnableAutomaticChecks` and
`defaults delete com.finetuneapp.FineTune SUAutomaticallyUpdate` (this build writes both as off).
