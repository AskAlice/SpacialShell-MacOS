import Testing
import AppKit
import Combine
import SwiftUI
import SpacialShellProtocol
@testable import SpacialShellUI
@testable import SpacialShellKit

@MainActor
@Suite(.serialized) struct SettingsAndOverlayBugfixTests {
    // MARK: - #231 SettingsWindow reactivity & Display P3 hex clamping

    @Test func settingsWindowReactsToInternalAndExternalOverridesWithoutReplacingHostingView() {
        var callbacks: [SettingsOverrides] = []
        var controllerRef: SettingsWindowController?
        let controller = SettingsWindowController(
            file: Config(),
            overrides: SettingsOverrides(),
            configPath: "/tmp/config.toml",
            openConfigFile: {},
            onChange: { updated in
                callbacks.append(updated)
                // Mirrors AppRuntime: onChange immediately feeds the saved overrides back in.
                controllerRef?.update(overrides: updated)
            }
        )
        controllerRef = controller

        let window = controller.loadWindowIfNeeded()
        let initialContentIdentity = window.contentView.map(ObjectIdentifier.init)
        #expect(initialContentIdentity != nil)

        // Internal edit via the root view's Binding updates the observable model immediately,
        // even when `onChange` echoes `controller.update(overrides:)` synchronously.
        let root = controller.makeRootView()
        var internalEdit = SettingsOverrides()
        internalEdit.gap = 16
        var changeCount = 0
        let cancellable = controller.model.objectWillChange.sink { _ in changeCount += 1 }
        root.model.applyFromUI(internalEdit, onChange: root.onChange)
        #expect(controller.model.overrides.gap == 16)
        #expect(callbacks.count == 1)
        #expect(changeCount == 1)
        #expect(window.contentView.map(ObjectIdentifier.init) == initialContentIdentity)

        // External edit (e.g. LayoutsController) updates model in place without replacing contentView.
        var externalEdit = internalEdit
        externalEdit.panelWidth = 64
        controller.update(overrides: externalEdit)
        #expect(controller.model.overrides.panelWidth == 64)
        #expect(changeCount == 2)
        #expect(window.contentView.map(ObjectIdentifier.init) == initialContentIdentity)
        #expect(callbacks.count == 1) // external update(overrides:) does not re-trigger onChange

        var updatedFile = Config()
        updatedFile.gap = 20
        controller.update(file: updatedFile)
        #expect(controller.model.file.gap == 20)
        #expect(window.contentView.map(ObjectIdentifier.init) == initialContentIdentity)
        _ = cancellable
    }

    @Test func hexBindingClampsExtendedRangeDisplayP3ColorsToValidSixDigitHex() throws {
        let p3Red = Color(.displayP3, red: 1.0, green: 0.0, blue: 0.0, opacity: 1.0)
        let p3Green = Color(.displayP3, red: 0.0, green: 1.0, blue: 0.0, opacity: 1.0)
        let p3Translucent = Color(.displayP3, red: 1.0, green: 0.0, blue: 1.0, opacity: 0.5)

        let redHex = try #require(SettingsView.hexString(for: p3Red))
        let greenHex = try #require(SettingsView.hexString(for: p3Green))
        let translucentHex = try #require(SettingsView.hexString(for: p3Translucent))

        #expect(redHex == "#FF0000")
        #expect(redHex.count == 7)
        #expect(HexColor.rgba(redHex) != nil)

        #expect(greenHex == "#00FF00")
        #expect(greenHex.count == 7)
        #expect(HexColor.rgba(greenHex) != nil)

        #expect(translucentHex.count == 9)
        #expect(HexColor.rgba(translucentHex) != nil)
    }

    // MARK: - #232 ChordRecorder, Clear/Reset & 10 missing Settings commands

    @Test func chordRecorderSuppressesHotkeyTapWhileActiveAndCleansUpOnStop() {
        #expect(!ChordRecorder.isRecordingActive)
        let view = ChordRecorder.CaptureView()
        view.start()
        #expect(ChordRecorder.isRecordingActive)
        view.stop()
        #expect(!ChordRecorder.isRecordingActive)
    }

    @Test func chordRecorderEvaluatesModifiersGlobeCapsLockEscAndUnmappedKeys() {
        // Bare modifiers (54...63) and Globe (179 / 0xB3) are ignored even with modifier flags.
        for code: UInt16 in [54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 179] {
            #expect(ChordRecorder.evaluate(keyCode: code, modifierFlags: [.function, .command]) == .ignore)
        }

        // Esc cancels even when Caps Lock or Numeric Pad flags are active.
        #expect(ChordRecorder.evaluate(keyCode: 53, modifierFlags: []) == .cancel)
        #expect(ChordRecorder.evaluate(keyCode: 53, modifierFlags: [.capsLock]) == .cancel)
        #expect(ChordRecorder.evaluate(keyCode: 53, modifierFlags: [.capsLock, .numericPad]) == .cancel)

        // Fn+Esc remains bindable (`toggle-shell-ui` default).
        #expect(
            ChordRecorder.evaluate(keyCode: 53, modifierFlags: [.function])
                == .capture(Chord(keyCode: 53, fn: true, control: false, option: false, shift: false, command: false))
        )

        // Unmapped keyCodes are ignored rather than producing unparseable strings.
        #expect(ChordRecorder.evaluate(keyCode: 999, modifierFlags: [.command]) == .ignore)
    }

    @Test func settingsViewListsAllBindableCommandsAndSupportsClearingUnboundDefaults() throws {
        let requiredCommands = [
            "shrink-width", "grow-width", "shrink-height", "grow-height", "balance",
            "move-app-up", "move-app-down", "split-columns-more", "split-columns-fewer", "rescue-windows",
        ]
        let listedNames = Set(SettingsView.commandOrder.map(\.0))
        for cmd in requiredCommands {
            #expect(listedNames.contains(cmd), "SettingsView.commandOrder missing \(cmd)")
        }
        for (name, _) in SettingsView.commandOrder {
            #expect(KeyBindings.command(named: name) != nil, "Unknown command \(name) in SettingsView.commandOrder")
        }

        // Default-unbound command (`toggle-pin`): bind then clear returns to unbound (`nil` override).
        let file = Config()
        var overrides = SettingsOverrides()
        let fnT = try #require(KeyBindings.parse("fn-t"))
        SettingsView.recordBinding(name: "toggle-pin", chord: fnT, file: file, overrides: &overrides)
        #expect(overrides.keybindingOverrides?["toggle-pin"] == "fn-t")
        SettingsView.clearBinding(name: "toggle-pin", file: file, overrides: &overrides)
        #expect(overrides.keybindingOverrides == nil)
        let effectiveAfterUnbind = Settings.effective(config: file, overrides: overrides)
        #expect(!KeyBindings.table(for: effectiveAfterUnbind).values.contains(.togglePin))

        // Default-bound command (`focus-workspace-up`): clear writes `""` to suppress default; reset restores it.
        SettingsView.clearBinding(name: "focus-workspace-up", file: file, overrides: &overrides)
        #expect(overrides.keybindingOverrides?["focus-workspace-up"] == "")
        let effectiveCleared = Settings.effective(config: file, overrides: overrides)
        #expect(!KeyBindings.table(for: effectiveCleared).values.contains(.focusWorkspace(.up)))

        SettingsView.resetBinding(name: "focus-workspace-up", overrides: &overrides)
        #expect(overrides.keybindingOverrides == nil)
        #expect(KeyBindings.table(for: Settings.effective(config: file, overrides: overrides)).values.contains(.focusWorkspace(.up)))
    }

    // MARK: - #242 SpatialController, Overview, CheatSheet & LayoutEditor

    @Test func spatialControllerVerifiesLiveHoldFlagsKeepsOpenOnMoveAndDismissesOnEscape() async throws {
        var world = World.empty(screens: ["D1"], defaultLayout: .split)
        let w1 = WindowRef(id: 1, pid: 42)
        world.adopt(w1, kind: .tile, on: "D1")
        let snapshot = ShellSnapshot(world: world, generation: 1, displays: [], config: Config(),
                                     layouts: .builtins, titles: [w1: "Editor"], appNames: [:],
                                     bundleIDs: [:], locked: false)

        var modalHandler: (@Sendable (CGKeyCode, CGEventFlags) -> Bool)?
        let spatial = SpatialController(config: Config(), appMeta: AppMetaCache(), send: { _ in })
        spatial.presentPanel = { _, _ in }
        spatial.onModal = { modalHandler = $0 }
        spatial.update(world: world, snapshot: snapshot)

        // Fast tap/release race: modifiers already empty when holdStarted() runs -> stays closed.
        spatial.keyboard = { [] }
        spatial.holdStarted()
        #expect(!spatial.isOpen)

        // Held under `ctrl-alt` arrow chord even when preset is `.fn`, then Shift added for moveWindow:
        spatial.keyboard = { [.maskControl, .maskAlternate] }
        spatial.holdStarted()
        #expect(spatial.isOpen)
        #expect(modalHandler != nil)

        spatial.flagsChanged([.maskControl, .maskAlternate, .maskShift])
        #expect(spatial.isOpen)
        spatial.handle(command: .moveWindowToWorkspace(.up))
        #expect(spatial.isOpen)
        spatial.handle(command: .moveWindow(.left))
        #expect(spatial.isOpen)

        // Esc via modal hook dismisses and clears modal handler.
        let consumed = modalHandler?(53, [.maskControl, .maskAlternate])
        #expect(consumed == true)
        for _ in 0..<20 where spatial.isOpen {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(!spatial.isOpen)
        #expect(modalHandler == nil)
    }

    @Test func overviewViewLetsSearchFieldHandleModifiedOrNonEmptyLeftRightArrows() {
        let hwArrows: EventModifiers = [.numericPad, .function, .capsLock]
        #expect(OverviewView.shouldHandleArrow(.leftArrow, modifiers: hwArrows, query: ""))
        #expect(OverviewView.shouldHandleArrow(.rightArrow, modifiers: hwArrows, query: ""))
        #expect(!OverviewView.shouldHandleArrow(.leftArrow, modifiers: hwArrows, query: "safari"))
        #expect(!OverviewView.shouldHandleArrow(.rightArrow, modifiers: hwArrows, query: "safari"))

        for mod: EventModifiers in [.shift, .option, .command, .control] {
            #expect(!OverviewView.shouldHandleArrow(.leftArrow, modifiers: hwArrows.union(mod), query: ""))
            #expect(!OverviewView.shouldHandleArrow(.rightArrow, modifiers: hwArrows.union(mod), query: ""))
        }

        // Unmodified up/down still navigate results while typing a search query.
        #expect(OverviewView.shouldHandleArrow(.upArrow, modifiers: hwArrows, query: "safari"))
        #expect(OverviewView.shouldHandleArrow(.downArrow, modifiers: hwArrows, query: "safari"))
    }

    @Test func overviewControllerFiltersPlaceholdersAndSheetsLabelsCategoriesAndUpdatesLive() throws {
        var world = World.empty(screens: ["D1"], defaultLayout: .split)
        world.screens["D1"]?.workspaces[0].name = "Workspace"
        world.screens["D1"]?.workspaces[0].category = .web
        let wsId = try #require(world.screens["D1"]?.workspaces[0].id)

        let mainWin = WindowRef(id: 10, pid: 100)
        let attachedSheet = WindowRef(id: 11, pid: 100)
        world.adopt(mainWin, kind: .tile, on: "D1")
        world.adopt(attachedSheet, kind: .float, on: "D1")
        world.parents[attachedSheet] = mainWin
        let placeholderRef = world.addPlaceholder(Placeholder(bundleID: "com.apple.Safari", title: "Saved Tab"), to: wsId)!

        let overview = OverviewController(appMeta: AppMetaCache(), send: { _ in })
        overview.presentPanel = { _, _ in }
        overview.keyboard = { [] }
        let snap1 = ShellSnapshot(world: world, generation: 1, displays: [], config: Config(),
                                  layouts: .builtins, titles: [mainWin: "Docs", attachedSheet: "Save As"],
                                  appNames: [:], bundleIDs: [:], locked: false)
        overview.update(world: world, snapshot: snap1)

        let items = overview.buildSections(world)
        #expect(items.map(\.ref) == [mainWin])
        #expect(!items.map(\.ref).contains(placeholderRef))
        #expect(!items.map(\.ref).contains(attachedSheet))
        #expect(items.first?.detail == "Web browsing")

        // Open overview and verify live world updates refresh displayedWindows.
        overview.toggle()
        #expect(overview.isOpen)
        #expect(overview.displayedWindows.map(\.ref) == [mainWin])

        let secondWin = WindowRef(id: 12, pid: 101)
        world.adopt(secondWin, kind: .tile, on: "D1")
        let snap2 = ShellSnapshot(world: world, generation: 2, displays: [], config: Config(),
                                  layouts: .builtins, titles: [mainWin: "Docs", secondWin: "Terminal"],
                                  appNames: [:], bundleIDs: [:], locked: false)
        overview.update(world: world, snapshot: snap2)
        #expect(overview.displayedWindows.map(\.ref) == [mainWin, secondWin])
        overview.toggle()
    }

    @Test func cheatSheetIgnoresMouseEventsAndSupportsFocusedDisplayShowAndToggle() {
        let cheat = CheatSheetController(config: Config())
        cheat.presentPanel = { _, _ in }
        #expect(cheat.ignoresMouseEvents)
        #expect(!cheat.isShown)

        cheat.toggle(focusedDisplay: "DISPLAY-2")
        #expect(cheat.isShown)
        cheat.toggle(focusedDisplay: "DISPLAY-2")
        #expect(!cheat.isShown)
    }

    @Test func layoutEditorDeleteConfirmationFallsBackToLayoutIDWhenNameIsEmpty() {
        let blankReadOnly = LayoutDef(id: LayoutID(rawValue: "custom-cols"), name: "   ",
                                      body: .zones([LayoutZone(x: 0, y: 0, w: 0.5, h: 1)]))
        #expect(
            LayoutEditorView.deleteDisplayName(
                mode: .readOnly(blankReadOnly, canDuplicate: false),
                editedName: "",
                editedID: ""
            ) == "custom-cols"
        )

        let namedReadOnly = LayoutDef(id: LayoutID(rawValue: "three-pane"), name: "Three Pane",
                                      body: .zones([LayoutZone(x: 0, y: 0, w: 0.5, h: 1)]))
        #expect(
            LayoutEditorView.deleteDisplayName(
                mode: .readOnly(namedReadOnly, canDuplicate: false),
                editedName: "",
                editedID: ""
            ) == "Three Pane"
        )

        let editModel = GridEditor(preset: .twoColumns, name: "My Split", id: "my-split")
        #expect(
            LayoutEditorView.deleteDisplayName(
                mode: .edit(editModel),
                editedName: "   ",
                editedID: "my-split"
            ) == "my-split"
        )
    }
}
