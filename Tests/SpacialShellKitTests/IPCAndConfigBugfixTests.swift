import Testing
import Foundation
import Darwin
import SpacialShellProtocol
@testable import SpacialShellKit

@Suite struct IPCServerBugfixTests {
    private static func snapshot(
        generation: UInt64,
        windows: [(WindowRef, UUID, String)] = [],
        focus: WindowRef? = nil
    ) -> ShellSnapshot {
        let ws1 = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let rows = windows.map { w, ws, title in
            ShellSnapshot.WindowRow(
                window: w, pid: w.pid, workspaceId: ws, title: title, appName: "Terminal",
                bundleID: "com.example.term", isFocused: w == focus, isVisibleUnderLayout: true,
                isFloating: false, isHidden: false
            )
        }
        let workspace = ShellSnapshot.WorkspaceRow(
            id: ws1, name: "one", symbol: "terminal", layout: .maximize, pinned: false,
            isActive: true, windowCount: rows.count, isTrailingEmpty: false
        )
        let screen = ShellSnapshot.ScreenRow(
            display: "D1", frame: nil, visibleFrame: nil, isMain: true, isFocused: true,
            isCoveredByFullscreen: false, insets: EdgeInsetsDTO(top: 0, left: 0, right: 0, bottom: 0),
            activeWorkspaceId: ws1, workspaces: [workspace], windows: rows
        )
        return ShellSnapshot(
            v: IPCProtocol.version, generation: generation, screens: [screen],
            focus: .init(screen: "D1", window: focus), zen: false, capabilities: WireState.capabilities,
            locked: false,
            chrome: .init(panelWidth: 0, panelHeight: 0, railSide: "left", launcherURL: "", showPanels: true)
        )
    }

    private static func connectClient(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var tv = socketTestReceiveTimeout
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = unixAddress(path)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 {
            close(fd)
            Issue.record("connect failed: \(errno)")
        }
        try #require(rc == 0)
        return fd
    }

    /// #244: a client that requests a >8 KiB reply and never reads must not block `IPCServer.queue`
    /// or deadlock `stop()`.
    @Test func stalledClientOnLargeReplyNeverBlocksQueueOrStop() async throws {
        let path = testSocketPath()
        let bigPayload = String(repeating: "x", count: 128 * 1024)
        let server = IPCServer(path: path, writeTimeout: 0.15) { request in
            switch request.cmd {
            case "big": .ok(id: request.id, data: .string(bigPayload))
            case "ping": .ok(id: request.id, data: .string("pong"))
            default: .failure(id: request.id, "unknown")
            }
        }
        try server.start()
        defer { server.stop() }

        let stalled = try Self.connectClient(path)
        defer { close(stalled) }
        let reqLine = try IPCCodec.line(IPCRequest(id: 1, cmd: "big"))
        _ = reqLine.withUnsafeBytes { write(stalled, $0.baseAddress, $0.count) }

        try await Task.sleep(for: .milliseconds(40))
        // Other clients must still be answered promptly while `stalled` sits unread.
        let pong = try await ask(path, IPCRequest(id: 2, cmd: "ping"))
        #expect(pong.ok && pong.data?.stringValue == "pong")

        // After writeTimeout with zero progress, the server drops the stalled connection.
        try await Task.sleep(for: .milliseconds(250))
        let reachedEOF = try await offPool { () -> Bool in
            var buf = [UInt8](repeating: 0, count: 16384)
            while true {
                let n = read(stalled, &buf, buf.count)
                if n <= 0 { return n == 0 || errno == ECONNRESET }
            }
        }
        #expect(reachedEOF)

        // A second stalled client still mid-write must not block `stop()` either.
        let stalled2 = try Self.connectClient(path)
        defer { close(stalled2) }
        _ = reqLine.withUnsafeBytes { write(stalled2, $0.baseAddress, $0.count) }
        try await Task.sleep(for: .milliseconds(40))
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    /// #244: non-blocking chunked writes still deliver a large response intact to an active reader.
    @Test func healthyClientReceivesLargeMultiChunkReply() async throws {
        let path = testSocketPath()
        let payload = String(repeating: "z", count: 256 * 1024)
        let server = IPCServer(path: path) { request in
            .ok(id: request.id, data: .string(payload))
        }
        try server.start()
        defer { server.stop() }

        let response = try await offPool { () throws -> IPCResponse in
            let fd = try Self.connectClient(path)
            defer { close(fd) }
            let line = try IPCCodec.line(IPCRequest(id: 9, cmd: "state"))
            _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            var framer = LineFramer(maxLineBytes: 1 << 20)
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = read(fd, &buf, buf.count)
                try #require(n > 0)
                if case .lines(let lines) = framer.push(Data(buf[0..<n])), let first = lines.first {
                    return try IPCCodec.decoder.decode(IPCResponse.self, from: first)
                }
            }
        }
        #expect(response.ok && response.id == 9 && response.data?.stringValue == payload)
    }

    /// #244: subscribing before the first `publish` still delivers the initial `shell` baseline as
    /// soon as the first snapshot arrives, and any pipelined lines after `subscribe` are ignored.
    @Test func subscribeBeforeFirstPublishDeliversBaselineAndDropsPipelinedRequests() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let handled = Counter()
        let path = testSocketPath()
        let server = IPCServer(path: path) { request in
            handled.increment()
            return .ok(id: request.id)
        }
        try server.start()
        defer { server.stop() }

        let subFD = try Self.connectClient(path)
        defer { close(subFD) }

        var combined = try IPCCodec.line(IPCRequest(id: 1, cmd: "subscribe"))
        combined.append(try IPCCodec.line(IPCRequest(id: 2, cmd: "quit")))
        _ = combined.withUnsafeBytes { write(subFD, $0.baseAddress, $0.count) }

        let ws1 = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let win = WindowRef(id: 1, pid: 10)

        let firstLine = try await offPool { () throws -> Data in
            var framer = LineFramer(maxLineBytes: 1 << 20)
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = read(subFD, &buf, buf.count)
                try #require(n > 0)
                if case .lines(let lines) = framer.push(Data(buf[0..<n])), let first = lines.first {
                    return first
                }
            }
        }
        let ack = try IPCCodec.decoder.decode(IPCResponse.self, from: firstLine)
        #expect(ack.ok && ack.id == 1)
        try await Task.sleep(for: .milliseconds(30))
        #expect(handled.count == 0, "pipelined request after subscribe must not run")

        server.publish(Self.snapshot(generation: 1, windows: [(win, ws1, "zsh")], focus: win))
        server.publish(Self.snapshot(generation: 2, windows: [(win, ws1, "vim")], focus: win))

        let events = try await offPool { () throws -> [IPCEvent] in
            var framer = LineFramer(maxLineBytes: 1 << 20)
            var buf = [UInt8](repeating: 0, count: 16384)
            var out: [IPCEvent] = []
            while out.count < 2 {
                let n = read(subFD, &buf, buf.count)
                try #require(n > 0)
                guard case .lines(let lines) = framer.push(Data(buf[0..<n])) else { break }
                for line in lines {
                    out.append(try IPCCodec.decoder.decode(IPCEvent.self, from: line))
                }
            }
            return out
        }
        try #require(events.count == 2)
        #expect(events[0].event == "shell")
        #expect(try events[0].data.decode(ShellSnapshot.self).generation == 1)
        #expect(events[1].event == "window-title-changed" && events[1].data["title"]?.stringValue == "vim")
    }
}

@Suite struct IPCDispatchAndWireStateBugfixTests {
    @Test func togglePinSupportsLiveWindowsPlaceholdersOptionalPidAndRunCommand() async throws {
        let a = WindowRef(id: 10, pid: 1), b = WindowRef(id: 20, pid: 2)
        var initial = World.empty(screens: ["D1"], defaultLayout: .column)
        initial.adopt(a, kind: .tile, on: "D1")
        initial.adopt(b, kind: .tile, on: "D1")
        let wsID = initial.screens["D1"]!.workspaces[0].id
        let placeholder = initial.addPlaceholder(Placeholder(bundleID: "com.notes", title: "Notes"), to: wsID)!
        #expect(placeholder.pid < 0)
        initial.focus = Focus(screen: "D1", window: a)

        let harness = IPCDispatchTests.Harness(initial)

        // 1. Standard {"window": {"id": ..., "pid": ...}} on non-focused window `b`.
        let r1 = await harness.dispatch.handle(
            IPCRequest(id: 1, cmd: "toggle-pin", args: [
                "window": .object(["id": .int(Int(b.id)), "pid": .int(Int(b.pid))])
            ])
        ).response
        #expect(r1.ok && harness.world.pinnedTabs == [b] && harness.world.focus.window == a)

        // 2. Placeholder with negative pid via {"window": {"id": ..., "pid": ...}}.
        let r2 = await harness.dispatch.handle(
            IPCRequest(id: 2, cmd: "toggle-pin", args: [
                "window": .object(["id": .int(Int(placeholder.id)), "pid": .int(Int(placeholder.pid))])
            ])
        ).response
        #expect(r2.ok && harness.world.pinnedTabs == [b, placeholder])

        // 3. Top-level {"id": ..., "pid": ...} unpins the placeholder.
        let r3 = await harness.dispatch.handle(
            IPCRequest(id: 3, cmd: "toggle-pin", args: [
                "id": .int(Int(placeholder.id)), "pid": .int(Int(placeholder.pid))
            ])
        ).response
        #expect(r3.ok && harness.world.pinnedTabs == [b])

        // 4. Optional pid omitted: {"id": ...} resolves against wireState() (including placeholder).
        let r4 = await harness.dispatch.handle(
            IPCRequest(id: 4, cmd: "toggle-pin", args: ["id": .int(Int(placeholder.id))])
        ).response
        #expect(r4.ok && harness.world.pinnedTabs == [b, placeholder])

        // 5. 0-arg `run toggle-pin` still toggles the focused window `a`.
        let r5 = await harness.dispatch.handle(
            IPCRequest(id: 5, cmd: "run", args: ["command": .string("toggle-pin")])
        ).response
        #expect(r5.ok && harness.world.pinnedTabs == [a, b, placeholder])
    }

    @Test func wireStateExposesSeenAndPlaceholderTitleFallbackAndFindWindowHandlesEmptyApp() throws {
        let live = WindowRef(id: 1, pid: 7)
        var world = World.empty(screens: ["D1"], defaultLayout: .maximize)
        world.adopt(live, kind: .tile, on: "D1")
        let wsID = world.screens["D1"]!.workspaces[0].id

        let unseen1 = Placeholder(bundleID: "com.notes", title: "Groceries")
        let unseen2 = Placeholder(bundleID: "com.term", title: "~/code — zsh")

        let p1 = world.addPlaceholder(unseen1, to: wsID)!
        let p2 = world.addPlaceholder(unseen2, to: wsID)!
        world.normalize()

        let state = WireState.test(
            world: world,
            bundleIDs: [live: "com.brave.Browser"],
            titles: [live: "Pull requests", p1: ""],
            appNames: [7: "Brave"]
        )
        let windows = state.screens[0].workspaces[0].windows
        try #require(windows.count == 3)
        #expect(windows[0].id == live.id && windows[0].title == "Pull requests" && windows[0].seen == true)
        #expect(windows[1].id == p1.id && windows[1].title == "Groceries" && windows[1].seen == false)
        #expect(windows[2].id == p2.id && windows[2].title == "~/code — zsh" && windows[2].seen == false)

        let roundTripped = try JSONValue(encoding: state).decode(WireState.self)
        #expect(roundTripped == state)

        // Empty or whitespace `app` must not prevent matching by `title`.
        #expect(state.findWindow(app: "", title: "pull req", index: nil, first: false) == .success(live))
        #expect(state.findWindow(app: "   ", title: "pull req", index: nil, first: false) == .success(live))
        #expect(state.findWindow(app: "", title: "missing", index: nil, first: false)
                == .failure(FindWindowRefusal("no window matches title \"missing\"")))
    }
}

@Suite struct ConfigKeyValidationBugfixTests {
    @Test func rejectsNonFiniteNegativeAndRectInvertingNumericValues() throws {
        let badConfigs = [
            "gap = nan",
            "gap = inf",
            "gap = -inf",
            "gap = -1",
            "gap = 1000",
            "screen-gap = nan",
            "screen-gap = inf",
            "screen-gap = -5",
            "screen-gap = 500",
            "screen-gap = 10000",
            "panel-width = nan",
            "panel-width = inf",
            "panel-width = -10",
            "panel-width = 2000",
            "panel-height = nan",
            "panel-height = -1",
            "panel-height = 2000",
            "panel-opacity = nan",
            "panel-opacity = inf",
            "panel-opacity = -inf",
            "ax-timeout-ms = 0",
            "ax-timeout-ms = -100",
            "refresh-interval-ms = 0",
            "refresh-interval-ms = -50",
        ]
        for toml in badConfigs {
            #expect(throws: (any Error).self, "\(toml) should be rejected") {
                try Config.parse(toml: toml)
            }
        }

        // Zero gaps/panels remain valid, and small positive refresh intervals clamp to >= 50 ms.
        let valid = try Config.parse(toml: """
        gap = 0
        screen-gap = 0
        panel-width = 0
        panel-height = 0
        refresh-interval-ms = 10
        """)
        #expect(valid.gap == 0 && valid.screenGap == 0 && valid.outerGap == 0)
        #expect(valid.panelWidth == 0 && valid.panelHeight == 0)
        #expect(valid.refreshIntervalMs == 50)

        // Settings overrides also clamp negative or huge values so settings.json cannot invert rects.
        var overrides = SettingsOverrides()
        overrides.gap = -20
        overrides.screenGap = 10_000
        overrides.panelWidth = -5
        overrides.panelHeight = 9_999
        let effective = Settings.effective(config: Config(), overrides: overrides)
        #expect(effective.gap == 0)
        #expect(effective.screenGap == ConfigKey.maxGap)
        #expect(effective.panelWidth == 0)
        #expect(effective.panelHeight == ConfigKey.maxPanelDimension)
    }
}
