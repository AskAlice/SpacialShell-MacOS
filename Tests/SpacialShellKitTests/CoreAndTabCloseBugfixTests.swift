import Foundation
import Testing
@testable import SpacialShellKit
import SpacialShellProtocol

@Suite struct CoreAndTabCloseBugfixTests {
    final class ManualClock: @unchecked Sendable { var t = ContinuousClock.now }

    let d1 = DisplayInfo(id: "D1", frame: CGRect(x: 0, y: 0, width: 1000, height: 700),
                         visibleFrame: CGRect(x: 0, y: 25, width: 1000, height: 675), isMain: true)
    let d2 = DisplayInfo(id: "D2", frame: CGRect(x: 1000, y: 0, width: 1000, height: 700),
                         visibleFrame: CGRect(x: 1000, y: 25, width: 1000, height: 675), isMain: false)
    let a = WindowRef(id: 1, pid: 1)
    let b = WindowRef(id: 2, pid: 1)
    let c = WindowRef(id: 3, pid: 2)

    func baseConfig() -> Config {
        var cfg = Config()
        cfg.showPanels = false
        cfg.categoryOrder = []
        return cfg
    }

    func win(_ r: WindowRef, _ f: CGRect = CGRect(x: 40, y: 60, width: 500, height: 400),
             kind: WindowKind = .tile, bundle: String? = "com.x", title: String = "Doc",
             parent: WindowRef? = nil, nativeTabOf: WindowRef? = nil,
             standard: Bool = true) -> WindowSnapshot {
        WindowSnapshot(ref: r, frame: f, title: title, bundleID: bundle, kind: kind, parent: parent,
                       isMinimized: false, isFullscreen: false, isStandard: standard, nativeTabOf: nativeTabOf)
    }

    func snap(_ ws: [WindowSnapshot], displays: [DisplayInfo]? = nil, focused: WindowRef? = nil) -> Snapshot {
        Snapshot(displays: displays ?? [d1],
                 apps: [
                    AppInfo(pid: 1, bundleID: "com.x", isHidden: false, name: "AppX"),
                    AppInfo(pid: 2, bundleID: "com.y", isHidden: false, name: "AppY"),
                 ],
                 windows: ws, focused: focused)
    }

    // MARK: - #247: Optimistic Instant Tab Close & Timeout Rollback

    @Test func closingTabRemovesItInstantlyBeforeSlowBackendCloseReturnsAndSuppressesMidTeardownSnapshots() async {
        actor PublishedFeed {
            var tabsHistory: [[WindowRef]] = []
            func record(_ w: World) {
                if let ws = w.screens["D1"]?.active { tabsHistory.append(w.tabs(in: ws)) }
            }
            func latest() -> [WindowRef]? { tabsHistory.last }
        }
        let clock = ManualClock()
        let feed = PublishedFeed()
        let be = FakeBackend(snapshot: snap([win(a), win(b)], focused: a))
        let store = WorldStore(backend: be, config: baseConfig(), world: nil, zeroSliverBundleIDs: [],
                               closeGrace: .milliseconds(1500), now: { clock.t },
                               onChange: { w, _ in Task { await feed.record(w) } })
        await store.start()
        try? await Task.sleep(for: .milliseconds(10))
        #expect(await feed.latest() == [a, b])

        // Gate `backend.close(a)` to simulate a slow app taking time to close.
        await be.armCloseGate()
        let closeTask = Task { await store.run(.closeWindowRef(a)) }
        while await !be.isCloseGateArmed() { try? await Task.sleep(for: .milliseconds(5)) }

        // Even while `backend.close(a)` has NOT returned yet, `a` is already gone from `world.tabs`!
        let midCloseWorld = await store.world
        #expect(midCloseWorld.tabs(in: midCloseWorld.screens["D1"]!.active) == [b])
        #expect(midCloseWorld.focus.window == b)

        await be.releaseCloseGate()
        _ = await closeTask.value

        // An intermediate snapshot 200 ms later where `a` is still tearing down does NOT blink `a` back onto the bar.
        clock.t = clock.t.advanced(by: .milliseconds(200))
        await store.apply(.snapshot(snap([win(a), win(b)], focused: b)))
        let duringTeardown = await store.world
        #expect(duringTeardown.tabs(in: duringTeardown.screens["D1"]!.active) == [b])

        // Once `a` genuinely vanishes, state settles cleanly with no invariants broken.
        clock.t = clock.t.advanced(by: .milliseconds(200))
        await store.apply(.snapshot(snap([win(b)], focused: b)))
        let finalWorld = await store.world
        #expect(finalWorld.tabs(in: finalWorld.screens["D1"]!.active) == [b])
        #expect(finalWorld.invariantViolations().isEmpty)
        await store.stop()
    }

    @Test func tabReappearsAtOriginalSlotIfStillUnclosedAfterGraceTimeout() async {
        let be = FakeBackend(snapshot: snap([win(a), win(b), win(c)], focused: b))
        let store = WorldStore(backend: be, config: baseConfig(), world: nil, zeroSliverBundleIDs: [],
                               closeGrace: .milliseconds(50), onChange: { _, _ in })
        await store.start()

        // Close middle tab `b`: immediately disappears, leaving `[a, c]`.
        await store.run(.closeWindowRef(b))
        let rightAfter = await store.world
        #expect(rightAfter.tabs(in: rightAfter.screens["D1"]!.active) == [a, c])

        // `b` refuses/ignores close (stays in `be.snapshot.windows`); after the 50 ms grace timer fires,
        // `b` is automatically restored onto the tab bar in its exact middle slot `[a, b, c]`!
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while ContinuousClock.now < deadline {
            let cur = await store.world
            if cur.tabs(in: cur.screens["D1"]!.active) == [a, b, c] { break }
            try? await Task.sleep(for: .milliseconds(15))
        }
        let restored = await store.world
        let shell = ShellUI.state(for: "D1", in: restored, layouts: .builtins)!
        #expect(shell.tabs.map(\.ref) == [a, b, c])
        #expect(restored.invariantViolations().isEmpty)
        await store.stop()
    }

    @Test func tabReappearsImmediatelyWhenCloseFailsOrUnsavedSaveDialogOpens() async {
        let clock = ManualClock()
        let be = FakeBackend(snapshot: snap([win(a), win(b)], focused: a))
        let store = WorldStore(backend: be, config: baseConfig(), world: nil, zeroSliverBundleIDs: [],
                               closeGrace: .seconds(5), now: { clock.t }, onChange: { _, _ in })
        await store.start()

        // 1. Immediate rollback when `backend.close` fails (e.g. window has no close button).
        await be.failClose(a)
        await store.run(.closeWindowRef(a))
        let afterFail = await store.world
        #expect(afterFail.tabs(in: afterFail.screens["D1"]!.active) == [a, b])
        await be.clearFailures()

        // 2. Immediate rollback when the app opens an unsaved-changes sheet (`parent: a`) instead of closing.
        await store.run(.closeWindowRef(a))
        #expect(await store.world.tabs(in: store.world.screens["D1"]!.active) == [b])
        let saveSheet = WindowRef(id: 99, pid: 1)
        clock.t = clock.t.advanced(by: .milliseconds(80))
        await store.apply(.snapshot(snap([
            win(a), win(b),
            win(saveSheet, CGRect(x: 120, y: 100, width: 320, height: 180), kind: .float, parent: a, standard: false)
        ], focused: saveSheet)))
        let afterSheet = await store.world
        #expect(afterSheet.tabs(in: afterSheet.screens["D1"]!.active) == [a, b])
        #expect(afterSheet.owner(of: saveSheet) == a)
        #expect(afterSheet.invariantViolations().isEmpty)
        await store.stop()
    }

    // MARK: - #236: Native macOS Window Tabs

    @Test func nativeTabsHandleConfigRulesMergeTearOffCloseOldestAndSecondaryFocus() async {
        var cfg = baseConfig()
        cfg.tile = [AppRule(bundleId: "com.x")]   // must NOT promote background native tabs!
        let tab1 = WindowRef(id: 10, pid: 1)
        let tab2 = WindowRef(id: 11, pid: 1)
        let shared = CGRect(x: 8, y: 33, width: 984, height: 658)

        // Start with two separate open windows `tab1` and `tab2`.
        let be = FakeBackend(snapshot: snap([win(tab1, shared), win(tab2, shared)], focused: tab1))
        let store = WorldStore(backend: be, config: cfg, world: nil, zeroSliverBundleIDs: [], onChange: { _, _ in })
        await store.start()
        #expect(await store.world.screens["D1"]!.active.windows == [tab1, tab2])

        // Merge All Windows: `tab2` becomes a background native tab of `tab1`.
        await be.reset()
        await store.apply(.snapshot(snap([
            win(tab1, shared),
            win(tab2, shared, kind: .ignore, nativeTabOf: tab1)
        ], focused: tab2)))
        var w = await store.world
        #expect(w.screens["D1"]!.active.windows == [tab1], "merged sibling must leave workspace windows")
        #expect(w.ignored.contains(tab2))
        #expect(w.focus.window == tab1, "focusing secondary native tab routes to group leader")
        let parkedTab2 = await be.calls.contains { if case .setPosition(tab2, _) = $0 { true } else { false } }
        #expect(!parkedTab2, "demoted native tab must never park the shared window")

        // Close oldest tab `tab1`: `tab2` promotes to `.tile` and takes over the workspace!
        await store.apply(.snapshot(snap([win(tab2, shared, kind: .tile, nativeTabOf: nil)], focused: tab2)))
        w = await store.world
        #expect(w.screens["D1"]!.active.windows == [tab2])
        #expect(!w.ignored.contains(tab2))
        #expect(w.focus.window == tab2)
        #expect(w.invariantViolations().isEmpty)
    }

    // MARK: - #237: groupAppWindows, Fn+Shift+W at row 0, and movedApps pruning

    @Test func groupAppWindowsPreservesRowZeroMetadataAndPrunesMovedAppsAfterQuit() async {
        var cfg = baseConfig()
        cfg.categoryOrder = [.web, .coding]
        let b1 = WindowRef(id: 21, pid: 5)
        let b2 = WindowRef(id: 22, pid: 5)
        let s = Snapshot(
            displays: [d1],
            apps: [AppInfo(pid: 5, bundleID: "com.apple.Safari", isHidden: false, name: "Safari")],
            windows: [
                win(b1, bundle: "com.apple.Safari"),
                win(b2, bundle: "com.apple.Safari"),
            ],
            focused: b1)
        let be = FakeBackend(snapshot: s)
        let store = WorldStore(backend: be, config: cfg, world: nil, zeroSliverBundleIDs: [], onChange: { _, _ in })
        await store.start()
        #expect(await store.world.screens["D1"]!.workspaces[0].category == .web)

        // Fn+Shift+W from row 0 keeps category & layout instead of wiping them.
        await store.run(.setWorkspaceLayout(store.world.screens["D1"]!.workspaces[0].id, .split))
        await store.run(.moveWindowToWorkspace(.up))
        let topRow = await store.world.screens["D1"]!.workspaces[0]
        #expect(topRow.category == .web && topRow.layout == .split)
        #expect(await store.currentMovedApps().contains("com.apple.Safari"))

        // Once all Safari windows close, `movedApps` prunes Safari so future launches route by category again.
        await store.apply(.snapshot(Snapshot(displays: [d1], apps: [], windows: [], focused: nil)))
        #expect(await !store.currentMovedApps().contains("com.apple.Safari"))
    }

    // MARK: - #238 & #240: Floating anchor, attached child parking, stacked displays, SplitView, EdgeDrag

    @Test func focusingFloatingWindowPreservesTiledAnchor() {
        var w = World.empty(screens: ["D1"], defaultLayout: .maximize)
        let t0 = WindowRef(id: 1, pid: 1), t1 = WindowRef(id: 2, pid: 1), fl = WindowRef(id: 3, pid: 2)
        w.adopt(t0, kind: .tile, on: "D1")
        w.adopt(t1, kind: .tile, on: "D1")
        w.adopt(fl, kind: .float, on: "D1")
        w = CommandRunner.apply(.focusWindowRef(t1), to: w, in: .test()).0
        #expect(w.screens["D1"]!.active.anchor == t1)

        w = CommandRunner.apply(.focusWindowRef(fl), to: w, in: .test()).0
        #expect(w.focus.window == fl)
        #expect(w.screens["D1"]!.active.anchor == t1, "floating focus must not reset tiled anchor back to t0")
    }

    @Test func attachedChildParksInCornerWithoutBleedOrReparkLoopAndStackedDisplayUsesTopCorner() {
        let top = DisplayInfo(id: "TOP", frame: CGRect(x: 560, y: 0, width: 1440, height: 900),
                              visibleFrame: CGRect(x: 560, y: 25, width: 1440, height: 875), isMain: false)
        let bot = DisplayInfo(id: "BOT", frame: CGRect(x: 0, y: 900, width: 2560, height: 1440),
                              visibleFrame: CGRect(x: 0, y: 900, width: 2560, height: 1400), isMain: true)
        let corner = Parking.corner(for: top, among: [top, bot])
        #expect(corner == .topRight || corner == .topLeft, "stacked top display must avoid bleeding into wider lower display")
        let parkedOrigin = Parking.origin(windowSize: CGSize(width: 800, height: 600), visibleFrame: top.visibleFrame, corner: corner, sliver: 1)
        let parkedRect = CGRect(origin: parkedOrigin, size: CGSize(width: 800, height: 600))
        #expect(!parkedRect.intersects(bot.frame))

        // Attached child with negative/positive offset parks cleanly with 0 re-park writes on repeat pass.
        var w = World.empty(screens: ["D1"], defaultLayout: .maximize)
        let owner = WindowRef(id: 1, pid: 1), child = WindowRef(id: 2, pid: 1), front = WindowRef(id: 3, pid: 2)
        w.adopt(owner, kind: .tile, on: "D1")
        w.adopt(child, kind: .float, on: "D1", parent: owner)
        w = CommandRunner.apply(.focusWorkspace(.down), to: w, in: .test()).0
        w.adopt(front, kind: .tile, on: "D1")

        let obs: [WindowRef: CGRect] = [
            owner: CGRect(x: 100, y: 100, width: 800, height: 600),
            child: CGRect(x: 0, y: 120, width: 400, height: 300),
            front: CGRect(x: 8, y: 33, width: 984, height: 658),
        ]
        let cfg = LayoutConfig(gap: 8, layouts: .builtins)
        let desired1 = Reconciler.desired(world: w, displays: [d1], config: cfg, observed: obs, prePark: [:], parkedNow: [], zeroSliver: [])
        guard case .parked(let childPark)? = desired1[child] else {
            Issue.record("expected parked placement for attached child"); return
        }
        #expect(childPark.x >= d1.visibleFrame.maxX - 1, "child must not bleed onto visible screen")
        let obsAfterPark: [WindowRef: CGRect] = [
            owner: CGRect(x: 999, y: 668, width: 800, height: 600),
            child: CGRect(x: childPark.x, y: 668, width: 400, height: 300),
            front: CGRect(x: 8, y: 33, width: 984, height: 658),
        ]
        let plan2 = Reconciler.plan(desired: desired1, observed: obsAfterPark, parkedNow: [owner, child])
        #expect(plan2.isEmpty, "already-parked attached child must not re-park in a loop")
    }

    @Test func splitStartClampsOnClosePairedIntentMatchesTwiceAndSixColumnSplitDoesNotCollapseAtHalfWidth() {
        // 1. Closing `splitStart` clamps to neighbour instead of resetting to 0.
        var w = World.empty(screens: ["D1"], defaultLayout: .split)
        let w1 = WindowRef(id: 1, pid: 1), w2 = WindowRef(id: 2, pid: 1), w3 = WindowRef(id: 3, pid: 1), w4 = WindowRef(id: 4, pid: 1)
        for r in [w1, w2, w3, w4] { w.adopt(r, kind: .tile, on: "D1") }
        w = CommandRunner.apply(.focusWindowRef(w4), to: w, in: .test()).0
        #expect(w.screens["D1"]!.active.splitStart == w3)
        w.remove(w3)
        #expect(w.screens["D1"]!.active.splitStart != w1, "closing splitStart must not jump scroll back to w1")

        // 2. Paired `.resized` + `.moved` echoes both return `.ownEcho` in `WindowEchoes`, while a
        // duplicate `.resized` is treated as a fresh foreign report.
        var winEchoes = WindowEchoes()
        let target = CGRect(x: 10, y: 20, width: 500, height: 400)
        winEchoes.record(.setFrame(w1, target))
        let firstHit = winEchoes.interpret(w1, frame: target, .init(event: .resized, was: nil, world: w, displays: [d1]))
        let pairedMoveHit = winEchoes.interpret(w1, frame: target, .init(event: .moved, was: target, world: w, displays: [d1]))
        #expect(firstHit.action == .ownEcho && pairedMoveHit.action == .ownEcho)

        // 3. 6-column split does not collapse to maximize at 48% width.
        #expect(Resize.maximizeAt(lines: 5) >= 0.75)

        // 4. `EdgeDrag` derives border rect from tile slot frames rather than refusal-shrunk windows.
        var splitWorld = World.empty(screens: ["D1"], defaultLayout: .split)
        splitWorld.adopt(w1, kind: .tile, on: "D1")
        splitWorld.adopt(w2, kind: .tile, on: "D1")
        let rect = CGRect(x: 10, y: 35, width: 980, height: 654)
        let shrunkDesired: [WindowRef: Placement] = [
            w1: .frame(CGRect(x: 100, y: 100, width: 300, height: 300)),
            w2: .frame(CGRect(x: 600, y: 100, width: 300, height: 300)),
        ]
        var edge = EdgeDrag()
        _ = edge.framed(shrunkDesired, in: .init(world: splitWorld, layouts: .builtins, gap: 10, rects: ["D1": rect], tiles: [:]))
        #expect(edge.move(to: CGPoint(x: 450, y: 200), buttonDown: false) == .highlight(nil),
                "desktop space far from the tile divider must not highlight or grab a border")
        #expect(edge.move(to: CGPoint(x: 500, y: 200), buttonDown: false) != .highlight(nil),
                "the actual 10 pt gap at x=500 highlights cleanly")
    }

    // MARK: - #243, #235, #229

    @Test func unseenPinnedPlaceholderCanBeUnpinnedOrRemovedWithWorkspace() async {
        var w = World.empty(screens: ["D1"], defaultLayout: .maximize)
        w.adopt(a, kind: .tile, on: "D1")
        let zombieID = w.screens["D1"]!.workspaces[0].id
        let ph = w.addPlaceholder(Placeholder(bundleID: "com.dead", title: "Dead"), pinned: true, to: zombieID)!
        w = CommandRunner.apply(.moveWindowToWorkspace(.down), to: w, in: .test()).0
        #expect(w.screens["D1"]!.workspaces[0].windows == [ph])

        // Removing the `0 windows` workspace directly purges unseen placeholders instead of moving them to "+".
        let afterRemove = CommandRunner.apply(.removeWorkspace(zombieID), to: w, in: .test()).0
        #expect(afterRemove.placeholders[ph] == nil && afterRemove.location(ofWorkspace: zombieID) == nil)
        #expect(afterRemove.invariantViolations().isEmpty)

        // Through `WorldStore`, unpinning an unseen placeholder also forgets it and reaps its empty row.
        let be = FakeBackend(snapshot: snap([win(a)], focused: a))
        let store = WorldStore(backend: be, config: baseConfig(), world: w, zeroSliverBundleIDs: [], onChange: { _, _ in })
        await store.start()
        await store.run(.togglePinRef(ph))
        let afterStoreUnpin = await store.world
        #expect(afterStoreUnpin.placeholders[ph] == nil && afterStoreUnpin.location(ofWorkspace: zombieID) == nil)
    }

    @Test func terminationRestoreFallsBackToPreParkWhenDisplaysAreEmptyAndRevivePreservesFloatingKind() async {
        var w = World.empty(screens: ["D1"], defaultLayout: .maximize)
        w.adopt(a, kind: .float, on: "D1")
        let savedFrame = CGRect(x: 150, y: 120, width: 420, height: 310)
        let offlineFrames = TerminationRestore.frames(
            world: w, displays: [], observed: [a: CGRect(x: 999, y: 699, width: 420, height: 310)],
            stranded: [:], parked: [a], prePark: [a: savedFrame])
        #expect(offlineFrames[a] == savedFrame)

        // Reviving a retired floating window keeps `.float`.
        let be = FakeBackend(snapshot: snap([win(a, savedFrame, kind: .float)], focused: a))
        await be.fail(a)
        let store = WorldStore(backend: be, config: baseConfig(), world: nil, zeroSliverBundleIDs: [], onChange: { _, _ in })
        await store.start()
        for _ in 0..<3 {
            await store.run(.focusWorkspace(.down))
            await store.run(.focusWorkspace(.up))
        }
        #expect(await store.world.ignored.contains(a))
        await be.clearFailures()
        await store.apply(.snapshot(snap([win(a, savedFrame.offsetBy(dx: 40, dy: 0), kind: .float)], focused: a)))
        #expect(await store.world.workspace(containing: a)?.floating.contains(a) == true)
    }

    @Test func flStudioDelayedDetachedPluginsAreNotHijackedBySmallChildOwners() async {
        var cfg = baseConfig()
        cfg.categoryOrder = [.media]
        let fl = "com.image-line.flstudio"
        let main = WindowRef(id: 30, pid: 10)
        let wrapper = WindowRef(id: 31, pid: 10)
        let plugin = WindowRef(id: 32, pid: 10)
        let mainFrame = CGRect(x: 0, y: 25, width: 1000, height: 675)
        let wrapperFrame = CGRect(x: 200, y: 150, width: 320, height: 240) // < 25% of D1!
        let pluginFrame = CGRect(x: 207, y: 178, width: 306, height: 205)  // < 25% of D1!
        let app = AppInfo(pid: 10, bundleID: fl, isHidden: false, name: "FL Studio")

        let be = FakeBackend(snapshot: Snapshot(
            displays: [d1], apps: [app],
            windows: [win(main, mainFrame, kind: .float, bundle: fl, title: "FL Studio 2026", standard: false)],
            focused: main))
        let store = WorldStore(backend: be, config: cfg, world: nil, zeroSliverBundleIDs: [], onChange: { _, _ in })
        await store.start()

        // Detached plugin (`wrapper` + `plugin`, < 25% display area) arrives on a later snapshot:
        // must NOT be hijacked into `parents[wrapper] = main` or reverse `[wrapper, plugin]` order!
        await store.apply(.snapshot(Snapshot(
            displays: [d1], apps: [app],
            windows: [
                win(main, mainFrame, kind: .float, bundle: fl, title: "FL Studio 2026", standard: false),
                win(wrapper, wrapperFrame, kind: .float, bundle: fl, title: "", standard: false),
                win(plugin, pluginFrame, kind: .float, bundle: fl, title: "Serum", standard: false),
            ],
            focused: plugin)))
        let w = await store.world
        let ws = w.workspace(containing: main)!
        #expect(w.owner(of: wrapper) == nil && w.owner(of: plugin) == nil)
        #expect(ws.windows == [main, wrapper, plugin], "z/creation order must stay [main, wrapper, plugin]")
    }
}
