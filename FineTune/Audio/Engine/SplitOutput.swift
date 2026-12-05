// FineTune/Audio/Engine/SplitOutput.swift
//
// Split-output fork patch: split FineTune's audio path into two processes so AirPods auto-switching stays intact.
//
// Why: a process that both reads a process tap (input) and plays to a device (output) is classified by macOS
// (audiomxd) as PlayAndRecord, then bumped to VoiceChat when its input starts ("Bumping the mode to Voice chat
// for session as session started recording"), which gives it AirPods smart-routing score 501. Media is 301, so an
// iPad's hijack request (301) was refused with "LowerPriority" and AirPods automatic switching stopped working while
// FineTune processed anything. Measured: input-only process -> "Record", score 200; output-only process ->
// "MediaPlayback", score 201; the tapped app keeps its own media score, so routing behaves as without FineTune.
//
// So FineTune keeps reading + processing taps (input only: its IOProc's output streams are switched off) and
// writes the processed audio into shared memory; FineTuneOutputHelper (Contents/Helpers) plays it. Layout must
// match Helper/ft_split_shm.h. Disable with: defaults write com.finetuneapp.FineTune SplitOutputDisabled -bool YES
//
// Safety net: a watchdog switches any ring the helper stops consuming to FineTune's original direct output (switching
// the IOProc's output streams back on works on a running IOProc — verified 2026-11-11 with a stand-alone harness, Record
// -> PlayAndRecord -> Record; not yet exercised inside FineTune), never while the helper is restarting, and switches it
// back to the split path once the helper is healthy and the tap is silent. A helper that keeps dying is given up and
// everything plays directly; 10 minutes later new taps try the helper again.
// Reviews 2026-11-10/11: Opus 5.5 (x3), Codex (Sol 6.1) — ~/work/appsettings/finetune-split-reviews.

import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import os

nonisolated final class SplitOutput: @unchecked Sendable {
    static let shared = SplitOutput()

    // MARK: Layout (Helper/ft_split_shm.h)
    static let shmPrefix = "/ftsplit4."
    static let magic: UInt32 = 0x4654_5331
    static let version: UInt32 = 4
    static let slotCount = 32
    static let capFrames = 8192
    static let maxCh = 8
    static let maxStreams = 8
    static let hdrSize = 4096
    static let slotHdrSize = 512
    static let slotStride = slotHdrSize + capFrames * maxCh * 4
    static let shmSize = hdrSize + slotCount * slotStride

    enum Off {
        // header
        static let magic = 0, version = 4, slots = 8, cap = 12, maxCh = 16, helperPID = 20, heartbeat = 24, busySince = 32
        // slot
        static let state = 0, generation = 4, channels = 8, nStreams = 12, sampleRate = 16
        static let writePos = 24, readPos = 32, lastWrite = 40, lastAudible = 48, streamCh = 56, deviceUID = 96
        static let writerFrames = 352, readerGen = 356, prestart = 360, acceptedGen = 364, genStart = 368
    }
    static let stateFree: UInt32 = 0, stateSetup: UInt32 = 1, stateActive: UInt32 = 2, stateRetiring: UInt32 = 3

    private struct WeakSlot { weak var slot: SplitSlot? }

    private let logger = Logger(subsystem: "com.finetuneapp.FineTune", category: "SplitOutput")
    private let lock = NSLock()
    private let shmName = SplitOutput.shmPrefix + String(getpid())
    private var base: UnsafeMutableRawPointer?
    private var helperPID: pid_t = 0
    private var exitSource: DispatchSourceProcess?
    private var nextSlot = 0
    private var slotsReset = false
    private var spawnUptime: TimeInterval = 0
    private var watchdogKilledPID: pid_t = 0
    private var rapidFailures = 0
    private var mapFailures = 0
    private var gaveUp = false
    private var gaveUpAt: TimeInterval = 0
    private var spawnFailed = false            // posix_spawn itself failed: the watchdog retries (re-review m3)
    private var lastSpawnAttempt: TimeInterval = 0
    private var watchdog: DispatchSourceTimer?
    private var healthySinceNs: UInt64 = 0     // watchdog queue: heartbeat continuously fresh since
    private var live: [Int: WeakSlot] = [:]

    var isEnabled: Bool { !UserDefaults.standard.bool(forKey: "SplitOutputDisabled") }

    /// The helper's main loop is in a long work phase (a blocking HAL call such as a Bluetooth AudioDeviceStart):
    /// its echo for a new ring is late, not missing.
    var isHelperBusy: Bool {
        lock.lock()
        let base = self.base
        lock.unlock()
        guard let base else { return false }
        let busy = base.load(fromByteOffset: Off.busySince, as: UInt64.self)
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        return busy > 0 && now >= busy && now - busy < 8_000_000_000
    }

    /// PID of the running FineTuneOutputHelper (0 when none); AudioProcessMonitor excludes it from tapping.
    var helperProcessID: pid_t {
        lock.lock()
        defer { lock.unlock() }
        return helperPID
    }

    private var helperPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/FineTuneOutputHelper").path
    }

    // MARK: Setup

    /// Starts the helper (which creates the shared memory) and maps it. False = use FineTune's original direct output.
    private func ensureStartedLocked() -> Bool {
        // Given up: try again after 10 minutes for new taps (a transient fault must not cost the whole session).
        if gaveUp, ProcessInfo.processInfo.systemUptime - gaveUpAt > 600 {
            gaveUp = false
            rapidFailures = 0
            mapFailures = 0
            logger.notice("Split output: trying the output helper again")
        }
        guard isEnabled, !gaveUp, FileManager.default.isExecutableFile(atPath: helperPath) else { return false }
        if helperPID <= 0 { spawnHelperLocked() }
        guard helperPID > 0 else { return false }
        if base == nil {
            base = Self.mapShared(name: shmName, timeout: 1.0)
            if base == nil {
                mapFailures += 1
                logger.error("Split output: shared memory \(self.shmName, privacy: .public) not available (\(self.mapFailures))")
                if mapFailures >= 3 { giveUpLocked() }
                return false
            }
        }
        guard let base else { return false }
        if !slotsReset {
            for i in 0..<Self.slotCount {
                let s = base + Self.hdrSize + i * Self.slotStride
                s.storeBytes(of: Self.stateFree, toByteOffset: Off.state, as: UInt32.self)
            }
            OSMemoryBarrier()
            slotsReset = true
        }
        startWatchdogLocked()
        return true
    }

    private func giveUpLocked() {
        gaveUp = true
        gaveUpAt = ProcessInfo.processInfo.systemUptime
        if helperPID > 0 { kill(helperPID, SIGTERM) }   // nothing will use it any more
    }

    private static func mapShared(name: String, timeout: TimeInterval) -> UnsafeMutableRawPointer? {
        // shm_open is variadic (unavailable in Swift); without O_CREAT the variadic mode argument is never read,
        // so calling it through a two-argument pointer is ABI-safe. The helper creates and sizes the object.
        typealias ShmOpen = @convention(c) (UnsafePointer<CChar>, Int32) -> Int32
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "shm_open") else { return nil }
        let shmOpen = unsafeBitCast(sym, to: ShmOpen.self)
        let deadline = Date().addingTimeInterval(timeout)
        repeat {   // at least one attempt (timeout 0 = a single non-blocking try)
            let fd = name.withCString { shmOpen($0, O_RDWR) }
            if fd >= 0 {
                var st = stat()
                // macOS rounds shared memory up to whole pages (16 KB): 8,409,088 bytes come back as 8,421,376.
                let sized = fstat(fd, &st) == 0 && Int(st.st_size) >= shmSize
                let p = sized ? mmap(nil, shmSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0) : nil
                close(fd)
                if let p, p != MAP_FAILED {
                    OSMemoryBarrier()
                    if p.load(fromByteOffset: Off.magic, as: UInt32.self) == magic,
                       p.load(fromByteOffset: Off.version, as: UInt32.self) == version,
                       p.load(fromByteOffset: Off.slots, as: UInt32.self) == UInt32(slotCount),
                       p.load(fromByteOffset: Off.cap, as: UInt32.self) == UInt32(capFrames),
                       p.load(fromByteOffset: Off.maxCh, as: UInt32.self) == UInt32(maxCh) {
                        return p
                    }
                    munmap(p, shmSize)
                }
            }
            if Date() >= deadline { break }
            usleep(20_000)
        } while true
        return nil
    }

    private func spawnHelperLocked() {
        let path = helperPath
        var pid: pid_t = 0
        lastSpawnAttempt = ProcessInfo.processInfo.systemUptime
        startWatchdogLocked()   // supervision from the first attempt, mapped or not (re-review 3 Codex F03)
        // Spawned from FineTune's queues: reset the signal mask/handlers (a dispatch thread has SIGTERM etc.
        // blocked), close inherited descriptors, send stdio to /dev/null, and keep the environment.
        var attr: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        posix_spawnattr_init(&attr)
        posix_spawn_file_actions_init(&actions)
        defer {
            posix_spawnattr_destroy(&attr)
            posix_spawn_file_actions_destroy(&actions)
        }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attr, &emptyMask)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for sig in [SIGTERM, SIGINT, SIGHUP, SIGPIPE] { sigaddset(&defaults, sig) }
        posix_spawnattr_setsigdefault(&attr, &defaults)
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)

        // The old helper's heartbeat must not count for the new one (it could be killed before its first loop).
        if let base {
            base.storeBytes(of: UInt64(0), toByteOffset: Off.heartbeat, as: UInt64.self)
            base.storeBytes(of: UInt64(0), toByteOffset: Off.busySince, as: UInt64.self)
            base.storeBytes(of: UInt32(0), toByteOffset: Off.helperPID, as: UInt32.self)
        }
        let args = [path, String(getpid()), shmName]
        let env = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
        var cargs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
        var cenv: [UnsafeMutablePointer<CChar>?] = env.map { strdup($0) } + [nil]
        defer {
            cargs.forEach { free($0) }
            cenv.forEach { free($0) }
        }
        let rc = posix_spawn(&pid, path, &actions, &attr, &cargs, &cenv)
        guard rc == 0 else {
            // Counted like a crash; the watchdog retries, and gives up (direct output) after repeated failures.
            spawnFailed = true
            rapidFailures += 1
            logger.error("Split output: could not start helper (\(rc)), failure \(self.rapidFailures)")
            if rapidFailures >= 6, !gaveUp {
                gaveUp = true
                gaveUpAt = ProcessInfo.processInfo.systemUptime
                DispatchQueue.global(qos: .utility).async { [weak self] in self?.bypassAll() }
            }
            return
        }
        spawnFailed = false
        helperPID = pid
        spawnUptime = ProcessInfo.processInfo.systemUptime
        logger.info("Split output: helper started, pid \(pid)")
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .userInitiated))
        src.setEventHandler { [weak self] in self?.helperExited(pid) }
        src.resume()
        exitSource?.cancel()
        exitSource = src
    }

    private func helperExited(_ pid: pid_t) {
        lock.lock()
        if helperPID == pid { helperPID = 0 }   // first, so nobody signals a reused PID
        let lived = ProcessInfo.processInfo.systemUptime - spawnUptime
        // A hang killed by the watchdog counts as a failure however long it lived (a hang that repeats would
        // otherwise be killed and respawned forever).
        let killed = watchdogKilledPID == pid
        rapidFailures = (lived < 2.0 || killed) ? rapidFailures + 1 : 0
        if rapidFailures >= 6 {
            gaveUp = true
            gaveUpAt = ProcessInfo.processInfo.systemUptime
        }
        let failures = rapidFailures
        let stop = gaveUp
        lock.unlock()
        var status: Int32 = 0
        waitpid(pid, &status, 0)   // blocking call, but it has already exited (that is why we are here): returns at once
        if stop {
            logger.error("Split output: helper keeps failing (status \(status)); split output off, taps play directly")
            bypassAll()
            return
        }
        // The shared memory outlives the helper, so a restarted helper picks up the active slots again.
        let delay = min(0.3 * pow(2.0, Double(max(0, failures - 1))), 10.0)
        logger.error("Split output: helper \(pid) exited (status \(status)), restarting in \(delay, format: .fixed(precision: 1)) s")
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.helperPID <= 0 && !self.gaveUp { self.spawnHelperLocked() }
            self.lock.unlock()
        }
    }

    // MARK: Watchdog

    private func startWatchdogLocked() {
        guard watchdog == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.watchdogTick() }
        timer.resume()
        watchdog = timer
    }

    private func watchdogTick() {
        lock.lock()
        let uptime = ProcessInfo.processInfo.systemUptime
        // A failed posix_spawn left no helper: retry every 3 s while rings exist (counted, see spawnHelperLocked).
        if gaveUp, uptime - gaveUpAt > 600 {
            // Ten minutes after giving up: try the helper again (also without a new tap); taps that went direct at
            // the give-up come back through the normal restore once it is healthy (re-review 3 max MIN-1).
            gaveUp = false
            rapidFailures = 0
            mapFailures = 0
            if helperPID <= 0 { spawnHelperLocked() }
            logger.notice("Split output: trying the output helper again")
        }
        if spawnFailed, helperPID <= 0, !gaveUp, uptime - lastSpawnAttempt > 3.0 {
            spawnHelperLocked()
        }
        if self.base == nil, helperPID > 0, !gaveUp {
            // Not mapped yet (the first claim timed out): one quick try per tick; a helper that has not created the
            // shared memory 3 s after its start is killed (counted) and respawned.
            if let p = Self.mapShared(name: shmName, timeout: 0) {
                self.base = p
                if !slotsReset {
                    for i in 0..<Self.slotCount {
                        p.storeBytes(of: Self.stateFree, toByteOffset: Off.state + Self.hdrSize + i * Self.slotStride, as: UInt32.self)
                    }
                    OSMemoryBarrier()
                    slotsReset = true
                }
            } else if uptime - spawnUptime > 3.0 {
                watchdogKilledPID = helperPID
                kill(helperPID, SIGKILL)
                logger.error("Split output: helper \(self.helperPID) did not provide its shared memory; restarting it")
            }
        }
        let base = self.base
        let pid = helperPID
        let sinceSpawn = uptime - spawnUptime
        let slots = live.values.compactMap { $0.slot }
        let stopped = gaveUp
        lock.unlock()
        guard let base, !stopped else { return }
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        // busy mark first, heartbeat second: the helper writes them in the opposite order at the end of a phase,
        // so "not busy" always comes with the fresh heartbeat (re-review 3 Codex F02)
        let busySince = base.load(fromByteOffset: Off.busySince, as: UInt64.self)
        OSMemoryBarrier()
        let heartbeat = base.load(fromByteOffset: Off.heartbeat, as: UInt64.self)
        let headerPID = base.load(fromByteOffset: Off.helperPID, as: UInt32.self)
        // Only the current helper's heartbeat counts (spawn clears it until the new helper writes its PID).
        let reporting = pid > 0 && headerPID == UInt32(pid) && heartbeat > 0
        let age = reporting && now > heartbeat ? now - heartbeat : 0
        // The helper's main loop marks its work phase; a long one means it is inside a blocking HAL call (Bluetooth
        // AudioDeviceStart/Stop can take seconds): wait for it up to 8 s before calling it a hang.
        let phaseAge: UInt64 = reporting && busySince > 0 && now > busySince ? now - busySince : 0
        let inHALCall = phaseAge > 0 && phaseAge < 8_000_000_000
        // A helper that never reports (stuck before its first loop) or stops reporting is killed; the exit handler
        // respawns it and counts it as a failure, so a helper that keeps hanging is given up (2026-11-11 re-review R01).
        let neverReported = pid > 0 && !reporting && sinceSpawn > 3.0
        if neverReported || (reporting && age > 4_000_000_000 && !inHALCall) {
            lock.lock()
            if helperPID == pid {
                watchdogKilledPID = pid
                kill(pid, SIGKILL)
            }
            lock.unlock()
            logger.error("Split output: helper \(pid) \(neverReported ? "never reported" : "stopped responding", privacy: .public); restarting it")
        }
        slots.forEach { $0.clearSettledPrestart(now: now) }
        // Rings are judged only while the helper is healthy (its main loop runs, not stuck in a HAL call): a restart
        // must win over the (sticky) fallback (2026-11-11 re-review R03).
        let healthy = reporting && age < 1_000_000_000 && sinceSpawn > 1.5 && phaseAge < 300_000_000
        // Starvation net, whatever the helper's state: a ring with sound that nobody has read for 7 s plays directly
        // (helper hung, restarting again and again, or unable to start its device). 7 s leaves room for the normal
        // kill + respawn (~6 s); a ring the helper still plays (another device's IOProc) is never moved
        // (re-reviews max m1, 3 F3). It comes back once the helper is healthy.
        for slot in slots where !slot.isReleased && slot.isStarved(now: now, for: 7_000_000_000) {
            if slot.enableDirectOutput(now: now) {
                logger.error("Split output: ring \(slot.index) has not been played for 7 s; that tap plays directly")
            }
        }
        if !healthy {
            healthySinceNs = 0
            slots.forEach { $0.resetStall(now: now) }
            return
        }
        if healthySinceNs == 0 { healthySinceNs = now }
        let healthyFor = now - healthySinceNs
        if healthyFor >= 60_000_000_000 {
            // A helper that has run cleanly for a minute clears earlier failures; otherwise watchdog kills spread over
            // days would add up to a permanent give-up (re-review M3).
            lock.lock()
            if rapidFailures > 0 { rapidFailures = 0 }
            lock.unlock()
        }
        for slot in slots where !slot.isReleased {
            slot.decayFallbacks(now: now)
            slot.refreshSampleRate()
            if slot.checkStalled(now: now) {
                if slot.enableDirectOutput(now: now) {
                    logger.error("Split output: ring \(slot.index) is not being played; that tap now plays directly")
                } else {
                    logger.error("Split output: ring \(slot.index) is not being played and direct output could not be restored yet; retrying")
                }
            } else if slot.canRestore(now: now, helperHealthyFor: healthyFor) {
                if slot.restoreSplit() {
                    logger.info("Split output: ring \(slot.index) plays through the helper again")
                } else {
                    logger.notice("Split output: ring \(slot.index) stays direct for now (helper did not pick it up)")
                }
            }
        }
    }

    private func bypassAll() {
        lock.lock()
        let slots = live.values.compactMap { $0.slot }
        lock.unlock()
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        for slot in slots where !slot.enableDirectOutput(now: now) {
            logger.error("Split output: could not restore direct output for ring \(slot.index); retrying")
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.bypassAll() }
            return
        }
    }

    fileprivate func forget(_ slot: SplitSlot) {
        lock.lock()
        if live[slot.index]?.slot === slot { live[slot.index] = nil }
        lock.unlock()
    }

    // MARK: Slots

    /// Claims a ring for one tap aggregate. nil = split not possible; the caller keeps the direct output path.
    /// `prestart`: let the helper start the device before audio arrives (crossfade/switch target of an audible tap).
    func claimSlot(deviceUID: String, streamChannels: [Int], sampleRate: Double, prestart: Bool) -> SplitSlot? {
        let total = streamChannels.reduce(0, +)
        guard total > 0, total <= Self.maxCh, streamChannels.count <= Self.maxStreams,
              streamChannels.allSatisfy({ $0 > 0 }), deviceUID.utf8.count < 255 else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard ensureStartedLocked(), let base else { return nil }
        for k in 0..<Self.slotCount {
            let i = (nextSlot + k) % Self.slotCount
            let s = base + Self.hdrSize + i * Self.slotStride
            guard s.load(fromByteOffset: Off.state, as: UInt32.self) == Self.stateFree else { continue }
            nextSlot = (i + 1) % Self.slotCount   // round robin: a released slot is reused as late as possible
            s.storeBytes(of: Self.stateSetup, toByteOffset: Off.state, as: UInt32.self)
            s.storeBytes(of: UInt32(total), toByteOffset: Off.channels, as: UInt32.self)
            s.storeBytes(of: UInt32(streamChannels.count), toByteOffset: Off.nStreams, as: UInt32.self)
            s.storeBytes(of: sampleRate, toByteOffset: Off.sampleRate, as: Double.self)
            for j in 0..<Self.maxStreams {
                let ch = j < streamChannels.count ? UInt32(streamChannels[j]) : 0
                s.storeBytes(of: ch, toByteOffset: Off.streamCh + j * 4, as: UInt32.self)
            }
            let uidBytes = Array(deviceUID.utf8)
            for j in 0..<256 {
                s.storeBytes(of: j < uidBytes.count ? uidBytes[j] : 0, toByteOffset: Off.deviceUID + j, as: UInt8.self)
            }
            // A FREE slot has no reader any more (RETIRING -> FREE waits for that), so a new claim starts both positions
            // at 0: a stale readPos would swallow the start of a short sound (2026-11-11 re-review R05).
            s.storeBytes(of: UInt64(0), toByteOffset: Off.writePos, as: UInt64.self)
            s.storeBytes(of: UInt64(0), toByteOffset: Off.readPos, as: UInt64.self)
            s.storeBytes(of: UInt64(0), toByteOffset: Off.genStart, as: UInt64.self)
            s.storeBytes(of: UInt32(0), toByteOffset: Off.readerGen, as: UInt32.self)
            s.storeBytes(of: UInt64(0), toByteOffset: Off.lastWrite, as: UInt64.self)
            s.storeBytes(of: UInt64(0), toByteOffset: Off.lastAudible, as: UInt64.self)
            s.storeBytes(of: UInt32(0), toByteOffset: Off.writerFrames, as: UInt32.self)
            s.storeBytes(of: UInt32(prestart ? 1 : 0), toByteOffset: Off.prestart, as: UInt32.self)
            var gen = s.load(fromByteOffset: Off.generation, as: UInt32.self) &+ 1
            if gen == 0 { gen = 1 }   // readerGen 0 means "not playing"
            OSMemoryBarrier()
            s.storeBytes(of: gen, toByteOffset: Off.generation, as: UInt32.self)
            OSMemoryBarrier()
            s.storeBytes(of: Self.stateActive, toByteOffset: Off.state, as: UInt32.self)
            let slot = SplitSlot(slot: s, index: i, generation: gen, streamChannels: streamChannels, prestart: prestart)
            live[i] = WeakSlot(slot: slot)
            return slot
        }
        logger.error("Split output: no free slot")
        return nil
    }

    /// Output stream layout (channels per stream) of a device or aggregate.
    static func outputStreamChannels(of deviceID: AudioObjectID) -> [Int] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { Int($0.mNumberChannels) }
    }

    /// Turns every output stream of `procID` on or off (kAudioDevicePropertyIOProcStreamUsage). Returns success.
    @discardableResult
    static func setOutputStreams(on: Bool, aggregateID: AudioObjectID, procID: AudioDeviceIOProcID) -> Bool {
        var streamsAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(aggregateID, &streamsAddress, 0, nil, &size) == noErr else { return false }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        guard count > 0 else { return true }
        let headerSize = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let totalSize = headerSize + count * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: totalSize, alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment)
        defer { raw.deallocate() }
        raw.storeBytes(of: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(count), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for i in 0..<count {
            raw.advanced(by: headerSize + i * MemoryLayout<UInt32>.size).storeBytes(of: UInt32(on ? 1 : 0), as: UInt32.self)
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectSetPropertyData(aggregateID, &address, 0, nil, UInt32(totalSize), raw) == noErr
    }
}

/// One ring in the shared memory, written from one tap aggregate's IOProc (HAL real-time thread).
nonisolated final class SplitSlot: @unchecked Sendable {
    let index: Int
    private(set) var generation: UInt32
    private let slot: UnsafeMutableRawPointer
    private let data: UnsafeMutablePointer<Float>
    private let nStreams: Int
    private let streamCh: UnsafeMutablePointer<Int>
    private let scratch: UnsafeMutableAudioBufferListPointer
    private let maxFrames = 8192
    private var lastFrames = 512
    private let releaseLock = NSLock()
    private var released = false
    /// 1 = this tap plays directly (helper not consuming / output streams could not be switched off). Read on the
    /// HAL thread every cycle; written under releaseLock after the output streams were switched on (or before they
    /// are switched off again on restore).
    private let bypass = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
    /// While bypassed, the HAL thread (noteDirect) stamps the last audible cycle here — kept out of the shared slot so
    /// the helper does not keep the device running for a tap that plays directly (re-review nit).
    private let directAudible = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
    private var pendingRate: Double = 0          // watchdog-only
    private var aggregateID: AudioObjectID = 0
    private var procID: AudioDeviceIOProcID?
    // setup handshake (releaseLock): a fallback requested before the IOProc's output direction was decided is applied
    // by configureOutput instead of racing it
    private var configured = false
    private var directRequested = false
    // fallback bookkeeping (releaseLock)
    private var restorable = true
    private var fallbacks = 0
    private var lastFallbackNs: UInt64 = 0
    private var splitSinceNs: UInt64 = 0       // when this tap last went (back) to the split path
    // PRESTART hold (see ft_split_shm.h): set at claim/restore, cleared by FineTune once settled (any thread)
    private let prestartLock = NSLock()
    private var prestartSetNs: UInt64 = 0
    // watchdog-only state (serial timer queue)
    private var starveRead: UInt64 = 0          // read position at the last tick (starvation net, never reset)
    private var starveMovedNs: UInt64 = 0       // when it last moved (or the ring was created / went split again)
    private var lastSeenRead: UInt64 = 0
    private var progressNs: UInt64 = 0          // when readPos last moved (or the slot was created / judged again)
    private var unconsumedSinceNs: UInt64 = 0   // first tick that saw audible audio newer than progressNs

    fileprivate init(slot: UnsafeMutableRawPointer, index: Int, generation: UInt32, streamChannels: [Int], prestart: Bool) {
        self.slot = slot
        self.index = index
        self.generation = generation
        self.progressNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        self.prestartSetNs = prestart ? self.progressNs : 0
        self.data = (slot + SplitOutput.slotHdrSize).assumingMemoryBound(to: Float.self)
        bypass.initialize(to: 0)
        directAudible.initialize(to: 0)
        nStreams = streamChannels.count
        streamCh = .allocate(capacity: nStreams)
        scratch = AudioBufferList.allocate(maximumBuffers: nStreams)
        for k in 0..<nStreams {
            streamCh[k] = streamChannels[k]
            let bytes = maxFrames * streamChannels[k] * MemoryLayout<Float>.size
            scratch[k] = AudioBuffer(
                mNumberChannels: UInt32(streamChannels[k]),
                mDataByteSize: UInt32(bytes),
                mData: UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
            )
        }
    }

    deinit {
        release()
        for k in 0..<nStreams { scratch[k].mData?.deallocate() }
        free(scratch.unsafeMutablePointer)
        streamCh.deallocate()
        bypass.deallocate()
        directAudible.deallocate()
    }

    // MARK: Output direction

    /// Decides this IOProc's output direction once, before AudioDeviceStart: switches its output streams off (split)
    /// unless a fallback was already requested or that fails, in which case the tap plays directly. Returns true when
    /// the split path is in use.
    func configureOutput(aggregateID: AudioObjectID, procID: AudioDeviceIOProcID?) -> Bool {
        releaseLock.lock()
        defer { releaseLock.unlock() }
        self.aggregateID = aggregateID
        self.procID = procID
        configured = true
        splitSinceNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard !released, !directRequested, let procID,
              SplitOutput.setOutputStreams(on: false, aggregateID: aggregateID, procID: procID) else {
            OSMemoryBarrier()
            bypass.pointee = 1      // output streams are still on: plain direct output
            if directRequested {
                // A direct start (helper unavailable / helper-caused crossfade failure) counts as a fallback, so the
                // watchdog can bring the tap back to the helper later (re-review 3 F1).
                fallbacks = max(fallbacks, 1)
                lastFallbackNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            } else {
                restorable = false  // switching the outputs off failed: don't try again
            }
            return false
        }
        return true
    }

    /// HAL thread: true when this tap must write to the device's own output buffers.
    @inline(__always)
    var isBypassed: Bool { bypass.pointee != 0 }

    /// True once FineTuneOutputHelper has primed and is playing this ring (it echoes the generation).
    var isReaderReady: Bool {
        slot.load(fromByteOffset: SplitOutput.Off.readerGen, as: UInt32.self) == generation
    }

    /// True once the helper's main loop has taken this generation into its mix (rate and layout match).
    var isAccepted: Bool {
        slot.load(fromByteOffset: SplitOutput.Off.acceptedGen, as: UInt32.self) == generation
    }

    var isReleased: Bool {
        releaseLock.lock()
        defer { releaseLock.unlock() }
        return released
    }

    /// True once FineTune's IOProc has written anything into the ring (its aggregate is running).
    var writerStarted: Bool {
        slot.load(fromByteOffset: SplitOutput.Off.writePos, as: UInt64.self) > 0
    }

    /// Ends the PRESTART hold (the helper plays the ring, or the switch is over): the device then runs on audio only.
    func clearPrestart() {
        prestartLock.lock()
        defer { prestartLock.unlock() }
        guard prestartSetNs != 0 else { return }
        prestartSetNs = 0
        slot.storeBytes(of: UInt32(0), toByteOffset: SplitOutput.Off.prestart, as: UInt32.self)
    }

    /// Watchdog: a hold nobody cleared ends once the helper plays the ring or after 6 s.
    func clearSettledPrestart(now: UInt64) {
        prestartLock.lock()
        let since = prestartSetNs
        prestartLock.unlock()
        guard since != 0, isReaderReady || (now > since && now - since > 6_000_000_000) else { return }
        clearPrestart()
    }

    /// Whether audible audio passed through this tap within `seconds`.
    func wasAudible(within seconds: Double) -> Bool {
        let audible = max(slot.load(fromByteOffset: SplitOutput.Off.lastAudible, as: UInt64.self), directAudible.pointee)
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        return audible > 0 && (audible >= now || Double(now - audible) < seconds * 1e9)
    }

    /// Falls back to FineTune's original direct output for this tap (its process is then PlayAndRecord again, but
    /// the app is audible). Output streams first, then the flag, so the IOProc never renders into disabled buffers;
    /// the flag is set only when the streams are really on again (otherwise the caller retries). Serialized with
    /// configureOutput/restoreSplit/release; a request before setup is deferred to configureOutput.
    @discardableResult
    func enableDirectOutput(now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), permanent: Bool = false) -> Bool {
        releaseLock.lock()
        defer { releaseLock.unlock() }
        guard !released else { return false }
        if permanent { restorable = false }
        guard bypass.pointee == 0 else { return true }
        guard configured else {
            directRequested = true   // configureOutput will keep the outputs on and go direct
            return true
        }
        if aggregateID != 0, let procID {
            guard SplitOutput.setOutputStreams(on: true, aggregateID: aggregateID, procID: procID) else { return false }
        }
        OSMemoryBarrier()
        bypass.pointee = 1
        // The writer is idle from now on: a new generation at the current write position makes the helper drop what
        // it had not read yet (it would replay up to ~170 ms under the direct output; re-review 3 N5 / Codex F04).
        startNewGenerationLocked()
        fallbacks += 1
        lastFallbackNs = now
        return true
    }

    /// Watchdog: a bypassed tap may go back to the helper once the helper has been healthy for a while, the tap has
    /// been silent for 1 s (no audible glitch), and its backoff (5 s, 10 s, … 5 min per fallback) has passed.
    func canRestore(now: UInt64, helperHealthyFor: UInt64) -> Bool {
        releaseLock.lock()
        defer { releaseLock.unlock() }
        guard !released, configured, restorable, bypass.pointee != 0, fallbacks > 0 else { return false }
        let backoff = min(UInt64(5_000_000_000) << UInt64(min(fallbacks - 1, 6)), 300_000_000_000)
        guard now > lastFallbackNs, now - lastFallbackNs >= backoff, helperHealthyFor >= 5_000_000_000 else { return false }
        // No IOProc needed: the helper's main loop accepts the ring (ACCEPTEDGEN), so a paused app can be restored
        // too (re-review 3 F2).
        let audible = max(slot.load(fromByteOffset: SplitOutput.Off.lastAudible, as: UInt64.self), directAudible.pointee)
        return audible < now && now - audible >= 1_000_000_000
    }

    /// Starts a new generation at the current write position (caller holds releaseLock; the writer is idle).
    private func startNewGenerationLocked() {
        let writePos = slot.load(fromByteOffset: SplitOutput.Off.writePos, as: UInt64.self)
        slot.storeBytes(of: writePos, toByteOffset: SplitOutput.Off.genStart, as: UInt64.self)
        var gen = generation &+ 1
        if gen == 0 { gen = 1 }
        generation = gen
        OSMemoryBarrier()   // genStart before the generation that refers to it
        slot.storeBytes(of: gen, toByteOffset: SplitOutput.Off.generation, as: UInt32.self)
    }

    /// Watchdog: ten minutes on the split path forgive earlier fallbacks (their backoff would otherwise only grow).
    func decayFallbacks(now: UInt64) {
        releaseLock.lock()
        defer { releaseLock.unlock() }
        guard fallbacks > 0, bypass.pointee == 0, splitSinceNs > 0, now > splitSinceNs,
              now - splitSinceNs > 600_000_000_000 else { return }
        fallbacks = 0
    }

    /// Watchdog: puts a silent bypassed tap back on the split path. New generation (starting where the reader is);
    /// once the helper's main loop has accepted it (ACCEPTEDGEN, ≤300 ms) the output streams are switched off and the
    /// device starts on audible audio as usual. Not accepted → stays direct (and backs off). True = split again.
    func restoreSplit() -> Bool {
        releaseLock.lock()
        guard !released, bypass.pointee != 0, aggregateID != 0, let procID else { releaseLock.unlock(); return false }
        // New generation starting at the current write position: the reader drops anything older (re-reviews max M2c,
        // 3 Codex F04 — the write position itself never moves backwards).
        startNewGenerationLocked()
        OSMemoryBarrier()
        bypass.pointee = 0          // the IOProc writes the ring again (and zeroes the still-enabled outputs)
        releaseLock.unlock()

        // No pre-start: the tap is silent, and starting the device silently would file an uncontested routing
        // request that can take the AirPods from an idle iPad (re-review M4). Wait for the helper's main loop to
        // accept the ring (rate/layout match); the device then starts on audible audio as usual.
        var waitedMs = 0
        while !isAccepted && waitedMs < 300 {
            usleep(10_000)
            waitedMs += 10
        }

        releaseLock.lock()
        defer { releaseLock.unlock() }
        guard !released else { return false }
        // A fallback during the wait (e.g. the helper was given up) already switched the outputs on: keep that
        // (switching them off now would leave the tap silent for good; re-review 3 F6).
        guard bypass.pointee == 0 else { return false }
        if isAccepted, SplitOutput.setOutputStreams(on: false, aggregateID: aggregateID, procID: procID) {
            progressNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            splitSinceNs = progressNs
            unconsumedSinceNs = 0
            return true
        }
        OSMemoryBarrier()
        bypass.pointee = 1          // outputs are still on: direct again
        lastFallbackNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        fallbacks += 1
        return false
    }

    // MARK: Watchdog checks

    /// Watchdog (every 0.5 s): audible audio was written after the helper last consumed anything, and it has not
    /// consumed anything for ~1.5 s since. Remembered until the reader moves, so a short alert sound counts too.
    func checkStalled(now: UInt64) -> Bool {
        guard !isBypassed else { return false }
        let audible = slot.load(fromByteOffset: SplitOutput.Off.lastAudible, as: UInt64.self)
        let read = slot.load(fromByteOffset: SplitOutput.Off.readPos, as: UInt64.self)
        if read != lastSeenRead {
            lastSeenRead = read
            progressNs = now
            unconsumedSinceNs = 0
            return false
        }
        if audible > progressNs && unconsumedSinceNs == 0 { unconsumedSinceNs = now }
        return unconsumedSinceNs != 0 && now > unconsumedSinceNs && now - unconsumedSinceNs >= 1_500_000_000
    }

    /// Watchdog: sound was written within the last second but the read position has not moved for `threshold`.
    func isStarved(now: UInt64, for threshold: UInt64) -> Bool {
        guard !isBypassed else { starveMovedNs = now; return false }
        let read = slot.load(fromByteOffset: SplitOutput.Off.readPos, as: UInt64.self)
        if read != starveRead || starveMovedNs == 0 {
            starveRead = read
            starveMovedNs = now
            return false
        }
        let audible = slot.load(fromByteOffset: SplitOutput.Off.lastAudible, as: UInt64.self)
        let recent = audible > 0 && (audible >= now || now - audible < 1_000_000_000)
        return recent && now > starveMovedNs && now - starveMovedNs >= threshold
    }

    /// Watchdog: while the helper is restarting nothing is judged; start over afterwards.
    func resetStall(now: UInt64) {
        progressNs = now
        unconsumedSinceNs = 0
        lastSeenRead = slot.load(fromByteOffset: SplitOutput.Off.readPos, as: UInt64.self)
    }

    /// Watchdog: keeps the ring's sample rate in step with the aggregate (a non-Bluetooth device may change rate
    /// without FineTune rebuilding the tap); the helper does not play a ring whose rate differs from the device.
    func refreshSampleRate() {
        releaseLock.lock()
        defer { releaseLock.unlock() }
        guard !released, aggregateID != 0 else { return }
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(aggregateID, &address, 0, nil, &size, &rate) == noErr, rate > 0 else { return }
        let current = slot.load(fromByteOffset: SplitOutput.Off.sampleRate, as: Double.self)
        guard abs(rate - current) > 1 else { pendingRate = 0; return }
        // Only a rate seen on two ticks in a row: during a Bluetooth A2DP <-> call switch the aggregate can show the
        // new rate while the ring still holds the old one, which the helper must not start playing (re-review m8).
        if abs(rate - pendingRate) <= 1 {
            slot.storeBytes(of: rate, toByteOffset: SplitOutput.Off.sampleRate, as: Double.self)
            pendingRate = 0
        } else {
            pendingRate = rate
        }
    }

    // MARK: Release

    /// Hands the ring back. Call only after the IOProc that writes it was destroyed. Waits up to 50 ms for the helper
    /// to play what is left (the tail of a fade-out), then marks the slot RETIRING; the helper makes it FREE
    /// (claimable) only after none of its IOProcs can still be reading it.
    func release() {
        releaseLock.lock()
        defer { releaseLock.unlock() }
        guard !released else { return }
        clearPrestart()   // later calls are no-ops (prestartSetNs is 0), so they never touch a reused slot
        released = true
        if !isBypassed && wasAudible(within: 0.5) {
            var waited = 0
            while waited < 50,
                  slot.load(fromByteOffset: SplitOutput.Off.readPos, as: UInt64.self)
                    < slot.load(fromByteOffset: SplitOutput.Off.writePos, as: UInt64.self) {
                usleep(2_000)
                waited += 2
            }
        }
        OSMemoryBarrier()
        slot.storeBytes(of: SplitOutput.stateRetiring, toByteOffset: SplitOutput.Off.state, as: UInt32.self)
        SplitOutput.shared.forget(self)
    }

    // MARK: HAL I/O thread

    /// Lets `process` render this cycle into a scratch buffer list that has the device's output layout (instead of
    /// the device's real output buffers), then appends the result to the ring.
    @inline(__always)
    func render(input: UnsafePointer<AudioBufferList>, process: (UnsafeMutablePointer<AudioBufferList>) -> Void) {
        var frames = 0
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        for buffer in inputs where buffer.mDataByteSize > 0 {
            frames = Int(buffer.mDataByteSize) / (max(1, Int(buffer.mNumberChannels)) * MemoryLayout<Float>.size)
            break
        }
        if frames <= 0 { frames = lastFrames }
        frames = min(frames, maxFrames)
        lastFrames = frames
        for k in 0..<nStreams {
            let bytes = frames * streamCh[k] * MemoryLayout<Float>.size
            scratch[k].mDataByteSize = UInt32(bytes)
            if let p = scratch[k].mData { memset(p, 0, bytes) }
        }
        process(scratch.unsafeMutablePointer)

        let w = slot.load(fromByteOffset: SplitOutput.Off.writePos, as: UInt64.self)
        let mask = UInt64(SplitOutput.capFrames - 1)
        let maxCh = SplitOutput.maxCh
        var peak: Float = 0
        var chOff = 0
        for k in 0..<nStreams {
            let ch = streamCh[k]
            guard let src = scratch[k].mData?.assumingMemoryBound(to: Float.self) else { chOff += ch; continue }
            for f in 0..<frames {
                let dst = data + Int((w &+ UInt64(f)) & mask) * maxCh + chOff
                let s = src + f * ch
                for c in 0..<ch {
                    let v = s[c]
                    dst[c] = v
                    let a = abs(v)
                    if a > peak { peak = a }
                }
            }
            chOff += ch
        }
        slot.storeBytes(of: UInt32(frames), toByteOffset: SplitOutput.Off.writerFrames, as: UInt32.self)
        OSMemoryBarrier()   // samples before position
        slot.storeBytes(of: w &+ UInt64(frames), toByteOffset: SplitOutput.Off.writePos, as: UInt64.self)
        let t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        slot.storeBytes(of: t, toByteOffset: SplitOutput.Off.lastWrite, as: UInt64.self)
        if peak > 1e-5 {
            slot.storeBytes(of: t, toByteOffset: SplitOutput.Off.lastAudible, as: UInt64.self)
        }
    }

    /// While bypassed: notes whether the directly played audio is audible (a restore waits for silence).
    /// Swift-side only; the helper never sees it.
    @inline(__always)
    func noteDirect(_ output: UnsafeMutablePointer<AudioBufferList>) {
        var peak: Float = 0
        for buffer in UnsafeMutableAudioBufferListPointer(output) {
            guard let p = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            for i in 0..<count {
                let a = abs(p[i])
                if a > peak { peak = a }
            }
        }
        if peak > 1e-5 { directAudible.pointee = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    }
}
