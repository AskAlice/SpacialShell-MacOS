import Foundation
import OpenTelemetryApi
import os
import SpacialShellProtocol

public actor WorldStore {
    /// Model membership changes only (adopt, fullscreen, retire, vanish): rare, and the one trail that
    /// answers "where did that window go?" after the fact.
    private static let log = Logger(subsystem: "sh.emu.SpacialShell", category: "store")
    public private(set) var world: World
    private let backend: any WindowBackend
    private var config: Config { didSet { layouts = LayoutCatalogue(config: config) } }
    /// #9: the layout ids' meaning, rebuilt whenever the config is — the one place every
    /// `Reconciler.desired` call and `commandEnvironment` here gets it from.
    private var layouts: LayoutCatalogue
    /// Unresolved layout ids already logged: once per id, not once per reconcile (design §8).
    private var loggedUnresolved: Set<LayoutID> = []
    private let zeroSliverBundleIDs: Set<String>
    /// M2 design "Store→UI/IPC feed": the world and its `ShellSnapshot`, in the same instant.
    /// Deduped — an unchanged world with an equivalent snapshot is not published again, so the 2 s
    /// backstop and a title that did not really change wake nobody (#110).
    private let onChange: @Sendable (World, ShellSnapshot) -> Void
    private var lastPublished: (world: World, snapshot: ShellSnapshot)?
    private var lastPublishedInputs: (recordsVersion: UInt64, displays: [DisplayInfo], config: Config, appNames: [Int32: String], locked: Bool)?
    private var publishGeneration: UInt64 = 0

    private var displays: [DisplayInfo] = []
    /// #171: what every command run here reads besides the world, from the config, layouts and
    /// displays as they stand. Computed, so it cannot fall behind any of them; the one place a
    /// `CommandRunner.run` call here gets its environment from.
    private var commandEnvironment: CommandEnvironment {
        CommandEnvironment(config: config, layouts: layouts, displays: displays)
    }
    /// #174: what the store knows of each window beyond the model, one record per window, so a
    /// vanished window is forgotten in one place (`forget`) and a retired one in one other (`retire`).
    private var records = WindowRecords()
    /// #169: our writes, and what their echoes taught us — refusals (#125, #164) and unmovable
    /// sheets (#165). Every move or resize report is read here first.
    private var echoes = WindowEchoes()
    /// #110: `appName` by pid, replaced wholesale by each refresh's app list.
    private var appNames: [Int32: String] = [:]
    /// Where each app's windows belong: bundle id → workspace id. Seeded from the state file at
    /// boot so a relaunch puts windows back, then kept current by every reconcile, so an app that
    /// is quit and reopened mid-session also comes back to where the user last had it.
    private var placements: [String: UUID]
    /// #98: apps the user moved as a whole (Fn+Shift+Option+W/S, Option+drop). Their placement is
    /// an explicit choice, so it beats category routing (#74) for their new windows from then on.
    /// ponytail: nothing clears it yet; "reset placement" is meant to, and does not exist yet.
    private var movedApps: Set<String>
    /// #170: our raises, our commands' focus moves and the human's input, and what each focus or
    /// activation report means against them (#67, #69, #84, #28). Shares the store's clock.
    private var focusEchoes: FocusEchoes
    /// #222: what a rail preview shows while it is peeked, sent when it changes.
    private let onPeek: @Sendable (PeekPreview?) -> Void
    private var shownPeek: PeekPreview?
    /// #195: the windows holding a focused password field, by their root (a sheet shows with its
    /// owner), as `SecureInputWatcher` last reported them; the reconciler keeps them out of the
    /// corners (`Reconciler.desired`'s `prompts`). Kept as reported, whether placed yet or not:
    /// each pass uses the ones in a row. `promptsRaised`: those raised since the last focus raise.
    /// `promptHomes`: where a prompt brought out of a corner was before it was parked, so parking it
    /// again keeps that, not the centred frame, for when its row comes back.
    private var prompts: Set<WindowRef> = []
    private var promptsRaised: Set<WindowRef> = []
    private var promptHomes: [WindowRef: CGRect] = [:]
    private let now: @Sendable () -> ContinuousClock.Instant
    /// #64: draws each switch as motion; nil (tests, headless) places instantly.
    private let animator: (any SwitchAnimator)?
    /// What each display's tiling showed at the end of the last reconcile — the "before" of the
    /// next switch.
    private var lastShown: [DisplayID: ShownRow] = [:]
    private var locked = false
    /// #190: `stop()` was called; nothing is written from here on.
    private var stopped = false
    /// #190: parks sent and not yet answered. A park `stop()` cuts off still lands, and nothing
    /// would record it, so the export counts these as parked.
    private var parking: Set<WindowRef> = []
    /// Bumped by every `reconcile()`; an in-flight pass abandons itself once a newer pass has started.
    /// Only a *newer reconcile* invalidates a plan — early-return event paths (intent echoes, locked,
    /// floating/unknown moves) must not abort a multi-write plan that is already in flight.
    private var generation = 0
    private var eventTask: Task<Void, Never>?
    private var started = false
    /// See `applySnapshot`: the boot reservations are retired after the first snapshot.
    private var reservationsExpired = false
    /// #13, the crowd rule's "at launch": the first snapshot, plus any app whose windows are first
    /// seen within this long of `start()` — login items and macOS's "reopen windows" trickle in
    /// after the shell is up, and they are exactly the apps that arrive with dozens of windows.
    /// After it, nothing is swept up: an app opened mid-session lands by the ordinary rules.
    static let launchWindow = Duration.seconds(10)
    /// #216: how long after `start()` a restored placeholder keeps its unseen slot for a window of
    /// its app to come back to. After a reboot, login items and macOS's "reopen windows" can take a
    /// minute or more on a loaded machine; after this, an app that has not come back has lost its slot.
    public static let placeholderGrace = Duration.seconds(180)
    /// #247: how long an optimistically closed tab stays hidden while the app finishes closing it;
    /// if the window still exists after this window, its tab is restored onto the tab bar.
    public static let defaultCloseGrace = Duration.milliseconds(1500)
    private let closeGrace: Duration
    private var placeholdersExpired = false
    private var startedAt: ContinuousClock.Instant?
    /// Bundle ids that have shown a window this session. The crowd rule looks only at an app's
    /// first appearance, so later windows of an app are never swept into a workspace of their own.
    private var seenApps: Set<String> = []
    /// #148: nil means the global provider — a no-op until the app registers the SDK. Tests pass
    /// their own, so they never race each other over the global.
    private let tracerProvider: (any TracerProvider)?
    private var tracer: any Tracer { Telemetry.tracer(tracerProvider) }

    /// #108: where the left button is held down, from its `pointerDown` to its `pointerUp`.
    private var pointerDown: CGPoint?
    /// #108: the tiled window being dragged by its title bar, where on it the hand holds it, and
    /// the tile it would land on. The reconciler leaves it where the hand has it until the drop.
    private struct Drag { let ref: WindowRef; let grab: CGVector; var target: WindowRef? }
    private var drag: Drag?
    /// Every tile a drop can land on, as the last reconcile framed it (`DropTarget.tiles`). Not in
    /// `WindowRecord` (#174): rebuilt whole by every pass, so a vanished window is gone from the next.
    private var tiles: [WindowRef: CGRect] = [:]
    /// #108: the drop target's frame (top-left global) for the indicator panel; nil hides it.
    private let onDropTarget: @Sendable (CGRect?) -> Void

    /// #113, #162, #173: the border or four-finger edge in the hand, and every border a press can
    /// take. It decides; the store lays out, highlights and settles. Moves arrive far faster than
    /// frames can be written, so a pump lays out only the newest (`pumpGrab`).
    private var edgeDrag = EdgeDrag()
    private var pump: Task<Void, Never>?
    private var hovered: CGRect?
    /// #113: the hovered or grabbed border's highlight (top-left global); nil hides it.
    private let onBorder: @Sendable (CGRect?) -> Void
    /// #135: what the pointer can focus, for focus-follows-mouse; sent on publish when it changed.
    private let onPointerTargets: @Sendable (PointerTargets) -> Void
    private var lastTargets: PointerTargets?
    /// #135: which window is over which, front to back, as far as the model can tell: the order
    /// focus landed on them (`PointerTargets.restack`). Kept on every publish, which drops windows
    /// the model no longer has; an order across windows, not a fact of one, so not in `WindowRecord`.
    private var stacking: [WindowRef] = []
    /// #236: background native macOS window tabs mapped to their tab group's managed representative.
    private var nativeTabLeaders: [WindowRef: WindowRef] = [:]
    /// #247: windows optimistically removed on `.close` while waiting for the app to tear them down.
    private struct PendingClose {
        let ref: WindowRef
        let expiresAt: ContinuousClock.Instant
        let wasEphemeral: Bool
        let screen: DisplayID
        let workspace: Workspace?
        let workspaceIndex: Int
        let windowIndex: Int
        let nextNeighbor: WindowRef?
        let isFloating: Bool
        let isPinned: Bool
        let placeholderRef: WindowRef?
        let parent: WindowRef?
        let attachedChildren: [(ref: WindowRef, floating: Bool)]
        let wasFocused: Bool
        var timer: Task<Void, Never>?
    }
    private var pendingCloses: [WindowRef: PendingClose] = [:]

    public init(backend: any WindowBackend, config: Config, world: World?, zeroSliverBundleIDs: Set<String>,
                placements: [String: UUID] = [:], movedApps: Set<String> = [],
                closeGrace: Duration = WorldStore.defaultCloseGrace,
                now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
                animator: (any SwitchAnimator)? = nil,
                tracerProvider: (any TracerProvider)? = nil,
                onDropTarget: @escaping @Sendable (CGRect?) -> Void = { _ in },
                onBorder: @escaping @Sendable (CGRect?) -> Void = { _ in },
                onPointerTargets: @escaping @Sendable (PointerTargets) -> Void = { _ in },
                onPeek: @escaping @Sendable (PeekPreview?) -> Void = { _ in },
                onChange: @escaping @Sendable (World, ShellSnapshot) -> Void) {
        self.onDropTarget = onDropTarget
        self.onBorder = onBorder
        self.onPointerTargets = onPointerTargets
        self.onPeek = onPeek
        self.closeGrace = closeGrace
        self.now = now
        self.focusEchoes = FocusEchoes(now: now)
        self.tracerProvider = tracerProvider
        self.animator = animator
        self.layouts = LayoutCatalogue(config: config)
        self.backend = backend; self.config = config; self.zeroSliverBundleIDs = zeroSliverBundleIDs; self.onChange = onChange
        self.placements = placements
        self.movedApps = movedApps
        self.world = world ?? World.seeded(screens: [], config: config)
    }

    public func start() async {
        guard !started else { return }; started = true
        startedAt = now()
        await apply(.snapshot(await backend.currentSnapshot()))
        // #52: the previous run may have ended without its §7.4 restore — a crash, an OOM kill, a
        // force quit, or (until #30) an ordinary SIGTERM. Whatever it parked is still in a corner,
        // and nothing else will move it: the reconciler leaves floating, ephemeral and ignored
        // windows alone by design. Sweep once, at the only moment we know reality predates us.
        await rescueBeyondReach(reason: "boot")
        eventTask = Task { [weak self] in
            guard let self else { return }
            for await e in self.backend.events { await self.apply(e) }
        }
    }
    /// The way out (#190): after this no event, command or pass moves a window. The termination
    /// restore puts every parked window back next, and each of its writes echoes back as a move
    /// nobody asked for — which a live store snaps back, parking the window again before the process
    /// exits. The generation bump abandons a pass already in flight at its next await, as the screen
    /// lock does. Terminal: a stopped store does not start again.
    public func stop() {
        stopped = true; generation += 1; eventTask?.cancel()
        for p in pendingCloses.values { p.timer?.cancel() }
        pendingCloses.removeAll()
    }

    /// Spec §7.4. Everything the termination path needs to put windows back where a human can
    /// reach them: the model, the topology it was laid out against, and the last frames the
    /// backend actually observed (parked windows included — `observed` keeps their real size),
    /// plus the windows that were retired while parked and can no longer be reached any other way.
    ///
    /// `parked` is what the restore actually acts on. §7.4 is about not stranding windows in a
    /// parking corner, and only parked windows are in one — a tiled window is already somewhere
    /// the user can reach, and centring it on the way out just scrambles their screen.
    public func exportForTermination() -> (world: World, displays: [DisplayInfo], observed: [WindowRef: CGRect], stranded: [WindowRef: CGRect], parked: Set<WindowRef>, placements: [String: UUID], movedApps: Set<String>, bundleIDs: [WindowRef: String], titles: [WindowRef: String]) {
        (world, displays, records.observed, records.stranded, records.parked.union(parking), placements, movedApps, records.bundleIDs, records.titles)
    }
    /// The placement memory to persist — see `PersistedState.placements`.
    public func currentPlacements() -> [String: UUID] { placements }
    /// #235: pre-park frames for floating/offline termination restore.
    public func currentPreParks() -> [WindowRef: CGRect] { records.prePark }
    /// #128: each live window's app and title — what `PersistedState` saves of a window so it can
    /// come back as a placeholder in its slot.
    public func currentWindowTables() -> (bundleIDs: [WindowRef: String], titles: [WindowRef: String]) { (records.bundleIDs, records.titles) }
    /// See `PersistedState.movedApps`.
    public func currentMovedApps() -> Set<String> { movedApps }
    /// `spacialctl state`, with the side tables the model itself does not carry (#57): which app a
    /// window belongs to, whether the shell has it parked, and the last frame it observed.
    public func wireState() -> WireState {
        WireState(world: world, bundleIDs: records.bundleIDs, parked: records.parked, observed: records.observed,
                  titles: records.titles, appNames: appNames, categoryOverrides: config.appCategories, layouts: layouts,
                  problems: ProblemCenter.shared.current)
    }
    public func update(config: Config) async { self.config = config; await reconcile() }

    /// #135: the pull side of `onPointerTargets`, for a watcher that starts after the first publish.
    public func pointerTargets() -> PointerTargets { lastTargets ?? .empty }

    /// The pull side of the feed: what the last publish would say now.
    public func shellSnapshot() -> ShellSnapshot { makeSnapshot(generation: publishGeneration) }

    private func makeSnapshot(generation: UInt64) -> ShellSnapshot {
        ShellSnapshot(world: world, generation: generation, displays: displays, config: config, layouts: layouts,
                      titles: records.titles, appNames: appNames, bundleIDs: records.bundleIDs, locked: locked)
    }

    private func publish() {
        // #135: frames can change with the world unchanged (a resize drag), so this has its own dedupe.
        stacking = PointerTargets.restack(stacking, focused: world.focus.window, world: world)
        let targets = PointerTargets(world: world, shown: lastShown, observed: records.observed, displays: displays, config: config,
                                     stacking: stacking)
        if targets != lastTargets { lastTargets = targets; onPointerTargets(targets) }
        // Fast path: when neither the world nor any side-table input changed (the 2 s idle backstop),
        // skip building a full `ShellSnapshot` and running `LayoutEngine.frames` across every row.
        if let last = lastPublished, let prev = lastPublishedInputs,
           last.world == world,
           prev.recordsVersion == records.version,
           prev.locked == locked,
           prev.displays == displays,
           prev.config == config,
           prev.appNames == appNames {
            return
        }
        let snapshot = makeSnapshot(generation: publishGeneration + 1)
        lastPublishedInputs = (records.version, displays, config, appNames, locked)
        if let last = lastPublished, last.world == world, last.snapshot.isEquivalent(to: snapshot) { return }
        publishGeneration += 1
        lastPublished = (world, snapshot)
        onChange(world, snapshot)
    }

    /// A span that is a root when `parent` is nil — never a child of whatever happens to be active.
    private func startSpan(_ name: String, parent: (any Span)?) -> any Span {
        let b = tracer.spanBuilder(spanName: name)
        if let parent { b.setParent(parent) } else { b.setNoParent() }
        return b.startSpan()
    }

    /// #109: hotkeys ignore the report; `spacialctl run` prints it and exits 1 on a failure.
    @discardableResult
    public func run(_ command: Command) async -> CommandReport {
        guard !locked, !stopped else { return .failed(.locked) }   // spec §7.7: no writes and no model changes while locked; #190: nor once stopped
        // #179: every command but `.peek` ends a peek — here, so one that fails or does nothing
        // ends it too; `bail` puts the window back on the way out of those.
        let endsPeek: Bool = if case .peek = command { false } else { world.peek != nil }
        if endsPeek { world.peek = nil }
        func bail(_ report: CommandReport) async -> CommandReport {
            if endsPeek { await reconcile() }
            return report
        }
        var command = command
        // #108, material-shell's M3: while a window is in the hand, Fn+W/S carries it to the row
        // above/below instead of leaving it behind.
        if let d = drag, case .focusWorkspace(let dir) = command, let loc = world.location(of: d.ref) {
            let rows = world.screens[loc.screen]!.workspaces
            let i = loc.index + (dir == .down ? 1 : -1)
            guard rows.indices.contains(i) else { return await bail(.noop("no workspace that way")) }
            command = .moveWindowRefToWorkspace(d.ref, rows[i].id)
        }
        // #113: a resize key is measured against the real tiling rect, so it edits the page the
        // #54 floor actually shows; `CommandRunner` alone only knows the model's page.
        if case .resizeWindow(let axis, let grow) = command, let rect = tilingRect(world.focus.screen) {
            guard let (id, page, i) = world.resizePage(layouts: layouts, in: rect, gap: config.gap) else { return await bail(.noop("nothing to resize")) }
            let (next, moved) = Resize.step(page, world.screens[world.focus.screen]?.active.portions[page.key],
                                            index: i, axis: axis, grow: grow)
            guard moved else { return await bail(.noop(Resize.stuck(page, index: i, axis: axis))) }
            command = .setPortions(id, key: page.key, next)
        }
        let issued = now()
        // #148: the root of a command's trace. The case name is the low-cardinality key; the detail
        // carries only ids and enum values — `Command` has no string payloads.
        let span = startSpan("command", parent: nil)
        defer { span.end() }
        let detail = String(describing: command)
        span.setAttribute(key: "command", value: String(detail.prefix { $0 != "(" }))
        span.setAttribute(key: "command.detail", value: detail)
        let before = world.focus
        let topSourceRow: Workspace? = if case .moveWindowToWorkspace(.up) = command,
                                          let s = world.screens[before.screen], s.activeIndex == 0 {
            s.workspaces[0]
        } else { nil }
        let outcome = CommandRunner.run(command, on: world, in: commandEnvironment)
        // M2 ruling: a failed command changes nothing, so there is nothing to reconcile.
        if case .failed(let e) = outcome.report {
            Self.log.notice("command \(String(describing: command), privacy: .public) failed: \(e.description, privacy: .public)")
            return await bail(outcome.report)
        }
        let (next, effects) = (outcome.world, outcome.effects)
        // #98: a whole-app move is an explicit placement for that app (see `movedApps`).
        let movedPid: Int32? = switch command {
        case .moveAppToWorkspace: before.window?.pid
        case .moveAppRefToWorkspace(let r, _): r.pid
        default: nil
        }
        if let movedPid, next != world, let bundle = records.bundleIDs.first(where: { $0.key.pid == movedPid })?.value {
            movedApps.insert(bundle)
        }
        let oldWorkspaces = Dictionary(
            world.screenOrder.flatMap { sid in
                world.screens[sid]!.workspaces.flatMap { ws in ws.windows.map { ($0, ws.id) } }
            },
            uniquingKeysWith: { a, _ in a })
        let relocated = next.screenOrder.flatMap { sid in
            next.screens[sid]!.workspaces.flatMap { ws in
                ws.windows.filter { r in oldWorkspaces[r].map { $0 != ws.id } ?? false }
            }
        }
        world = next
        if case .togglePinRef(let r) = command, r.isPlaceholder, !world.pinnedTabs.contains(r) {
            world.remove(r)
        }
        groupAppWindows(preferred: relocated)
        // #237: moving an app's window above row 0 (`Fn+⇧W`) creates a fresh row 0 and `groupAppWindows`
        // pulls the rest of the app into it, reaping the original row; preserve its category/layout/portions.
        if let src = topSourceRow, world.location(ofWorkspace: src.id) == nil,
           var newTop = world.screens[before.screen]?.workspaces.first, !newTop.isEmpty, newTop.category == nil {
            newTop.category = src.category
            newTop.symbol = src.symbol
            newTop.name = src.name
            newTop.layout = src.layout
            newTop.portions = src.portions
            newTop.splitColumns = src.splitColumns
            world.screens[before.screen]!.workspaces[0] = newTop
            for r in newTop.windows {
                if let b = records[r].bundleID { placements[b] = newTop.id }
            }
        }
        if !config.categoryOrder.isEmpty {
            movedApps.formUnion(relocated.compactMap { records[$0].bundleID })
        }
        if let f = world.focus.window, f != before.window {
            focusEchoes.commanded(f)
        } else if case .focusWindowRef(let r) = command, r == before.window {
            focusEchoes.clearLastRaised()
        } else if world.focus.window == nil {
            focusEchoes.clearLastRaised()
        }
        Self.log.notice("command \(String(describing: command), privacy: .public) screen=\(String(before.screen.prefix(8)), privacy: .public)->\(String(self.world.focus.screen.prefix(8)), privacy: .public) focus=\(before.window?.id ?? 0, privacy: .public)->\(self.world.focus.window?.id ?? 0, privacy: .public)")
        for e in effects {
            switch e {
            case .close(let r):
                beginOptimisticClose(r)
                let closeResult = await backend.close(r)
                if case .failure = closeResult, pendingCloses[r] != nil {
                    restorePendingClose(r, reason: "close failed")
                }
            case .exitFullscreen(let r):
                Self.log.notice("exit fullscreen \(r.id, privacy: .public) \(self.records[r].bundleID ?? "-", privacy: .public) before workspace switch")
                _ = await backend.setFullscreen(r, false)
            // #48: the model already calls it visible, so make that true before the reconciler
            // places it — otherwise the frame lands on a window macOS still has put away.
            case .unhide(let r): _ = await backend.unhide(r)
            case .launch(let bundle):
                Self.log.notice("launch \(bundle, privacy: .public) for a placeholder")
                _ = await backend.launch(bundleID: bundle)
            case .focus, .relayout: break
            }
        }
        await reconcile(parent: span, since: issued)
        // #107: after the reconcile, so the focused window's frame is the one it now has.
        if config.pointerWarp, world.focus.screen != before.screen,
           let p = PointerWarp.target(after: command, from: before.screen, world: world, frames: records.observed,
                                      displays: displays, pointer: await backend.pointerLocation()) {
            await backend.warpPointer(to: p)
        }
        switch command {
        case .rescueWindows, .recoverWindow: await rescueBeyondReach(reason: "command")   // #73: the tray's "off every display"
        default: break
        }
        return outcome.report
    }

    public func apply(_ event: BackendEvent) async {
        // #148: a snapshot is traced with the reconcile it causes as its child; every other event's
        // reconcile is a root of its own.
        var eventSpan: (any Span)?
        defer { eventSpan?.end() }
        switch event {
        case .snapshot(let s):
            if locked { return }
            // The backend sweeps only with the button up, so a drag still open here lost its
            // mouse-up (released over the shell's own panels, which the global monitor never
            // sees). It lands nowhere: the reconcile below snaps the window home. (A four-finger
            // drag has no button; it ends at its lift.)
            pointerDown = nil; endDrag(); act(edgeDrag.drop(pointerOnly: true))
            eventSpan = tracedSnapshot(s)
        case .pointerDown(let p):
            pointerDown = p; focusEchoes.humanInput()
            // #113: a press on a shared edge takes it, instead of anything else a press can start.
            act(edgeDrag.press(at: p, locked: locked))
            return
        case .pointerMoved(let p):
            if locked { return }
            act(edgeDrag.move(to: p, buttonDown: pointerDown != nil))
            return
        case .pointerUp(let p):
            pointerDown = nil
            if edgeDrag.release(at: p) == .settle {
                // The release lands where it was let go: after the pump in flight, one more pass.
                await settleGrab()
                show(edgeDrag.border(at: p))
                return
            }
            guard let d = drag else { return }
            endDrag()
            if locked { return }
            if let command = drop(d.ref, at: p) { await run(command); return }
        case .windowMoved(let r, let f), .windowResized(let r, let f):
            // #169: `WindowEchoes` says what the report is; the store only acts on it.
            let was = records[r].observed
            let kind: WindowEchoes.Context.Event = if case .windowMoved = event { .moved } else { .resized }
            let verdict = echoes.interpret(r, frame: f, WindowEchoes.Context(
                event: kind, was: was, locked: locked, grabbing: edgeDrag.hand != nil, pointerDown: pointerDown,
                dragging: drag?.ref, isTile: tiles[r] != nil, humanRecently: focusEchoes.humanRecently,
                world: world, displays: displays, parked: records.parked))
            records[r].observed = f
            if verdict.learned.contains(.sheetUnmovable) { logUnmovable(r) }
            switch verdict.action {
            case .ownEcho, .hold, .leave: return
            case .drag(let start):
                // #108: suspended until the mouse-up; each move re-aims the drop indicator.
                if let start {
                    drag = Drag(ref: r, grab: start)
                    Self.log.notice("drag \(r.id, privacy: .public) \(self.records[r].bundleID ?? "-", privacy: .public)")
                }
                guard let d = drag else { return }
                aim(DropTarget.tile(at: CGPoint(x: f.minX + d.grab.dx, y: f.minY + d.grab.dy), dragging: r, in: tiles))
                return
            case .rehome(let dest, let target):
                world = CommandRunner.run(.moveWindowRefToWorkspace(r, target), on: world, in: commandEnvironment).world
                Self.log.notice("dragged \(r.id, privacy: .public) \(self.records[r].bundleID ?? "-", privacy: .public) to \(String(dest.prefix(8)), privacy: .public)")
            case .moveOwner, .snapBack: break   // the reconcile below moves the owner, or puts it back
            }
        case .focusChanged(let r):
            if locked { return }
            applyNativeFocus(r)
        case .appActivated(let pid):
            if locked { return }
            // #195: an app that activates itself when a password prompt of its is raised out of
            // its row must not pull the model onto it.
            if prompts.contains(where: { $0.pid == pid }), !focusEchoes.humanRecently { return }
            // 2026-10-02: a report true when macOS sent it may be history by now — events queue
            // behind a slow switch, and our own raise's echo then outlives `echoWindow` and reads
            // as the user's. Acting on one switched workspaces, and that switch's raise queued
            // another late report: apps took turns in front with no input. Only an app still in
            // front is acted on. Unknown (nil) acts as before.
            let front = await backend.frontmostPid()
            if let front, front != pid {
                Self.log.notice("activation pid=\(pid) dropped: stale, pid=\(front) is frontmost now")
                return
            }
            // #170: our own raise's activation is ignored (`FocusEchoes.activationReported`).
            let verdict = focusEchoes.activationReported(pid: pid, world: world)
            Self.log.info("activation pid=\(pid) \(self.bundleIDForPid(pid), privacy: .public) verdict=\(String(describing: verdict), privacy: .public) frontmost=\(front.map(String.init) ?? "?", privacy: .public) human=\(self.focusEchoes.humanRecently)")
            switch verdict {
            case .intrusion(let fs): interceptFocus(by: candidateWindow(ofPid: pid), behind: fs)
            case .change: surfaceActivatedApp(pid)
            case .ownEcho, .repeated, .stale: return
            }
        case .humanInput:
            focusEchoes.humanInput(); return
        case .windowTitleChanged(let r, let title):
            // Not spatial: no sweep, no reconcile, no span. Only a window a refresh has already
            // seen, and only a real change reaches `publish`'s dedupe.
            guard let was = records[r].title, was != title else { return }
            records[r].title = title
            if !locked { publish() }
            return
        case .screenLocked:
            // Spec §7.7 freeze. Setting the flag only stops the *next* pass from starting; a plan
            // already mid-flight would keep writing frames at a locked screen, and its writes land
            // against whatever the lock screen reports. Bumping the generation is the same signal
            // a newer reconcile sends, and every await in `reconcile()` checks it.
            locked = true; generation += 1; pointerDown = nil; endDrag(); act(edgeDrag.drop()); publish(); return
        case .screenUnlocked:
            locked = false
            eventSpan = tracedSnapshot(await backend.currentSnapshot())
        case .secureInputWindows(let refs):
            let next = Set(refs.map { world.root(of: $0) })
            guard next != prompts else { return }
            Self.log.notice("password prompts \(next.map(\.id).sorted(), privacy: .public)")
            prompts = next
            if locked { return }   // the unlock's pass places them
        }
        drainDeferredFocus()
        await reconcile(parent: eventSpan)
    }

    private func tracedSnapshot(_ s: Snapshot) -> any Span {
        let span = startSpan("snapshot", parent: nil)
        let (adopted, vanished) = applySnapshot(s)
        span.setAttribute(key: "windows", value: s.windows.count)
        span.setAttribute(key: "displays", value: s.displays.count)
        span.setAttribute(key: "adopted", value: adopted)
        span.setAttribute(key: "vanished", value: vanished)
        return span
    }

    // MARK: snapshot → world

    /// Returns how many windows it adopted and how many vanished, for the trace.
    private func applySnapshot(_ s: Snapshot) -> (adopted: Int, vanished: Int) {
        // An empty display topology is always transient (wake, hot-plug, the lock screen). The
        // backend guards its own snapshots, but a snapshot reaches the store from more than one
        // door, and applying one would reseed the world from nothing: every workspace dropped,
        // every window re-adopted onto a screen that does not exist. Drop it instead.
        guard !s.displays.isEmpty else { return (0, 0) }
        var adopted = 0, vanished = 0
        // displays
        let sorted = s.displays.sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }
        let displaysChanged = !displays.isEmpty && displays != sorted
        displays = sorted
        let main = sorted.first(where: \.isMain)?.id ?? sorted.first?.id ?? ""
        if world.screens.isEmpty && !sorted.isEmpty {
            world = World.seeded(screens: sorted.map(\.id), config: config)
        } else {
            world.setScreens(sorted.map(\.id), main: main)
        }
        let hiddenApps = Set(s.apps.filter(\.isHidden).map(\.pid))
        let crowds = crowdedApps(s)
        let systemCategories = Dictionary(s.apps.map { ($0.pid, $0.systemCategory) }, uniquingKeysWith: { a, _ in a })
        appNames = Dictionary(s.apps.compactMap { a in a.name.map { (a.pid, $0) } }, uniquingKeysWith: { a, _ in a })
        let presentRefs = Set(s.windows.map(\.ref))
        if !pendingCloses.isEmpty && !s.loginwindowFrontmost {
            for (closingRef, pending) in Array(pendingCloses) {
                if !presentRefs.contains(closingRef) {
                    pending.timer?.cancel()
                    pendingCloses.removeValue(forKey: closingRef)
                    vanished += 1
                    forget(closingRef)
                } else if now() >= pending.expiresAt {
                    restorePendingClose(closingRef, reason: "timeout")
                } else {
                    let spawnedPrompt = s.windows.contains { w in
                        w.ref != closingRef && world.location(of: w.ref) == nil
                            && !world.ephemeral.contains(w.ref) && !world.ignored.contains(w.ref)
                            && pendingCloses[w.ref] == nil
                            && (w.parent == closingRef || (w.ref.pid == closingRef.pid && (w.kind == .float || w.kind == .ephemeral) && w.nativeTabOf == nil))
                    }
                    if spawnedPrompt {
                        restorePendingClose(closingRef, reason: "prompt opened")
                    }
                }
            }
        }
        let children = smallChildOwners(in: s)
        let fills = placeholderFills(s).filter { children[$0.key] == nil }
        var present: Set<WindowRef> = []
        for w in s.windows {
            present.insert(w.ref)
            defer { records[w.ref].lastSeen = w.frame }
            if echoes.settle(w.ref, seenAt: w.frame) { logUnmovable(w.ref) }
            records[w.ref].observed = w.frame
            records[w.ref].bundleID = w.bundleID
            records[w.ref].title = w.title
            if pendingCloses[w.ref] != nil { continue }
            // #236: native macOS window tab transitions (merge -> demote to `.ignore` without parking;
            // close-oldest / tear-off -> promote out of `world.ignored` into the leader's workspace).
            if let leader = w.nativeTabOf {
                nativeTabLeaders[w.ref] = leader
                if world.location(of: w.ref) != nil || world.ephemeral.contains(w.ref) {
                    world.remove(w.ref)
                    world.ignored.insert(w.ref)
                    records[w.ref].parked = false
                    records[w.ref].prePark = nil
                }
            } else if let prevLeader = nativeTabLeaders.removeValue(forKey: w.ref) {
                if world.ignored.contains(w.ref), records[w.ref].retired == nil, w.kind != .ignore {
                    world.ignored.remove(w.ref)
                    if let b = w.bundleID, let wsID = world.workspace(containing: prevLeader)?.id {
                        placements[b] = wsID
                    }
                }
            }
            // Spec §11 "until it changes": a retired window that has moved, resized or changed
            // fullscreen state is alive and ours again — `ignored` is not a one-way door (#36). So
            // is one back on the active Space after time away: its frame never changed (#55).
            if !w.onActiveSpace, world.ignored.contains(w.ref) { records[w.ref].retired?.wentAway = true }
            if world.ignored.contains(w.ref), let was = records[w.ref].retired,
               !Reconciler.approx(was.frame, w.frame) || was.fullscreen != w.isFullscreen
                || (was.wentAway && w.onActiveSpace) {
                revive(w.ref, frame: w.frame, reason: "changed")
            }
            let known = world.location(of: w.ref) != nil || world.ephemeral.contains(w.ref) || world.ignored.contains(w.ref)
            if !known, let p = fills[w.ref], let loc = world.location(of: p) {
                // #128: it is the window a placeholder was waiting for — it takes that slot, ahead
                // of every rung of the ladder below. Its row becomes the app's placement, as any
                // landing does.
                let kind = w.nativeTabOf != nil ? .ignore : (config.kindOverride(bundleID: w.bundleID, title: w.title, standard: w.isStandard) ?? w.kind)
                if let b = w.bundleID { placements[b] = world.screens[loc.screen]!.workspaces[loc.index].id }
                world.fill(p, with: w.ref, kind: kind)
                adopted += 1
                Self.log.notice("adopt \(w.ref.id, privacy: .public) pid=\(w.ref.pid) \(w.bundleID ?? "-", privacy: .public) kind=\(kind.rawValue, privacy: .public) into placeholder \(p.id, privacy: .public)")
            } else if !known {
                let parent = children[w.ref] ?? w.parent
                let kind: WindowKind = if w.nativeTabOf != nil {
                    .ignore
                } else if children[w.ref] != nil {
                    .float
                } else {
                    config.kindOverride(bundleID: w.bundleID, title: w.title, standard: w.isStandard) ?? w.kind
                }
                // #13's ladder, with #74's category routing: its category's row on the display it
                // is on (app type beats memory), else the app's remembered workspace if it still
                // exists, else a workspace of its own for a crowd arriving at launch, else a row of
                // its own, else nil — `adopt`'s ordinary rules. Whichever row it gets becomes the
                // app's placement, so the other windows of an app outside the order follow it. Only a window `adopt` will file on its own is routed: an
                // ephemeral, ignored or child window would leave its new row empty.
                // #98: an app the user moved as a whole goes where they put it, not by category.
                let routable = w.bundleID.map { !movedApps.contains($0) } == true && parent == nil && (kind == .tile || kind == .float)
                let local = config.categoryOrder.isEmpty ? nil : w.bundleID.flatMap { appWorkspace($0, on: screenFor(w.frame)) }
                let remembered = w.bundleID.flatMap { placements[$0] }.flatMap { id in
                    config.categoryOrder.isEmpty || world.location(ofWorkspace: id)?.screen == screenFor(w.frame) ? id : nil
                }
                let landing = local ?? world.landing(remembered: remembered,
                                            crowdOn: w.bundleID.flatMap { crowds[$0] },
                                            routeOn: routable ? screenFor(w.frame) : nil,
                                            category: AppCategories.category(bundleID: w.bundleID,
                                                                             systemCategory: systemCategories[w.ref.pid] ?? nil,
                                                                             overrides: config.appCategories),
                                            order: config.categoryOrder, maxWorkspaces: config.maxWorkspaces)
                if let b = w.bundleID, let landing { placements[b] = landing }
                let popup: PopupRequest? = if let b = w.bundleID, Self.clampOnlyPopupBundleIDs.contains(b),
                                              kind == .float || kind == .ephemeral {
                    PopupRequest(.clamp)
                } else {
                    children[w.ref].map { PopupRequest(.place, owner: $0) } ?? popupRequest(for: w, kind: kind)
                }
                world.adopt(w.ref, kind: kind, on: screenFor(w.frame), parent: parent, workspace: landing)
                adopted += 1
                Self.log.notice("adopt \(w.ref.id, privacy: .public) pid=\(w.ref.pid) \(w.bundleID ?? "-", privacy: .public) kind=\(kind.rawValue, privacy: .public) fullscreen=\(w.isFullscreen) placed=\(self.world.location(of: w.ref) != nil)")
                if let popup { records[w.ref].pendingPopup = popup; records[w.ref].isPopup = true }
            }
            let nowHidden = w.isMinimized || hiddenApps.contains(w.ref.pid)
            let filledPlaceholder = !known && fills[w.ref] != nil
            if w.nativeTabOf == nil, (known || w.isFullscreen) && !filledPlaceholder {
                rehomeIfMacOSOwnsFrame(w, hidden: nowHidden)
            }
            if nowHidden != world.hidden.contains(w.ref), world.location(of: w.ref) != nil {
                Self.log.notice("hidden \(nowHidden ? "on" : "off", privacy: .public) \(w.ref.id, privacy: .public) \(w.bundleID ?? "-", privacy: .public) minimized=\(w.isMinimized) appHidden=\(hiddenApps.contains(w.ref.pid))")
            }
            world.setHidden(w.ref, nowHidden)
            if w.isFullscreen != world.fullscreen.contains(w.ref), world.location(of: w.ref) != nil {
                Self.log.notice("fullscreen \(w.isFullscreen ? "enter" : "exit", privacy: .public) \(w.ref.id, privacy: .public) \(w.bundleID ?? "-", privacy: .public)")
            }
            world.setFullscreen(w.ref, w.isFullscreen)
            if w.onActiveSpace == world.offSpace.contains(w.ref), world.location(of: w.ref) != nil {
                Self.log.notice("space \(w.onActiveSpace ? "back" : "away", privacy: .public) \(w.ref.id, privacy: .public) \(w.bundleID ?? "-", privacy: .public)")
            }
            world.setOnActiveSpace(w.ref, w.onActiveSpace)
        }
        if !s.loginwindowFrontmost {
            // #128: placeholders are never in a snapshot — they have no window — so they are not
            // candidates for vanishing; only closing one (or a match) removes it.
            let all = Set(world.screens.values.flatMap { $0.workspaces.flatMap(\.windows) }.filter { !$0.isPlaceholder })
                .union(world.ephemeral).union(world.ignored)
            for gone in all.subtracting(present) {
                vanished += 1
                Self.log.notice("vanished \(gone.id, privacy: .public) pid=\(gone.pid) \(self.records[gone].bundleID ?? "-", privacy: .public) wasIgnored=\(self.world.ignored.contains(gone))")
                // #129: a pinned window leaves a placeholder in its slot instead of its tab going.
                if let b = records[gone].bundleID, world.leavePlaceholder(for: gone, bundleID: b, title: records[gone].title ?? "") != nil {
                    Self.log.notice("pinned \(gone.id, privacy: .public) \(b, privacy: .public) closed: placeholder left in its slot")
                } else { world.remove(gone) }
                forget(gone)
            }
            if vanished > 0 {
                publishWriteProblems()
                // #237: once all windows (and pinned placeholders) of a moved app have closed and
                // its unpinned row is empty/reaped, prune `movedApps` so future launches route cleanly.
                if !movedApps.isEmpty {
                    var liveBundles = Set(world.placeholders.values.map(\.bundleID))
                    for s in world.screens.values {
                        for ws in s.workspaces {
                            for r in ws.windows where !r.isPlaceholder {
                                if let b = records[r].bundleID { liveBundles.insert(b) }
                            }
                        }
                    }
                    for r in pendingCloses.keys {
                        if let b = records[r].bundleID { liveBundles.insert(b) }
                    }
                    movedApps = movedApps.filter { bundle in
                        if liveBundles.contains(bundle) { return true }
                        if let wsID = placements[bundle], let loc = world.location(ofWorkspace: wsID) {
                            let ws = world.screens[loc.screen]!.workspaces[loc.index]
                            if ws.pinned || !ws.isEmpty { return true }
                        }
                        placements.removeValue(forKey: bundle)
                        return false
                    }
                }
            }
        }
        // #165: a display came, went or changed size: every popup is clamped back inside its
        // display once. A popup still waiting for its first placement keeps that instead.
        if displaysChanged {
            for r in records.popups where records[r].pendingPopup == nil { records[r].pendingPopup = PopupRequest(.clamp) }
        }
        // Reservations only have to survive the gap between `PersistedState.restore` and the first
        // snapshot: restore holds a workspace open for each remembered placement so its window can
        // land back in it. By here every window that is actually running has been adopted, so a
        // reserved workspace still empty belongs to an app that did not come back — and holding it
        // open any longer leaves a dead row in the middle of the rail forever. One shot: a later
        // snapshot must not re-reap a workspace the user has deliberately emptied and is about to
        // fill, which `normalize()` already protects by never reaping the active row.
        if !reservationsExpired {
            reservationsExpired = true
            world.clearReservations()
        }
        // #216: the grace is over: the placeholders nothing filled are forgotten (a row they alone
        // held goes with them). A pinned one (#129) keeps its slot: pinning asked for that.
        if !placeholdersExpired, let t0 = startedAt, now() - t0 >= Self.placeholderGrace {
            placeholdersExpired = true
            let stale = world.placeholders.keys.filter { !world.pinnedTabs.contains($0) }
            if !stale.isEmpty { Self.log.notice("forgetting \(stale.count, privacy: .public) placeholder(s) nothing came back to") }
            for p in stale { world.remove(p) }
            world.normalize()
        }
        applyNativeFocus(s.focused)
        return (adopted, vanished)
    }

    /// #128: which placeholder each window this snapshot shows for the first time fills. Only a
    /// window `adopt` would file on its own is a candidate — tileable, no parent, with a bundle id:
    /// a dialog belongs with its owner and a popup in no row, so neither may take a slot.
    private func placeholderFills(_ s: Snapshot) -> [WindowRef: WindowRef] {
        guard !world.placeholders.isEmpty else { return [:] }
        let arrivals: [PlaceholderMatch.Arrival] = s.windows.compactMap { w in
            guard let b = w.bundleID, w.parent == nil, w.nativeTabOf == nil, pendingCloses[w.ref] == nil,
                  world.location(of: w.ref) == nil,
                  !world.ephemeral.contains(w.ref), !world.ignored.contains(w.ref) else { return nil }
            let kind = config.kindOverride(bundleID: b, title: w.title, standard: w.isStandard) ?? w.kind
            return kind == .tile || kind == .float ? PlaceholderMatch.Arrival(ref: w.ref, bundleID: b, title: w.title) : nil
        }
        return PlaceholderMatch.match(arrivals, in: world)
    }

    /// #13 rung 2: bundle id → display, for each app making its first appearance at launch with
    /// more than `crowdThreshold` new tileable windows. The display is the one most of them are on.
    /// ponytail: counts only the windows in the app's first snapshot; an app whose windows arrive
    /// across several snapshots is judged on the first batch. Upgrade path: count per app over the
    /// launch window before adopting.
    private func crowdedApps(_ s: Snapshot) -> [String: DisplayID] {
        defer { seenApps.formUnion(s.windows.compactMap(\.bundleID)) }
        guard !reservationsExpired || startedAt.map({ now() - $0 < Self.launchWindow }) == true else { return [:] }
        var displaysByApp: [String: [DisplayID]] = [:]
        for w in s.windows {
            guard let b = w.bundleID, w.nativeTabOf == nil, pendingCloses[w.ref] == nil,
                  !seenApps.contains(b), world.location(of: w.ref) == nil,
                  !world.ephemeral.contains(w.ref), !world.ignored.contains(w.ref) else { continue }
            let kind = config.kindOverride(bundleID: b, title: w.title, standard: w.isStandard) ?? w.kind
            if kind == .tile || kind == .float { displaysByApp[b, default: []].append(screenFor(w.frame)) }
        }
        return displaysByApp.filter { $0.value.count > config.crowdThreshold }.mapValues { ds in
            world.screenOrder.max { a, b in ds.filter { $0 == a }.count < ds.filter { $0 == b }.count } ?? ds[0]
        }
    }

    /// I6's corollary — *switching to an app always shows a window* (#56, and the cause of #57).
    ///
    /// `focusChanged` only ever names a window. An app whose windows are all parked in an inactive
    /// workspace becomes frontmost with **no focused window**, so the store heard nothing: macOS
    /// named the app in the menu bar, its tab highlighted, and the window stayed off-screen at a
    /// parking corner. Measured live: activating Finder produced no store event at all, and the
    /// model was byte-identical before and after.
    ///
    /// So an activation surfaces a window of that app itself. The workspace's anchor wins where
    /// there is one — it is the window the user last used there — and the reconcile that follows
    /// unparks it.
    private func surfaceActivatedApp(_ pid: Int32) {
        // Already showing a window of this app: nothing to surface. The test is per display, not
        // "does this app own the single global focus" — with more than one screen two apps are on
        // screen at once, one per screen, and a focus test answers no for the app on the *other*
        // display. Surfacing it then switches that display's workspace for nothing, and the switch
        // activates the app we just left, which surfaces it right back: the two displays trade
        // workspaces forever.
        if world.screens.values.contains(where: { world.visible(in: $0.active).contains { $0.pid == pid } }) { return }
        guard let target = candidateWindow(ofPid: pid), let loc = world.location(of: target) else { return }
        Self.log.notice("surface \(target.id, privacy: .public) pid=\(pid) \(self.records[target].bundleID ?? "-", privacy: .public) after app activation")
        world.focus.screen = loc.screen
        if world.screens[loc.screen]?.activeIndex != loc.index { world.activate(index: loc.index, on: loc.screen) }
        world.focus.window = target
        if !world.screens[loc.screen]!.workspaces[loc.index].floating.contains(target) || world.screens[loc.screen]!.workspaces[loc.index].anchor == nil {
            world.screens[loc.screen]!.workspaces[loc.index].anchor = target
        }
        world.normalize()
    }

    /// For logs: the bundle id of any window the app has, else "-".
    private func bundleIDForPid(_ pid: Int32) -> String {
        records.bundleIDs.first { $0.key.pid == pid }?.value ?? "-"
    }

    /// The window to show for an app: its workspace's anchor if that belongs to the app, else the
    /// first of its windows the model can actually put on screen.
    private func candidateWindow(ofPid pid: Int32) -> WindowRef? {
        let mine = world.screenOrder
            .flatMap { world.screens[$0]!.workspaces.flatMap(\.windows) }
            .filter { $0.pid == pid && !world.hidden.contains($0) }
        guard !mine.isEmpty else { return nil }
        for w in mine {
            guard let loc = world.location(of: w) else { continue }
            if world.screens[loc.screen]!.workspaces[loc.index].anchor == w { return w }
        }
        return mine.first
    }

    private func applyNativeFocus(_ rawRef: WindowRef?) {
        guard let rawRef else { return }
        // #236: focusing a secondary native macOS tab routes focus to its managed representative.
        let r = nativeTabLeaders[rawRef] ?? rawRef
        guard pendingCloses[r] == nil else { return }
        // The focused-window invariant (#36): a window macOS reports as focused is by definition
        // managed, so a retired one comes back rather than sitting "just under everything".
        if world.ignored.contains(r), let was = records[r].retired {
            revive(r, frame: records[r].observed ?? was.frame, reason: "focused")
        }
        // #170: our own raise's echo, a repeat, the past (#67, #69, #84), the user, or an intrusion (#28).
        let verdict = focusEchoes.focusReported(r, world: world)
        // #68: the backstop snapshot re-reports an unchanged focus every refresh; at .notice that
        // pushed every interesting line out of a `log show --last 5m` window. Changes stay loud.
        if verdict == .repeated {
            Self.log.debug("native focus \(r.id, privacy: .public) unchanged")
        } else { Self.log.notice("native focus \(r.id, privacy: .public) \(self.records[r].bundleID ?? "-", privacy: .public) verdict=\(String(describing: verdict), privacy: .public) placed=\(self.world.location(of: r) != nil) hidden=\(self.world.hidden.contains(r)) ignored=\(self.world.ignored.contains(r)) focusScreen=\(String(self.world.focus.screen.prefix(8)), privacy: .public)") }
        let isEcho: Bool
        switch verdict {
        case .stale: return
        case .intrusion(let fs): interceptFocus(by: r, behind: fs); return
        case .ownEcho, .repeated: isEcho = true
        case .change: isEcho = false
        }
        if world.ephemeral.contains(r) { world.focus.window = r; return }
        guard let loc = world.location(of: r), !world.hidden.contains(r) else { return }
        // An unchanged native focus is news about nothing, and must never drag the active
        // workspace back to where it was. Activating an *empty* workspace (the rail's "+", or any
        // empty row) focuses nothing — there is nothing there to focus — so macOS legitimately
        // keeps the previous window focused, and the very click that activated it schedules a
        // refresh via the global mouse-up monitor. Honouring that echo bounced the user straight
        // back out of the workspace they had just opened.
        // …but a *fullscreen* window's echo is news, not noise (#49): macOS re-reports it as focused
        // for as long as its Space is front, and dropping those left the model with no focused
        // window at all, so the next workspace verb ran from a stale belief on a stale screen.
        if isEcho && !world.fullscreen.contains(r) && world.screens[loc.screen]!.activeIndex != loc.index { return }
        focus(r)
    }

    /// Model focus onto `r`: its workspace goes active and `r` becomes its anchor.
    private func focus(_ r: WindowRef) {
        if world.ephemeral.contains(r) { world.focus.window = r; return }
        guard let loc = world.location(of: r), !world.hidden.contains(r) else { return }
        if world.screens[loc.screen]!.activeIndex != loc.index { world.activate(index: loc.index, on: loc.screen) }
        world.focus = Focus(screen: loc.screen, window: r)
        if !world.screens[loc.screen]!.workspaces[loc.index].floating.contains(r) || world.screens[loc.screen]!.workspaces[loc.index].anchor == nil {
            world.screens[loc.screen]!.workspaces[loc.index].anchor = r
        }
        world.normalize()
    }

    // MARK: fullscreen focus protection (#28)

    /// `requester` asked for focus with no human behind it while `fs` is in front: it goes where
    /// `FocusEchoes.intercept` decides (another display's active row, or held until fullscreen
    /// ends), and `fs` goes back in front.
    private func interceptFocus(by requester: WindowRef?, behind fs: WindowRef) {
        guard let i = focusEchoes.intercept(requester, behind: fs, world: world) else { return }
        if let r = requester {
            switch i.requester {
            case .move(let dest, let target)?:
                world = CommandRunner.run(.moveWindowRefToWorkspace(r, target), on: world, in: commandEnvironment).world
                Self.log.notice("fullscreen guard: moved \(r.id, privacy: .public) \(self.records[r].bundleID ?? "-", privacy: .public) to \(String(dest.prefix(8)), privacy: .public)")
            case .deferred?:
                Self.log.notice("fullscreen guard: deferred \(r.id, privacy: .public) \(self.records[r].bundleID ?? "-", privacy: .public) behind \(fs.id, privacy: .public)")
            case nil: break
            }
        }
        world.focus = Focus(screen: i.screen, window: fs)
        world.normalize()
    }

    /// Hands out held-back focus (#28) once the window it was held behind has left fullscreen
    /// (`FocusEchoes.drainDeferred`).
    private func drainDeferredFocus() {
        guard let next = focusEchoes.drainDeferred(world: world) else { return }
        Self.log.notice("fullscreen guard: fullscreen ended, focusing deferred \(next.id, privacy: .public)")
        focus(next)
    }

    /// Points the drop indicator at `target` (nil hides it), telling the panel only on a change.
    private func aim(_ target: WindowRef?) {
        guard drag != nil, drag?.target != target else { return }
        drag?.target = target
        onDropTarget(target.flatMap { tiles[$0] })
    }

    private func endDrag() {
        guard drag != nil else { return }
        aim(nil)
        drag = nil
    }

    /// #108: what releasing `r` at `p` does. Over another tile, `dropWindow` (a swap in its own
    /// row; that tile's slot in another). Over no tile on another display, #57's rehome into that
    /// display's active row, at the drop instead of mid-drag. Anywhere else, nothing: the
    /// reconcile that follows snaps it back to its tile.
    private func drop(_ r: WindowRef, at p: CGPoint) -> Command? {
        if let t = DropTarget.tile(at: p, dragging: r, in: tiles) { return .dropWindow(r, onto: t) }
        guard let loc = world.location(of: r),
              let dest = displays.first(where: { $0.frame.contains(p) })?.id, dest != loc.screen,
              let target = world.screens[dest]?.active.id else { return nil }
        return .moveWindowRefToWorkspace(r, target)
    }

    /// #113: lays the held line's row out for the newest place the hand has it, then the next,
    /// until it has caught up.
    private func pumpGrab() async {
        while edgeDrag.behind {
            let t0 = ContinuousClock.now, bySwipe = edgeDrag.hand?.bySwipe == true
            var moved = false
            if let c = edgeDrag.step(in: edgeScene) {
                let o = CommandRunner.run(c, on: world, in: commandEnvironment)
                if !o.effects.isEmpty { world = o.world; moved = true }
            }
            if moved { await reconcile() }
            // #162: how live a drag can look is how long one step takes; logged for tuning.
            if bySwipe { Self.log.debug("swipe edge step: moved=\(moved, privacy: .public) took \((ContinuousClock.now - t0).formatted(.units(allowed: [.milliseconds])), privacy: .public)") }
        }
        pump = nil
    }

    /// The release, a mouse-up's or (#162) a lift's: after the pump in flight, one more pass for
    /// where the hand let go; then #178's collapse to maximize, if the drag decides on one, by
    /// commands like a hotkey's.
    private func settleGrab() async {
        await pump?.value
        await pumpGrab()
        for c in edgeDrag.settle(in: edgeScene) { await run(c) }
    }

    /// What the edge drag decides against: the world now, and the geometry the reconcile uses.
    private var edgeScene: EdgeDrag.Scene {
        EdgeDrag.Scene(world: world, layouts: layouts, gap: config.gap,
                       rects: Dictionary(uniqueKeysWithValues: world.screenOrder.compactMap { id in tilingRect(id).map { (id, $0) } }),
                       tiles: tiles)
    }

    /// Acts on what the edge drag decided: the highlight, or a layout the pump owes it.
    private func act(_ verdict: EdgeDrag.Verdict) {
        switch verdict {
        case .highlight(let rect): show(rect)
        case .layOut: if pump == nil { pump = Task { await self.pumpGrab() } }
        case .nothing, .settle, .noop: break
        }
    }

    // MARK: four-finger edge drag (#162)

    /// #162: a four-finger horizontal drag moves the focused tile's side edge the way a mouse
    /// drags a border (#113) — the same hand, the same pump, the same `setPortions`, snaps and
    /// floor (`EdgeDrag.swipe`). The platform recognizes; this is the only door to the model.
    @discardableResult
    public func swipeEdge(_ drag: SwipeDrag) async -> CommandReport {
        if drag.phase == .began {
            guard !locked else { return .failed(.locked) }
            // A lost lift (the tap re-armed, the config changed): the old drag lands first.
            if edgeDrag.hand?.bySwipe == true { await settleGrab() }
        }
        switch edgeDrag.swipe(drag, in: edgeScene) {
        case .noop(let why): return .noop(why)
        case .settle:
            let key = edgeDrag.hand?.key ?? ""
            await settleGrab()
            show(nil)
            Self.log.notice("swipe edge settled: \(String(describing: self.world.screens[self.world.focus.screen]?.active.portions[key]), privacy: .public)")
        case let verdict:
            if drag.phase == .began, let h = edgeDrag.hand {
                Self.log.notice("swipe edge \(h.line, privacy: .public) of \(h.key, privacy: .public) from \(h.swipeStart ?? 0, privacy: .public)")
            }
            focusEchoes.humanInput()
            act(verdict)
        }
        return .done
    }

    /// Points the border highlight at `rect` (nil hides it), telling the panel only on a change.
    private func show(_ rect: CGRect?) {
        guard rect != hovered else { return }
        hovered = rect
        onBorder(rect)
    }

    /// The rect `display`'s active row is tiled in, as the reconciler computes it.
    private func tilingRect(_ display: DisplayID) -> CGRect? {
        guard let screen = world.screens[display], let d = displays.first(where: { $0.id == display }) else { return nil }
        return Reconciler.tilingRect(screen: screen, display: d, insets: ShellInsets(config: config, hidden: world.zen), screenGap: config.outerGap)
    }

    /// Puts a retired window back in the model (spec §11 "until it changes"). The app's remembered
    /// workspace still applies, exactly as at first adoption.
    private func revive(_ r: WindowRef, frame: CGRect, reason: StaticString) {
        guard let retired = records[r].retired else { return }
        records[r].retired = nil
        world.ignored.remove(r)
        records[r].failures = 0
        let bundle = records[r].bundleID
        let kind = config.kindOverride(bundleID: bundle, title: records[r].title ?? "") ?? retired.kind
        world.adopt(r, kind: kind, on: screenFor(frame), workspace: bundle.flatMap { placements[$0] })
        Self.log.notice("revive \(r.id, privacy: .public) pid=\(r.pid) \(bundle ?? "-", privacy: .public) \(reason, privacy: .public)")
        publishWriteProblems()
    }

    /// Which display a window belongs to is decided by whoever owns its frame (#72, #57).
    ///
    /// The shell owns a *tiled* window's frame: the model wins and the reconciler moves the window
    /// to its tab. macOS owns a *fullscreen* window's frame (it picks the display and the Space),
    /// and nothing moves a *floating* window — so for those the display under the frame is the
    /// truth and the model follows it, into that display's active workspace. Otherwise the tab sits
    /// on one display with its window on another, and everything that asks "which display is this
    /// on?" — the fullscreen panel check, the #28 guard, a tab click — answers wrong. Parked and
    /// hidden windows are skipped: a parking corner or a minimized window's frame says nothing —
    /// except a fullscreen one's, which is macOS's word even if we parked it before it went fullscreen.
    private func rehomeIfMacOSOwnsFrame(_ w: WindowSnapshot, hidden: Bool) {
        // #195: a password prompt is on the focused display only while it is one; its row stays put.
        guard !hidden, !prompts.contains(world.root(of: w.ref)), let loc = world.location(of: w.ref) else { return }
        let floating = world.screens[loc.screen]!.workspaces[loc.index].floating.contains(w.ref)
        // A fullscreen window's frame is always macOS's word, even one we once parked (a window in
        // an inactive row that went fullscreen); a parked floating window's frame is our corner.
        guard w.isFullscreen || (floating && !records[w.ref].parked),
              let d = displayUnder(w.frame), d != loc.screen, world.screens[d] != nil else { return }
        let focused = world.focus.window == w.ref
        world.remove(w.ref)
        world.adopt(w.ref, kind: floating ? .float : .tile, on: d)
        if focused { world.focus = Focus(screen: d, window: w.ref) }
        world.normalize()
        Self.log.notice("rehome \(w.ref.id, privacy: .public) \(w.bundleID ?? "-", privacy: .public) to \(String(d.prefix(8)), privacy: .public): macOS owns its frame (\(w.isFullscreen ? "fullscreen" : "floating", privacy: .public))")
    }

    /// The display holding most of `frame`, or nil when it is on none.
    private func displayUnder(_ frame: CGRect) -> DisplayID? { Reconciler.mostlyOn(frame, displays) }

    private func screenFor(_ frame: CGRect) -> DisplayID {
        var best: (DisplayID, CGFloat)? = nil
        for d in displays {
            let a = d.frame.intersection(frame); let area = a.isNull ? 0 : a.width * a.height
            if best == nil || area > best!.1 { best = (d.id, area) }
        }
        return best?.0 ?? world.focus.screen
    }

    // MARK: dialogs and popups (#165)

    private func appWorkspace(_ bundle: String, on screen: DisplayID) -> UUID? {
        world.screens[screen]?.workspaces.first { row in
            row.windows.contains { records[$0].bundleID == bundle }
        }?.id
    }

    /// #220: one app row per display. Explicit moves choose the destination; otherwise the
    /// focused window's row wins, then the first existing row. A different display is independent.
    private func groupAppWindows(preferred: [WindowRef] = []) {
        guard !config.categoryOrder.isEmpty else { return }
        for screen in world.screenOrder {
            var byBundle: [String: (firstWS: UUID, split: Bool, refs: [WindowRef])] = [:]
            for ws in world.screens[screen]!.workspaces {
                for r in ws.windows {
                    guard let b = records[r].bundleID else { continue }
                    if var existing = byBundle[b] {
                        if existing.firstWS != ws.id { existing.split = true }
                        existing.refs.append(r)
                        byBundle[b] = existing
                    } else {
                        byBundle[b] = (ws.id, false, [r])
                    }
                }
            }
            let splitBundles = byBundle.compactMap { $0.value.split ? $0.key : nil }.sorted()
            guard !splitBundles.isEmpty else { continue }
            for bundle in splitBundles {
                let group = byBundle[bundle]!.refs
                let wasFocused = world.focus.window
                guard let leader = preferred.first(where: group.contains)
                    ?? wasFocused.flatMap({ group.contains($0) ? $0 : nil }) ?? group.first,
                      let target = world.workspace(containing: leader)?.id else { continue }
                for r in group where world.workspace(containing: r)?.id != target {
                    world = CommandRunner.run(.moveWindowRefToWorkspace(r, target, follow: false),
                                              on: world, in: commandEnvironment).world
                }
                // #237: if grouping pulled the active workspace's last window into `target` and left
                // the active display stranded on an empty row (`focus.window == nil`), follow into `target`.
                if screen == world.focus.screen, world.screens[screen]?.active.isEmpty == true,
                   let f = wasFocused, group.contains(f), let loc = world.location(ofWorkspace: target) {
                    world.activate(index: loc.index, on: loc.screen)
                    world.focus = Focus(screen: loc.screen, window: f)
                    world.normalize()
                }
            }
        }
    }

    /// #219: creation size is considered once, against this display, with an existing app window.
    /// Browser extension popouts often omit AXParent and claim to be standard windows.
    private func smallChildOwners(in snapshot: Snapshot) -> [WindowRef: WindowRef] {
        var owners: [WindowRef: WindowRef] = [:]
        for w in snapshot.windows where pendingCloses[w.ref] == nil
            && world.location(of: w.ref) == nil && !world.ignored.contains(w.ref)
            && !world.ephemeral.contains(w.ref) && !w.isFullscreen && !w.isMinimized && w.onActiveSpace
            && w.nativeTabOf == nil
            && w.bundleID.map(Self.clampOnlyPopupBundleIDs.contains) != true
            && (w.kind == .tile || w.kind == .float)
            && config.kindOverride(bundleID: w.bundleID, title: w.title, standard: w.isStandard) == nil {
            let screen = screenFor(w.frame)
            guard let display = displays.first(where: { $0.id == screen }), w.frame.width > 0, w.frame.height > 0,
                  w.frame.width * w.frame.height < display.frame.width * display.frame.height / 4 else { continue }
            let candidates = world.screens[screen]!.workspaces.flatMap(\.windows).filter { r in
                !r.isPlaceholder && r != w.ref && world.owner(of: r) == nil
                    && !world.hidden.contains(r) && !world.offSpace.contains(r)
                    && (r.pid == w.ref.pid || w.bundleID.map { records[r].bundleID == $0 } == true)
            }
            if let owner = w.parent.flatMap({ candidates.contains($0) ? $0 : nil })
                ?? world.focus.window.flatMap({ candidates.contains($0) ? $0 : nil }) ?? candidates.first {
                owners[w.ref] = owner
            }
        }
        return owners
    }

    /// #229: apps that manage their own custom-chrome window and paired plugin/wrapper coordinates;
    /// clamp only when off-screen instead of recentering each window independently on adoption.
    private static let clampOnlyPopupBundleIDs: Set<String> = ["com.image-line.flstudio"]

    /// A window seen for the first time that is a dialog or popup gets placed on the next pass:
    /// an ephemeral visitor, a floating child window (an attached dialog or sheet, #134), or a
    /// floating window that is not an app's main window (AX subrole other than `AXStandardWindow`:
    /// a standalone alert or file panel). A standard window floated by a `[[float]]` rule is the
    /// user's own window and is left where it opens.
    private func popupRequest(for w: WindowSnapshot, kind: WindowKind) -> PopupRequest? {
        switch kind {
        case .ephemeral: break
        case .float where w.parent != nil || !w.isStandard: break
        default: return nil
        }
        return PopupRequest(.place, owner: w.parent ?? ownerHint(pid: w.ref.pid))
    }

    /// The window a popup with no AX parent most likely came from: the focused window if it is the
    /// same app's, else that app's first window tiled in an active row.
    private func ownerHint(pid: Int32) -> WindowRef? {
        if let f = world.focus.window, f.pid == pid, world.location(of: f) != nil { return f }
        return world.screenOrder.lazy.compactMap { self.world.screens[$0] }
            .compactMap { s in self.world.tiled(in: s.active).first { $0.pid == pid } }.first
    }

    /// #165: `WindowEchoes` has learned a sheet will not move (its placement's echo, or a snapshot,
    /// still showed it where it was).
    private func logUnmovable(_ r: WindowRef) {
        Self.log.notice("sheet \(r.id, privacy: .public) \(self.records[r].bundleID ?? "-", privacy: .public) did not move: its owner moves instead")
    }

    // MARK: reconcile

    private func reconcile(parent: (any Span)? = nil, since: ContinuousClock.Instant? = nil) async {
        guard !stopped else { return }
        groupAppWindows()
        let since = since ?? now()
        // Placement memory follows the model: whatever the last command or snapshot did, the
        // windows on screen now define where their apps belong.
        placements.merge(PersistedState.placements(world: world, bundleIDs: records.bundleIDs)) { _, live in live }
        generation += 1
        let gen = generation
        // #148: one span per pass, one child for all its writes and one for the raise — counts, not
        // a span per window, so a burst of Fn+D stays a handful of spans a press. A pass a newer
        // one overtook is `superseded`: it returned early, and its writes are the newer pass's now.
        let span = startSpan("reconcile", parent: parent)
        span.setAttribute(key: "generation", value: gen)
        var finished = false
        var writes: (any Span)?
        var frames = 0, parks = 0, failedWrites = 0
        func beginWrites() { if writes == nil { writes = startSpan("reconcile.writes", parent: span) } }
        func endWrites() {
            guard let w = writes else { return }
            w.setAttribute(key: "frames", value: frames)
            w.setAttribute(key: "parks", value: parks)
            w.setAttribute(key: "failures", value: failedWrites)
            w.end(); writes = nil
        }
        func count(_ result: Result<Void, BackendError>) { if case .failure = result { failedWrites += 1 } }
        defer {
            endWrites()
            span.setAttribute(key: "superseded", value: !finished)
            span.end()
        }
        let zero = Set(records.bundleIDs.filter { zeroSliverBundleIDs.contains($0.value) }.map(\.key))
        // Zen and `show-panels` decide whether the panels' edges belong to the layout (M2 design
        // §Decisions: `ShellInsets(config:hidden:)` computed purely in Kit; same insets on every
        // screen — each screen carries both panels).
        let shellInsets = ShellInsets(config: config, hidden: world.zen)
        let insets = Dictionary(uniqueKeysWithValues: world.screenOrder.map { ($0, shellInsets) })
        logUnresolvedLayouts()
        let shownPrompts = prompts.filter { world.location(of: $0) != nil }
        for p in shownPrompts where records[p].parked && promptHomes[p] == nil { promptHomes[p] = records[p].prePark }
        var desired = Reconciler.desired(world: world, displays: displays, config: layoutConfig,
                                         observed: records.observed, prePark: records.prePark, parkedNow: records.parked, zeroSliver: zero,
                                         insets: insets, suspended: drag.map { [$0.ref] } ?? [], refused: echoes.refused,
                                         unmovable: echoes.unmovable,
                                         prompts: shownPrompts)
        // #222: a peek moves no window. The preview shows the window where the click on it would
        // put it: the same layout, run on the world that click makes.
        let preview = world.peek.flatMap { peekPreview($0, insets: insets, zero: zero, prompts: shownPrompts) }
        if preview != shownPeek { shownPeek = preview; onPeek(preview) }
        // #165: the popups due a placement, and the requests they were placed for.
        let pendingPopups = records.pendingPopups
        let placed = Reconciler.placePopups(pendingPopups, into: &desired, world: world, displays: displays,
                                            observed: records.observed, parkedNow: records.parked, unmovable: echoes.unmovable)
        let placing = pendingPopups.filter { placed.contains($0.key) }
        tiles = DropTarget.tiles(world: world, desired: desired)
        // #113: the borders a press can take; the held one's highlight follows it to this pass.
        act(edgeDrag.framed(desired, in: edgeScene))
        if let t = drag?.target, tiles[t] == nil { aim(nil) }   // its row went away under the hand (Fn+W/S)
        // #64: a switch is motion. The overlay goes up *before* the first write, so the real windows
        // jump to their final frames underneath it; `play` then slides the proxies after them.
        let shownNow = shownRows(world, desired: desired, insets: insets)
        let transitions = self.transitions(world, to: shownNow, insets: insets)
        // Recorded *before* the first await: an event that lands while the overlay is being
        // prepared (the echo of this very raise) re-enters and reconciles again, and compared to
        // the old rows it would plan this same switch a second time and cancel the first mid-flight.
        lastShown = shownNow
        span.setAttribute(key: "windows", value: desired.count)
        span.setAttribute(key: "transitions", value: transitions.count)
        let trace = span.context
        var animating = false
        // Once the overlay is up, every way out of this pass plays it — including the early
        // returns when a newer pass supersedes this one mid-write (the echo of our own raise does,
        // routinely). That pass compares against the `lastShown` recorded above, plans no motion,
        // and would never play this one: the pictures sat frozen until the watchdog cut them (#66).
        defer { if animating, let animator { Task { await animator.play(trace: trace) } } }
        // #113: a border drag lays out on every move; the hand is the motion, so nothing slides.
        // #140: re-tiles only with `animate-retile`; see `MotionRules.animated`.
        let motion = MotionRules.animated(transitions,
                                          animations: config.animations,
                                          animateRetile: config.animateRetile, grabbing: edgeDrag.hand != nil)
        if let animator, !motion.isEmpty {
            span.setAttribute(key: "motion", value: MotionRules(motion).kind.rawValue)
            animating = await animator.prepare(motion, trace: trace, since: since)
            span.setAttribute(key: "animating", value: animating)
            if gen != generation { return }          // superseded: the deferred play still lands it
        }
        let plan = Reconciler.plan(desired: desired, observed: records.observed, parkedNow: records.parked)
        // #165: a popup already where its placement puts it is placed; one being written is placed
        // once its write returns, superseded or not, so no later pass drags it back there after
        // the user has moved it.
        for r in placing.keys where !plan.contains(where: { if case .setFrame(r, _) = $0 { true } else { false } }) {
            if records[r].pendingPopup == placing[r] { records[r].pendingPopup = nil }
        }
        if !plan.isEmpty {
            beginWrites()
            var preParks: [WindowRef: CGRect] = [:]
            var fromFrames: [WindowRef: CGRect] = [:]
            for w in plan {
                echoes.record(w)
                switch w {
                case .setFrame(let r, _):
                    frames += 1
                    if let obs = records[r].observed { fromFrames[r] = obs }
                case .setPosition(let r, _):
                    parks += 1
                    if !records[r].parked, let pre = promptHomes[r] ?? records[r].observed { preParks[r] = pre }
                    parking.insert(r)
                }
            }
            // Per-app AX threads are independent (`RefreshSession` already snapshots them in parallel):
            // group writes by `pid` so switching between apps waits on the slowest app rather than the
            // sum of all apps, while preserving `frames`-before-`parks` order within each `pid`.
            var byPid: [Int32: [(index: Int, write: Write)]] = [:]
            for (i, w) in plan.enumerated() {
                let pid: Int32 = switch w { case .setFrame(let r, _), .setPosition(let r, _): r.pid }
                byPid[pid, default: []].append((i, w))
            }
            let backend = self.backend
            var results = Array(repeating: Result<Void, BackendError>.success(()), count: plan.count)
            if byPid.count <= 1 {
                for (i, w) in plan.enumerated() {
                    switch w {
                    case .setFrame(let r, let f): results[i] = await backend.setFrame(r, f)
                    case .setPosition(let r, let o): results[i] = await backend.setPosition(r, o)
                    }
                    if gen != generation {
                        if !stopped { for case .setPosition(let r, _) in plan { parking.remove(r) } }
                        for (r, req) in placing where records[r].pendingPopup == req { records[r].pendingPopup = nil }
                        return
                    }
                }
            } else {
                let completed = await withTaskGroup(of: [(Int, Result<Void, BackendError>)].self) { group in
                    for chain in byPid.values {
                        group.addTask {
                            var out: [(Int, Result<Void, BackendError>)] = []
                            out.reserveCapacity(chain.count)
                            for (i, w) in chain {
                                let res: Result<Void, BackendError> = switch w {
                                case .setFrame(let r, let f): await backend.setFrame(r, f)
                                case .setPosition(let r, let o): await backend.setPosition(r, o)
                                }
                                out.append((i, res))
                            }
                            return out
                        }
                    }
                    var all: [(Int, Result<Void, BackendError>)] = []
                    all.reserveCapacity(plan.count)
                    for await batch in group { all.append(contentsOf: batch) }
                    return all
                }
                for (i, res) in completed { results[i] = res }
            }
            for (i, w) in plan.enumerated() {
                let result = results[i]
                count(result)
                if case .setFrame(let r, let f) = w, let request = placing[r] {
                    if records[r].pendingPopup == request { records[r].pendingPopup = nil }
                    if request.mode == .place, world.owner(of: r) != nil { echoes.probe(r, from: fromFrames[r], to: f) }
                }
            }
            if gen != generation {
                if !stopped { for case .setPosition(let r, _) in plan { parking.remove(r) } }
                return
            }
            for (i, w) in plan.enumerated() {
                let result = results[i]
                switch w {
                case .setFrame(let r, let f):
                    if case .success = result {
                        records[r].observed = f; records[r].parked = false; records[r].prePark = nil
                    }
                    note(result, for: r)
                case .setPosition(let r, let o):
                    parking.remove(r)
                    if case .success = result {
                        if let pre = preParks[r] { records[r].prePark = pre }
                        if let cur = records[r].observed { records[r].observed = CGRect(origin: o, size: cur.size) }
                        records[r].parked = true
                    }
                    note(result, for: r)
                }
            }
            endWrites()
        }
        var raisedFocus = false
        if world.focus.window == nil {
            focusEchoes.clearLastRaised()
        } else if let f = world.focus.window, focusEchoes.recordRaise(of: f) {
            raisedFocus = true
            let raise = startSpan("reconcile.raise", parent: span)
            raise.setAttribute(key: "window.id", value: Int(f.id))
            if let b = records[f].bundleID { raise.setAttribute(key: "bundle.id", value: b) }
            let result = await backend.raise(f)
            if case .failure = result { raise.setAttribute(key: "failed", value: true) }
            raise.end()
            if gen != generation { return }
            // Spec §11 as amended: a failed raise never retires. Raising fails for transient reasons
            // — the window is in its own fullscreen Space, the app is mid-transition — and counting
            // it left live windows on screen with no tab (#36). Frame writes are the real signal.
            if case .failure(let e) = result {
                focusEchoes.clearLastRaised()
                Self.log.notice("raise failed \(f.id, privacy: .public) \(String(describing: e), privacy: .public); not counted")
            }
        }
        // #219: an inferred browser child is not an OS-attached sheet. Raising its owner must
        // leave the child above it, without turning that raise into another focus request.
        if raisedFocus, let f = world.focus.window, world.owner(of: f) == nil,
           let row = world.workspace(containing: f) {
            for r in row.windows where world.owner(of: r) != nil && world.root(of: r) == f && world.canPeek(r) {
                focusEchoes.peekRaised(r)
                _ = await backend.raiseWithoutActivating(r)
                if gen != generation { return }
            }
        }
        // #195: a password prompt goes in front, without being focused, so it is seen: once, and
        // again after any focus raise, which went over it. Until it is answered no hotkey works,
        // so keeping it in sight is the way out.
        promptsRaised = raisedFocus ? [] : promptsRaised.intersection(shownPrompts)
        promptHomes = promptHomes.filter { prompts.contains($0.key) }
        for p in shownPrompts.subtracting(promptsRaised).sorted(by: { $0.id < $1.id }) {
            promptsRaised.insert(p)
            focusEchoes.peekRaised(p)
            if case .failure(let e) = await backend.raiseWithoutActivating(p) {
                Self.log.notice("password prompt raise failed \(p.id, privacy: .public) \(String(describing: e), privacy: .public)")
            }
            if gen != generation { return }
        }
        if animating, let animator { animating = false; await animator.play(trace: trace) }
        finished = true
        publish()
        // #77: only a pass that finished speaks for what is on screen; a superseded one returned above.
        if let animator, config.animations, gen == generation {
            await animator.prefetch(predictedSwitches(insets: insets, zero: zero))
            await animator.warm(warmableActiveRowWindows(insets: insets))
        }
    }

    /// Live windows in the focused display's active workspace that are currently parked off-screen
    /// (up to 8 beyond the shown ones), with the size they would take when focused, so multi-step
    /// horizontal `Fn+A` / `Fn+D` repeats and tab clicks hit cached textures immediately.
    private func warmableActiveRowWindows(insets: [DisplayID: ShellInsets]) -> [(ref: WindowRef, size: CGSize)] {
        let sid = world.focus.screen
        guard let screen = world.screens[sid],
              let display = displays.first(where: { $0.id == sid }) else { return [] }
        let ws = screen.active
        let rect = Reconciler.tilingRect(screen: screen, display: display, insets: insets[sid, default: .zero],
                                         screenGap: config.outerGap)
        let shown = lastShown[sid]?.frames ?? [:]
        let skip = world.hidden.union(world.fullscreen).union(world.offSpace)
        let candidates = world.tabs(in: ws).filter { !$0.isPlaceholder && !skip.contains($0) && shown[$0] == nil }
        let tiled = world.tiled(in: ws)
        let def = layouts.resolve(ws.layout).def
        return candidates.prefix(8).compactMap { r in
            if ws.floating.contains(r) {
                guard let s = (records.prePark[r] ?? records.observed[r])?.size else { return nil }
                return (r, s)
            }
            guard let ti = tiled.firstIndex(of: r) else { return nil }
            let frames = LayoutEngine.frames(def, count: tiled.count, focused: ti, in: rect, gap: config.gap,
                                             portions: ws.portions, split: ws.split(in: tiled))
            guard frames.indices.contains(ti), let f = frames[ti] else { return nil }
            let fitted = echoes.refused[r]?.fitted(in: f, bounds: rect) ?? f
            return (r, fitted.size)
        }
    }

    /// #222: where clicking `p`'s preview would put it: `.focusWindowRef`, then this pass's layout
    /// of that world. A window the layout leaves where it is (floating) shows where it was before
    /// it was parked, which is where it comes back to.
    private func peekPreview(_ p: WindowRef, insets: [DisplayID: ShellInsets], zero: Set<WindowRef>,
                             prompts: Set<WindowRef>) -> PeekPreview? {
        let clicked = CommandRunner.run(.focusWindowRef(p), on: world, in: commandEnvironment).world
        guard let display = clicked.screenContaining(p) else { return nil }
        let laid = Reconciler.desired(world: clicked, displays: displays, config: layoutConfig,
                                      observed: records.observed, prePark: records.prePark, parkedNow: records.parked,
                                      zeroSliver: zero, insets: insets, refused: echoes.refused,
                                      unmovable: echoes.unmovable, prompts: prompts)
        let frame: CGRect? = if case .frame(let f)? = laid[p] { f }
            else { records[p].parked ? records[p].prePark ?? records[p].observed : records[p].observed }
        return frame.map { PeekPreview(window: p, display: display, frame: $0) }
    }

    private var layoutConfig: LayoutConfig { LayoutConfig(gap: config.gap, screenGap: config.outerGap, layouts: layouts) }

    /// Design §8: a workspace whose layout was deleted (or mistyped) keeps its id and draws the
    /// fallback; the switcher badges it, and the log says so once per id.
    private func logUnresolvedLayouts() {
        for sid in world.screenOrder {
            for ws in world.screens[sid]?.workspaces ?? [] {
                guard let warning = layouts.warning(for: ws.layout), loggedUnresolved.insert(ws.layout).inserted else { continue }
                Self.log.notice("\(warning, privacy: .public)")
            }
        }
    }

    /// #77: the keys the overlay prefetches for — Fn+A, Fn+D, Fn+W, Fn+S — in `prefetch`'s order.
    static let predictedCommands: [Command] = [.focusWindow(.left), .focusWindow(.right),
                                               .focusWorkspace(.up), .focusWorkspace(.down)]

    /// What each of `predictedCommands` would draw from here: the real command on a copy of the
    /// world, the real reconciler, and the planner against `lastShown` — the same path `run` takes,
    /// so the prediction is exactly what the next `prepare` will ask for. Nothing is written.
    private func predictedSwitches(insets: [DisplayID: ShellInsets], zero: Set<WindowRef>) -> [[Transition]] {
        let env = commandEnvironment
        let (observed, prePark, parked) = (records.observed, records.prePark, records.parked)
        return Self.predictedCommands.map { command in
            let next = CommandRunner.run(command, on: world, in: env).world
            let desired = Reconciler.desired(world: next, displays: displays, config: layoutConfig,
                                             observed: observed, prePark: prePark, parkedNow: parked, zeroSliver: zero,
                                             insets: insets, refused: echoes.refused, unmovable: echoes.unmovable)
            return transitions(next, to: shownRows(next, desired: desired, insets: insets), insets: insets)
        }
    }

    /// Each display's active row as `desired` is about to show it: the tiled windows that get a
    /// frame, in tab order, and which of them the row is focused on.
    private func shownRows(_ world: World, desired: [WindowRef: Placement], insets: [DisplayID: ShellInsets]) -> [DisplayID: ShownRow] {
        var out: [DisplayID: ShownRow] = [:]
        for sid in world.screenOrder {
            guard let screen = world.screens[sid] else { continue }
            let ws = screen.active
            let row = world.tiled(in: ws)
            var frames: [WindowRef: CGRect] = [:]
            for r in row { if case .frame(let f)? = desired[r] { frames[r] = f } }
            // A floating window is `.frame` when it comes back from parking, `.untouched` while it stays.
            for r in ws.floating where !world.hidden.contains(r) && !world.fullscreen.contains(r) && !world.offSpace.contains(r) {
                switch desired[r] {
                case .frame(let f)?: frames[r] = f
                case .untouched?: if let f = records[r].observed { frames[r] = f }
                default: break
                }
            }
            out[sid] = ShownRow(workspace: ws.id, index: screen.activeIndex, order: screen.workspaces.map(\.id),
                                row: row, focused: ws.anchor, frames: frames)
        }
        return out
    }

    private func transitions(_ world: World, to shownNow: [DisplayID: ShownRow], insets: [DisplayID: ShellInsets]) -> [Transition] {
        world.screenOrder.compactMap { sid in
            guard let before = lastShown[sid], let after = shownNow[sid], let screen = world.screens[sid],
                  let display = displays.first(where: { $0.id == sid }) else { return nil }
            let viewport = Reconciler.viewport(screen: screen, display: display, insets: insets[sid, default: .zero])
            return Transition.plan(display: sid, before: before, after: after, viewport: viewport, gap: config.gap)
        }
    }

    /// Spec §13.3 / M3a A4 (#52). Put back every window that has ended up off every display.
    ///
    /// Only windows the reconciler would *not* move are touched: a window whose desired placement
    /// is `.frame` is about to be laid out anyway, and one whose placement is `.parked` is in a
    /// corner on purpose (its workspace is inactive, and the rail is how the user gets it back).
    /// That leaves exactly the windows nothing else looks after — floating, ephemeral, ignored, and
    /// anything stranded by a run that died before its restore — which is the set that strands.
    private func rescueBeyondReach(reason: StaticString) async {
        guard !stopped, !locked, !displays.isEmpty else { return }
        let shellInsets = ShellInsets(config: config, hidden: world.zen)
        let insets = Dictionary(uniqueKeysWithValues: world.screenOrder.map { ($0, shellInsets) })
        let desired = Reconciler.desired(world: world, displays: displays, config: layoutConfig,
                                         observed: records.observed, prePark: records.prePark, parkedNow: records.parked,
                                         zeroSliver: [], insets: insets, refused: echoes.refused, unmovable: echoes.unmovable)
        for (ref, frame) in records.observed.sorted(by: { $0.key.id < $1.key.id }) {
            guard Reconciler.isBeyondReach(frame, displays: displays) else { continue }
            // #55: never write to a window on another Space. ponytail: only placed windows carry the
            // flag, so an ignored or ephemeral one away on another Space can still be rescued.
            guard !world.offSpace.contains(ref) else { continue }
            switch desired[ref] {
            case .frame, .parked: continue          // the reconciler owns this one
            case .untouched, nil: break
            }
            let screen = world.screenContaining(ref) ?? world.focus.screen
            let display = displays.first { $0.id == screen } ?? displays[0]
            let rescued = Reconciler.centered(size: frame.size, in: display.visibleFrame)
            Self.log.notice("rescue \(ref.id, privacy: .public) \(self.records[ref].bundleID ?? "-", privacy: .public) from \(String(describing: frame.origin), privacy: .public) (\(reason, privacy: .public))")
            echoes.record(.setFrame(ref, rescued))
            let result = await backend.setFrame(ref, rescued)
            records[ref].observed = rescued
            note(result, for: ref)
        }
    }

    /// Spec §11: three failed *writes* in a row retire the window to `ignored` so we stop fighting
    /// it — until it changes, when `revive` brings it back. Raises never reach here (see `reconcile`).
    private func note(_ result: Result<Void, BackendError>, for r: WindowRef) {
        switch result {
        case .success:
            records[r].failures = 0
        case .failure:
            records[r].failures += 1
            guard records[r].failures >= 3 else { return }
            records[r].failures = 0
            // macOS owns a fullscreen window and the shell writes nothing for it, so a failure
            // there says nothing about manageability (#36).
            guard !world.fullscreen.contains(r) else { return }
            Self.log.notice("retire \(r.id, privacy: .public) pid=\(r.pid) \(self.records[r].bundleID ?? "-", privacy: .public) after 3 failed writes")
            retire(r)
            publishWriteProblems()
        }
    }

    /// Spec §11: `r` goes to `ignored`, keeping who it is and what brings it back
    /// (`WindowRecord.retire`); nothing learned from placing it or from its echoes stays.
    private func retire(_ r: WindowRef) {
        let kind: WindowKind = world.workspace(containing: r)?.floating.contains(r) == true ? .float : .tile
        records[r].retire(fullscreen: world.fullscreen.contains(r), kind: kind)
        world.remove(r); world.ignored.insert(r)
        echoes.forget(r); focusEchoes.retired(r)
    }

    /// #174: `r` vanished: nothing the store knew about it outlives it, here or in the echoes.
    private func forget(_ r: WindowRef) {
        if let p = pendingCloses.removeValue(forKey: r) { p.timer?.cancel() }
        nativeTabLeaders.removeValue(forKey: r)
        records.forget(r); echoes.forget(r); focusEchoes.vanished(r)
        prompts.remove(r); promptsRaised.remove(r); promptHomes[r] = nil   // #195
    }

    // MARK: optimistic close (#247)

    /// Optimistically removes `r` from `world` and publishes immediately so the tab disappears in
    /// 0 ms even when the app takes hundreds of milliseconds to tear down its window; schedules a
    /// grace timer so if `r` still exists after `closeGrace` (e.g. an unsaved-changes Cancel/Save
    /// prompt or ignored close), `r` is restored onto the tab bar at its original slot.
    private func beginOptimisticClose(_ r: WindowRef) {
        guard !r.isPlaceholder else { return }
        if let prev = pendingCloses.removeValue(forKey: r) { prev.timer?.cancel() }
        let wasEphemeral = world.ephemeral.contains(r)
        let loc = world.location(of: r)
        guard wasEphemeral || loc != nil else { return }
        let wasFocused = world.focus.window == r || world.focus.window.map({ world.root(of: $0) }) == r
        let parent = world.parents[r]
        let isPinned = world.pinnedTabs.contains(r)
        var wsSnap: Workspace?
        var wsIdx = 0
        var winIdx = 0
        var nextNeighbor: WindowRef?
        var isFloating = false
        var attached: [(ref: WindowRef, floating: Bool)] = []
        let screen = loc?.screen ?? world.focus.screen
        if let loc {
            let ws = world.screens[loc.screen]!.workspaces[loc.index]
            wsSnap = ws
            wsIdx = loc.index
            winIdx = ws.windows.firstIndex(of: r) ?? ws.windows.count
            isFloating = ws.floating.contains(r)
            attached = ws.windows.filter { $0 != r && world.root(of: $0) == r }
                .map { ($0, ws.floating.contains($0)) }
            let attachedSet = Set(attached.map(\.ref))
            if winIdx + 1 < ws.windows.count {
                nextNeighbor = ws.windows[(winIdx + 1)...].first { !attachedSet.contains($0) }
            }
        }
        for child in attached { world.remove(child.ref) }
        var placeholderRef: WindowRef?
        if isPinned, let b = records[r].bundleID,
           let ph = world.leavePlaceholder(for: r, bundleID: b, title: records[r].title ?? "") {
            placeholderRef = ph
        } else {
            world.remove(r)
        }
        let delay = closeGrace
        let timer = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await self.expirePendingClose(r)
        }
        pendingCloses[r] = PendingClose(
            ref: r, expiresAt: now().advanced(by: closeGrace), wasEphemeral: wasEphemeral,
            screen: screen, workspace: wsSnap, workspaceIndex: wsIdx, windowIndex: winIdx,
            nextNeighbor: nextNeighbor, isFloating: isFloating, isPinned: isPinned,
            placeholderRef: placeholderRef, parent: parent, attachedChildren: attached,
            wasFocused: wasFocused, timer: timer)
        publish()
    }

    private func expirePendingClose(_ r: WindowRef) async {
        guard !stopped, !locked, pendingCloses[r] != nil else { return }
        let snap = await backend.currentSnapshot()
        guard !stopped, !locked, let pending = pendingCloses[r] else { return }
        if snap.windows.contains(where: { $0.ref == r }) {
            restorePendingClose(r, reason: "timeout")
            _ = applySnapshot(snap)
            drainDeferredFocus()
            await reconcile()
        } else {
            pending.timer?.cancel()
            pendingCloses.removeValue(forKey: r)
            forget(r)
            if !snap.displays.isEmpty {
                _ = applySnapshot(snap)
                drainDeferredFocus()
                await reconcile()
            }
        }
    }

    private func restorePendingClose(_ r: WindowRef, reason: StaticString) {
        guard let pending = pendingCloses.removeValue(forKey: r) else { return }
        pending.timer?.cancel()
        Self.log.notice("restore unclosed window \(r.id, privacy: .public) (\(reason, privacy: .public))")
        if let ph = pending.placeholderRef, world.location(of: ph) != nil {
            world.fill(ph, with: r, kind: pending.isFloating ? .float : .tile)
        } else if pending.wasEphemeral {
            world.ephemeral.insert(r)
        } else if world.location(of: r) == nil {
            let targetScreen = world.screens[pending.screen] != nil ? pending.screen : world.focus.screen
            guard world.screens[targetScreen] != nil else { return }
            let wsIndex: Int
            if let saved = pending.workspace, let existing = world.location(ofWorkspace: saved.id), existing.screen == targetScreen {
                wsIndex = existing.index
            } else if let saved = pending.workspace {
                let recreated = Workspace(
                    id: saved.id, name: saved.name, symbol: saved.symbol, layout: saved.layout,
                    windows: [], floating: [], anchor: nil, pinned: saved.pinned, reserved: false,
                    category: saved.category, portions: saved.portions, splitColumns: saved.splitColumns)
                let maxInsert = max(0, world.screens[targetScreen]!.workspaces.count - 1)
                let insertAt = min(max(0, pending.workspaceIndex), maxInsert)
                world.screens[targetScreen]!.workspaces.insert(recreated, at: insertAt)
                if world.screens[targetScreen]!.activeIndex >= insertAt {
                    world.screens[targetScreen]!.activeIndex += 1
                }
                wsIndex = insertAt
            } else {
                wsIndex = world.screens[targetScreen]!.activeIndex
            }
            var ws = world.screens[targetScreen]!.workspaces[wsIndex]
            let at: Int
            if let neighbor = pending.nextNeighbor, let ni = ws.windows.firstIndex(of: neighbor) {
                at = ni
            } else {
                at = min(max(0, pending.windowIndex), ws.windows.count)
            }
            ws.windows.insert(r, at: at)
            if pending.isFloating { ws.floating.insert(r) }
            if pending.isPinned { world.pinnedTabs.insert(r) }
            if let p = pending.parent, ws.windows.contains(p) { world.parents[r] = p }
            var childInsert = at + 1
            for child in pending.attachedChildren where world.location(of: child.ref) == nil {
                ws.windows.insert(child.ref, at: min(childInsert, ws.windows.count))
                if child.floating { ws.floating.insert(child.ref) }
                world.parents[child.ref] = r
                childInsert += 1
            }
            if !pending.isFloating, ws.anchor == nil || pending.wasFocused {
                ws.anchor = r
            }
            world.screens[targetScreen]!.workspaces[wsIndex] = ws
        }
        if pending.wasFocused, let loc = world.location(of: r),
           world.focus.window == nil || (world.focus.screen == loc.screen && world.screens[loc.screen]?.activeIndex == loc.index) {
            world.focus = Focus(screen: loc.screen, window: r)
            focusEchoes.clearLastRaised()
        }
        world.normalize()
        publish()
    }

    /// #109: a retired window is a write failure that persisted. One problem per app, rebuilt from
    /// `retired` whenever it changes, so a revived or vanished window clears itself.
    private func publishWriteProblems() {
        let apps = Set(records.retired.map { records[$0].bundleID ?? "pid:\($0.pid)" })
        ProblemCenter.shared.replace(prefix: Problem.Key.axWritePrefix, with: apps.map { Problem.axWriteFailing(app: $0) })
    }

    /// Test-only: the size `r` is known to refuse, and for which frame (#164, #179).
    func debugRefusal(_ r: WindowRef) -> Refusal? { echoes.refused[r] }
    /// Test-only: what the store holds for `r` (#179).
    func debugRecord(_ r: WindowRef) -> WindowRecord { records[r] }
}
