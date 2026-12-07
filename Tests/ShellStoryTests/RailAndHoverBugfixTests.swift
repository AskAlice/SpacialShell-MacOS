import AppKit
import Foundation
import SwiftUI
import Testing
import SpacialShellKit
import SpacialShellProtocol
@testable import SpacialShellUI

@MainActor
@Suite(.serialized) struct RailAndHoverBugfixTests {
    private let meta: (Int32) -> AppMeta = { pid in
        AppMeta(name: "App \(abs(pid))", icon: nil, bundleID: "com.apple.Terminal", category: .terminal)
    }

    private final class Sent: @unchecked Sendable {
        var commands: [Command] = []
    }

    private final class PointerStage {
        var pointer: CGPoint
        init(_ pointer: CGPoint) { self.pointer = pointer }
    }

    private nonisolated static func sampleCGImage() -> CGImage {
        let ctx = CGContext(
            data: nil, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
        return ctx.makeImage()!
    }

    // MARK: - #243: placeholder Pin/Unpin & workspace menu

    @Test func placeholderWindowMenuIncludesPinOrUnpinBetweenOpenAndClose() throws {
        _ = NSApplication.shared
        let ref = WindowRef(id: 9, pid: WindowRef.placeholderPid(bundleID: "com.apple.Terminal"))
        let sent = Sent()

        let pinnedInfo = RailMenu.WindowInfo(
            ref: ref, title: "~/code — zsh", isFloating: false, isPinned: true, isPlaceholder: true)
        let pinnedMenu = RailMenu.window(pinnedInfo, rail: [], metaFor: meta) { sent.commands.append($0) }
        #expect(pinnedMenu.items.map(\.title) == ["Open", "Unpin", "Close"])
        #expect(pinnedMenu.items[1].isEnabled)
        #expect(pinnedMenu.items[1].image != nil)
        #expect(!pinnedMenu.items[2].isEnabled, "a pinned placeholder cannot close until unpinned")
        pinnedMenu.performActionForItem(at: 1)
        #expect(sent.commands == [.togglePinRef(ref)])

        let unpinnedInfo = RailMenu.WindowInfo(
            ref: ref, title: "~/code — zsh", isFloating: false, isPinned: false, isPlaceholder: true)
        let unpinnedMenu = RailMenu.window(unpinnedInfo, rail: [], metaFor: meta) { sent.commands.append($0) }
        #expect(unpinnedMenu.items.map(\.title) == ["Open", "Pin", "Close"])
        #expect(unpinnedMenu.items[1].isEnabled)
        #expect(unpinnedMenu.items[2].isEnabled)
    }

    @Test func shellControllerWindowInfoReadsPlaceholderTitleAndPinState() throws {
        let display: DisplayID = "D1"
        let wsID = UUID()
        var world = World(
            screens: [display: Screen(display: display, workspaces: [
                Workspace(id: wsID, name: "Code", layout: .split),
                Workspace(name: "Workspace", layout: .maximize),
            ], activeIndex: 0)],
            screenOrder: [display],
            focus: Focus(screen: display, window: nil),
            ephemeral: [], ignored: [], hidden: [], parents: [:], defaultLayout: .maximize)

        let pinnedRef = world.addPlaceholder(
            Placeholder(bundleID: "com.apple.Terminal", title: "~/code/spacial-shell — zsh"),
            floating: true, pinned: true, to: wsID)!
        let untitledRef = world.addPlaceholder(
            Placeholder(bundleID: "com.apple.Safari", title: ""),
            floating: false, pinned: false, to: wsID)!

        let pinnedInfo = ShellController.windowInfo(pinnedRef, in: world, titles: [:]) { _ in
            AppMeta(name: "Terminal", icon: nil, bundleID: "com.apple.Terminal", category: .terminal)
        }
        #expect(pinnedInfo.title == "~/code/spacial-shell — zsh")
        #expect(pinnedInfo.isPinned)
        #expect(pinnedInfo.isFloating)
        #expect(pinnedInfo.isPlaceholder)
        #expect(!pinnedInfo.canClose)

        let untitledInfo = ShellController.windowInfo(untitledRef, in: world, titles: [:]) { _ in
            AppMeta(name: "Safari", icon: nil, bundleID: "com.apple.Safari", category: .web)
        }
        #expect(untitledInfo.title == "Safari")
        #expect(!untitledInfo.isPinned)
        #expect(untitledInfo.isPlaceholder)
        #expect(untitledInfo.canClose)
    }

    @Test func emptyWorkspaceMenuEnablesRemoveWorkspace() throws {
        _ = NSApplication.shared
        let wsID = UUID()
        let emptyTile = WorkspaceRailItem(
            id: wsID, index: 0, name: "Stuck", symbol: "terminal", windowCount: 0,
            windows: [], isActive: true, isPinned: true, isTrailingEmpty: false)
        let sent = Sent()
        let menu = RailMenu.workspace(
            emptyTile, layouts: [], categories: Config.defaultCategoryOrder, rail: [emptyTile],
            windowInfo: { RailMenu.WindowInfo(ref: $0, title: "", isFloating: false, isPinned: false, isPlaceholder: false) },
            metaFor: meta) { sent.commands.append($0) }
        let idx = try #require(menu.items.firstIndex { $0.title == "Remove workspace" })
        #expect(menu.items[idx].isEnabled)
        menu.performActionForItem(at: idx)
        #expect(sent.commands == [.removeWorkspace(wsID)])
    }

    // MARK: - #241: RailHoverController capture, follow, and pointer bridge

    @Test func crossingTileToCardGapDoesNotCancelCaptureTask() async throws {
        final class Stage: @unchecked Sendable {
            var pointer = CGPoint(x: 24, y: 424)
            var captured = 0
        }
        let stage = Stage()
        let w1 = WindowRef(id: 101, pid: 1)
        let item = WorkspaceRailItem(
            id: UUID(), index: 0, name: "Code", symbol: "terminal",
            windowCount: 1, windows: [w1], isActive: true, isPinned: false, isTrailingEmpty: false)

        let hover = RailHoverController(
            send: { _ in },
            pointer: { stage.pointer },
            present: { _ in },
            hoverDelay: .milliseconds(40),
            hideGrace: .milliseconds(60),
            thumbs: WindowThumbnails(),
            screenRecordingGranted: { true },
            capture: { refs in
                stage.captured += 1
                return Dictionary(uniqueKeysWithValues: refs.map { ($0.id, Self.sampleCGImage()) })
            })
        hover.railFrame = { CGRect(x: 0, y: 0, width: 48, height: 900) }
        hover.show(
            item: item, tile: CGRect(x: 0, y: 400, width: 48, height: 48), railSide: .left,
            bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), metaFor: meta)

        // Leave the tile across the 8 pt bridge before `hoverDelay` elapses; capture must keep running.
        stage.pointer = CGPoint(x: 52, y: 424)
        hover.hide(item.id)
        await hover.captureSettled()
        await hover.hideSettled()

        #expect(hover.shownWorkspace == item.id)
        #expect(stage.captured == 1)
        guard case .previews(let previews) = hover.drawnSnapshot.content else {
            Issue.record("expected .previews, got \(hover.drawnSnapshot.content)")
            return
        }
        #expect(previews.map(\.ref) == [w1])
        #expect(previews[0].image != nil)
    }

    @Test func inFlightCaptureMergesIntoLiveItemsWithoutResurrectingClosedWindowAndFollowEndsPeek() async {
        let w1 = WindowRef(id: 201, pid: 1)
        let w2 = WindowRef(id: 202, pid: 2)
        let wsID = UUID()
        let initial = WorkspaceRailItem(
            id: wsID, index: 0, name: "Code", symbol: "terminal",
            windowCount: 2, windows: [w1, w2], isActive: true, isPinned: false, isTrailingEmpty: false)

        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        let sent = Sent()

        let hover = RailHoverController(
            send: { sent.commands.append($0) },
            peekDwell: .milliseconds(15),
            present: { _ in },
            hoverDelay: .milliseconds(5),
            thumbs: WindowThumbnails(),
            screenRecordingGranted: { true },
            capture: { refs in
                enteredCont.yield()
                for await _ in releaseStream { break }
                let img = Self.sampleCGImage()
                return Dictionary(uniqueKeysWithValues: refs.map { ($0.id, img) })
            })
        hover.show(
            item: initial, tile: CGRect(x: 8, y: 700, width: 32, height: 32), railSide: .left,
            bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), metaFor: meta)

        // Wait until `captureTask` has captured the stale [w1, w2] list and is suspended mid-capture.
        for await _ in enteredStream { break }

        // Hover and peek w2, then close w2 while the capture of [w1, w2] is still in flight.
        hover.previewHovered(w2, inside: true)
        await hover.peekSettled()
        #expect(hover.peekState.highlighted == w2 && hover.peekState.peeking == w2)
        #expect(sent.commands == [.peek(w2)])

        let afterClose = WorkspaceRailItem(
            id: wsID, index: 0, name: "Code", symbol: "terminal",
            windowCount: 1, windows: [w1], isActive: true, isPinned: false, isTrailingEmpty: false)
        hover.railChanged(ScreenShellState(
            display: "D1", isFocusedScreen: true, rail: [afterClose], tabs: [],
            layout: .split, layouts: .builtins))

        #expect(hover.peekState.highlighted == nil && hover.peekState.peeking == nil)
        #expect(sent.commands == [.peek(w2), .peek(nil)])

        // Now finish the stale capture for [w1, w2]; only w1 may remain, with its fresh image.
        releaseCont.yield()
        releaseCont.finish()
        await hover.captureSettled()

        #expect(hover.drawnSnapshot.subtitle == "1 window")
        guard case .previews(let previews) = hover.drawnSnapshot.content else {
            Issue.record("expected .previews, got \(hover.drawnSnapshot.content)")
            return
        }
        #expect(previews.map(\.ref) == [w1], "closed window w2 must not be resurrected by stale capture")
        #expect(previews[0].image != nil, "surviving window w1 receives its captured thumbnail")
    }

    @Test func pointerBridgeDoesNotStickHoverCardWhenMovingOntoEmptyRailSpace() async {
        let stage = PointerStage(CGPoint(x: 24, y: 716))
        let w1 = WindowRef(id: 301, pid: 1)
        let w2 = WindowRef(id: 302, pid: 2)
        let item = WorkspaceRailItem(
            id: UUID(), index: 0, name: "Code", symbol: "terminal",
            windowCount: 2, windows: [w1, w2], isActive: true, isPinned: false, isTrailingEmpty: false)

        // Real 48 pt rail with a 32 pt tile inset by 8 pt (`x: 8..40`, `card.minX == 48`).
        let tile = CGRect(x: 8, y: 700, width: 32, height: 32)
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)

        let crossing = RailHoverController(
            send: { _ in }, pointer: { stage.pointer }, present: { _ in },
            hideGrace: .milliseconds(25), thumbs: WindowThumbnails(), screenRecordingGranted: { true },
            capture: { _ in [:] })
        crossing.railFrame = { CGRect(x: 0, y: 0, width: 48, height: 900) }
        crossing.show(item: item, tile: tile, railSide: .left, bounds: bounds, metaFor: meta)
        stage.pointer = CGPoint(x: 44, y: 716)   // in the 8 pt corridor directly beside the hovered tile
        crossing.hide(item.id)
        await crossing.hideSettled()
        #expect(crossing.shownWorkspace == item.id, "crossing beside the hovered tile keeps the card")

        let emptyRail = RailHoverController(
            send: { _ in }, pointer: { stage.pointer }, present: { _ in },
            hideGrace: .milliseconds(25), thumbs: WindowThumbnails(), screenRecordingGranted: { true },
            capture: { _ in [:] })
        emptyRail.railFrame = { CGRect(x: 0, y: 0, width: 48, height: 900) }
        emptyRail.show(item: item, tile: tile, railSide: .left, bounds: bounds, metaFor: meta)
        // `x = 44` is within 8 pt of `card.minX == 48`, and `y = 688` (`tile.minY - 12`) is inside
        // the card's vertical span, but on empty rail space below `tile` (`y: 700..732`): must dismiss.
        stage.pointer = CGPoint(x: 44, y: tile.minY - 12)
        emptyRail.hide(item.id)
        await emptyRail.hideSettled()
        #expect(emptyRail.shownWorkspace == nil, "empty rail space outside the tile must not pin the card")
    }

    // MARK: - #241: ScreenPanelView, ShellController, and WorkspacePanelView geometry/drag fixes

    @Test func screenPanelChromeSeparatorAndReorderBottomClamping() {
        #expect(ScreenPanelView.separatorAlignment(for: .left) == .trailing)
        #expect(ScreenPanelView.separatorAlignment(for: .right) == .leading)
        #expect(ScreenPanelView.topDropHeight <= ScreenPanelView.itemSpacing,
                "newTopDrop must fit inside the 4 pt VStack gap so it never steals Search button clicks")

        let ws0 = WorkspaceRailItem(
            id: UUID(), index: 0, name: "Code", symbol: "terminal",
            windowCount: 1, windows: [WindowRef(id: 1, pid: 1)],
            isActive: true, isPinned: false, isTrailingEmpty: false)
        let ws1 = WorkspaceRailItem(
            id: UUID(), index: 1, name: "Web", symbol: "globe",
            windowCount: 1, windows: [WindowRef(id: 2, pid: 2)],
            isActive: false, isPinned: false, isTrailingEmpty: false)
        let plus = WorkspaceRailItem(
            id: UUID(), index: 2, name: "Workspace", symbol: "plus",
            windowCount: 0, windows: [],
            isActive: false, isPinned: false, isTrailingEmpty: true)
        let state = ScreenShellState(
            display: "D1", isFocusedScreen: true, rail: [ws0, ws1, plus],
            tabs: [], layout: .split, layouts: .builtins)
        let frames: [UUID: CGRect] = [
            ws0.id: CGRect(x: 8, y: 42, width: 32, height: 32),    // midY = 58
            ws1.id: CGRect(x: 8, y: 78, width: 32, height: 32),    // midY = 94
            plus.id: CGRect(x: 8, y: 114, width: 32, height: 32),  // midY = 130
        ]

        // Dragging ws0 past the midpoint of "+" (y = 145 and y = 400) clamps to "+" rather than nil.
        for y in [CGFloat(145), CGFloat(400)] {
            let target = ScreenPanelView.reorderTarget(at: y, in: state.rail, frames: frames)
            #expect(target == plus.id, "y=\(y) should clamp to trailing '+'")
            #expect(state.railReorder(ws0.id, before: target!) == .moveWorkspace(ws0.id, toIndex: 1))
        }

        // Right-side tinted rail hosts cleanly with `chrome` and `railSide`.
        let panel = PanelWindow()
        panel.setContentSize(NSSize(width: 48, height: 800))
        let host = NSHostingView(rootView: ScreenPanelView(
            state: state, launcherURL: "raycast://", metaFor: meta,
            chrome: PanelChrome(color: "#1E293B", opacity: 0.9), railSide: .right, send: { _ in }))
        host.frame = NSRect(x: 0, y: 0, width: 48, height: 800)
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        #expect(host.bounds.size == CGSize(width: 48, height: 800))
    }

    @Test func autohideHomeFrameAnchorsTileOutsideFullSlidOutRail() {
        let vf = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let leftHome = ShellController.railHomeFrame(on: vf, railWidth: 48, railSide: .left)
        #expect(leftHome == NSRect(x: 0, y: 0, width: 48, height: 900))
        let leftTile = ShellController.tileFrameInScreen(CGRect(x: 8, y: 42, width: 32, height: 32), railFrame: leftHome)
        #expect(leftTile == CGRect(x: 8, y: 826, width: 32, height: 32))

        let rightHome = ShellController.railHomeFrame(on: vf, railWidth: 48, railSide: .right)
        #expect(rightHome == NSRect(x: 1392, y: 0, width: 48, height: 900))
        let rightTile = ShellController.tileFrameInScreen(CGRect(x: 8, y: 42, width: 32, height: 32), railFrame: rightHome)
        #expect(rightTile == CGRect(x: 1400, y: 826, width: 32, height: 32))
    }

    @Test func workspaceBarDropSlotIgnoresStaleExitAfterNewTargetEnters() {
        let t1 = WindowRef(id: 1, pid: 1)
        let t2 = WindowRef(id: 2, pid: 2)
        var slot: WorkspacePanelView.DropSlot?

        slot = WorkspacePanelView.updatedDropSlot(slot, target: .before(t1), isTargeted: true)
        #expect(slot == .before(t1))

        // Enter t2 before t1's exit callback arrives: t1's late `false` must not blank `.before(t2)`.
        slot = WorkspacePanelView.updatedDropSlot(slot, target: .before(t2), isTargeted: true)
        slot = WorkspacePanelView.updatedDropSlot(slot, target: .before(t1), isTargeted: false)
        #expect(slot == .before(t2))

        // Same transition into `.endOfRow`.
        slot = WorkspacePanelView.updatedDropSlot(slot, target: .endOfRow, isTargeted: true)
        slot = WorkspacePanelView.updatedDropSlot(slot, target: .before(t2), isTargeted: false)
        #expect(slot == .endOfRow)

        // Exiting the active slot itself clears `dropSlot`.
        slot = WorkspacePanelView.updatedDropSlot(slot, target: .endOfRow, isTargeted: false)
        #expect(slot == nil)
    }

    // MARK: - #227: RailHoverController preview drag lifecycle

    private final class DragStage {
        var pointer = CGPoint(x: 24, y: 716)
        var clock = ContinuousClock.now
        var pressed = true
        var presented = 0
    }

    @Test func previewDragBeganEndsPeekCancelsCaptureAndHidesCardWithoutOrderOut() async {
        let w1 = WindowRef(id: 401, pid: 1)
        let w2 = WindowRef(id: 402, pid: 2)
        let ws1 = WorkspaceRailItem(
            id: UUID(), index: 0, name: "Code", symbol: "terminal",
            windowCount: 2, windows: [w1, w2], isActive: true, isPinned: false, isTrailingEmpty: false)
        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        let sent = Sent()
        let stage = DragStage()

        let hover = RailHoverController(
            send: { sent.commands.append($0) },
            peekDwell: .milliseconds(15),
            pointer: { stage.pointer },
            now: { stage.clock },
            present: { _ in stage.presented += 1 },
            hoverDelay: .milliseconds(5),
            thumbs: WindowThumbnails(),
            screenRecordingGranted: { true },
            capture: { refs in
                enteredCont.yield()
                for await _ in releaseStream { break }
                let img = Self.sampleCGImage()
                return Dictionary(uniqueKeysWithValues: refs.map { ($0.id, img) })
            },
            isMousePressed: { stage.pressed },
            dragPollInterval: 0.01)

        hover.show(
            item: ws1, tile: CGRect(x: 8, y: 700, width: 32, height: 32), railSide: .left,
            bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), metaFor: meta)
        for await _ in enteredStream { break }

        hover.previewHovered(w2, inside: true)
        await hover.peekSettled()
        #expect(hover.peekState.highlighted == w2 && hover.peekState.peeking == w2)
        #expect(sent.commands == [.peek(w2)])

        hover.previewDragBegan(w1)

        #expect(hover.isDraggingPreview)
        #expect(hover.shownWorkspace == ws1.id, "must not call hideNow/clear shownWorkspace mid-start")
        #expect(hover.peekState.highlighted == nil && hover.peekState.peeking == nil)
        #expect(sent.commands == [.peek(w2), .peek(nil)])
        #expect(hover.cardWindowState.alphaValue == 0)
        #expect(hover.cardWindowState.ignoresMouseEvents)

        releaseCont.yield()
        releaseCont.finish()
        await hover.captureSettled()
        #expect(hover.isDraggingPreview)
        #expect(hover.shownWorkspace == ws1.id)
        #expect(hover.cardWindowState.alphaValue == 0)
        #expect(hover.cardWindowState.ignoresMouseEvents)

        hover.hideNow("test cleanup")
    }

    @Test func whileDraggingPreviewHoverShowHidePointerAndRailChangesAreSuppressed() async {
        let w1 = WindowRef(id: 501, pid: 1)
        let w2 = WindowRef(id: 502, pid: 2)
        let ws1 = WorkspaceRailItem(
            id: UUID(), index: 0, name: "Code", symbol: "terminal",
            windowCount: 2, windows: [w1, w2], isActive: true, isPinned: false, isTrailingEmpty: false)
        let ws2 = WorkspaceRailItem(
            id: UUID(), index: 1, name: "Web", symbol: "globe",
            windowCount: 1, windows: [WindowRef(id: 503, pid: 3)],
            isActive: false, isPinned: false, isTrailingEmpty: false)
        let sent = Sent()
        let stage = DragStage()
        let tile = CGRect(x: 8, y: 700, width: 32, height: 32)
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)

        let hover = RailHoverController(
            send: { sent.commands.append($0) },
            peekDwell: .milliseconds(15),
            pointer: { stage.pointer },
            now: { stage.clock },
            present: { _ in stage.presented += 1 },
            hideGrace: .milliseconds(20),
            thumbs: WindowThumbnails(),
            screenRecordingGranted: { true },
            capture: { _ in [:] },
            isMousePressed: { stage.pressed },
            dragPollInterval: 0.01)
        hover.railFrame = { CGRect(x: 0, y: 0, width: 48, height: 900) }
        hover.show(item: ws1, tile: tile, railSide: .left, bounds: bounds, metaFor: meta)

        hover.previewDragBegan(w1)

        // Hovering previews while dragging must not highlight or schedule/send peeks.
        hover.previewHovered(w2, inside: true)
        await hover.peekSettled()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(hover.peekState.highlighted == nil && hover.peekState.peeking == nil)
        #expect(sent.commands.isEmpty)

        // Show/tray/problems/hide/pointer/railChanged must not unhide, replace, or dismiss mid-drag.
        hover.show(item: ws2, tile: tile, railSide: .left, bounds: bounds, metaFor: meta)
        hover.showTray([w2], tile: tile, railSide: .left, bounds: bounds, metaFor: meta)
        hover.showProblems([.screenRecordingMissing], tile: tile, railSide: .left, bounds: bounds)
        hover.hide(ws1.id)
        await hover.hideSettled()

        stage.pointer = CGPoint(x: 900, y: 100)
        hover.checkPointer()
        stage.clock += .seconds(1)
        hover.checkPointer()

        hover.railChanged(ScreenShellState(
            display: "D1", isFocusedScreen: true, rail: [ws2], tabs: [],
            layout: .split, layouts: .builtins))

        #expect(hover.isDraggingPreview)
        #expect(hover.shownWorkspace == ws1.id)
        #expect(hover.cardWindowState.alphaValue == 0)
        #expect(hover.cardWindowState.ignoresMouseEvents)
        #expect(stage.presented == 1)

        hover.hideNow("test cleanup")
    }

    @Test func previewDragCompletionRestoresWindowStateAndAllowsNextShow() {
        let w1 = WindowRef(id: 601, pid: 1)
        let ws1 = WorkspaceRailItem(
            id: UUID(), index: 0, name: "Code", symbol: "terminal",
            windowCount: 1, windows: [w1], isActive: true, isPinned: false, isTrailingEmpty: false)
        let ws2 = WorkspaceRailItem(
            id: UUID(), index: 1, name: "Web", symbol: "globe",
            windowCount: 1, windows: [WindowRef(id: 602, pid: 2)],
            isActive: false, isPinned: false, isTrailingEmpty: false)
        let stage = DragStage()
        let tile = CGRect(x: 8, y: 700, width: 32, height: 32)
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)

        let hover = RailHoverController(
            send: { _ in },
            pointer: { stage.pointer },
            now: { stage.clock },
            present: { _ in stage.presented += 1 },
            thumbs: WindowThumbnails(),
            screenRecordingGranted: { true },
            capture: { _ in [:] },
            isMousePressed: { stage.pressed },
            dragPollInterval: 0.01)

        hover.show(item: ws1, tile: tile, railSide: .left, bounds: bounds, metaFor: meta)
        hover.previewDragBegan(w1)
        #expect(hover.isDraggingPreview)
        #expect(hover.cardWindowState.alphaValue == 0)
        #expect(hover.cardWindowState.ignoresMouseEvents)

        stage.pressed = false
        let deadline = Date().addingTimeInterval(0.5)
        while hover.shownWorkspace != nil && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }

        #expect(hover.shownWorkspace == nil)
        #expect(!hover.isDraggingPreview)
        #expect(hover.cardWindowState.alphaValue == 1)
        #expect(!hover.cardWindowState.ignoresMouseEvents)

        hover.show(item: ws2, tile: tile, railSide: .left, bounds: bounds, metaFor: meta)
        #expect(hover.shownWorkspace == ws2.id)
        #expect(!hover.isDraggingPreview)
        #expect(hover.cardWindowState.alphaValue == 1)
        #expect(!hover.cardWindowState.ignoresMouseEvents)
        #expect(stage.presented == 2)

        hover.hideNow("test cleanup")
    }

    @Test func previewDragBeganCancelsPendingPeekAndHideNowResetsState() async {
        let w1 = WindowRef(id: 701, pid: 1)
        let ws1 = WorkspaceRailItem(
            id: UUID(), index: 0, name: "Code", symbol: "terminal",
            windowCount: 1, windows: [w1], isActive: true, isPinned: false, isTrailingEmpty: false)
        let sent = Sent()
        let stage = DragStage()

        let hover = RailHoverController(
            send: { sent.commands.append($0) },
            peekDwell: .milliseconds(30),
            present: { _ in },
            thumbs: WindowThumbnails(),
            screenRecordingGranted: { true },
            capture: { _ in [:] },
            isMousePressed: { stage.pressed },
            dragPollInterval: 1.0)

        hover.show(
            item: ws1, tile: CGRect(x: 8, y: 700, width: 32, height: 32), railSide: .left,
            bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), metaFor: meta)
        hover.previewHovered(w1, inside: true)
        #expect(hover.peekState.highlighted == w1)
        #expect(sent.commands.isEmpty)

        hover.previewDragBegan(w1)
        #expect(hover.peekState.highlighted == nil && hover.peekState.peeking == nil)
        try? await Task.sleep(for: .milliseconds(60))
        await hover.peekSettled()
        #expect(sent.commands.isEmpty, "pending peek task must be cancelled without firing")

        hover.hideNow("cancelled")
        #expect(!hover.isDraggingPreview)
        #expect(hover.shownWorkspace == nil)
        #expect(hover.cardWindowState.alphaValue == 1)
        #expect(!hover.cardWindowState.ignoresMouseEvents)
    }
}
