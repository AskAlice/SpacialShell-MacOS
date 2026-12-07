import Foundation

/// `spacialctl`'s argument grammar: a command line → the one request it sends, or nil for a usage
/// error (exit 2). Pure, so the wire each subcommand produces is tested without a socket.
public enum SpacialCtlCommandLine {
    public static let usage = """
    usage: spacialctl [--socket PATH] <subcommand>
      version              daemon version
      state                spatial model as JSON
      run <command-name>   run a bound command, e.g. `run focus-workspace-2`; a command that
                           fails (unknown workspace, no focused window, ...) exits 1
      change-layout <id> [--workspace <uuid>]
                           change a workspace's layout (default: the focused one), e.g.
                           `change-layout split`; unknown ids exit 1 (`set-layout` still works)
      focus-window --app <name|bundle-id|pid> --title <text> [--index N | --first]
                           switch to a window by its app and/or a piece of its title
                           (case-insensitive); several matches exit 1 listing them, numbered
                           for --index; --first takes the focused, else the shown one
      window-preview <id> <pid>
                           write the window's thumbnail to a PNG and print its path
                           (needs Screen Recording); used by Raycast's Switch to Window…
      focus-workspace <uuid>
                           switch to a workspace by id, on whichever display holds it; an unknown
                           id exits 1
      quit                 quit the shell the way the rail menu does: every window is put back
      reload               quit as above, then start the same SpacialShell.app again
      reset-state          delete the saved state (state.json); the windows stay where they are,
                           nothing more is saved, and the next launch starts fresh
      call <cmd> [<json-object>]
                           send any socket verb with its args, e.g.
                           call move-window '{"window":{"id":42,"pid":501},"workspace":"<uuid>"}'
      karabiner-rules [--write]
                           SpacialShell's hotkeys as a Karabiner-Elements rules file (JSON), so they
                           work in password fields; --write saves it to Karabiner's
                           assets/complex_modifications/spacialshell.json
      subscribe            stream events, one JSON object per line: a `shell` snapshot first, then
                           only changes (workspace-activated, focus-changed, window-adopted, ...)
    """

    public static func isHelp(_ args: [String]) -> Bool {
        args.contains("--help") || args.contains("-h")
    }

    public static func request(_ args: [String]) -> IPCRequest? {
        guard !isHelp(args) else { return nil }
        switch args.first {
        case "version" where args.count == 1: return IPCRequest(id: 1, cmd: "version")
        case "state" where args.count == 1: return IPCRequest(id: 1, cmd: "state")
        case "subscribe" where args.count == 1: return IPCRequest(id: 1, cmd: "subscribe")
        case "quit" where args.count == 1: return IPCRequest(id: 1, cmd: "quit")
        case "reload" where args.count == 1: return IPCRequest(id: 1, cmd: "reload")   // #194
        case "reset-state" where args.count == 1: return IPCRequest(id: 1, cmd: "reset-state")   // #139
        case "karabiner-rules" where args.count == 1: return IPCRequest(id: 1, cmd: "karabiner-rules")   // #196
        case "karabiner-rules" where args == ["karabiner-rules", "--write"]:
            return IPCRequest(id: 1, cmd: "karabiner-rules", args: ["write": .bool(true)])
        // #109: extra words are passed through, so `run switch 42` is the daemon's clear "unknown command".
        case "run" where args.count >= 2:
            return IPCRequest(id: 1, cmd: "run", args: ["command": .string(args.dropFirst().joined(separator: " "))])
        case "set-layout" where args.count == 2, "change-layout" where args.count == 2:   // #198
            return IPCRequest(id: 1, cmd: "set-layout", args: ["layout": .string(args[1])])
        case "set-layout" where args.count == 4 && args[2] == "--workspace",
             "change-layout" where args.count == 4 && args[2] == "--workspace":
            return IPCRequest(id: 1, cmd: "set-layout", args: ["layout": .string(args[1]), "workspace": .string(args[3])])
        // #131: passed through unparsed — an id that is not a UUID is the daemon's "unknown workspace".
        case "window-preview" where args.count == 3:   // #199: the window's thumbnail as a PNG path
            guard let id = Int(args[1]), let pid = Int(args[2]) else { return nil }
            return IPCRequest(id: 1, cmd: "window-preview", args: ["window": .object(["id": .int(id), "pid": .int(pid)])])
        case "focus-window" where args.count > 1:   // #199: by app and/or title
            return focusWindow(Array(args.dropFirst()))
        case "focus-workspace" where args.count == 2:
            return IPCRequest(id: 1, cmd: "focus-workspace", args: ["workspace": .string(args[1])])
        case "call" where args.count == 2:
            return IPCRequest(id: 1, cmd: args[1])
        case "call" where args.count == 3:
            guard case .object(let object)? = try? IPCCodec.decoder.decode(JSONValue.self, from: Data(args[2].utf8))
            else { return nil }
            return IPCRequest(id: 1, cmd: args[1], args: object)
        default: return nil
        }
    }

    /// `focus-window --app <a> --title <t> [--index N | --first]`: at least one of app and title;
    /// a flag without its value, an unknown flag or a non-positive index is a usage error.
    static func focusWindow(_ flags: [String]) -> IPCRequest? {
        var args: [String: JSONValue] = [:], i = 0
        while i < flags.count {
            switch flags[i] {
            case "--app", "--title":
                guard i + 1 < flags.count else { return nil }
                args[String(flags[i].dropFirst(2))] = .string(flags[i + 1]); i += 2
            case "--index":
                guard i + 1 < flags.count, let n = Int(flags[i + 1]), n > 0 else { return nil }
                args["index"] = .int(n); i += 2
            case "--first":
                args["first"] = .bool(true); i += 1
            default:
                return nil
            }
        }
        guard args["app"] != nil || args["title"] != nil else { return nil }
        return IPCRequest(id: 1, cmd: "focus-window", args: args)
    }
}
