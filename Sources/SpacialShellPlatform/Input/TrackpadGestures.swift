import AppKit
import CoreGraphics
import SpacialShellKit
import os

/// #141 (G27): trackpad swipes, watched with public API only — a **listen-only** `CGEvent` tap for
/// `NSEvent.EventType.gesture` events, each turned back into an `NSEvent` for its
/// `allTouches()` (`NSTouch.normalizedPosition`, `phase`). The private MultitouchSupport framework
/// is off the table (project rule: no private API).
///
/// **Why a tap and not `NSEvent.addGlobalMonitorForEvents(matching: .gesture)`.** The global
/// monitor was the plan, and measured on macOS 26.5 it receives *no* gesture events at all: over
/// 4 minutes of trackpad use, 0, while a listen-only tap in the same process received a frame
/// every ~30 ms whenever a finger touched (`docs/platform-notes.md`, check 10). A session-level tap
/// also sees the events aimed at this app (the rail, the tab bar), which a global monitor never does.
///
/// **It only watches.** Listen-only: the tap cannot modify or consume an event, so macOS's own
/// three- and four-finger gestures still fire alongside ours; `checkSystemGestures` reads the trackpad
/// preferences and lists a Problem when they overlap.
///
/// **Threading.** The tap's source is on the main run loop and every method runs on the main
/// thread. A listen-only tap does not hold the event stream while it waits, so a busy main thread
/// only delays recognition, never the trackpad. Per event: one `NSEvent(cgEvent:)`, a handful of
/// touches, a few arithmetic operations (`SwipeRecognizer`). `onSwipe` must only hand the command
/// off, as `HotkeyTap.onCommand` does.
///
/// **What a swipe runs** is `SwipeBindings`' (Kit): three fingers navigate like Fn+W/A/S/D and,
/// with `gesture-layout` (#160), four fingers up/down cycle the layout. Four fingers sideways are a
/// continuous drag (#162): `onDrag` gets `began`, `moved`… and one `ended` at the lift, for the
/// store's border-drag path (`WorldStore.swipeEdge`). After a real lift no frame comes to confirm
/// it, so while a drag is open an empty frame also starts a `liftGrace` timer (`expire`).
///
/// `SPACIAL_LOG_GESTURES=1` logs every frame (finger count, centroid) and every recognized swipe —
/// the instrument for the checks in `docs/platform-notes.md`.
@MainActor
public final class TrackpadGestures {
    private static let log = Logger(subsystem: "sh.emu.SpacialShell", category: "gestures")
    /// Where the trackpad settings are changed; leaving it is when a fix may have happened.
    private nonisolated static let systemSettingsBundleID = "com.apple.systempreferences"

    private let onSwipe: @Sendable (Command) -> Void
    private let onDrag: @Sendable (SwipeDrag) -> Void
    private let problems: ProblemCenter
    private let logFrames: Bool
    private var bindings = SwipeBindings()
    private var recognizer = SwipeRecognizer(bindings: SwipeBindings())
    /// #202: only contacts that move together are fingers; a resting palm or thumb is not.
    private var contacts = ContactFilter()
    private var enabled = false
    private var tapPort: CFMachPort?
    private var source: CFRunLoopSource?
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []
    private var lastFingers = 0
    /// #162: the pending lift check while a drag is open (`expire`).
    private var liftCheck: DispatchWorkItem?

    /// `onSwipe` gets the command a recognized swipe runs, to route exactly as a hotkey's. `onDrag`
    /// (#162) gets each step of a four-finger drag, in order, ending with exactly one `ended`.
    public init(problems: ProblemCenter = .shared, onSwipe: @escaping @Sendable (Command) -> Void,
                onDrag: @escaping @Sendable (SwipeDrag) -> Void = { _ in }) {
        self.problems = problems
        self.onSwipe = onSwipe
        self.onDrag = onDrag
        self.logFrames = ProcessInfo.processInfo.environment["SPACIAL_LOG_GESTURES"] == "1"
    }

    /// Boot and every config change. Installs or removes the tap as `enabled` says, and re-checks
    /// macOS's own gestures (the finger counts decide whether they conflict).
    public func update(enabled: Bool, bindings: SwipeBindings) {
        if bindings != self.bindings {
            reset()   // under the old bindings: an open drag lands before they change
            self.bindings = bindings
            recognizer.fingers = bindings.fingerCounts
            recognizer.dragFingers = bindings.dragFingers
        }
        if enabled != self.enabled {
            self.enabled = enabled
            if enabled { install() } else { uninstall() }
        }
        checkSystemGestures()
    }

    /// Terminal: the tap goes and so does the Problem, which only means something while swipes are on.
    public func stop() {
        enabled = false
        uninstall()
        problems.clear(Problem.Key.gestureConflict)
    }

    // MARK: - The tap

    private func install() {
        let mask: CGEventMask = CGEventMask(1) << CGEventMask(NSEvent.EventType.gesture.rawValue)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: trackpadTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            // Same trust as the hotkey tap: if that one works, this one does.
            Self.log.error("the trackpad gesture tap could not be created; swipes are off")
            return
        }
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        tapPort = port
        self.source = source

        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        observers = [
            (workspace, workspace.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == Self.systemSettingsBundleID else { return }
                MainActor.assumeIsolated { self?.checkSystemGestures() }
            }),
            // Sleep or screen lock can disable a tap; a disabled listen-only tap is otherwise silent forever.
            (workspace, workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reenable() }
            }),
            (workspace, workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reenable() }
            }),
            (distributed, distributed.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reenable() }
            }),
        ]
        Self.log.info("trackpad swipes on: navigation \(self.bindings.navigationFingers) fingers, invert=\(self.bindings.invert), layout \(self.bindings.layoutFingers.map { "\($0) fingers" } ?? "off", privacy: .public)")
    }

    private func uninstall() {
        for (center, token) in observers { center.removeObserver(token) }
        observers = []
        if let tapPort {
            CGEvent.tapEnable(tap: tapPort, enable: false)
            CFMachPortInvalidate(tapPort)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tapPort = nil
        source = nil
        reset()
        lastFingers = 0
    }

    fileprivate func reenable() {
        guard let tapPort, !CGEvent.tapIsEnabled(tap: tapPort) else { return }
        Self.log.notice("re-enabling the trackpad gesture tap")
        CGEvent.tapEnable(tap: tapPort, enable: true)
        reset()
    }

    /// Forgets the gesture in progress. An open drag lands where it last was: frames were missed,
    /// and whatever the fingers did meanwhile is unknown.
    private func reset() {
        liftCheck?.cancel(); liftCheck = nil
        if let end = recognizer.reset() { deliver(.drag(end)) }
        contacts = ContactFilter()
    }

    /// #202: the touches on the trackpad, filtered to the fingers that move together, then recognized.
    fileprivate func handle(_ touches: [TouchContact], time: TimeInterval) {
        handle(contacts.frame(touches, time: time))
    }

    fileprivate func handle(_ frame: TouchFrame) {
        guard enabled else { return }
        if logFrames, frame.fingers != 0 || lastFingers != 0 {
            Self.log.info("gesture frame fingers=\(frame.fingers) centroid=(\(frame.x, format: .fixed(precision: 3)), \(frame.y, format: .fixed(precision: 3)))")
        }
        lastFingers = frame.fingers
        let gesture = recognizer.step(frame)
        // #162: after a real lift no next frame comes to confirm it, so the clock does.
        if frame.fingers == 0, recognizer.isDragging, liftCheck == nil {
            let check = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.liftCheck = nil
                    if let g = self.recognizer.expire(at: ProcessInfo.processInfo.systemUptime) { self.deliver(g) }
                }
            }
            liftCheck = check
            DispatchQueue.main.asyncAfter(deadline: .now() + SwipeRecognizer.liftGrace + 0.01, execute: check)
        } else if frame.fingers != 0 {
            liftCheck?.cancel(); liftCheck = nil
        }
        if let gesture { deliver(gesture) }
    }

    private func deliver(_ gesture: TrackpadGesture) {
        switch gesture {
        case .swipe(let swipe):
            let command = bindings.command(for: swipe)
            if logFrames {
                Self.log.info("swipe recognized: \(swipe.fingers) fingers \(String(describing: swipe.direction), privacy: .public) -> \(command.map { String(describing: $0) } ?? "nothing", privacy: .public)")
            }
            guard let command else { return }
            onSwipe(command)
        case .drag(let drag):
            if logFrames || drag.phase != .moved {
                Self.log.info("drag \(String(describing: drag.phase), privacy: .public): \(drag.fingers) fingers travel \(drag.travel, format: .fixed(precision: 3))")
            }
            guard bindings.dragsEdge(drag) else { return }
            onDrag(drag)
        }
    }

    /// The contacts on the trackpad now: touches that have not ended or been cancelled, and are not
    /// marked resting (a thumb parked on a Magic Trackpad's edge is not part of the swipe). #202:
    /// each keyed by its touch's identity, so `ContactFilter` can tell the movers from a palm.
    public nonisolated static func contacts(_ touches: Set<NSTouch>) -> [TouchContact] {
        touches.filter { NSTouch.Phase.touching.contains($0.phase) && !$0.isResting }.map {
            TouchContact(id: ($0.identity as AnyObject).hash,
                         x: Double($0.normalizedPosition.x), y: Double($0.normalizedPosition.y))
        }
    }

    // MARK: - macOS's own gestures

    /// Lists or clears the conflict Problem. Cheap (two preference domains, five keys each), so it
    /// runs on every config change and whenever System Settings is left.
    public func checkSystemGestures() {
        let system = Self.readSystemGestures()
        if let problem = system.conflict(gestures: enabled, fingers: bindings.navigationFingers, layout: bindings.layout) {
            problems.report(problem)
        } else {
            problems.clear(Problem.Key.gestureConflict)
        }
    }

    /// Read straight from the trackpad drivers' preference domains. Synchronized first: this
    /// process's copy of another app's domain is otherwise cached from the first read. Unsandboxed,
    /// as the app ships; a sandboxed build would read its own container and see nothing.
    public nonisolated static func readSystemGestures() -> TrackpadSystemGestures {
        TrackpadSystemGestures(domains: TrackpadSystemGestures.domains.map { domain in
            let id = domain as CFString
            CFPreferencesAppSynchronize(id)
            var values: [String: Int] = [:]
            for key in TrackpadSystemGestures.keys {
                if let n = CFPreferencesCopyAppValue(key as CFString, id) as? NSNumber { values[key] = n.intValue }
            }
            return values
        })
    }
}

/// #172: the runtime's watcher lifecycle. `apply` installs or removes the tap, so `start` has
/// nothing left to do.
extension TrackpadGestures: Watcher {
    public func apply(_ config: Config) {
        update(enabled: config.gestures, bindings: SwipeBindings(config: config))
    }

    public func start() {}
}

/// A C callback: it cannot capture, so `TrackpadGestures` rides in `userInfo`. The source is on the
/// main run loop, so this runs on the main thread. Listen-only: the event is returned untouched and
/// the return value is ignored anyway.
private func trackpadTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?,
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let gestures = Unmanaged<TrackpadGestures>.fromOpaque(userInfo).takeUnretainedValue()
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        MainActor.assumeIsolated { gestures.reenable() }
    default:
        guard let ns = NSEvent(cgEvent: event), ns.type == .gesture else { break }
        let touches = TrackpadGestures.contacts(ns.allTouches()), time = ns.timestamp
        MainActor.assumeIsolated { gestures.handle(touches, time: time) }
    }
    return Unmanaged.passUnretained(event)
}
