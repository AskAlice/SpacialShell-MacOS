import AppKit
import OSLog
import OpenTelemetryApi
import QuartzCore
import ScreenCaptureKit
import SpacialShellKit
import SpacialShellPlatform
import SpacialShellProtocol

/// #64's motion, as #65 ruled it: screenshot proxies (mechanism 3b in
/// `2026-09-12-window-animation-feasibility.md`).
///
/// `prepare` captures, per display, a backdrop — the tiling area with the moving windows taken out,
/// so whatever else is there (wallpaper, floating windows, the gaps) stays put — and one image per
/// moving window, then covers the tiling area with them, each window drawn where it was. The store
/// writes the real frames underneath; `play` slides the images to where the real windows now are
/// and drops the overlay on landing, when the pictures sit exactly over the windows they show.
///
/// #77: the pictures are kept. `prefetch` takes the next switches' pictures ahead of time, and the
/// last few prepared sets stay, so a switch whose pictures are already here starts with no capture.
///
/// #97: stale-while-revalidate — a kept set flies however old it is (the prefetch after landing
/// takes it again), and a switch with nothing kept waits at most `captureBudget` for its capture
/// before placing instantly; the late capture still lands in the cache for next time.
///
/// #140: re-tiles (a layout change, a window opening or closing next to the others) fly on the same
/// overlay, under `MotionRules`: a little longer, captured fresh every time, never cached, and
/// without feeding the rail thumbnails. The store only asks with `animate-retile` on.
///
/// The overlay is click-through and never key, like every other panel here. Anything that goes
/// wrong — no Screen Recording grant, reduce-motion, a window ScreenCaptureKit will not hand over —
/// answers "place instantly", which is always safe: the
/// real windows are at real frames the whole time. A second switch while one is in flight drops
/// that flight and animates the new one from where the windows really are.
public final class SwitchOverlay: SwitchAnimator {
    private let stage: Stage

    @MainActor public init() { stage = Stage() }

    public func prepare(_ transitions: [Transition], trace: SpanContext?, since: ContinuousClock.Instant) async -> Bool {
        await stage.prepare(transitions, trace: trace, since: since)
    }
    public func play(trace: SpanContext?) async { await stage.play(trace: trace) }
    public func prefetch(_ predicted: [[Transition]]) async { await stage.prefetch(predicted) }
    public func warm(_ windows: [(ref: SpacialShellProtocol.WindowRef, size: CGSize)]) async {
        await stage.warm(windows)
    }
}

@MainActor
private final class Stage {
    private struct Sprite { let layer: CALayer; let to: CGRect }

    private typealias Key = SwitchPictureKey
    /// Every picture one transition needs; never partial. Immutable, and so is a `CGImage`.
    private struct Pictures: @unchecked Sendable {
        let key: Key; let backdrop: CGImage; let windows: [WindowID: CGImage]; let taken: ContinuousClock.Instant
    }

    private var panels: [NSPanel] = []
    private var reusablePanels: [DisplayID: OverlayPanel] = [:]
    private var sprites: [Sprite] = []
    /// Bumped by every prepare and teardown, so a capture or a landing that belongs to a switch
    /// that has since been dropped does nothing.
    private var token = 0
    private var busy = false
    /// Component-level cache of per-window textures and per-display backdrops: reverse switches
    /// (`Fn+D` then `Fn+A`), rapid multi-step horizontal repeats, and arbitrary tab clicks reuse
    /// cached window and backdrop textures directly instead of re-capturing 5K backdrops per pair.
    private var components = SwitchComponentCache<CGImage>()
    private var prefetchTask: Task<Void, Never>?
    /// A prefetch that arrived mid-flight; it starts once the overlay lands.
    private var pendingPrefetch: [[Transition]]?
    private var pendingWarm: [(ref: SpacialShellProtocol.WindowRef, size: CGSize)] = []
    private var content: (listing: SCShareableContent, at: ContinuousClock.Instant)?
    /// #148: the flight in the air, ended when it lands or is dropped.
    private var playSpan: (any Span)?
    /// #140: the re-tile being measured, only with `SPACIAL_LOG_RETILE=1` (see `RetileProbe`).
    private var probe: RetileProbe?
    /// How long the flight `play` starts lasts: the prepared pass's `MotionRules.duration`.
    private var flight: CFTimeInterval = Stage.duration

    static let log = Logger(subsystem: "sh.emu.SpacialShell", category: "motion")
    /// Test hook (#81), like the Simulator's slow animations: `defaults write sh.emu.SpacialShell
    /// SpacialMotionScale 100` stretches every switch (and its watchdog) 100x, so the e2e suite can
    /// photograph one mid-flight in a guest that cannot record 200 ms of motion. Unset: 1.
    static let scale = max(1, UserDefaults.standard.double(forKey: "SpacialMotionScale"))
    static let duration: CFTimeInterval = seconds(MotionRules([]).duration) * scale
    /// The pictures must not be pulled before the window server has drawn the real windows under
    /// them; the feasibility study's hand-off rule. 200 ms of flight already covers the AX writes.
    // ponytail: fixed hold rather than polling CGWindowList for the landed frame — poll if a seam shows.
    static let landingHold = Duration.milliseconds(30)
    /// An overlay whose `play` never came (its reconcile was superseded) must not outlive it.
    static let watchdog = Duration.seconds(1 * scale)
    /// #97: how long a switch with no kept pictures waits for its capture before placing instantly.
    /// Much longer and the switch reads as firing on key-up. Scaled by the test hook, so a slow
    /// guest still gets its slide.
    static let captureBudget = MotionRules.captureBudget * scale
    /// Reused across switches; `shots` automatically refreshes when a newly opened `CGWindowID` is
    /// absent from the cached listing, avoiding a 35–55 ms `SCShareableContent` LaunchServices pass
    /// on cold switches (#210).
    static let listingFreshFor = Duration.seconds(30)

    /// #148: a child of the reconcile pass that asked for it.
    private static func span(_ name: String, trace: SpanContext?) -> any Span {
        let b = Telemetry.tracer().spanBuilder(spanName: name)
        if let trace { b.setParent(trace) } else { b.setNoParent() }
        return b.startSpan()
    }

    func prepare(_ transitions: [Transition], trace: SpanContext?, since: ContinuousClock.Instant) async -> Bool {
        // A real switch outranks every prefetch.
        prefetchTask?.cancel(); prefetchTask = nil
        let span = Self.span("animation.prepare", trace: trace)
        var outcome = "instant"
        // #97: command to slide (or to instant placement): the delay the key press feels.
        defer {
            span.setAttribute(key: "latency.ms", value: Self.ms(.now - since))
            span.setAttribute(key: "outcome", value: outcome); span.end()
        }
        // A switch that arrives mid-flight drops that flight (its real windows are already at their
        // final frames) and animates from there, never queueing, so the model is never behind the
        // motion. Skipping instead meant the second of two quick presses never animated (#66).
        // ponytail: restart, not a smooth retarget — a held key restarts every repeat and only the
        // last one slides; blend from the in-flight positions if that feels choppy.
        let rules = MotionRules(transitions)
        let kind = rules.kind.rawValue
        let moves = transitions.reduce(0) { $0 + $1.moves.count }
        span.setAttribute(key: "moves", value: moves)
        span.setAttribute(key: "displays", value: transitions.count)
        span.setAttribute(key: "kind", value: kind)
        if busy { teardown(); Self.log.notice("\(kind, privacy: .public) restarted: previous still in flight") }
        if case .instant(let why) = MotionRules.gate(screenRecording: ScreenRecordingAccess.isGranted,
                                                    reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
            outcome = why.rawValue
            Self.log.notice("\(kind, privacy: .public) instant: \(why.rawValue, privacy: .public)")
            return false
        }
        busy = true
        token += 1
        let mine = token
        flight = Self.seconds(rules.duration) * Self.scale

        let probe = RetileProbe.enabled && rules.kind == .retile ? RetileProbe(windows: moves, since: since, flight: flight) : nil
        self.probe = probe
        let started = ContinuousClock.now
        // #97: a kept picture flies whatever its age; the prefetch after landing refreshes stale
        // components. A re-tile is captured fresh every time and never kept (#140: `usesPictureCache`).
        var preBackdrops: [Int: CGImage] = [:]
        var preWindows: [Int: [WindowID: CGImage]] = [:]
        var neededShots = 0
        var foundShots = 0
        if rules.usesPictureCache {
            for (i, t) in transitions.enumerated() {
                neededShots += 1 + t.moves.count
                if let bg = components.backdrop(SwitchBackdropKey(t)) {
                    preBackdrops[i] = bg
                    foundShots += 1
                }
                for m in t.moves {
                    if let wimg = components.window(SwitchWindowKey(id: m.ref.id, size: m.to.size)) {
                        preWindows[i, default: [:]][m.ref.id] = wimg
                        foundShots += 1
                    }
                }
            }
        } else {
            neededShots = transitions.reduce(0) { $0 + 1 + $1.moves.count }
        }
        let allCached = rules.usesPictureCache && foundShots == neededShots
        let hit = allCached ? "hit" : (foundShots == 0 ? "miss" : "partial")
        span.setAttribute(key: "cache", value: hit)

        var capturedPictures: [Pictures]?
        var capture: Duration = .zero
        if allCached {
            let now = ContinuousClock.now
            capturedPictures = transitions.enumerated().compactMap { i, t in
                guard let back = preBackdrops[i] else { return nil }
                return Pictures(key: Key(t), backdrop: back, windows: preWindows[i] ?? [:], taken: now)
            }
            capture = ContinuousClock.now - started
        } else {
            let existingBG = preBackdrops
            let existingWin = preWindows
            // Its own task, so a switch's capture that overruns the budget still lands in the cache.
            // Measure `took` inside the task before hopping back to `@MainActor` so scheduling jitter
            // never discards already-captured frames at ~80.6 ms.
            let job = Task { [weak self] () -> ([Pictures]?, Duration) in
                let t0 = ContinuousClock.now
                guard let self,
                      let got = await self.capture(transitions, rules: rules, existingBackdrops: existingBG,
                                                   existingWindows: existingWin, probe: probe)
                else { return (nil, ContinuousClock.now - t0) }
                let took = ContinuousClock.now - t0
                if rules.usesPictureCache {
                    for (t, p) in zip(transitions, got) {
                        self.components.putBackdrop(SwitchBackdropKey(t), p.backdrop, taken: p.taken)
                        for m in t.moves {
                            if let img = p.windows[m.ref.id] {
                                self.components.putWindow(SwitchWindowKey(id: m.ref.id, size: m.to.size), img, taken: p.taken)
                            }
                        }
                    }
                }
                return (got, took)
            }
            probe?.captureBegan()
            if let outcome = await job.value(within: Self.captureBudget) {
                capturedPictures = outcome.0
                capture = outcome.1
            } else {
                capturedPictures = nil
                capture = ContinuousClock.now - started
            }
        }
        probe?.captureEnded(capture)
        span.setAttribute(key: "capture.ms", value: Self.ms(capture))
        guard mine == token else { outcome = "superseded"; probe?.abandoned(outcome); return false }
        // #97, #140: over the budget, or any picture missing, and the windows are placed instantly.
        let verdictTook: Duration? = allCached ? capture : (capturedPictures != nil ? capture : nil)
        if case .instant(let why) = MotionRules.verdict(took: verdictTook, complete: capturedPictures != nil,
                                                       budget: Self.captureBudget) {
            busy = false
            outcome = why.rawValue
            probe?.abandoned(outcome); self.probe = nil
            Self.log.notice("\(kind, privacy: .public) instant: \(why.rawValue, privacy: .public) (\(moves) moves); capture \(Self.ms(capture), format: .fixed(precision: 1), privacy: .public) ms; latency \(Self.ms(.now - since), format: .fixed(precision: 1), privacy: .public) ms")
            return false
        }
        let pictures = capturedPictures!
        show(transitions, pictures)
        probe?.shown()
        // One frame for the window server to composite the overlay before anything moves under it.
        try? await Task.sleep(for: .milliseconds(16))
        guard mine == token else { outcome = "superseded"; return false }
        outcome = "animating"
        Self.log.notice("\(kind, privacy: .public) animating \(moves) moves on \(transitions.count) display(s); cache \(hit, privacy: .public); capture \(Self.ms(capture), format: .fixed(precision: 1), privacy: .public) ms; latency \(Self.ms(.now - since), format: .fixed(precision: 1), privacy: .public) ms")
        Task { [weak self] in
            try? await Task.sleep(for: Self.watchdog)
            guard let self, self.token == mine else { return }
            self.teardown()
            self.startPrefetch()
        }
        return true
    }

    func play(trace: SpanContext?) {
        guard busy, !sprites.isEmpty else { return }
        let mine = token
        playSpan?.end()
        playSpan = Self.span("animation.play", trace: trace)
        playSpan?.setAttribute(key: "sprites", value: sprites.count)
        probe?.playing(on: panels.first?.contentView)
        CATransaction.begin()
        CATransaction.setAnimationDuration(flight)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1))
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.landingHold)
                guard let self, self.token == mine else { return }
                self.playSpan?.setAttribute(key: "landed", value: true)
                self.probe?.landed(); self.probe = nil
                self.teardown()
                self.startPrefetch()
            }
        }
        for s in sprites { s.layer.frame = s.to }
        CATransaction.commit()
    }

    /// Never while a switch is on screen: a prefetch that arrives mid-flight waits for the landing.
    func prefetch(_ predicted: [[Transition]]) {
        pendingPrefetch = predicted
        if !busy { startPrefetch() }
    }

    func warm(_ windows: [(ref: SpacialShellProtocol.WindowRef, size: CGSize)]) {
        pendingWarm = windows
        if !busy, prefetchTask == nil { startPrefetch() }
    }

    private func teardown() {
        playSpan?.end(); playSpan = nil
        probe?.abandoned("dropped before landing"); probe = nil
        token += 1
        busy = false
        for p in panels { p.orderOut(nil); p.contentView = nil }
        panels = []
        sprites = []
    }

    private static func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }
    private static func seconds(_ d: Duration) -> CFTimeInterval { ms(d) / 1000 }

    // MARK: - cache

    /// Takes whatever the predicted switches (and remaining active-row tabs) lack or hold only
    /// stale (#97: the revalidate half), deduplicating backdrops and windows across all directions
    /// so each unique backdrop or window is captured at most once instead of 4x.
    private func startPrefetch() {
        let predicted = pendingPrefetch ?? []
        let warmList = pendingWarm
        guard !predicted.isEmpty || !warmList.isEmpty else { return }
        pendingPrefetch = nil
        pendingWarm = []
        prefetchTask?.cancel()
        guard ScreenRecordingAccess.isGranted, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        prefetchTask = Task(priority: .utility) { [weak self] in
            guard await CaptureGate.shared.admitsPrefetch else { return }   // #92: never the first capture
            for ts in predicted {
                guard let self, !Task.isCancelled, !self.busy else { return }
                let now = ContinuousClock.now
                var existingBG: [Int: CGImage] = [:]
                var existingWin: [Int: [WindowID: CGImage]] = [:]
                var anyMissing = false
                for (i, t) in ts.enumerated() {
                    let bKey = SwitchBackdropKey(t)
                    if !self.components.needsBackdropRefresh(bKey, now: now), let bg = self.components.backdrop(bKey) {
                        existingBG[i] = bg
                    } else if self.components.needsBackdropRefresh(bKey, now: now) {
                        self.components.triedBackdrop(bKey, at: now)
                        anyMissing = true
                    } else if let bg = self.components.backdrop(bKey) {
                        existingBG[i] = bg
                    }
                    for m in t.moves {
                        let wKey = SwitchWindowKey(id: m.ref.id, size: m.to.size)
                        if !self.components.needsWindowRefresh(wKey, now: now), let img = self.components.window(wKey) {
                            existingWin[i, default: [:]][m.ref.id] = img
                        } else if self.components.needsWindowRefresh(wKey, now: now) {
                            self.components.triedWindow(wKey, at: now)
                            anyMissing = true
                        } else if let img = self.components.window(wKey) {
                            existingWin[i, default: [:]][m.ref.id] = img
                        }
                    }
                }
                guard anyMissing else { continue }
                guard let pictures = await self.capture(ts, rules: MotionRules(ts),
                                                        existingBackdrops: existingBG,
                                                        existingWindows: existingWin), !Task.isCancelled else {
                    if !Task.isCancelled { Self.log.notice("prefetch: \(ts.count) switch(es) not captured") }
                    continue
                }
                for (t, p) in zip(ts, pictures) {
                    self.components.putBackdrop(SwitchBackdropKey(t), p.backdrop, taken: p.taken)
                    for m in t.moves {
                        if let img = p.windows[m.ref.id] {
                            self.components.putWindow(SwitchWindowKey(id: m.ref.id, size: m.to.size), img, taken: p.taken)
                        }
                    }
                }
            }
            guard let self, !Task.isCancelled, !self.busy, !warmList.isEmpty else { return }
            let now = ContinuousClock.now
            let dueWarm = warmList.filter { item in
                let key = SwitchWindowKey(id: item.ref.id, size: item.size)
                guard self.components.needsWindowRefresh(key, now: now) else { return false }
                self.components.triedWindow(key, at: now)
                return true
            }
            guard !dueWarm.isEmpty else { return }
            let warmed = await self.captureWarmWindows(dueWarm)
            guard !Task.isCancelled else { return }
            let taken = ContinuousClock.now
            for (key, img) in warmed {
                self.components.putWindow(key, img, taken: taken)
            }
        }
    }

    /// The window server's listing, reused for `listingFreshFor`.
    private func listing(refresh: Bool) async -> SCShareableContent? {
        if !refresh, let content, ContinuousClock.now - content.at < Self.listingFreshFor { return content.listing }
        guard let listing = await CaptureGate.listing({
            try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        }) else { return nil }
        // #210: no eviction pass here. It resolved every cached key's windows (`captureIDs`: a
        // window-server list and AX reads into other apps) on the main actor, once per key, while
        // a switch waited on its capture budget — a 186 ms capture held a tab click 194 ms.
        content = (listing, .now)
        return listing
    }

    // MARK: - drawing

    private func show(_ transitions: [Transition], _ pictures: [Pictures]) {
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (t, shots) in zip(transitions, pictures) {
            let vp = t.viewport
            let panel = reusablePanels[t.display] ?? OverlayPanel()
            reusablePanels[t.display] = panel
            panel.setFrame(NSRect(x: vp.minX, y: mainHeight - vp.maxY, width: vp.width, height: vp.height),
                           display: false)
            let view = NSView(frame: NSRect(origin: .zero, size: vp.size))
            // Layer-*hosting*: the layer is assigned before `wantsLayer`, so AppKit never touches
            // its geometry, and it keeps Core Animation's bottom-left origin. The AX → layer flip is
            // done explicitly by `local` below. (Setting `isGeometryFlipped` on a layer-*backed*
            // view did not hold — AppKit owns it — and rows travelled the wrong way vertically:
            // Fn+S came in from the top, #66.)
            let root = CALayer()
            view.layer = root
            view.wantsLayer = true
            /// An AX (top-left, global) rect in this layer's bottom-left space.
            func local(_ r: CGRect) -> CGRect {
                CGRect(x: r.minX - vp.minX, y: vp.maxY - r.maxY, width: r.width, height: r.height)
            }
            root.masksToBounds = true
            root.contents = shots.backdrop
            root.contentsGravity = .resize
            for m in t.moves {
                guard let image = shots.windows[m.ref.id] else { continue }
                let layer = CALayer()
                layer.contents = image
                layer.contentsGravity = .resize
                layer.frame = local(m.from)
                root.addSublayer(layer)
                sprites.append(Sprite(layer: layer, to: local(m.to)))
            }
            panel.contentView = view
            panel.orderFrontRegardless()
            panels.append(panel)
        }
        CATransaction.commit()
    }

    // MARK: - capture

    private enum Slot: Sendable { case backdrop(Int), window(Int, WindowID) }
    /// One screenshot to take. Its filter and configuration are built once and then only read, by
    /// the one child task that takes it.
    private struct Shot: @unchecked Sendable { let slot: Slot; let filter: SCContentFilter; let config: SCStreamConfiguration }

    /// Every picture the transitions need, in their order, or nil if any is missing — a window with
    /// no image would pop in at the end instead of sliding, which is worse than no animation at all.
    private func capture(_ transitions: [Transition], rules: MotionRules,
                         existingBackdrops: [Int: CGImage] = [:],
                         existingWindows: [Int: [WindowID: CGImage]] = [:],
                         probe: RetileProbe? = nil) async -> [Pictures]? {
        guard !transitions.isEmpty else { return [] }
        let taken = ContinuousClock.now
        // Only resolve `WindowID`s we actually still need to capture or exclude from a missing backdrop.
        var refsNeeded: [SpacialShellProtocol.WindowRef] = []
        for (i, t) in transitions.enumerated() {
            if existingBackdrops[i] == nil {
                refsNeeded.append(contentsOf: t.moves.map(\.ref) + t.offstage)
            } else {
                for m in t.moves where existingWindows[i]?[m.ref.id] == nil {
                    refsNeeded.append(m.ref)
                }
            }
        }
        // A reused listing can predate a window that has just opened: one retry with a new one.
        var shots: [Shot]?
        for refresh in [false, true] where shots == nil {
            guard let listing = await listing(refresh: refresh) else { return nil }
            let captureIDs = await Self.resolveCaptureIDs(for: refsNeeded.map(\.id), in: listing)
            shots = Self.shots(transitions, in: listing, captureIDs: captureIDs,
                               existingBackdrops: existingBackdrops, existingWindows: existingWindows)
        }
        guard let shots else { return nil }

        // All at once: only the missing backdrop(s) and window(s). Each is timed (#140).
        let measured = probe != nil
        let images: [(Slot, CGImage?, Duration)] = shots.isEmpty ? [] : await withTaskGroup(of: (Slot, CGImage?, Duration).self) { group in
            for s in shots {
                group.addTask {
                    let sp = RetileProbe.signposter
                    let state = measured ? sp.beginInterval("retile.shot", id: sp.makeSignpostID()) : nil
                    let t0 = ContinuousClock.now
                    let image = await CaptureGate.image { try await SCScreenshotManager.captureImage(contentFilter: s.filter, configuration: s.config) }
                    if let state { sp.endInterval("retile.shot", state) }
                    return (s.slot, image, ContinuousClock.now - t0)
                }
            }
            var out: [(Slot, CGImage?, Duration)] = []
            for await r in group { out.append(r) }
            return out
        }
        var backdrops = existingBackdrops, windows = existingWindows
        var freshlyCapturedWindows: [(key: WindowID, value: CGImage)] = []
        for (slot, image, took) in images {
            if case .window = slot { probe?.shot(window: true, took) } else { probe?.shot(window: false, took) }
            guard let image else { return nil }
            switch slot {
            case .backdrop(let i): backdrops[i] = image
            case .window(let i, let id):
                windows[i, default: [:]][id] = image
                freshlyCapturedWindows.append((key: id, value: image))
            }
        }
        // #90: rail hover thumbnails, no extra capture. Not from a re-tile (#140: its CPU hot spot).
        if rules.feedsThumbnails, !freshlyCapturedWindows.isEmpty {
            WindowThumbnails.shared.ingest(freshlyCapturedWindows)
        }
        var out: [Pictures] = []
        for (i, t) in transitions.enumerated() {
            guard let back = backdrops[i] else { return nil }
            out.append(Pictures(key: Key(t), backdrop: back, windows: windows[i] ?? [:], taken: taken))
        }
        return out
    }

    private func captureWarmWindows(_ items: [(ref: SpacialShellProtocol.WindowRef, size: CGSize)]) async -> [(SwitchWindowKey, CGImage)] {
        guard let listing = await listing(refresh: false) else { return [] }
        let captureIDs = await Self.resolveCaptureIDs(for: items.map(\.ref.id), in: listing)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var byID: [CGWindowID: SCWindow] = [:]
        for w in listing.windows where w.owningApplication?.processID != ownPID { byID[w.windowID] = w }
        let defaultScale = NSScreen.main?.backingScaleFactor ?? 2
        var out: [(SwitchWindowKey, CGImage)] = []
        for item in items {
            if Task.isCancelled || busy { break }
            guard let cgID = captureIDs[item.ref.id], let window = byID[cgID] else { continue }
            let config = SCStreamConfiguration()
            config.width = max(1, Int((item.size.width * defaultScale).rounded()))
            config.height = max(1, Int((item.size.height * defaultScale).rounded()))
            config.showsCursor = false
            let filter = SCContentFilter(desktopIndependentWindow: window)
            if let img = await CaptureGate.image({
                try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            }) {
                out.append((SwitchWindowKey(id: item.ref.id, size: item.size), img))
                WindowThumbnails.shared.ingest([(key: item.ref.id, value: img)])
            }
        }
        return out
    }

    /// Resolves `WindowID -> CGWindowID` off `@MainActor` so a slow/wedged app's AX attributes can
    /// never block `@MainActor` during `prepare` or `prefetch` (#233). Cached bindings return in O(1).
    private static func resolveCaptureIDs(for ids: [WindowID], in content: SCShareableContent) async -> [WindowID: CGWindowID] {
        let unique = Array(Set(ids))
        guard !unique.isEmpty else { return [:] }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let scListed: [WindowIdentities.Listed] = content.windows.compactMap { w in
            guard w.isOnScreen, let pid = w.owningApplication?.processID, pid != ownPID else { return nil }
            return WindowIdentities.Listed(id: w.windowID, pid: pid, bounds: w.frame, title: w.title, layer: w.windowLayer)
        }
        // O(1) lock-only check first before spawning a detached task.
        let present = Set(scListed.map(\.id))
        var fast: [WindowID: CGWindowID] = [:]
        fast.reserveCapacity(unique.count)
        var allCached = true
        for id in unique {
            if let cg = WindowIdentities.cachedCaptureID(for: id), present.contains(cg) {
                fast[id] = cg
            } else {
                allCached = false
                break
            }
        }
        if allCached { return fast }
        return await Task.detached(priority: .userInitiated) {
            WindowIdentities.captureIDs(for: unique, listed: scListed.isEmpty ? nil : scListed)
        }.value
    }

    private static func shots(_ transitions: [Transition], in content: SCShareableContent,
                              captureIDs: [WindowID: CGWindowID],
                              existingBackdrops: [Int: CGImage],
                              existingWindows: [Int: [WindowID: CGImage]]) -> [Shot]? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var byID: [CGWindowID: SCWindow] = [:]
        for w in content.windows where w.owningApplication?.processID != ownPID { byID[w.windowID] = w }

        var shots: [Shot] = []
        for (i, t) in transitions.enumerated() {
            let center = CGPoint(x: t.viewport.midX, y: t.viewport.midY)
            guard let display = content.displays.first(where: { $0.frame.contains(center) }) else { return nil }
            let scale = Self.scale(of: display)

            if existingBackdrops[i] == nil {
                let moving = t.moves.compactMap { captureIDs[$0.ref.id].flatMap { byID[$0] } }
                guard moving.count == t.moves.count else { return nil }
                let offstage = t.offstage.compactMap { captureIDs[$0.id].flatMap { byID[$0] } }
                // Also exclude 1pt parked corner slivers so a cached display backdrop stays clean
                // across all switches on that display.
                let parkedSlivers = content.windows.filter { w in
                    guard w.isOnScreen, w.owningApplication?.processID != ownPID else { return false }
                    let inter = w.frame.intersection(t.viewport)
                    return !inter.isNull && inter.width <= 2
                }
                let backdrop = SCStreamConfiguration()
                backdrop.sourceRect = t.viewport.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
                backdrop.width = Int((t.viewport.width * scale).rounded())
                backdrop.height = Int((t.viewport.height * scale).rounded())
                backdrop.showsCursor = false
                shots.append(Shot(slot: .backdrop(i),
                                  filter: SCContentFilter(display: display, excludingWindows: moving + offstage + parkedSlivers),
                                  config: backdrop))
            }

            for m in t.moves {
                if existingWindows[i]?[m.ref.id] != nil { continue }
                guard let cgID = captureIDs[m.ref.id], let window = byID[cgID] else { return nil }
                let targetSize = m.to.size.width > 0 && m.to.size.height > 0 ? m.to.size : window.frame.size
                let config = SCStreamConfiguration()
                config.width = max(1, Int((targetSize.width * scale).rounded()))
                config.height = max(1, Int((targetSize.height * scale).rounded()))
                config.showsCursor = false
                shots.append(Shot(slot: .window(i, m.ref.id), filter: SCContentFilter(desktopIndependentWindow: window),
                                  config: config))
            }
        }
        return shots
    }

    private static func scale(of display: SCDisplay) -> CGFloat {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        }?.backingScaleFactor ?? 2
    }
}

/// The furniture the proxies fly in: click-through, never key, above the tiled windows. It covers
/// only the tiling area, which the rail and bar sit outside of, so it never hides a panel.
private final class OverlayPanel: PanelWindow {
    override init() {
        super.init()
        ignoresMouseEvents = true
    }
}
