import Testing
@testable import SpacialShellKit

@Suite struct KeyBindingsBugfixTests {
    @Test func parsesAndFormatsFunctionKeysF1ThroughF20() throws {
        let expectedCodes: [(String, UInt16)] = [
            ("f1", 122), ("f2", 120), ("f3", 99), ("f4", 118), ("f5", 96),
            ("f6", 97), ("f7", 98), ("f8", 100), ("f9", 101), ("f10", 109),
            ("f11", 103), ("f12", 111), ("f13", 105), ("f14", 107), ("f15", 113),
            ("f16", 106), ("f17", 64), ("f18", 79), ("f19", 80), ("f20", 90),
        ]
        for (name, code) in expectedCodes {
            let parsed = try #require(KeyBindings.parse("cmd-\(name)"))
            #expect(parsed == Chord(keyCode: code, fn: false, control: false, option: false, shift: false, command: true))
            #expect(KeyBindings.format(parsed) == "cmd-\(name)")
            #expect(KeyBindings.displayKey(code) == name.uppercased())
        }
    }

    @Test func parsesAndFormatsStandardNavigationKeysAndAliases() throws {
        let cases: [(input: String, code: UInt16, canonical: String)] = [
            ("ctrl-alt-forwarddelete", 117, "ctrl-alt-forwardDelete"),
            ("ctrl-alt-forwardDelete", 117, "ctrl-alt-forwardDelete"),
            ("cmd-home", 115, "cmd-home"),
            ("cmd-end", 119, "cmd-end"),
            ("cmd-pageup", 116, "cmd-pageUp"),
            ("cmd-pageUp", 116, "cmd-pageUp"),
            ("cmd-pagedown", 121, "cmd-pageDown"),
            ("cmd-pageDown", 121, "cmd-pageDown"),
            ("cmd-help", 114, "cmd-help"),
            ("cmd-insert", 114, "cmd-help"),
        ]
        for entry in cases {
            let chord = try #require(KeyBindings.parse(entry.input))
            #expect(chord.keyCode == entry.code)
            #expect(KeyBindings.format(chord) == entry.canonical)
        }
        #expect(KeyBindings.displayKey(117) == "⌦")
        #expect(KeyBindings.displayKey(114) == "Help")
    }

    @Test func formatRejectsUnmappedHardwareKeyCodes() {
        let globe = Chord(keyCode: 179, fn: true, control: false, option: false, shift: false, command: false)
        let unknown = Chord(keyCode: 999, fn: false, control: false, option: false, shift: false, command: true)
        #expect(KeyBindings.format(globe) == nil)
        #expect(KeyBindings.format(unknown) == nil)
    }

    @Test func emptyOverrideUnbindsDefaultCommandAndArrowAlias() throws {
        var config = Config()
        config.keybindingOverrides = ["focus-workspace-up": ""]
        let table = KeyBindings.table(for: config)
        #expect(table[try #require(KeyBindings.parse("fn-w"))] == nil)
        #expect(table[try #require(KeyBindings.parse("ctrl-alt-up"))] == nil)
        #expect(!table.values.contains(.focusWorkspace(.up)))
    }

    @Test func conflictingOverridesResolveDeterministicallyBySortedCommandName() throws {
        var config = Config()
        config.keybindingOverrides = [
            "toggle-pin": "fn-t",
            "balance": "fn-t",
        ]
        let chord = try #require(KeyBindings.parse("fn-t"))
        // Sorted order: "balance" precedes "toggle-pin", so "toggle-pin" is applied second and wins
        // consistently on every run regardless of Set/Dictionary hash randomization.
        for _ in 0..<20 {
            let table = KeyBindings.table(for: config)
            #expect(table[chord] == .togglePin)
        }
    }
}
