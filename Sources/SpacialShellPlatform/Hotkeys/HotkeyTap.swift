import AppKit
import Carbon.HIToolbox
import CoreGraphics
import SpacialShellKit
import os

/// Spec §6.2, §13. A session-level, active `CGEventTap` that consumes bound chords and passes
/// everything else through untouched.
///
/// **Threading.** The tap runs on its own `Thread` with its own `CFRunLoop`, never the main one.
/// An active tap's callback has a hard deadline (~1 s, tunable by the system): if the run loop
/// servicing the tap is busy when a key arrives, macOS posts `kCGEventTapDisabledByTimeout` and
/// silently stops delivering events. The main run loop of a window manager is exactly the run loop
/// that *will* be busy — it drives AX refresh sessions — so the tap gets a thread of its own whose
/// only job is to answer keystrokes. The callback itself is O(µs): one dictionary lookup under an
/// uncontended lock, then `onCommand`.
///
/// **`onCommand` must not block.** It is called on the tap thread, inside the callback's deadline;
/// it is expected to hand the command off (`Task { await store.run(cmd) }`) and return immediately.
///
/// **Re-enable hygiene.** macOS disables the tap for reasons that are not bugs: a callback that
/// overran once, `kCGEventTapDisabledByUserInput`, sleep, fast user switching, the lock screen.
/// Four things put it back: the in-callback re-enable on the two `tapDisabled*` events, the wake /
/// unlock / session-active notifications, and a 1 s health poll that re-enables and — if the port
/// is truly dead — re-creates the tap, behind a circuit breaker so a permanently revoked grant
/// cannot spin.
///
/// **What it never touches** (ruling 3): the Globe/Fn key tapped alone, `Fn`+F1…F20 (the hardware
/// function row and its system actions), and it never *posts* a synthetic event of any kind — the
/// only two outcomes for an event are "pass through unmodified" and "swallow".
///
/// Lifecycle: `init` → `start()` (main actor, once, throwing) → … → `stop()`. `stop()` is terminal.
public final class HotkeyTap: @unchecked Sendable {
    public enum TapError: Error { case creationFailed }

    private static let log = Logger(subsystem: "sh.emu.SpacialShell", category: "hotkeys")

    private struct RecordingSuppression: Sendable {
        var activeRecorders = 0
        var manualOverride = false
        var isActive: Bool { activeRecorders > 0 || manualOverride }
    }
    private static let recordingSuppression = OSAllocatedUnfairLock(initialState: RecordingSuppression())

    /// True while a shortcut recorder (`ChordRecorder`) is listening for a chord, causing the tap
    /// to pass key events through to the app instead of consuming bound chords.
    public static var isRecordingShortcut: Bool {
        recordingSuppression.withLock { $0.isActive }
    }

    /// Explicitly enables or clears shortcut-recording suppression.
    public static func setRecordingActive(_ active: Bool) {
        recordingSuppression.withLock { state in
            state.manualOverride = active
            if !active { state.activeRecorders = 0 }
        }
    }

    public static func beginRecording() {
        recordingSuppression.withLock { $0.activeRecorders += 1 }
    }

    public static func endRecording() {
        recordingSuppression.withLock { $0.activeRecorders = max(0, $0.activeRecorders - 1) }
    }

    /// Health poll interval; also how long a tap can stay dead before we notice. 1 s, not 5: while
    /// the tap is off, Globe+S goes to Type to Siri (#37), so every second dead is a second in which
    /// Fn+S can open Siri. A healthy poll is one `tapIsEnabled` call.
    private static let healthIntervalSeconds: CFTimeInterval = 1
    /// Ruling 2: a wake re-enable that lands before the window server has finished restoring the
    /// session is a no-op, so wait for it to settle.
    private static let wakeDelaySeconds: TimeInterval = 3
    /// Circuit breaker; see `Breaker`.

    /// `kVK_Function` and the Globe key's own keyDown on Apple keyboards (0xB3). Neither is ever
    /// a chord; both pass through so macOS's own Globe behaviour keeps working.
    private static let functionKeyCode = UInt16(kVK_Function)
    private static let globeKeyCode: UInt16 = 0xB3
    /// F1…F20. `Fn`+these is the hardware function row (brightness, volume, Mission Control…);
    /// binding them would break the keyboard, so they are never looked up.
    private static let functionRow: Set<UInt16> = Set(
        [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
            kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
        ].map { UInt16($0) })

    private let onCommand: @Sendable (Command) -> Void
    /// Never consumes the event. Used for the Command-hold cheatsheet.
    private let onFlags: (@Sendable (CGEventFlags) -> Void)?
    /// Every keyDown, bound or not, before anything else — the "a human did this" signal for
    /// fullscreen focus protection (#28). Same deadline rule as `onCommand`: must not block.
    private let onKeyDown: (@Sendable () -> Void)?
    /// #132: an autorepeat of a bound chord — the chord is being held. The repeat is still
    /// swallowed and never fires the command; this only says it is held (holding Fn+W/S opens the
    /// spatial view). Arrives ~30×/s while held: must hand off and return, like `onCommand`.
    private let onRepeat: (@Sendable (Command) -> Void)?
    /// `SPACIAL_LOG_KEYS=1` logs every keyDown's keycode and flags — the instrument for the
    /// empirical checks in `docs/platform-notes.md`.
    private let logKeys: Bool

    /// One lock over everything mutable. Every hold is a handful of instructions and no callout
    /// happens under it, so the callback's lookup is uncontended in practice.
    private let lock = NSLock()
    private var table: [Chord: Command]
    /// #188 / #242: chords and handlers bound only while modal surfaces (`overview`, `appWindows`,
    /// `spatial`) are open, keyed per surface so closing one never clobbers another.
    private var modalTables: [String: [Chord: Command]] = [:]
    private var modalTableOrder: [String] = []
    private var modalHandlers: [String: @Sendable (CGKeyCode, CGEventFlags) -> Bool] = [:]
    private var modalHandlerOrder: [String] = []
    private var lastFlags: CGEventFlags = []
    private var flagsProvider: @Sendable () -> CGEventFlags = {
        CGEventSource.flagsState(.combinedSessionState)
    }
    private var tapPort: CFMachPort?
    private var source: CFRunLoopSource?
    private var health: CFRunLoopTimer?
    /// Keeps the tap thread's run loop non-empty for the thread's whole life, independent of the
    /// tap. Without it, a re-creation that fails leaves the run loop with nothing to service,
    /// `CFRunLoopRunInMode` returns `.finished`, the thread exits, `runLoop` goes nil — and every
    /// re-arm path is guarded on that run loop, so the hotkeys would be dead until relaunch.
    private var keepAlive: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []
    private var breaker = Breaker()
    private var created = false
    private var started = false
    private var stopping = false
    /// Test seam: makes `createTap()` fail without touching CoreGraphics, so the "what happens
    /// when re-creation fails" path is reachable on a host with no Accessibility grant.
    private var failCreation = false
    /// Test seam: counts re-arm blocks that actually ran on the tap thread.
    private var rearmCount = 0
    /// Signalled by the tap thread on its way out, so `stop()` can be synchronous.
    private let finished = DispatchSemaphore(value: 0)

    /// The re-creation circuit breaker (ruling 2), as a pure state machine so it can be tested
    /// without a tap.
    ///
    /// It counts **consecutive** failures, not failures inside a time window. A window is the
    /// obvious design and it cannot work here: the only thing that drives re-creation is the 5 s
    /// health poll, so any window shorter than 5 s has always pruned every entry by the time the
    /// next attempt arrives and the breaker can never trip.
    struct Breaker: Equatable {
        static let limit = 5
        private(set) var consecutiveFailures = 0
        private(set) var tripped = false

        /// False once the breaker has tripped: stop trying until a wake/unlock resets it.
        var allowsAttempt: Bool { !tripped }

        mutating func recordSuccess() {
            consecutiveFailures = 0
            tripped = false
        }

        /// Returns true when *this* failure is the one that trips the breaker.
        mutating func recordFailure() -> Bool {
            consecutiveFailures += 1
            guard consecutiveFailures >= Self.limit, !tripped else { return false }
            tripped = true
            return true
        }

        /// A wake, unlock or session activation forgives everything: whatever made the tap
        /// unrecreatable (a locked session, a restarting window server) is most likely over.
        mutating func reset() {
            consecutiveFailures = 0
            tripped = false
        }
    }

    /// `table` is empty by default: as a `Watcher`, the tap gets its bindings from `apply`, which runs
    /// before `start`.
    public init(
        table: [Chord: Command] = [:],
        onCommand: @escaping @Sendable (Command) -> Void,
        onFlags: (@Sendable (CGEventFlags) -> Void)? = nil,
        onKeyDown: (@Sendable () -> Void)? = nil,
        onRepeat: (@Sendable (Command) -> Void)? = nil,
    ) {
        self.table = table
        self.onCommand = onCommand
        self.onFlags = onFlags
        self.onKeyDown = onKeyDown
        self.onRepeat = onRepeat
        self.logKeys = ProcessInfo.processInfo.environment["SPACIAL_LOG_KEYS"] == "1"
    }

    public func update(table: [Chord: Command]) {
        lock.lock(); self.table = table; lock.unlock()
    }

    /// #188: backwards-compatible `"default"` modal chord table. Pass `[:]` when the surface closes.
    public func update(modal: [Chord: Command]) {
        update(modal: modal, forKey: "default")
    }

    /// #242: per-surface modal chord table (`"overview"`, `"appWindows"`, `"spatial"`), evaluated
    /// most-recently-registered first before `table`. Pass `[:]` when `key`'s surface closes.
    public func update(modal: [Chord: Command], forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        modalTableOrder.removeAll { $0 == key }
        if modal.isEmpty {
            modalTables.removeValue(forKey: key)
        } else {
            modalTables[key] = modal
            modalTableOrder.append(key)
        }
    }

    /// Backwards-compatible `"default"` modal key handler.
    public var modal: (@Sendable (CGKeyCode, CGEventFlags) -> Bool)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return modalHandlers["default"]
        }
        set {
            setModal("default", newValue)
        }
    }

    /// #242: registers or clears a keyed modal key handler (`true` = consume event, `false` = pass
    /// to remaining modal handlers and chord tables). Multiple surfaces coexist without clobbering.
    public func setModal(_ key: String, _ handler: (@Sendable (CGKeyCode, CGEventFlags) -> Bool)?) {
        lock.lock()
        defer { lock.unlock() }
        modalHandlerOrder.removeAll { $0 == key }
        if let handler {
            modalHandlers[key] = handler
            modalHandlerOrder.append(key)
        } else {
            modalHandlers.removeValue(forKey: key)
        }
    }

    /// Pure: the five modifiers the model knows about, and nothing else. Caps lock, the numeric-pad
    /// flag and the help flag ride along on ordinary keystrokes and must never affect matching.
    ///
    /// Arrow keys (123–126) drop the Fn flag: macOS sets it on *every* arrow keyDown, so keeping
    /// it would make every arrow binding miss (#31). A real Fn+arrow never arrives here as an
    /// arrow — it is remapped below the tap to Home/End/PgUp/PgDn (`docs/platform-notes.md`).
    static func chord(from flags: CGEventFlags, keyCode: UInt16) -> Chord {
        Chord(
            keyCode: keyCode,
            fn: flags.contains(.maskSecondaryFn) && !(123...126).contains(keyCode),
            control: flags.contains(.maskControl),
            option: flags.contains(.maskAlternate),
            shift: flags.contains(.maskShift),
            command: flags.contains(.maskCommand))
    }

    /// Pure: what to do with a keyDown, given whether it is an autorepeat and whether its chord is
    /// bound. `swallow` is "consume the event"; `fire` is "run the command".
    ///
    /// The repeats of a *bound* chord are swallowed, not passed through. Holding Fn+S must not
    /// fire the command 30×/s — but it must not leak a burst of bare `S` into the front app
    /// either, which is what passing the repeats through did: the first keyDown was consumed and
    /// every repeat after it landed in the editor. Unbound chords keep repeating normally, and
    /// the front app still gets the keyUp in both cases.
    static func decision(isRepeat: Bool, bound: Bool) -> (swallow: Bool, fire: Bool) {
        guard bound else { return (swallow: false, fire: false) }
        return (swallow: true, fire: !isRepeat)
    }

    // MARK: - Lifecycle

    /// Spawns the tap thread and waits (briefly) for it to report whether `CGEvent.tapCreate`
    /// succeeded — it fails when the process is not trusted for Accessibility / Input Monitoring,
    /// and the caller needs to know that synchronously to tell the user.
    @MainActor public func start() throws {
        lock.lock()
        if started || stopping { lock.unlock(); return }
        started = true
        lock.unlock()

        // tapCreate is a synchronous kernel call; a second is three orders of magnitude of slack.
        let reported = spawnThread(exitIfCreationFails: true)
        lock.lock()
        let ok = reported && created
        if !ok { stopping = true }
        lock.unlock()
        guard ok else {
            Self.log.error("CGEvent.tapCreate failed — the process is not trusted to observe keys")
            throw TapError.creationFailed
        }
        installObservers()
        Self.log.info("hotkey tap active on its own run loop")
    }

    /// Terminal. Removes the observers, tears the tap down on its own thread and waits for that
    /// thread to exit, so a caller that stops the tap can rely on no further commands arriving.
    public func stop() {
        removeObservers()
        lock.lock()
        let alreadyStopping = stopping
        stopping = true
        let runLoop = self.runLoop
        lock.unlock()
        guard let runLoop, !alreadyStopping else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [self] in
            teardownOnTapThread()
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        CFRunLoopWakeUp(runLoop)
        if finished.wait(timeout: .now() + 1) != .success {
            Self.log.error("hotkey tap thread did not exit within 1 s")
        }
    }

    // MARK: - The tap thread

    /// Returns whether the thread reported back inside the timeout.
    private func spawnThread(exitIfCreationFails: Bool) -> Bool {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in threadMain(ready: ready, exitIfCreationFails: exitIfCreationFails) }
        thread.name = "sh.emu.SpacialShell.hotkeys"
        thread.qualityOfService = .userInteractive
        lock.lock(); self.thread = thread; lock.unlock()
        thread.start()
        return ready.wait(timeout: .now() + 1) == .success
    }

    private func threadMain(ready: DispatchSemaphore, exitIfCreationFails: Bool) {
        let runLoop = CFRunLoopGetCurrent()!
        lock.lock(); self.runLoop = runLoop; lock.unlock()

        let ok = createTap()
        lock.lock(); created = ok; lock.unlock()
        ready.signal()

        // A creation failure *at start* is reported to the caller, which throws — nothing should
        // linger. A creation failure *later* is a different thing entirely: the thread has to stay
        // up so the health poll and the wake/unlock re-arms can keep trying.
        if ok || !exitIfCreationFails {
            installKeepAlive(on: runLoop)
            installHealthTimer(on: runLoop)
            while true {
                lock.lock(); let stopping = self.stopping; lock.unlock()
                if stopping { break }
                // A bounded run keeps the thread responsive to `stopping`. `.finished` should be
                // impossible while the keep-alive source is installed; if it ever happens, put the
                // source back rather than exiting — exiting is what stranded the re-arm paths.
                if CFRunLoopRunInMode(.defaultMode, 60, false) == .finished {
                    Self.log.error("hotkey run loop emptied unexpectedly; re-installing the keep-alive source")
                    installKeepAlive(on: runLoop)
                }
            }
        }

        teardownOnTapThread()
        lock.lock(); self.runLoop = nil; self.thread = nil; lock.unlock()
        finished.signal()
    }

    /// A version-0 source that is never signalled. Its only job is to be there, so the run loop
    /// always has something to service and `CFRunLoopRunInMode` blocks instead of returning
    /// `.finished`. Tap thread only.
    private func installKeepAlive(on runLoop: CFRunLoop) {
        var context = CFRunLoopSourceContext()
        context.perform = { _ in }
        guard let source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context) else {
            Self.log.error("could not create the hotkey run loop's keep-alive source")
            return
        }
        CFRunLoopAddSource(runLoop, source, .commonModes)
        lock.lock()
        let previous = keepAlive
        keepAlive = source
        lock.unlock()
        if let previous { CFRunLoopSourceInvalidate(previous) }
    }

    /// Tap thread only.
    private func createTap() -> Bool {
        lock.lock(); let failCreation = self.failCreation; lock.unlock()
        if failCreation { return false }
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.tapDisabledByTimeout.rawValue)
            | (1 << CGEventType.tapDisabledByUserInput.rawValue)
        // #37: tap at the HID level, ahead of the window server. On macOS 26, Globe+S is Type to
        // Siri's hotkey and the window server fires it (`SiriNCActionHotkeyPress`) before a
        // session-level tap ever sees the key — with Siri's own shortcuts disabled, and the tap
        // healthy, Fn+S still opened Siri. A HID tap swallows the chord before that. It needs the
        // same Accessibility trust; if macOS refuses it anyway, fall back to the session level.
        func make(_ location: CGEventTapLocation) -> CFMachPort? {
            CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: .defaultTap,
                              eventsOfInterest: mask, callback: hotkeyTapCallback,
                              userInfo: Unmanaged.passUnretained(self).toOpaque())
        }
        let hid = make(.cghidEventTap)
        guard let port = hid ?? make(.cgSessionEventTap) else { return false }
        Self.log.notice("hotkey tap at the \(hid != nil ? "HID" : "session (HID refused)", privacy: .public) level")
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        lock.lock(); self.tapPort = port; self.source = source; lock.unlock()
        return true
    }

    private func installHealthTimer(on runLoop: CFRunLoop) {
        let timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault,
            CFAbsoluteTimeGetCurrent() + Self.healthIntervalSeconds,
            Self.healthIntervalSeconds, 0, 0,
        ) { [weak self] _ in self?.healthCheck() }
        CFRunLoopAddTimer(runLoop, timer, .commonModes)
        lock.lock(); health = timer; lock.unlock()
    }

    /// Drops the port and its run loop source **and nothing else** — the health timer and the
    /// keep-alive source must outlive a re-creation, or the first successful re-creation would be
    /// the last one the poll ever notices. Tap thread only; idempotent.
    private func teardownTapOnly() {
        lock.lock()
        let port = tapPort, source = self.source
        tapPort = nil; self.source = nil
        lock.unlock()
        if let source { CFRunLoopSourceInvalidate(source) }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
    }

    /// The terminal teardown: the tap, plus the two things that keep the thread's run loop alive.
    /// Tap thread only; idempotent.
    private func teardownOnTapThread() {
        teardownTapOnly()
        lock.lock()
        let health = self.health, keepAlive = self.keepAlive
        self.health = nil; self.keepAlive = nil
        lock.unlock()
        if let health { CFRunLoopTimerInvalidate(health) }
        if let keepAlive { CFRunLoopSourceInvalidate(keepAlive) }
    }

    /// Drops the current port and makes a new one — the only cure when the port itself is dead
    /// (revoked and re-granted trust, a window-server restart). Tap thread only.
    private func recreateTap() {
        lock.lock(); let allowed = breaker.allowsAttempt; lock.unlock()
        guard allowed else { return }

        teardownTapOnly()
        let ok = createTap()

        lock.lock()
        var tripped = false
        if ok { breaker.recordSuccess() } else { tripped = breaker.recordFailure() }
        lock.unlock()

        if ok {
            Self.log.info("event tap re-created")
            resyncFlags()
            return
        }
        Self.log.error("event tap re-creation failed — Accessibility may have been revoked")
        if tripped {
            Self.log.error(
                "event tap could not be re-created \(Breaker.limit)× in a row; giving up until the next wake or unlock")
        }
    }

    /// The 1 s poll (ruling 2; was 5 s until #37). Cheap when healthy: one `tapIsEnabled` call.
    private func healthCheck() {
        lock.lock()
        let port = tapPort
        let allowed = breaker.allowsAttempt
        let stopping = self.stopping
        lock.unlock()
        guard !stopping else { return }

        if let port {
            if CGEvent.tapIsEnabled(tap: port) { return }
            Self.log.warning("event tap found disabled by the health poll; re-enabling")
            CGEvent.tapEnable(tap: port, enable: true)
            if CGEvent.tapIsEnabled(tap: port) {
                resyncFlags()
                return
            }
        }
        guard allowed else { return }
        recreateTap()
    }

    // MARK: - Wake / unlock / session change

    private func installObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.didWakeNotification, after: Self.wakeDelaySeconds, reason: "wake")
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification, after: 0, reason: "session activation")
        observe(
            DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsUnlocked"),
            after: 0, reason: "screen unlock")
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, after: TimeInterval, reason: String) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            self?.rearm(after: after, reason: reason)
        }
        lock.lock(); observers.append((center, token)); lock.unlock()
    }

    private func removeObservers() {
        lock.lock()
        let observers = self.observers
        self.observers = []
        lock.unlock()
        for (center, token) in observers { center.removeObserver(token) }
    }

    /// A wake or unlock is also the moment to forgive the circuit breaker: whatever made the tap
    /// unrecreatable (a locked session, a restarting window server) is most likely over.
    private func rearm(after delay: TimeInterval, reason: String) {
        perform(after: delay) { [weak self] in
            guard let self else { return }
            lock.lock()
            let stopping = self.stopping
            breaker.reset()
            rearmCount += 1
            lock.unlock()
            guard !stopping else { return }
            Self.log.info("re-arming hotkey tap after \(reason, privacy: .public)")
            healthCheck()
            resyncFlags()
        }
    }

    /// Re-reads live session modifier flags so `onFlags` consumers (`SpatialController`,
    /// `OverviewController`, `CheatSheetController`, `AppWindowSwitcher`) never stay stuck in a
    /// held state if a modifier was released while the tap was disabled or the screen was locked.
    private func resyncFlags() {
        lock.lock()
        let provider = flagsProvider
        lock.unlock()
        let live = provider()
        lock.lock()
        lastFlags = live
        lock.unlock()
        onFlags?(live)
    }

    /// Runs `body` on the tap thread's run loop. `CFRunLoop` is thread-safe for exactly this.
    private func perform(after delay: TimeInterval, _ body: @escaping @Sendable () -> Void) {
        lock.lock()
        let runLoop = self.runLoop
        let stopping = self.stopping
        lock.unlock()
        guard let runLoop, !stopping else { return }
        if delay <= 0 {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, body)
        } else {
            let timer = CFRunLoopTimerCreateWithHandler(
                kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + delay, 0, 0, 0,
            ) { _ in body() }
            CFRunLoopAddTimer(runLoop, timer, .commonModes)
        }
        CFRunLoopWakeUp(runLoop)
    }

    // MARK: - The callback

    /// Called on the tap thread inside macOS's deadline. Everything here is O(µs) and nothing
    /// blocks, awaits or allocates beyond a dictionary lookup.
    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let passThrough = Unmanaged.passUnretained(event)
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            lock.lock(); let port = tapPort; lock.unlock()
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            Self.log.warning(
                "event tap disabled by \(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public); re-enabled")
            resyncFlags()
            return passThrough

        case .keyDown:
            onKeyDown?()
            let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if logKeys {
                Self.log.info(
                    "keyDown code=\(code) flags=0x\(String(flags.rawValue, radix: 16), privacy: .public) repeat=\(isRepeat)")
            }
            if Self.isRecordingShortcut { return passThrough }
            // Ruling 3: never the Globe key itself, never Fn+F1…F20.
            if code == Self.globeKeyCode || code == Self.functionKeyCode { return passThrough }
            let chord = Self.chord(from: flags, keyCode: code)
            if chord.fn && Self.functionRow.contains(code) { return passThrough }

            lock.lock()
            let handlers = modalHandlerOrder.reversed().compactMap { modalHandlers[$0] }
            let modalCommand = modalTableOrder.reversed().compactMap { modalTables[$0]?[chord] }.first
            let command = modalCommand ?? table[chord]
            lock.unlock()

            for handler in handlers {
                if handler(code, flags) { return nil }
            }

            let decision = Self.decision(isRepeat: isRepeat, bound: command != nil)
            guard decision.swallow else { return passThrough }
            guard decision.fire, let command else {
                if isRepeat, let command { onRepeat?(command) }
                return nil
            }
            onCommand(command)
            return nil                                       // consume: the front app never sees it

        case .flagsChanged:
            lock.lock(); lastFlags = event.flags; lock.unlock()
            onFlags?(event.flags)
            return passThrough

        default:
            return passThrough
        }
    }

    // MARK: - Test seams

    /// Starts the tap thread with **no tap**: `createTap()` is forced to fail. That is the only
    /// way to ask the lifecycle question that matters here — "does the thread survive a creation
    /// failure?" — on a machine with no Accessibility grant, where a real tap cannot exist.
    func _testStartWithoutTap() {
        lock.lock()
        guard !started, !stopping else { lock.unlock(); return }
        started = true
        failCreation = true
        lock.unlock()
        _ = spawnThread(exitIfCreationFails: false)
    }

    /// True while the tap thread's run loop is live and reachable.
    func _isThreadAlive() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return runLoop != nil
    }

    /// Runs the re-creation path (with creation failing) *on the tap thread*, and returns once it
    /// has finished — so a test can assert about the state it left behind.
    func _simulateRecreationFailure() {
        let done = DispatchSemaphore(value: 0)
        perform(after: 0) { [weak self] in
            self?.recreateTap()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)
    }

    /// A wake-style re-arm. Asynchronous by nature (it hops to the tap thread), so the counter is
    /// what proves it was not swallowed.
    func _rearm() { rearm(after: 0, reason: "test") }

    func _rearmCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return rearmCount
    }

    func _breakerState() -> Breaker {
        lock.lock(); defer { lock.unlock() }
        return breaker
    }

    func _setFlagsProvider(_ provider: @escaping @Sendable () -> CGEventFlags) {
        lock.lock(); flagsProvider = provider; lock.unlock()
    }

    func _lastFlags() -> CGEventFlags {
        lock.lock(); defer { lock.unlock() }
        return lastFlags
    }
}

/// #172: the runtime's watcher lifecycle. `apply` re-binds the keys; `start` and `stop` are the
/// tap's own. The termination gate also stops the tap directly, first thing and from any thread, so
/// the runtime's later `stop` finds it already stopped.
extension HotkeyTap: Watcher {
    public func apply(_ config: Config) {
        update(table: KeyBindings.table(for: config))
    }
}

/// A `@convention(c)` trampoline; captures nothing, so it converts to `CGEventTapCallBack`.
private func hotkeyTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?,
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    return Unmanaged<HotkeyTap>.fromOpaque(userInfo).takeUnretainedValue().handle(type: type, event: event)
}
