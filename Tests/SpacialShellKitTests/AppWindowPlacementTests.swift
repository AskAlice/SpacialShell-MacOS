import Foundation
import Testing
@testable import SpacialShellKit

extension WorldStoreTests {
    @Test(arguments: [499.0, 500.0, 501.0])
    func onlyPopoutsStrictlyBelowAQuarterOfTheirDisplayFloat(width: Double) async {
        let main = CGRect(x: 0, y: 25, width: 800, height: 600)
        let (store, be) = await make(snap([win(a, main)], focused: a))
        let popup = CGRect(x: 100, y: 100, width: width, height: 350)
        await be.open(b, at: popup)
        await store.apply(.snapshot(snap([win(a, main), win(b, popup)], focused: b)))
        let world = await store.world
        #expect(world.workspace(containing: b)?.floating.contains(b) == (width < 500))
        #expect(world.owner(of: b) == (width < 500 ? a : nil))
        #expect(world.focus.window == b)
        if width < 500 {
            #expect(await be.frames[b]?.size == popup.size)
            #expect(world.tabs(in: world.workspace(containing: a)!) == [a])
            await be.reset()
            await store.run(.focusWindowRef(a))
            #expect(await be.calls.contains(.raiseWithoutActivating(b)))
            #expect(await store.world.focus.window == a)
            await store.apply(.snapshot(snap([win(a, main), win(b, main)], focused: b)))
            #expect(await store.world.workspace(containing: b)?.floating.contains(b) == true)
        }
    }

    @Test func anExplicitTileRuleWinsOverSmallPopoutDetection() async {
        var config = m1Config(); config.tile = [AppRule(bundleId: "com.x")]
        let (store, _) = await make(snap([win(a)], focused: a), config: config)
        await store.apply(.snapshot(snap([win(a), win(b)], focused: b)))
        #expect(await store.world.owner(of: b) == nil)
        #expect(await store.world.workspace(containing: b)?.floating.contains(b) == false)
    }

    @Test func aSmallWindowNeedsAnOwnerOnItsOwnDisplay() async {
        let (store, _) = await make(twoDisplays([win(a)], focused: a))
        let frame = CGRect(x: d2.frame.minX + 50, y: d2.frame.minY + 50, width: 200, height: 150)
        await store.apply(.snapshot(twoDisplays([win(a), win(b, frame)], focused: b)))
        #expect(await store.world.owner(of: b) == nil)
        #expect(await store.world.workspace(containing: b)?.floating.contains(b) == false)
    }

    @Test func movingOneWindowCarriesItsAppGroupOnThatDisplay() async {
        let other = WindowRef(id: 3, pid: 3)
        let (store, _) = await make(snap([win(a), win(b), win(other, bundle: "com.other")], focused: a), config: routing())
        let destination = await store.world.workspace(containing: other)!.id
        await store.run(.moveWindowRefToWorkspace(b, destination, follow: false))
        #expect(await store.world.workspace(containing: a)?.id == destination)
        #expect(await store.world.workspace(containing: b)?.id == destination)
        #expect(await store.currentMovedApps().contains("com.x"))
        let later = WindowRef(id: 4, pid: 4)
        await store.apply(.snapshot(snap([win(a), win(b), win(other, bundle: "com.other"),
                                         win(later, CGRect(x: 0, y: 25, width: 800, height: 600))])))
        #expect(await store.world.workspace(containing: later)?.id == destination)
        #expect(await store.world.invariantViolations().isEmpty)
    }

    @Test func existingAppSplitsAreRepairedWithoutCrossingDisplays() async {
        let other = WindowRef(id: 3, pid: 1)
        var world = World.empty(screens: ["D1", "D2"], defaultLayout: .maximize)
        world.adopt(a, kind: .tile, on: "D1")
        world = CommandRunner.apply(.focusWorkspace(.down), to: world, in: .test()).0
        world.adopt(b, kind: .float, on: "D1")
        world.adopt(other, kind: .tile, on: "D2")
        let there = CGRect(x: d2.frame.minX + 50, y: d2.frame.minY + 50, width: 600, height: 400)
        let (store, _) = await make(twoDisplays([win(a), win(b, kind: .float), win(other, there)], focused: b),
                                    config: routing(), world: world)
        let grouped = await store.world
        #expect(grouped.workspace(containing: a)?.id == grouped.workspace(containing: b)?.id)
        #expect(grouped.workspace(containing: b)?.floating.contains(b) == true)
        #expect(grouped.location(of: other)?.screen == "D2")
        #expect(grouped.location(of: a)?.screen == "D1")
        #expect(grouped.invariantViolations().isEmpty)
    }

    /// #229: FL Studio's custom-chrome windows float in the Media row (despite Info.plist declaring
    /// utilities), keep their native positions (preserving plugin wrapper + UI alignment and
    /// detached panel placement), park/unpark together on workspace switches, and clamp only if
    /// opened off-screen.
    @Test func flStudioLandsInMediaPreservesPairedPluginPositionsAndParksTogether() async {
        let fl = "com.image-line.flstudio"
        let main = WindowRef(id: 10, pid: 10)
        let wrapper = WindowRef(id: 11, pid: 10)
        let plugin = WindowRef(id: 12, pid: 10)
        let offscreen = WindowRef(id: 13, pid: 10)
        let mainFrame = CGRect(x: 0, y: 25, width: 1000, height: 675)
        let wrapperFrame = CGRect(x: 113, y: 120, width: 574, height: 480)
        let pluginFrame = CGRect(x: 120, y: 148, width: 560, height: 445)
        let offscreenFrame = CGRect(x: 900, y: 600, width: 300, height: 200)
        func flWin(_ r: WindowRef, _ f: CGRect, title: String = "") -> WindowSnapshot {
            WindowSnapshot(ref: r, frame: f, title: title, bundleID: fl, kind: .float, parent: nil,
                           isMinimized: false, isFullscreen: false, isStandard: false)
        }
        let s = Snapshot(
            displays: [d1],
            apps: [AppInfo(pid: 10, bundleID: fl, isHidden: false, systemCategory: "public.app-category.utilities", name: "FL Studio")],
            windows: [
                flWin(wrapper, wrapperFrame),
                flWin(plugin, pluginFrame),
                flWin(main, mainFrame, title: "FL Studio 2026"),
            ],
            focused: plugin,
        )
        let (store, be) = await make(s, config: routing())
        let world = await store.world
        let row = world.workspace(containing: main)
        #expect(row?.category == .media)
        #expect(world.workspace(containing: wrapper)?.id == row?.id)
        #expect(world.workspace(containing: plugin)?.id == row?.id)
        #expect(await be.frames[main] == mainFrame)
        #expect(await be.frames[wrapper] == wrapperFrame)
        #expect(await be.frames[plugin] == pluginFrame)

        // Switching away parks all FL Studio windows; switching back restores their exact frames.
        await be.reset()
        await store.run(.focusWorkspace(.down))
        #expect(await be.calls.contains(where: { if case .setPosition(main, _) = $0 { true } else { false } }))
        #expect(await be.calls.contains(where: { if case .setPosition(wrapper, _) = $0 { true } else { false } }))
        #expect(await be.calls.contains(where: { if case .setPosition(plugin, _) = $0 { true } else { false } }))
        await be.reset()
        await store.run(.focusWorkspace(.up))
        #expect(await be.frames[main] == mainFrame)
        #expect(await be.frames[wrapper] == wrapperFrame)
        #expect(await be.frames[plugin] == pluginFrame)

        // An off-screen FL Studio window is clamped back inside the display without moving the others.
        await be.open(offscreen, at: offscreenFrame)
        await store.apply(.snapshot(Snapshot(
            displays: [d1],
            apps: s.apps,
            windows: s.windows + [flWin(offscreen, offscreenFrame)],
            focused: offscreen,
        )))
        #expect(await be.frames[offscreen] == CGRect(x: 700, y: 500, width: 300, height: 200))
        #expect(await be.frames[wrapper] == wrapperFrame)
        #expect(await be.frames[plugin] == pluginFrame)
    }
}
