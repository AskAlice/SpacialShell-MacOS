import AppKit
import SwiftUI
import SpacialShellKit

/// The settings window's contents: a sidebar of panes over the knobs the shell actually reads.
///
/// Everything here edits `SettingsOverrides`, never `config.toml` — see `Settings` for why. Each
/// control shows the value the shell runs on; setting one back to the file's value drops the
/// override (#211).
struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general = "General", appearance = "Appearance", layout = "Layout", workspaces = "Workspaces"
        case keys = "Keybindings"
        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .appearance: "paintpalette"
            case .layout: "square.grid.2x2"
            case .workspaces: "rectangle.stack"
            case .keys: "keyboard"
            }
        }
    }

    /// What `config.toml` says, before any override — the baseline a "Reset" returns you to.
    let file: Config
    @Binding var overrides: SettingsOverrides
    /// Where the running build actually reads the file from. Worth showing, not just opening: a
    /// sandboxed build reads it inside its container, where nobody would think to look and no
    /// dotfile symlink points — see docs/config.md.
    let configPath: String
    let openConfigFile: () -> Void
    /// #58: Sparkle's check, from the app target. `nil` when there is no updater (a loose dev build,
    /// or no signing key yet), and the row is not shown.
    let checkForUpdates: (() -> Void)?
    /// #139: deletes state.json and stops saving until the next launch (`AppRuntime.resetState`).
    /// `nil` hides the button.
    var resetState: (() -> Void)? = nil
    /// #194: quit through the termination gate and start the same bundle again. `nil` hides it.
    var reload: (() -> Void)? = nil
    @State private var confirmingReset = false
    /// #196: the Karabiner-Elements bridge, from the app target. `nil` (Karabiner is not
    /// installed) hides the section.
    var karabiner: KarabinerBridge? = nil
    @State private var karabinerWrote = false
    @State private var karabinerError: String?

    @State private var pane: Pane = .general
    /// The command currently listening for a chord, if any. One at a time: two recorders would
    /// both swallow the same keystroke.
    @State private var recording: String?

    /// Stories only: one pane's contents on their own. `NavigationSplitView` does not draw into an
    /// offscreen bitmap, so the snapshot tests render the pane without the sidebar around it.
    var standalone: Pane? = nil

    var body: some View {
        if let standalone {
            content(standalone).frame(width: 520, alignment: .leading).padding(22)
                .background(Color(nsColor: .windowBackgroundColor))
        } else {
            NavigationSplitView {
                List(Pane.allCases, selection: Binding(get: { pane }, set: { pane = $0 ?? pane })) { p in
                    Label(p.rawValue, systemImage: p.symbol).tag(p)
                }
                .navigationSplitViewColumnWidth(min: 150, ideal: 170, max: 220)
            } detail: {
                ScrollView {
                    content(pane)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(22)
                }
            }
            .frame(minWidth: 620, minHeight: 420)
        }
    }

    private func content(_ pane: Pane) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            switch pane {
            case .general: general
            case .appearance: appearance
            case .layout: layout
            case .workspaces: workspaces
            case .keys: keys
            }
        }
    }

    // MARK: panes

    private var general: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("General", "Anything set here wins over config.toml. The file is never written.")
            row("Modifier") {
                Picker("", selection: binding(\.keybindingPreset, default: file.keybindingPreset)) {
                    Text("fn").tag(KeybindingPreset.fn); Text("\u{2303}\u{2325}").tag(KeybindingPreset.ctrlAlt)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 170)
            }

            row("Open at login") {
                Toggle("", isOn: binding(\.startAtLogin, default: file.startAtLogin)).labelsHidden()
                    .help("Start SpacialShell when you log in")
            }

            row("Launcher") {
                TextField("raycast://", text: binding(\.launcherUrl, default: file.launcherURL))
                    .textFieldStyle(.roundedBorder).frame(width: 170)
                    .help("The URL the rail's launcher button opens, such as raycast:// or alfred://")
            }

            row("Rail side") {
                Picker("", selection: binding(\.railSide, default: file.railSide)) {
                    Text("Left").tag(RailSide.left); Text("Right").tag(RailSide.right)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 170)
            }

            row("Pointer follows focus") {
                Toggle("", isOn: binding(\.pointerWarp, default: file.pointerWarp)).labelsHidden()
            }

            // #135: opt-in.
            row("Focus follows mouse") {
                Toggle("", isOn: binding(\.focusFollowsMouse, default: file.focusFollowsMouse)).labelsHidden()
                    .help("Rest the pointer on another window for \(effective.focusFollowsMouseDelayMs) ms to focus it, as a click on its tab would")
            }
            row("Focus delay", note: effective.focusFollowsMouse ? nil : "Needs Focus follows mouse") {
                let range = FocusFollowsMouse.delayRangeMs
                stepper(doubles(binding(\.focusFollowsMouseDelayMs, default: file.focusFollowsMouseDelayMs)),
                        range: Double(range.lowerBound)...Double(range.upperBound), suffix: " ms")
                    .disabled(!effective.focusFollowsMouse)
            }

            row("Wrap workspaces") {
                Toggle("", isOn: binding(\.workspaceWrap, default: file.workspaceWrap)).labelsHidden()
                    .help("Fn+W on the first workspace goes to the last one, and Fn+S on the last back to the first")
            }

            // #141: swipes are Fn+W/A/S/D.
            row("Trackpad swipes") {
                Toggle("", isOn: binding(\.gestures, default: file.gestures)).labelsHidden()
                    .help("Swipe with \(effective.gestureFingers) fingers to move between windows (left, right) and workspaces (up, down), like Fn+W/A/S/D")
            }

            row("Swipe fingers", note: swipesOn ? nil : "Needs Trackpad swipes") {
                Picker("", selection: binding(\.gestureFingers, default: file.gestureFingers)) {
                    ForEach(Array(Config.gestureFingerRange), id: \.self) { Text("\($0)").tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 170)
                    .disabled(!swipesOn)
                    .help("Turn off macOS's own swipes with the same number of fingers in System Settings > Trackpad")
            }

            // #160: four fingers; off while swipes are, and when navigation itself takes four.
            row("Layout swipes", note: layoutSwipesNote) {
                Toggle("", isOn: binding(\.gestureLayout, default: file.gestureLayout)).labelsHidden()
                    .disabled(layoutSwipesNote != nil)
                    .help("Swipe with four fingers up or down to cycle the layout (Fn+Space, Fn+⇧Space); drag them left or right to move the focused tile's edge, like dragging the border with the mouse")
            }

            row("Invert swipes", note: swipesOn ? nil : "Needs Trackpad swipes") {
                Toggle("", isOn: binding(\.gestureInvert, default: file.gestureInvert)).labelsHidden()
                    .disabled(!swipesOn)
                    .help("Off: content follows your fingers, as with natural scrolling (swipe left for the next window). On: swipe the way the keys point (swipe left for Fn+A)")
            }

            // #138: what "Don't warn again" silenced, and the way back. Only shown when there is any.
            if let silenced = overrides.silencedWarnings, !silenced.isEmpty {
                row("Silenced warnings") {
                    HStack(spacing: 8) {
                        Text(silenced.map(Self.warningLabel).joined(separator: ", "))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        Button("Warn again") { overrides.silencedWarnings = nil }
                            .help("Warn again about everything you chose Don't warn again for")
                    }
                }
            }

            if let karabiner {
                Divider()
                karabinerSection(karabiner)
            }

            Divider()
            // #139: what is remembered across launches, and the way to forget it.
            VStack(alignment: .leading, spacing: 10) {
                row("Save workspaces") {
                    Toggle("", isOn: binding(\.persistState, default: file.persistState)).labelsHidden()
                        .help("Keep workspaces, their layouts and sizes, and where each app's windows go, across launches (state.json)")
                }
                if let resetState {
                    HStack(spacing: 12) {
                        Color.clear.frame(width: 120, height: 1)
                        Button("Reset saved state\u{2026}") { confirmingReset = true }
                            .confirmationDialog("Reset saved state?", isPresented: $confirmingReset) {
                                Button("Reset", role: .destructive, action: resetState)
                            } message: {
                                Text("SpacialShell forgets its saved workspaces and where each app's windows go. The windows stay where they are; nothing more is saved, and the next launch starts fresh.")
                            }
                        Spacer(minLength: 0)
                    }
                }
            }

            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("config.toml").font(.system(size: 12, weight: .semibold))
                Text("The file is the source of truth for everything this window does not override, and it is the only place to set workspace seeds, app rules, app categories and category colours.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(configPath)
                    .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                    .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open config.toml…", action: openConfigFile)
            }
            if let checkForUpdates {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Updates").font(.system(size: 12, weight: .semibold))
                    Text("SpacialShell checks for a new release once a day.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Button("Check for Updates…", action: checkForUpdates)
                }
            }
            if let reload {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Reload").font(.system(size: 12, weight: .semibold))
                    Text("Quit, putting every window back on screen, and start SpacialShell again.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Button("Reload SpacialShell", action: reload)
                }
            }
        }
    }

    /// What the shell runs on: the file with the overrides on top. Every disabled-state check reads
    /// this rather than re-deriving `overrides.x ?? file.x` by hand.
    private var effective: Config { Settings.effective(config: file, overrides: overrides) }
    private var swipesOn: Bool { effective.gestures }

    /// #211: why Layout swipes is disabled, or nil when it is not.
    private var layoutSwipesNote: String? {
        if !swipesOn { return "Needs Trackpad swipes" }
        if effective.gestureFingers == SwipeBindings.layoutFingerCount { return "Trackpad swipes already use four fingers" }
        return nil
    }

    private var appearance: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("Appearance", "Colour and opacity of the workspace rail and the window tab bar, what the rail's tiles show, switch and re-tile motion, and whether the rail hides.")
            row("Rail and tab bar") {
                Toggle("", isOn: binding(\.showPanels, default: file.showPanels)).labelsHidden()
                    .help("Off: no rail or tab bar is drawn and windows use the whole screen. The open-settings key (Fn+, by default) brings this window back.")
            }
            row("Panel colour") {
                HStack(spacing: 8) {
                    ColorPicker("", selection: colorBinding).labelsHidden()
                    Button("System") { overrides.panelColor = file.panelColor == "system" ? nil : "system" }
                        .disabled((overrides.panelColor ?? file.panelColor) == "system")
                }
            }

            // #115: what a rail tile draws. Colours per category are config.toml's `category-colors`.
            row("Rail icons") {
                Picker("", selection: binding(\.railIconStyle, default: file.railIconStyle)) {
                    Text("Apps").tag(RailIconStyle.app); Text("Category").tag(RailIconStyle.category)
                    Text("Hybrid").tag(RailIconStyle.hybrid)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 210)
                    .help("Apps: the workspace's app icons. Category: its category's symbol. Hybrid: the symbol over its top apps.")
            }

            // #126: the Dock's badges and bounces, as a dot on the tile and the tab.
            row("Attention marks") {
                Toggle("", isOn: binding(\.dockAttention, default: file.dockAttention)).labelsHidden()
                    .help("A red dot on the workspace and the tab of an app whose Dock icon has a badge or is bouncing")
            }

            Divider()
            row("Switch animation") {
                Toggle("", isOn: binding(\.animations, default: file.animations)).labelsHidden()
            }
            // #140: off by default; only while switches animate at all.
            let animating = effective.animations
            row("Re-tile animation", note: animating ? nil : "Needs Switch animation") {
                Toggle("", isOn: binding(\.animateRetile, default: file.animateRetile)).labelsHidden()
                    .disabled(!animating)
                    .help("Windows slide to their new places when the layout changes or a window opens or closes. Instant when the capture takes longer than 80 ms, or with Reduce Motion on.")
            }
            row("Empty cheat sheet") {
                Toggle("", isOn: binding(\.emptyCheatsheet, default: file.emptyCheatsheet)).labelsHidden()
            }
            row("Auto-hide rail") {
                Toggle("", isOn: binding(\.railAutohide, default: file.railAutohide)).labelsHidden()
            }
        }
    }

    private var layout: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("Layout", "Panel sizes, the gap between tiled windows and the gap to the screen edge.")
            row("Rail width") {
                stepper(binding(\.panelWidth, default: file.panelWidth), range: 36...320, suffix: "pt")
            }

            row("Tab bar height") {
                stepper(binding(\.panelHeight, default: file.panelHeight), range: 24...80, suffix: "pt")
            }

            row("Window gap") {
                stepper(binding(\.gap, default: file.gap), range: 0...64, suffix: "pt")
            }

            // #124: the row's distance from the screen edge; follows the window gap until set.
            row("Screen edge gap") {
                stepper(binding(\.screenGap, default: file.screenGap ?? overrides.gap ?? file.gap, clearsAt: file.screenGap),
                        range: 0...64, suffix: "pt")
            }

            row("Tab sizing") {
                Picker("", selection: binding(\.tabSizing, default: file.tabSizing)) {
                    Text("Fit").tag(TabSizing.fit); Text("Equal").tag(TabSizing.equal)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 170)
            }

            // #116: how much a tab shows. The whole title stays in each tab's tooltip.
            row("Tab style") {
                Picker("", selection: binding(\.tabStyle, default: file.tabStyle)) {
                    Text("Full").tag(TabStyle.full); Text("Name").tag(TabStyle.name); Text("Icon").tag(TabStyle.icon)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 170)
            }
        }
    }

    /// #74: the category order and the row cap. The order is a list of every category, the ones
    /// switched on first and in order; "off" means left out of `category-order`. Up/down buttons
    /// rather than `List.onMove`: a `List` does not size itself inside this pane's `ScrollView`.
    private var workspaces: some View {
        let order = overrides.categoryOrder ?? file.categoryOrder
        let off = AppCategory.allCases.filter { !order.contains($0) }
        return VStack(alignment: .leading, spacing: 18) {
            header("Workspaces", "Where an app's first window goes. Apps of a category that is on share one workspace per display, kept at the top in this order. Every other app gets a workspace of its own below them.")
            row("Categories") {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(order + off, id: \.self) { categoryRow($0, order: order) }
                }
            }

            Divider()
            row("Maximum") {
                let cap = binding(\.maxWorkspaces, default: file.maxWorkspaces)
                Stepper(value: cap, in: 1...30) {
                    Text("\(cap.wrappedValue) workspaces per display")
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            row("Crowded apps") {
                let crowd = binding(\.crowdThreshold, default: file.crowdThreshold)
                Stepper(value: crowd, in: 1...50) {
                    Text("Own workspace past \(crowd.wrappedValue) windows")
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                }.help("An app that arrives at launch with more windows than this gets a workspace of its own")
            }
        }
    }

    /// The file's own order clears the override (#211), like every other control.
    private func setCategoryOrder(_ o: [AppCategory]) {
        overrides.categoryOrder = o == file.categoryOrder ? nil : o
    }

    private func categoryRow(_ c: AppCategory, order: [AppCategory]) -> some View {
        let i = order.firstIndex(of: c)
        func move(_ by: Int) {
            guard let i else { return }
            var o = order; o.swapAt(i, i + by); setCategoryOrder(o)
        }
        return HStack(spacing: 8) {
            Toggle(c.label, isOn: Binding(get: { i != nil }, set: { on in
                var o = order.filter { $0 != c }
                if on { o.append(c) }
                setCategoryOrder(o)
            }))
            .labelsHidden().toggleStyle(.switch).controlSize(.mini)
            Text(c.label.prefix(1).uppercased() + c.label.dropFirst())
                .font(.system(size: 12)).foregroundStyle(i == nil ? .secondary : .primary)
                .frame(width: 120, alignment: .leading)
            Button { move(-1) } label: { Label("Move up", systemImage: "chevron.up").labelStyle(.iconOnly) }
                .disabled(i == nil || i == 0).help("Move up")
            Button { move(1) } label: { Label("Move down", systemImage: "chevron.down").labelStyle(.iconOnly) }
                .disabled(i.map { $0 == order.count - 1 } ?? true).help("Move down")
        }
        .buttonStyle(.borderless)
    }

    private var keys: some View {
        return VStack(alignment: .leading, spacing: 14) {
            header("Keybindings", "Click a chord and press the keys you want. Escape cancels. A chord needs at least one of fn, \u{2303}, \u{2325} or \u{2318} \u{2014} a bare key would be swallowed everywhere.")
            if effective.keybindingPreset == .fn {
                Text("Note: some keyboards cannot produce the fn modifier at all \u{2014} a virtual HID device such as Karabiner's re-emits your keys without it, because Apple handles fn in hardware. If fn chords never fire, switch the modifier to \u{2303}\u{2325} under General.")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 2)
            }
            ForEach(Self.commandOrder, id: \.0) { name, label in
                keyRow(name: name, label: label, config: effective)
            }
            // #119: one "set layout" command per layout the catalogue knows, saved ones included.
            ForEach(LayoutCatalogue(config: effective).all.map(\.id), id: \.self) { id in
                keyRow(name: KeyBindings.setLayoutPrefix + id.rawValue,
                       label: "Layout: \(LayoutCatalogue(config: effective).resolve(id).def.name)", config: effective)
            }
        }
    }

    private func keyRow(name: String, label: String, config: Config) -> some View {
        let cmd = KeyBindings.command(named: name)
        let bound = cmd.flatMap { CheatSheet.primaryDisplay(for: $0, config: config) }
        let baseCfg = Self.baseConfig(excluding: name, file: file, overrides: overrides)
        let baseBound = cmd.flatMap { CheatSheet.primaryDisplay(for: $0, config: baseCfg) }
        let hasOverride = overrides.keybindingOverrides?[name] != nil
        return HStack(spacing: 10) {
            Text(label).font(.system(size: 12)).frame(width: 190, alignment: .leading)
            Button {
                recording = recording == name ? nil : name
            } label: {
                Text(recording == name ? "Press keys\u{2026}" : (bound ?? "unbound"))
                    .font(.system(size: 11).monospacedDigit())
                    .frame(width: 120)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 5)
                        .fill(recording == name ? AnyShapeStyle(Color.accentColor.opacity(0.25))
                                                : AnyShapeStyle(.quaternary.opacity(0.5))))
            }
            .buttonStyle(.plain)
            .overlay {
                if recording == name {
                    ChordRecorder(onCapture: { chord in
                        Self.recordBinding(name: name, chord: chord, file: file, overrides: &overrides)
                        recording = nil
                    }, onCancel: { recording = nil })
                    .frame(width: 0, height: 0)
                }
            }
            if bound != nil {
                Button("Clear") {
                    recording = nil
                    Self.clearBinding(name: name, file: file, overrides: &overrides)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            if hasOverride && bound != baseBound && baseBound != nil {
                Button("Reset") {
                    recording = nil
                    Self.resetBinding(name: name, overrides: &overrides)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    static func baseConfig(excluding name: String, file: Config, overrides: SettingsOverrides) -> Config {
        var without = overrides
        var m = without.keybindingOverrides ?? [:]
        m[name] = nil
        without.keybindingOverrides = m.isEmpty ? nil : m
        return Settings.effective(config: file, overrides: without)
    }

    static func recordBinding(name: String, chord: Chord, file: Config, overrides: inout SettingsOverrides) {
        guard let formatted = KeyBindings.format(chord) else { return }
        let base = KeyBindings.table(for: baseConfig(excluding: name, file: file, overrides: overrides))
        var m = overrides.keybindingOverrides ?? [:]
        // #211: the chord the file and preset already give this command clears the override instead
        // of storing a copy — that is the way back to the file.
        if base[chord] == KeyBindings.command(named: name) {
            m[name] = nil
        } else {
            m[name] = formatted
        }
        overrides.keybindingOverrides = m.isEmpty ? nil : m
    }

    static func clearBinding(name: String, file: Config, overrides: inout SettingsOverrides) {
        let baseCfg = baseConfig(excluding: name, file: file, overrides: overrides)
        let baseBound = KeyBindings.command(named: name).flatMap { CheatSheet.primaryDisplay(for: $0, config: baseCfg) }
        var m = overrides.keybindingOverrides ?? [:]
        m[name] = baseBound == nil ? nil : ""
        overrides.keybindingOverrides = m.isEmpty ? nil : m
    }

    static func resetBinding(name: String, overrides: inout SettingsOverrides) {
        var m = overrides.keybindingOverrides ?? [:]
        m[name] = nil
        overrides.keybindingOverrides = m.isEmpty ? nil : m
    }

    /// Grouped the way the cheat sheet groups them, so the two surfaces read the same.
    static let commandOrder: [(String, String)] = [
        ("focus-workspace-up", "Focus workspace up"), ("focus-workspace-down", "Focus workspace down"),
        ("focus-window-left", "Focus window left"), ("focus-window-right", "Focus window right"),
        ("focus-previous-window", "Focus previous window"),
        ("switch-app-window", "Switch app window"), ("switch-app-window-reverse", "Switch app window backwards"),
        ("move-window-left", "Move window left"), ("move-window-right", "Move window right"),
        ("move-window-up", "Move window to workspace up"), ("move-window-down", "Move window to workspace down"),
        ("move-app-up", "Move app to workspace up"), ("move-app-down", "Move app to workspace down"),
        ("focus-screen-prev", "Focus previous screen"), ("focus-screen-next", "Focus next screen"),
        ("move-window-to-screen-prev", "Move window to previous screen"),
        ("move-window-to-screen-next", "Move window to next screen"),
        ("focus-screen-left", "Focus screen left"), ("focus-screen-right", "Focus screen right"),
        ("focus-screen-up", "Focus screen above"), ("focus-screen-down", "Focus screen below"),
        ("move-window-to-screen-left", "Move window to screen left"),
        ("move-window-to-screen-right", "Move window to screen right"),
        ("move-window-to-screen-up", "Move window to screen above"),
        ("move-window-to-screen-down", "Move window to screen below"),
        ("move-workspace-to-screen-left", "Move workspace to screen left"),
        ("move-workspace-to-screen-right", "Move workspace to screen right"),
        ("move-workspace-to-screen-up", "Move workspace to screen above"),
        ("move-workspace-to-screen-down", "Move workspace to screen below"),
        ("shrink-width", "Shrink width"), ("grow-width", "Grow width"),
        ("shrink-height", "Shrink height"), ("grow-height", "Grow height"),
        ("balance", "Balance sizes"),
        ("cycle-layout", "Cycle layout"), ("cycle-layout-reverse", "Cycle layout backwards"),
        ("split-columns-more", "More split columns"), ("split-columns-fewer", "Fewer split columns"),
        ("toggle-float", "Toggle float"),
        ("toggle-pin", "Pin / unpin tab"),
        ("close-window", "Close window"), ("rescue-windows", "Rescue windows"),
        ("toggle-shell-ui", "Toggle Zen mode"),
        ("toggle-overview", "Open overview"), ("toggle-spatial-view", "Spatial view"), ("open-settings", "Open settings"),
    ]

    /// A silenced problem key as the user knows it: the `other-window-managers` entry it names.
    static func warningLabel(_ key: String) -> String {
        if key == Problem.Key.karabiner { return "Karabiner-Elements offer" }   // #196
        return key.hasPrefix(Problem.Key.otherWindowManagerPrefix) ? String(key.dropFirst(Problem.Key.otherWindowManagerPrefix.count)) : key
    }

    /// #196: asks, and writes only on the button: the rules file, never karabiner.json.
    private func karabinerSection(_ k: KarabinerBridge) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Karabiner-Elements").font(.system(size: 12, weight: .semibold))
            Text("Hotkeys stop working while an app has a password field focused (secure input). Karabiner-Elements can deliver them anyway. Write SpacialShell's rules for Karabiner?")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(k.rulesPath)
                .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Write rules file") {
                    do { try k.write(); karabinerError = nil; karabinerWrote = true }
                    catch { karabinerError = error.localizedDescription }
                }
                Button("Open Karabiner-Elements", action: k.open)
            }
            if let karabinerError {
                Text(karabinerError).font(.system(size: 11)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if karabinerWrote || k.rulesExist() {
                Text("Now enable it in Karabiner-Elements \u{2192} Settings \u{2192} Complex Modifications \u{2192} Add predefined rule \u{2192} SpacialShell. SpacialShell keeps this file current when you change a hotkey; Karabiner keeps its own copy of an enabled rule, so remove the rule there and add it again to pick up the change.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: pieces

    private func header(_ title: String, _ blurb: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 17, weight: .semibold))
            Text(blurb).font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One knob. No "Use file" escape hatch (#211): the control shows the value the shell runs
    /// on, and setting it back to the file's value is how the window lets go (see `binding`).
    /// `note` says why a control is disabled, so a greyed-out switch is never a riddle.
    private func row(_ label: String, note: String? = nil,
                     @ViewBuilder control: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).font(.system(size: 12)).frame(width: 120, alignment: .leading)
            control()
            if let note {
                Text(note).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private func stepper(_ value: Binding<Double>, range: ClosedRange<Double>, suffix: String) -> some View {
        HStack(spacing: 6) {
            Slider(value: value, in: range).frame(width: 170)
            Text("\(Int(value.wrappedValue))\(suffix)")
                .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)
        }
    }

    /// Reads through to the file when unset. Writing the file's own value clears the override
    /// instead of storing a copy (#211): with "Use file" gone, that is the way back, and it keeps a
    /// stale copy from silently shadowing a later edit to config.toml.
    /// `clearsAt` is the file's own value when the shown default is derived from something else:
    /// the screen edge gap shows the window gap until set, and setting it to that must pin it, not
    /// let it go on following the window gap.
    private func binding<V: Equatable>(_ key: WritableKeyPath<SettingsOverrides, V?>, default fallback: V) -> Binding<V> {
        binding(key, default: fallback, clearsAt: fallback)
    }

    private func binding<V: Equatable>(_ key: WritableKeyPath<SettingsOverrides, V?>, default fallback: V,
                                       clearsAt fileValue: V?) -> Binding<V> {
        Binding(get: { overrides[keyPath: key] ?? fallback },
                set: { overrides[keyPath: key] = $0 == fileValue ? nil : $0 })
    }

    /// An integer setting on a slider: rounded on the way in.
    private func doubles(_ b: Binding<Int>) -> Binding<Double> {
        Binding(get: { Double(b.wrappedValue) }, set: { b.wrappedValue = Int($0.rounded()) })
    }

    private var colorBinding: Binding<Color> { hexBinding(\.panelColor, default: file.panelColor, system: .gray) }

    /// Converts `color` to sRGB `#RRGGBB` (or `#RRGGBBAA` when translucent), clamping extended-range
    /// Display P3 components to `0...1` so out-of-gamut values never overflow two hex digits.
    static func hexString(for color: Color) -> String? {
        guard let c = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func byte(_ v: CGFloat) -> Int {
            guard !v.isNaN else { return 0 }
            let clamped = min(max(v, 0), 1)
            return Int((clamped * 255).rounded())
        }
        var hex = String(format: "#%02X%02X%02X",
                         byte(c.redComponent), byte(c.greenComponent), byte(c.blueComponent))
        if byte(c.alphaComponent) < 255 {
            hex += String(format: "%02X", byte(c.alphaComponent))
        }
        return hex
    }

    /// A "system"-or-#RRGGBB setting as a colour well; `system` is what the well shows for "system".
    private func hexBinding(_ key: WritableKeyPath<SettingsOverrides, String?>, default fallback: String,
                            system: Color = .accentColor) -> Binding<Color> {
        Binding(
            get: {
                guard let rgba = HexColor.rgba(overrides[keyPath: key] ?? fallback) else { return system }
                return Color(.sRGB, red: rgba.0, green: rgba.1, blue: rgba.2, opacity: rgba.3)
            },
            set: { new in
                // The well's opacity slider is the panel's opacity: written as #RRGGBBAA. It used
                // to be dropped here, so that slider did nothing.
                guard let hex = Self.hexString(for: new) else { return }
                overrides[keyPath: key] = HexColor.normalize(fallback) == hex ? nil : hex
            })
    }
}

/// #196: what the settings window needs of the Karabiner-Elements bridge; the file IO is the app's.
public struct KarabinerBridge {
    public var rulesPath: String
    public var rulesExist: () -> Bool
    public var write: () throws -> Void
    public var open: () -> Void
    public init(rulesPath: String, rulesExist: @escaping () -> Bool, write: @escaping () throws -> Void, open: @escaping () -> Void) {
        self.rulesPath = rulesPath; self.rulesExist = rulesExist; self.write = write; self.open = open
    }
}
