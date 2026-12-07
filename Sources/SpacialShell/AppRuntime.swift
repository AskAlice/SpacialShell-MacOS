import AppKit
import CoreGraphics
import SpacialShellKit
import struct SpacialShellProtocol.WindowRef
import enum SpacialShellProtocol.JSONValue
import enum SpacialShellProtocol.IPCProtocol
import SpacialShellPlatform
import SpacialShellUI
import OpenTelemetryApi
import OpenTelemetrySdk
import Sparkle
import os

/// Boot, live wiring, and the way out.
///
/// Boot order is not negotiable (spec §10, T18 handoff): the Accessibility grant has to land
/// *before* `AXWindowBackend.start()`, because the global event monitors it installs are silently
/// `nil` without it and would never be retried; the world has to be built before the store, since
/// the store's first reconcile lays out against it. The hotkey tap comes up first, right after the
/// grant and the config (#184): while no tap exists, Globe+S opens Siri. What it fires before the
/// store has started is held and replayed once it has, so a keystroke still never reaches a store
/// that has not started.
@MainActor
final class AppRuntime: NSObject, NSApplicationDelegate {
    private let log = Logger(subsystem: Paths.bundleID, category: "app")

    /// Spec §7.4: apps whose windows must be parked with a zero-width sliver instead of a 1×32 one.
    private static let zeroSliverBundleIDs: Set<String> = ["us.zoom.xos"]
    /// The config file is edited by hand; a save can arrive as several events (write, rename).
    private static let configDebounce = Duration.milliseconds(300)
    /// A world change per keystroke would mean a write per keystroke.
    private static let saveDebounce = Duration.milliseconds(500)

    /// What `config.toml` says, untouched. The settings window shows this as the baseline every
    /// control falls back to, and it is never written back — see `Settings`.
    private var fileConfig = Config()
    /// What the settings window has set on top. App-owned, written to `Paths.settingsFile`.
    private var overrides = SettingsOverrides()
    /// The two layered together: what the shell actually runs on.
    private var config = Config()
    /// #210: the login item has been brought in line with `start-at-login` this launch.
    private var loginItemSynced = false
    private var backend: AXWindowBackend?
    private var store: WorldStore?
    /// #172: the hotkey tap, trackpad gestures, focus follows the mouse, the Dock's attention marks
    /// (#126), the other-window-manager watch (#138) and the secure input watch (#193), started stage
    /// by stage as boot reaches each.
    private lazy var watchers = Watchers { [log] in log.error("\($0, privacy: .public)") }
    /// Also fed by the store's pointer targets, which are not part of the world.
    private var pointerFocus: PointerFocus?
    private var shell: ShellController?
    private var overview: OverviewController?
    private var spatial: SpatialController?
    private var appWindows: AppWindowSwitcherController?
    private var settingsWindow: SettingsWindowController?
    private var updater: SPUStandardUpdaterController?
    private var layouts: LayoutsController?
    private var cheatSheet: CheatSheetController?
    /// #130: problems that break something the user is about to reach for (the hotkeys, the
    /// control socket) open an alert once, as well as being listed under the rail cog.
    private let alerts = ProblemAlertController()
    private var ipc: IPCServer?
    private var saveTask: Task<Void, Never>?
    /// #139: whether state.json is read and written — `persist-state`, and a reset this session.
    private var persistence = StatePersistence(enabled: true)
    private var reloadTask: Task<Void, Never>?
    private var configWatch: DispatchSourceFileSystemObject?
    private var signalSources: [any DispatchSourceSignal] = []

    /// Holds the pieces the termination path needs, reachable off the main actor.
    private nonisolated let termination = TerminationGate()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // #131: one shell at a time. Two would fight over every window, and the second used to take
        // the control socket from the first. Checked before anything is touched, so leaving is free.
        let socket = IPCProtocol.defaultSocketPath()
        if IPCServer.isAnswering(path: socket) {
            log.error("another SpacialShell is running (\(socket, privacy: .public)); exiting")
            FileHandle.standardError.write(Data(
                "SpacialShell is already running. Quit it first (`spacialctl quit`, or the rail menu's Quit).\n".utf8))
            exit(1)
        }
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = ShellMainMenu.make()   // #200: ⌘A/⌘C/⌘V/⌘X/⌘Z in the shell's text fields
        // Before the Accessibility wait: an update must still reach a copy that never got its grant.
        updater = Updates.makeController()
        Task { await boot() }
    }

    // MARK: - Boot

    private func boot() async {
        log.info("stage 1/8: waiting for the Accessibility grant")
        // #109: listed while the wait lasts. #130: and shown, in a window with the way to grant it
        // and the way out — until then the wait was a silent hang. Quit goes straight out: nothing
        // is armed yet, so there is no window to put back.
        if !AXIsProcessTrusted() {
            ProblemCenter.shared.report(.accessibilityMissing)
            let grantWait = GrantWaitController(openSettings: { Permissions.openAccessibilitySettings() },
                                                quit: { NSApp.terminate(nil) })
            await Permissions.waitForAccessibility(bundleID: Paths.bundleID) { grantWait.update(GrantWait(elapsed: $0)) }
            grantWait.close()
        }
        ProblemCenter.shared.clear(Problem.Key.accessibility)
        // Takes effect only at the next launch, so one look at boot is the whole check; a declined
        // capture later (#92) reports the same key from `CaptureGate`.
        if !CGPreflightScreenCaptureAccess() { ProblemCenter.shared.report(.screenRecordingMissing) }

        log.info("stage 2/8: loading config")
        loadOverrides()
        loadConfig()
        // #148: before anything that traces. Read once: turning it on or off takes a relaunch.
        termination.arm(tracing: Tracing.start(config.telemetry))

        log.info("stage 2b/8: arming the hotkey tap")
        // #184: first, before the snapshot, the adoption and the panels. While no tap exists, every
        // bound chord reaches macOS: Globe+S opens Type to Siri. It needs only the grant and the key
        // table. What it fires goes to `hotkeys`, which holds commands until stage 7 connects it
        // and replays them then (one older than 2 s is dropped).
        let hotkeys = HotkeyOutlet<CGEventFlags> { .now }
        let tap = HotkeyTap(
            onCommand: { hotkeys.command($0) },
            onFlags: { hotkeys.flags($0) },
            onKeyDown: { hotkeys.keyDown() },
            onRepeat: { hotkeys.repeated($0) },
        )
        termination.arm(tap: tap)
        if let error = watchers.start(tap, "the hotkey tap", config: config) {
            ProblemCenter.shared.report(.hotkeysInactive(String(describing: error)))
        }

        log.info("stage 3/8: constructing the AX backend")
        let backend = AXWindowBackend(config: config)
        self.backend = backend

        log.info("stage 4/8: building the world")
        // #139: `persist-state = false` starts from the config alone and leaves the file untouched.
        persistence.enabled = config.persistState
        termination.persists(persistence.writes)
        let restored = persistence.reads ? (try? PersistedState.load(from: Paths.stateFile)) ?? nil : nil
        // #235: `NSScreen.screens` can be transiently empty at login/wake (matching C1 in `AXWindowBackend`).
        var topology = DisplayTopology.current()
        for _ in 0..<6 where topology.isEmpty {
            try? await Task.sleep(for: .milliseconds(500))
            topology = DisplayTopology.current()
        }
        let seeded = World.seeded(screens: topology.map(\.id), config: config)
        let initial = restored?.restore(into: seeded, main: topology.first(where: \.isMain)?.id, order: config.categoryOrder) ?? seeded
        log.info("world on \(initial.screenOrder.count) screen(s), restored=\(restored != nil)")

        log.info("stage 5/8: constructing the store")
        let gate = termination
        let dropIndicator = DropIndicator()
        let borderIndicator = DropIndicator.border()
        let store = WorldStore(
            backend: backend, config: config, world: initial, zeroSliverBundleIDs: Self.zeroSliverBundleIDs,
            placements: restored?.placements ?? [:], movedApps: restored?.movedApps ?? [],
            // #64: switches slide as screenshot proxies (#65); instant without the grant.
            animator: SwitchOverlay(),
            // #108: the tile a dragged window would swap with.
            onDropTarget: { frame in Task { @MainActor in dropIndicator.show(frame) } },
            // #113: the border between tiles under the pointer, or being dragged.
            onBorder: { frame in Task { @MainActor in borderIndicator.show(frame) } },
            // #135: what the pointer can focus, for focus-follows-mouse.
            onPointerTargets: { [weak self] targets in Task { @MainActor in self?.pointerFocus?.update(targets: targets) } },
            // #222: the window a rail preview shows, where a click would put it.
            onPeek: { [weak self] preview in Task { @MainActor in self?.shell?.showPeek(preview) } },
        ) { [weak self] world, snapshot in
            gate.note(world: world)
            Task { @MainActor in
                self?.ipc?.publish(snapshot)   // #117: returns at once; the diff runs on the IPC queue
                self?.scheduleSave(world)
                self?.shell?.update(world: world, snapshot: snapshot)
                self?.watchers.observe(world)
                self?.overview?.update(world: world, snapshot: snapshot)
                self?.spatial?.update(world: world, snapshot: snapshot)
                self?.appWindows?.update(world: world, snapshot: snapshot)
                self?.cheatSheet?.update(focusedDisplay: world.focus.screen)
                self?.layouts?.update(world: world)
            }
        }
        self.store = store
        termination.arm(store: store, backend: backend)
        termination.arm(watchers: watchers)
        termination.arm(onTerminate: { [weak self] in
            Task { @MainActor in self?.saveTask?.cancel() }
        })

        // The shell panels and the overview (M2). Wired before the store starts so the first
        // reconcile's onChange already reaches them; they draw nothing until that first world
        // arrives. Clicks re-enter through the same command pipeline as hotkeys — the store and
        // the overview are captured directly (ruling 8's spirit: these callbacks run off the main
        // actor and must not depend on `self`).
        let appMeta = AppMetaCache()
        let overview = OverviewController(appMeta: appMeta) { command in
            Task { await store.run(command) }
        }
        self.overview = overview
        // #132: the spatialisation view. Same door out: clicks are store commands.
        let spatial = SpatialController(config: config, appMeta: appMeta) { command in
            Task { await store.run(command) }
        }
        self.spatial = spatial
        // #188: the app window switcher. Its commit is a store command, like a tab click; while it
        // is open the tap binds Esc to cancel it.
        let appWindows = AppWindowSwitcherController(appMeta: appMeta) { command in
            Task { await store.run(command) }
        }
        spatial.attach(hotkeyTap: tap)
        appWindows.onModal = { tap.update(modal: $0, forKey: "appWindows") }
        overview.onModal = { tap.update(modal: $0, forKey: "overview") }   // #205, #242
        self.appWindows = appWindows

        // Same rule: captured directly, never through `self`. `onChange` hops back onto the main
        // actor to persist and re-layer, which is the only thing that needs the runtime at all.
        let settings = SettingsWindowController(
            file: fileConfig, overrides: overrides,
            configPath: Paths.configFile.path,
            openConfigFile: {
                let url = Paths.configFile
                if !FileManager.default.fileExists(atPath: url.path) {
                    try? FileManager.default.createDirectory(at: Paths.configDir, withIntermediateDirectories: true)
                    try? Data().write(to: url)
                }
                NSWorkspace.shared.open(url)
            },
            checkForUpdates: updater.map { updater in { updater.checkForUpdates(nil) } },
            resetState: { [weak self] in self?.resetState() },
            // #196: offered only when Karabiner-Elements is installed.
            karabiner: Karabiner.isInstalled ? KarabinerBridge(
                rulesPath: Karabiner.rulesFile.path, rulesExist: { Karabiner.rulesExist },
                write: { [weak self] in try self?.writeKarabinerRules() }, open: Karabiner.open) : nil,
            reload: { gate.quit(relaunching: Bundle.main.bundleURL) },   // #194
            onChange: { [weak self] new in
                Task { @MainActor in self?.applyOverrides(new) }
            })
        self.settingsWindow = settings

        // #10: the layout popover's settings edits and the editor window. Same door as the settings
        // window: `onChange` persists, re-layers and pushes.
        let layouts = LayoutsController(
            config: config, overrides: overrides,
            send: { command in Task { await store.run(command) } },
            onChange: { [weak self] new in
                Task { @MainActor in self?.applyOverrides(new) }
            })
        self.layouts = layouts

        // One dispatch path for every command source — hotkey tap, panel clicks, and whatever
        // comes next. App-layer surfaces route to their controllers; everything else is a model
        // command for the store. Without this, a panel's `.toggleOverview` (the search glyph's
        // no-launcher fallback) would reach the store, where it is deliberately a no-op.
        let route: @Sendable (Command) -> Void = { [weak self] command in
            switch command {
            case .toggleOverview:
                Task { @MainActor in overview.toggle() }
            case .toggleSpatialView:
                Task { @MainActor in spatial.toggle() }
            case .switchAppWindow, .cancelAppWindowSwitch:
                Task { @MainActor in appWindows.handle(command) }
            case .overviewStep(let reverse):   // #205
                Task { @MainActor in overview.step(reverse: reverse) }
            case .openSettings:
                Task { @MainActor in settings.toggle() }
            case .editLayout, .setDefaultLayout, .showLayoutOnBar:
                Task { @MainActor in layouts.handle(command) }
            // #111: the rail's app menu.
            case .reloadConfig:
                Task { @MainActor in self?.reloadConfig() }
            case .showAbout:
                Task { @MainActor in
                    // An LSUIElement app's About panel only comes forward if the app is active.
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.orderFrontStandardAboutPanel(nil)
                }
            case .checkForUpdates:
                // #192: the rail cog's update entry — brings Sparkle's alert up, in front.
                Task { @MainActor in
                    NSApp.activate(ignoringOtherApps: true)
                    self?.updater?.checkForUpdates(nil)
                }
            case .dismissProblem(let key):
                // #196: for good, in settings.json, like "Don't warn again" (#138).
                Task { @MainActor in
                    self?.silence(key)
                    ProblemCenter.shared.clear(key)
                }
            case .quit:
                // Spec §7.4 and the M2 ruling: through the gate, never `NSApp.terminate` — the same
                // path, on the same queue, as SIGTERM, so every parked window is put back first.
                gate.quit()
            case .reload:
                gate.quit(relaunching: Bundle.main.bundleURL)   // #194
            default:
                Task { @MainActor in spatial.handle(command: command) }
                Task { await store.run(command) }
            }
        }
        let shell = ShellController(config: config, appMeta: appMeta, send: route)
        self.shell = shell
        // #109: the rail cog's badge. Reporters run on any thread; the panels on the main actor.
        // #130: the same list feeds the alerts, so a failure is listed and announced by one report.
        let alerts = alerts
        ProblemCenter.shared.observe { problems in
            Task { @MainActor in
                shell.update(problems: problems)
                alerts.update(problems: problems)
            }
        }
        watchers.start(DockAttention { shell.update(attention: $0) }, "Dock attention", config: config)

        log.info("stage 6/8: installing signal handlers and starting backend + store")
        // #235: install signal handlers *before* `store.start()` parks background windows, so a
        // SIGTERM arriving mid-boot still runs `TerminationGate` and unparks everything cleanly.
        installSignalHandlers()
        backend.start()
        await store.start()

        log.info("stage 6b/8: starting the control socket")
        // #131: the verb table lives in Kit (`IPCDispatch`), where it is tested and `capabilities`
        // is built from it. App-layer commands, `quit` included, go through `route` like a hotkey.
        let dispatch = IPCDispatch(
            version: SpacialShellKit.version,
            wireState: { await store.wireState() },
            run: { await store.run($0) },
            route: route,
            resetState: { await MainActor.run { [weak self] in self?.resetState() } ?? "not running" },
            // #196: `spacialctl karabiner-rules [--write]`; passing --write is the consent.
            karabinerRules: { write in
                try await MainActor.run { [weak self] in
                    guard let self else { return .null }
                    guard write else { return try JSONDecoder().decode(JSONValue.self, from: Karabiner.rules(for: self.config)) }
                    try self.writeKarabinerRules()
                    return .object(["message": .string("Wrote \(Karabiner.rulesFile.path). \(Karabiner.enableHint)")])
                }
            },
            // #199: `spacialctl window-preview <id> <pid>`, for Raycast's Switch to Window….
            windowPreview: { ref in try await WindowPreviewFile.write(ref) })
        let ipc = IPCServer(reply: { await dispatch.handle($0) })
        do {
            try ipc.start()
            self.ipc = ipc
            // #117: the first publishes happened before the socket existed; seed the diff base.
            ipc.publish(await store.shellSnapshot())
            termination.arm(ipc: ipc)
        } catch {
            log.error("control socket failed (\(String(describing: error), privacy: .public)); spacialctl is inactive")
            ProblemCenter.shared.report(.controlSocketInactive(String(describing: error)))
        }

        log.info("stage 7/8: connecting the hotkey tap")
        // Ruling 8: `route` and the cheat sheet are captured directly, never `self` — these
        // closures run on the tap thread inside the event tap's deadline and must not touch the
        // main actor. Spawning a task that hops there later is fine; blocking on it is not.
        // `flags` never consumes events: holding the bare modifier shows the cheat sheet.
        let cheatSheet = CheatSheetController(config: config)
        // #185: never over the spatial view, nor the app window switcher (#188).
        cheatSheet.isSuppressed = { [weak spatial, weak appWindows] in
            (spatial?.isOpen ?? false) || (appWindows?.isOpen ?? false)
        }
        spatial.onOpen = { [weak cheatSheet] in cheatSheet?.spatialOpened() }
        appWindows.onOpen = { [weak cheatSheet] in cheatSheet?.spatialOpened() }
        self.cheatSheet = cheatSheet
        // #135: focus follows the mouse, opt-in. A completed dwell is a click on that window's tab:
        // the same `route`, the same `.focusWindowRef`. Made before the hotkey tap is connected so
        // a key press can cancel a pending dwell; installed only while `focus-follows-mouse` is on.
        let pointerFocus = PointerFocus { ref in
            guard !gate.isTerminating else { return }
            backend.noteHumanInput()
            route(.focusWindowRef(ref))
        }
        watchers.start(pointerFocus, "focus-follows-mouse", config: config)
        self.pointerFocus = pointerFocus
        // The store has published already; later publishes arrive through `onPointerTargets`.
        pointerFocus.update(targets: await store.pointerTargets())
        // #184: the store is running, so the chords held since stage 2b replay now, in press order.
        let replay = hotkeys.connect(.init(
            command: { command in
                // A quit stops the tap first, but not a replay already under way (the control
                // socket is up): the restore has decided where every window goes.
                guard !gate.isTerminating else { return }
                // #148: the tap thread's share of a key press — inside the tap's deadline, so it
                // is worth watching. The command's own trace starts in `WorldStore.run`.
                let span = Telemetry.tracer().spanBuilder(spanName: "hotkey.dispatch").setNoParent().startSpan()
                span.setAttribute(key: "command", value: String(String(describing: command).prefix { $0 != "(" }))
                route(command)
                span.end()
                Task { @MainActor in cheatSheet.chordFired() }
            },
            flags: { flags in
                Task { @MainActor in
                    cheatSheet.flagsChanged(flags)
                    spatial.flagsChanged(flags)   // #132: a held-open spatial view lands on release
                    appWindows.flagsChanged(flags)   // #188: so does the app window switcher
                    overview.flagsChanged(flags)     // #205: and a held Fn+Tab overview opens its pick
                }
            },
            keyDown: {
                backend.noteHumanInput()
                Task { @MainActor in pointerFocus.cancel() }   // #135: the keyboard has the floor
            },
            // #132: holding Fn+W/S (their autorepeat) opens the spatial view.
            repeated: { command in
                guard SpatialView.opensOnHold(command) else { return }
                Task { @MainActor in spatial.holdStarted() }
            },
        ))
        if replay.commands.count + replay.dropped > 0 {
            log.info("chords pressed during boot: \(replay.commands.count) replayed, \(replay.dropped) dropped as older than 2 s")
        }

        // #141: trackpad swipes are Fn+W/A/S/D by another route — the same `route`, the same
        // commands, so the slide animation and command outcomes are the hotkeys' own. #160: four
        // fingers up/down are Fn+Space/⇧Space the same way. Only installed while `gestures` is on;
        // `apply` turns it on and off on config changes.
        // #162: four fingers sideways drag the focused tile's edge — the store's own border-drag
        // path (#113), which a mouse drives with pointer events. The steps go through one stream,
        // so they reach the store in order: a `moved` must never overtake its `began` or `ended`.
        let (edgeDrags, edgeDragSink) = AsyncStream.makeStream(of: SwipeDrag.self)
        let dragLog = log
        Task {
            for await drag in edgeDrags {
                let report = await store.swipeEdge(drag)
                if drag.phase == .began, report != .done {
                    dragLog.info("four-finger drag: \(String(describing: report), privacy: .public)")
                }
            }
        }
        let gestures = TrackpadGestures(onSwipe: { command in
            guard !gate.isTerminating else { return }   // the tap is already stopped; so is this
            backend.noteHumanInput()
            route(command)
        }, onDrag: { drag in
            guard !gate.isTerminating else { return }
            if drag.phase == .began { backend.noteHumanInput() }
            edgeDragSink.yield(drag)
        })
        watchers.start(gestures, "trackpad gestures", config: config)

        // #138: after the socket and the tap, so its alert queues behind theirs, errors first.
        // "Don't warn again" is remembered in settings.json, like every other window edit.
        alerts.onSilence = { [weak self] key in self?.silence(key) }
        let otherWindowManagers = OtherWindowManagerWatch(silenced: { [weak self] in self?.silencedWarnings ?? [] })
        watchers.start(otherWindowManagers, "the other-window-manager watch", config: config)
        // #193: another app's secure input silences the tap without a word; this says whose. #195:
        // and a window holding it with a focused password field is never left parked out of sight.
        let secureInput = SecureInputWatcher(world: { await store.world }, onPrompts: { refs in
            Task { await store.apply(.secureInputWindows(refs)) }
        })
        watchers.start(secureInput, "the secure input watch", config: config)

        log.info("stage 8/8: config watch")
        watchConfig()
        refreshKarabiner()   // #196: a new build may live at a new path
        log.info("SpacialShell running")
    }

    // MARK: - Config

    /// A malformed config keeps the previous one: an editor mid-save must not disarm the window
    /// manager. A *missing* config is not an error — it means "all defaults". An unknown key is
    /// neither: it is skipped with a warning and the rest of the file applies (#133).
    private func loadConfig() {
        do {
            let text = try String(contentsOf: Paths.configFile, encoding: .utf8)
            fileConfig = try Config.parse(toml: text)
            log.info("config loaded from \(Paths.configFile.path, privacy: .public)")
            ProblemCenter.shared.clear(Problem.Key.config)
            // #133: a typo is skipped, not fatal; say which keys, or the user never learns why
            // their setting did nothing.
            let unknown = Config.unknownKeys(toml: text)
            if unknown.isEmpty {
                ProblemCenter.shared.clear(Problem.Key.configUnknownKeys)
            } else {
                log.warning("config has unknown keys, skipped: \(unknown.joined(separator: ", "), privacy: .public)")
                ProblemCenter.shared.report(.configUnknownKeys(unknown))
            }
        } catch CocoaError.fileReadNoSuchFile {
            fileConfig = Config()
            log.info("no config file; using defaults")
            ProblemCenter.shared.clear(Problem.Key.config)
            ProblemCenter.shared.clear(Problem.Key.configUnknownKeys)
        } catch {
            log.error("config invalid, keeping previous: \(String(describing: error), privacy: .public)")
            ProblemCenter.shared.report(.configInvalid(String(describing: error)))
        }
        config = Settings.effective(config: fileConfig, overrides: overrides)
    }

    /// A missing or unreadable settings file means "nothing overridden" — the file is ours, so a
    /// corrupt one is our problem to shrug off, not the user's config to reject. An unreadable one
    /// is moved aside first: the next save would otherwise overwrite it, destroying every setting
    /// in it for one bad byte.
    private func loadOverrides() {
        guard let data = try? Data(contentsOf: Paths.settingsFile) else { return }
        guard let decoded = try? JSONDecoder().decode(SettingsOverrides.self, from: data) else {
            let aside = Paths.settingsFile.deletingPathExtension()
                .appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: Paths.settingsFile, to: aside)
            log.error("settings.json unreadable; moved to \(aside.lastPathComponent, privacy: .public) and starting from defaults")
            return
        }
        overrides = decoded
    }

    private func saveOverrides() {
        do {
            try FileManager.default.createDirectory(at: Paths.stateDir, withIntermediateDirectories: true)
            let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
            try e.encode(overrides).write(to: Paths.settingsFile, options: .atomic)
        } catch {
            log.error("could not write settings.json: \(String(describing: error), privacy: .public)")
        }
    }

    /// The settings window changed something: persist it, re-layer, and push it through the same
    /// path a config-file edit takes.
    private func applyOverrides(_ new: SettingsOverrides) {
        overrides = new
        saveOverrides()
        // Both editors of `settings.json` hold a copy; the one that did not make this change must
        // not write its stale copy back over it on its next edit.
        settingsWindow?.update(overrides: new)
        applyEffectiveConfig()
        // `push` refreshes the layouts' copy only when the config changed, and #138's silenced
        // warnings change settings.json without changing the config.
        layouts?.update(config: config, overrides: new)
    }

    /// #138: the problem keys answered "Don't warn again".
    private var silencedWarnings: Set<String> { Set(overrides.silencedWarnings ?? []) }

    private func silence(_ key: String) {
        var new = overrides
        new.silence(key)
        applyOverrides(new)
    }

    // MARK: - Karabiner-Elements (#196)

    /// The settings button and `spacialctl karabiner-rules --write`: the user asked.
    private func writeKarabinerRules() throws {
        try Karabiner.write(for: config)
        log.info("karabiner rules written to \(Karabiner.rulesFile.path, privacy: .public)")
        ProblemCenter.shared.clear(Problem.Key.karabiner)
    }

    /// Keeps a written rules file current (deleting it is the opt-out), and otherwise offers it
    /// once under the rail cog while Karabiner-Elements is installed and the offer not dismissed.
    private func refreshKarabiner() {
        if Karabiner.rulesExist {
            do {
                if try Karabiner.write(for: config) { log.info("karabiner rules re-exported") }
            } catch {
                log.error("karabiner rules re-export failed: \(String(describing: error), privacy: .public)")
            }
        } else if Karabiner.isInstalled, !silencedWarnings.contains(Problem.Key.karabiner) {
            ProblemCenter.shared.report(.karabinerOffer)
        }
    }

    /// Watches the *directory*, not the file: editors replace configs by rename, which leaves the
    /// watched file descriptor pointing at an unlinked inode.
    private func watchConfig() {
        try? FileManager.default.createDirectory(at: Paths.configDir, withIntermediateDirectories: true)
        let fd = open(Paths.configDir.path, O_EVTONLY)
        guard fd >= 0 else {
            log.error("cannot watch \(Paths.configDir.path, privacy: .public); config reloads are off")
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            // Ruling 8: the handler runs on the main *queue*, which is not the same thing as being
            // on the main actor as far as the compiler is concerned.
            Task { @MainActor in self?.configDidChange() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        configWatch = source
    }

    private func configDidChange() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: Self.configDebounce)
            guard !Task.isCancelled, let self else { return }
            reloadConfig()
        }
    }

    private func reloadConfig() {
        let previous = config
        loadConfig()
        settingsWindow?.update(file: fileConfig)   // the baseline every control falls back to has moved
        push(previous: previous)
    }

    /// Re-layer the settings window's overrides over the file and push the result.
    private func applyEffectiveConfig() {
        let previous = config
        config = Settings.effective(config: fileConfig, overrides: overrides)
        push(previous: previous)
    }

    /// One path for both doors into a config change — a file edit and a settings-window edit end
    /// up in exactly the same place, so neither can quietly skip a step the other does.
    private func push(previous: Config) {
        // #172: before the guard, on every push — each watcher acts only on its own settings, and
        // #138's "Don't warn again" changes the silenced set, not the config.
        watchers.apply(config)
        // #210: the login item follows the setting. Only a change, or a launch with it on, touches
        // it, so a login item the user added by hand is not removed by the default `false`.
        if config.startAtLogin != previous.startAtLogin || (config.startAtLogin && !loginItemSynced) {
            loginItemSynced = true
            LoginItem.set(config.startAtLogin, log: log)
        }
        // #196: a rebind or preset change re-exports; same bytes are not rewritten. Before the
        // guard too, so "Warn again" brings a dismissed offer back now.
        refreshKarabiner()
        // #139: switched off live, pending and future writes stop; switched on, they resume.
        if persistence.enabled != config.persistState {
            persistence.enabled = config.persistState
            if !persistence.writes { saveTask?.cancel() }
            termination.persists(persistence.writes)
        }
        guard config != previous else { return }
        log.info("config changed; re-binding keys and re-laying out")
        if config.axTimeoutMs != previous.axTimeoutMs || config.refreshIntervalMs != previous.refreshIntervalMs {
            // The backend reads both once, at construction; re-creating it live would drop every
            // AX observer and re-adopt every window mid-session.
            log.notice("ax-timeout-ms / refresh-interval-ms changed; those take effect at the next launch")
        }
        shell?.update(config: config)
        spatial?.update(config: config)
        cheatSheet?.update(config: config)
        layouts?.update(config: config, overrides: overrides)
        guard let store else { return }
        let config = config
        Task { await store.update(config: config) }   // reconcile picks up new insets; onChange re-renders the panels
    }

    // MARK: - State

    private func scheduleSave(_ world: World) {
        // #235: never overwrite a non-empty `state.json` from a transient 0-display world, and never
        // race `TerminationGate`'s synchronous `saveFinalState`.
        guard persistence.writes, !world.screenOrder.isEmpty, !termination.isTerminating else { return }   // #139, #235
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.saveDebounce)
            guard !Task.isCancelled else { return }
            let placements = await self?.store?.currentPlacements() ?? [:]
            let movedApps = await self?.store?.currentMovedApps() ?? []
            let tables = await self?.store?.currentWindowTables() ?? (bundleIDs: [:], titles: [:])
            // #139: checked again here, on the main actor like `resetState`, so a reset or a switch
            // to off during the awaits above cannot be followed by one last write.
            guard !Task.isCancelled, self?.persistence.writes == true, self?.termination.isTerminating == false else { return }
            do {
                try PersistedState(world: world, placements: placements, movedApps: movedApps,
                                   bundleIDs: tables.bundleIDs, titles: tables.titles).save(to: Paths.stateFile)
            } catch {
                self?.log.error("state save failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// #139: `spacialctl reset-state` and the settings window's button. Deletes state.json and
    /// stops writing it until the next launch, which then starts fresh; the windows stay where they
    /// are. Listed as a warning until then, since "nothing is saved" is the surprising part.
    /// Returns what happened, for `spacialctl`.
    @discardableResult
    private func resetState() -> String {
        persistence.reset()
        saveTask?.cancel()
        termination.persists(false)
        do {
            try FileManager.default.removeItem(at: Paths.stateFile)
        } catch CocoaError.fileNoSuchFile {
            // Nothing saved yet, or already reset: the outcome the user asked for either way.
        } catch {
            log.error("state reset: could not delete state.json: \(String(describing: error), privacy: .public)")
            return "could not delete \(Paths.stateFile.path): \(error.localizedDescription)"
        }
        log.notice("state reset: state.json deleted; nothing is saved until the next launch")
        ProblemCenter.shared.report(.stateReset)
        return "Saved state deleted. The windows stay where they are and nothing more is saved; the next launch starts fresh."
    }

    // MARK: - Termination

    /// Ruling 10: a `DispatchSourceSignal`, never a raw C handler — the restore has to make AX
    /// calls and wait on them, neither of which is async-signal-safe.
    ///
    /// The handlers run on a **private serial queue**, not the main one. `exportForTermination()`
    /// is actor-isolated and the store's in-flight work hops through the main actor, so blocking
    /// the main thread on the export's semaphore is exactly how to make it time out.
    private func installSignalHandlers() {
        let gate = termination
        // Issue #30. `setEventHandler`'s parameter is *not* `@Sendable`, so a closure written
        // inline here — inside a `@MainActor` type — inherits main-actor isolation. libdispatch
        // then runs it on the termination queue, the isolation preamble's executor check fails,
        // and the process traps (SIGTRAP, exit 133) on the handler's first instruction: before
        // `gate.run`, i.e. before the §7.4 restore, leaving parked windows in their corner.
        // Typing the closure `@Sendable` keeps it nonisolated, which is what it always had to be.
        let handler: @Sendable () -> Void = {
            gate.run(onMainThread: false)
            exit(0)
        }
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: TerminationGate.queue)
            source.setEventHandler(handler: handler)
            source.resume()
            signalSources.append(source)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        termination.cancelRelaunch()   // #194: a logout during a reload is a logout
        termination.run(onMainThread: true)
    }
}

/// The way out (spec §7.4), reachable from a signal handler on a background queue *and* from
/// `applicationWillTerminate` on the main thread. Every step is bounded: a hung app must not cost
/// us the whole termination grace period, and every window we can still reach gets moved.
final class TerminationGate: @unchecked Sendable {
    static let queue = DispatchQueue(label: "\(Paths.bundleID).termination")
    private static let log = Logger(subsystem: Paths.bundleID, category: "termination")
    /// Ruling 10. The export only has to get four values out of an actor.
    private static let exportBudget: TimeInterval = 3
    /// Handed to `restoreAllForTermination`: one wait for every window's write, made all at once
    /// (#190), well inside the grace macOS gives a terminating app.
    private static let restoreBudget: TimeInterval = 2
    private static let teardownBudget: TimeInterval = 1
    /// #190: how long a second way out waits for the first: every budget above — the fallback's
    /// display lookup and the two teardowns are one `teardownBudget` each — and slack.
    private static let waitBudget = exportBudget + restoreBudget + 3 * teardownBudget + 2

    /// Entered by the one `run` that restores, left when its windows are back and the teardown is
    /// done — not after the trace flush, which a second way out need not wait for.
    private let restoring = DispatchGroup()

    private let lock = NSLock()
    private var store: WorldStore?
    private var backend: AXWindowBackend?
    private var tap: HotkeyTap?
    private var ipc: IPCServer?
    private var watchers: Watchers?
    private var tracing: TracerProviderSdk?
    private var onTerminateHook: (@Sendable () -> Void)?
    private var didTerminate = false
    /// #194: a plain quit (or an AppKit termination) arrived while a reload was under way; it wins.
    private var relaunchCancelled = false
    /// #139: whether the exit path writes state.json. Off with `persist-state = false` and after a
    /// reset; the restore of parked windows runs either way.
    private var writesState = true
    /// The most recent world `WorldStore.onChange` published. The fallback when the export times
    /// out — see `fallbackExport`.
    private var lastWorld: World?

    func arm(store: WorldStore, backend: AXWindowBackend) {
        lock.lock(); self.store = store; self.backend = backend; lock.unlock()
    }

    func arm(tap: HotkeyTap) {
        lock.lock(); self.tap = tap; lock.unlock()
    }

    func arm(ipc: IPCServer) {
        lock.lock(); self.ipc = ipc; lock.unlock()
    }

    /// #172: stopped at teardown, on the main actor. The hotkey tap among them is also armed on its
    /// own: it has to stop first, and it can from any thread.
    func arm(watchers: Watchers) {
        lock.lock(); self.watchers = watchers; lock.unlock()
    }

    func persists(_ writes: Bool) {
        lock.lock(); writesState = writes; lock.unlock()
    }

    func arm(tracing: TracerProviderSdk?) {
        lock.lock(); self.tracing = tracing; lock.unlock()
    }

    func arm(onTerminate: @escaping @Sendable () -> Void) {
        lock.lock(); self.onTerminateHook = onTerminate; lock.unlock()
    }

    /// Once true, command sources that cannot be stopped from this queue (the trackpad monitor is
    /// main-actor bound) drop what they see instead of moving windows the restore has decided about.
    var isTerminating: Bool { lock.withLock { didTerminate } }

    /// Called from `WorldStore`'s `onChange`, off the main actor.
    func note(world: World) {
        lock.lock(); lastWorld = world; lock.unlock()
    }

    /// The rail's Quit and `spacialctl quit`: `run` on `queue`, the same path as SIGTERM, then out.
    /// #194: with a bundle (a reload), a helper that reopens it once this process is gone is
    /// started after the windows are back and before the exit.
    func quit(relaunching bundle: URL? = nil) {
        // Set now, not on `queue`: a reload already there ends in `exit(0)`, and this would never run.
        if bundle == nil { cancelRelaunch() }
        Self.queue.async { [self] in
            run(onMainThread: false)
            if let bundle, !lock.withLock({ relaunchCancelled }) {
                do {
                    if try Relaunch.start(bundle: bundle) { Self.log.info("reloading: \(bundle.path, privacy: .public) reopens once we exit") }
                    else { Self.log.error("reload: \(bundle.path, privacy: .public) is not an app bundle; quitting only") }
                } catch {
                    Self.log.error("reload: the relaunch helper did not start (\(String(describing: error), privacy: .public)); quitting only")
                }
            }
            exit(0)
        }
    }

    func cancelRelaunch() {
        lock.withLock { relaunchCancelled = true }
    }

    /// Idempotent: SIGTERM followed by `applicationWillTerminate` must not restore twice.
    ///
    /// #190: and a second way out *waits* for the first. The two run on different threads — the
    /// signal source and `spacialctl quit` on `queue`, `applicationWillTerminate` (a Sparkle
    /// relaunch, a logout, any `NSApp.terminate`) on the main thread — so a SIGTERM that lands
    /// while AppKit is terminating, or the other way round, used to return here at once, and its
    /// caller exited (`exit(0)`, or AppKit's own once `applicationWillTerminate` returned) with the
    /// restore still under way on the other thread.
    func run(onMainThread: Bool) {
        lock.lock()
        if didTerminate {
            lock.unlock()
            let finished = DispatchSemaphore(value: 0)
            restoring.notify(queue: .global()) { finished.signal() }
            if !wait(finished, Self.waitBudget, onMainThread: onMainThread) {
                Self.log.error("the restore under way on another thread did not finish in time; exiting anyway")
            }
            return
        }
        didTerminate = true
        restoring.enter()
        let store = self.store, backend = self.backend, tap = self.tap, ipc = self.ipc, tracing = self.tracing
        let watchers = self.watchers, onTerminate = self.onTerminateHook
        lock.unlock()
        onTerminate?()
        // #148: last, after the windows are back — the flush waits on the network, bounded by the
        // exporter's timeout. It sends the spans of this very shutdown too.
        defer { tracing?.shutdown() }
        defer { restoring.leave() }

        // First, stop taking commands: a keystroke or IPC request landing between the export and
        // the restore would move windows the restore has already decided about.
        tap?.stop()
        ipc?.stop()
        guard let store, let backend else { return }

        let export = Box<TerminationExport>()
        let preParks = Box<[WindowRef: CGRect]>()
        let exported = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            // #190: stopped first, so nothing the store does can undo the restore below — the
            // restore's own writes echo back to it as moves to snap back, i.e. to park again.
            await store.stop()
            export.value = await store.exportForTermination()
            preParks.value = await store.currentPreParks()
            exported.signal()
        }
        if !wait(exported, Self.exportBudget, onMainThread: onMainThread) {
            Self.log.error("world export timed out; falling back to the last published world")
        }

        // The export may have landed while we were giving up on it; prefer it either way.
        if let e = export.value ?? fallbackExport(onMainThread: onMainThread) {
            // The 500 ms save debounce is about to be abandoned by `exit(0)`, so the last few
            // commands would be lost. This write is synchronous and happens before the restore:
            // the restore moves every window off its workspace, so a save after it would persist
            // a layout that no longer matches anything. #139: skipped when persistence is off or
            // was reset; the restore below still runs.
            if lock.withLock({ writesState }) && !e.world.screenOrder.isEmpty { saveFinalState(e) }
            Self.log.info("restoring windows before exit")
            backend.restoreAllForTermination(
                world: e.world, displays: e.displays, observed: e.observed, stranded: e.stranded,
                parked: e.parked, prePark: preParks.value ?? [:], deadline: Self.restoreBudget)
        }

        // `AXWindowBackend.stop()` and the watchers' are main-actor isolated. On the main thread we
        // are already there; from the signal queue we have to hop, and the main actor is free to answer.
        if onMainThread {
            MainActor.assumeIsolated { watchers?.stop(); backend.stop() }
        } else {
            run(Self.teardownBudget, onMainThread: false) { await MainActor.run { watchers?.stop(); backend.stop() } }
        }
        Self.log.info("terminated cleanly")
    }

    private func saveFinalState(_ e: TerminationExport) {
        do {
            var state = PersistedState(world: e.world, placements: e.placements, movedApps: e.movedApps,
                                       bundleIDs: e.bundleIDs, titles: e.titles)
            // The fallback export (store timed out) carries no placement memory; the debounced
            // save left a good one on disk moments ago, so keep that rather than forget where
            // every app lived — and, with no app per window, the rows' tabs too (#128).
            if state.placements.isEmpty, let saved = (try? PersistedState.load(from: Paths.stateFile)) ?? nil {
                state.placements = saved.placements; state.movedApps = saved.movedApps
                if e.bundleIDs.isEmpty { state.keepWindows(from: saved) }
            }
            try state.save(to: Paths.stateFile)
        } catch {
            Self.log.error("final state save failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// A timed-out export must not mean "leave every window in its parking corner" — that is the
    /// one outcome §7.4 exists to prevent, and it would happen precisely when the store is busiest.
    /// The last world `onChange` published is at most one command stale and describes the same
    /// parked windows. `observed` is empty, so the restore uses its own fallback size: a window at
    /// a sensible size in the middle of the screen beats a 1×32 sliver in a corner.
    ///
    /// `parked` is every placed window, i.e. this path keeps centring *everything*. Which windows
    /// are parked lives only in the store's side tables, and the published world does not carry
    /// it — so the choice is between scrambling a tiled layout and leaving a parked window in its
    /// corner, and §7.4 is unambiguous about which of those is worse. The real export, which knows,
    /// moves only the parked ones; this is the degraded path when the store could not answer.
    private func fallbackExport(onMainThread: Bool) -> TerminationExport? {
        lock.lock(); let world = lastWorld; lock.unlock()
        guard let world, let displays = currentDisplays(onMainThread: onMainThread), !displays.isEmpty else {
            Self.log.error("no fallback world or no displays; windows are left where they are")
            return nil
        }
        let placed = Set(world.screens.values.flatMap { $0.workspaces.flatMap(\.windows) }.filter { !$0.isPlaceholder })
        return (world: world, displays: displays, observed: [:], stranded: [:], parked: placed, placements: [:], movedApps: [],
                bundleIDs: [:], titles: [:])
    }

    /// `DisplayTopology.current()` is `@MainActor`. On the main thread we are already there; from
    /// the signal queue the main actor is free, so the hop is bounded and cheap.
    private func currentDisplays(onMainThread: Bool) -> [DisplayInfo]? {
        if onMainThread { return MainActor.assumeIsolated { DisplayTopology.current() } }
        let displays = Box<[DisplayInfo]>()
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            displays.value = await MainActor.run { DisplayTopology.current() }
            done.signal()
        }
        guard done.wait(timeout: .now() + Self.teardownBudget) == .success else { return nil }
        return displays.value
    }

    private func run(
        _ budget: TimeInterval, onMainThread: Bool, _ body: @escaping @Sendable () async -> Void,
    ) {
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await body()
            done.signal()
        }
        _ = wait(done, budget, onMainThread: onMainThread)
    }

    /// Ruling 10's bridge: a bounded `Task` + `DispatchSemaphore`. With one refinement for the
    /// main-thread path (`applicationWillTerminate`, which is how a bundled app is told about a
    /// logout): the store can only answer once its in-flight work finishes, and that work — a
    /// refresh session — hops through the **main actor**. Blocking the main thread outright is
    /// therefore the one sure way to *cause* the timeout we are guarding against, and the cost of
    /// that timeout is every window left in its parking corner. So on the main thread the wait is
    /// sliced, and the main run loop (which is what drains the main actor) is serviced in between.
    /// Same total budget either way.
    private func wait(_ semaphore: DispatchSemaphore, _ budget: TimeInterval, onMainThread: Bool) -> Bool {
        guard onMainThread else { return semaphore.wait(timeout: .now() + budget) == .success }
        let deadline = Date(timeIntervalSinceNow: budget)
        while Date() < deadline {
            // The 5 ms semaphore wait is also what paces the loop — `RunLoop.run(before:)` returns
            // immediately when there is nothing to service, and must not be allowed to spin.
            if semaphore.wait(timeout: .now() + .milliseconds(5)) == .success { return true }
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
        }
        return semaphore.wait(timeout: .now()) == .success
    }
}

/// What `WorldStore.exportForTermination()` hands back.
private typealias TerminationExport = (
    world: World, displays: [DisplayInfo], observed: [WindowRef: CGRect], stranded: [WindowRef: CGRect],
    parked: Set<WindowRef>, placements: [String: UUID], movedApps: Set<String>,
    bundleIDs: [WindowRef: String], titles: [WindowRef: String]
)

/// A one-shot handoff out of a `Task` into a semaphore-blocked thread.
private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    var value: T? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
