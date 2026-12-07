import Foundation
import Darwin
import OpenTelemetryApi
import SpacialShellProtocol
import os

public enum IPCServerError: Error, Equatable, CustomStringConvertible {
    /// Another process accepted a connection on the socket: it is the running shell's.
    case alreadyRunning(String)
    public var description: String {
        switch self { case .alreadyRunning(let path): "another SpacialShell is already listening at \(path)" }
    }
}

/// v0 control socket: one NDJSON `IPCRequest` per line, one `IPCResponse` back, over a unix
/// socket at `IPCProtocol.defaultSocketPath()` (0600). Enough for `spacialctl` and Raycast.
/// ponytail: blocking write(2) for replies — replaced by the full M2 IPCServer (SnapshotHub,
/// NWListener) when Tasks 9–13 land.
///
/// #131: one shell per socket. `start()` probes an existing socket file before unlinking it, and a
/// live answer is `IPCServerError.alreadyRunning` — a second instance used to steal the socket.
///
/// #117: `subscribe` turns a connection into an event stream — an ok reply, one `shell` baseline
/// event (the full snapshot), then only the typed deltas `ShellEvents.diff` finds per publish.
/// Back-pressure: subscriber sockets are non-blocking with a large send buffer; a write that would
/// block or lands short drops the subscriber (deltas cannot be coalesced, and a torn line is
/// useless). It reconnects and gets a fresh baseline. The store only ever enqueues.
public final class IPCServer: @unchecked Sendable {
    private static let log = Logger(subsystem: "sh.emu.SpacialShell", category: "ipc")
    private let path: String
    private let handle: @Sendable (IPCRequest) async -> IPCReply
    private let queue = DispatchQueue(label: "sh.emu.SpacialShell.ipc")
    private var listenFD: Int32 = -1
    private var acceptSource: (any DispatchSourceRead)?
    private var readers: [Int32: Connection] = [:]
    private var subscribers: Set<Int32> = []
    /// The last snapshot `publish` accepted: the next diff's base and a new subscriber's baseline.
    private var lastSnapshot: ShellSnapshot?
    /// Kernel buffer per subscriber — the whole queue a slow client gets before it is dropped.
    private let subscriberSendBuffer: Int32
    /// Max time a non-subscriber response write may sit with zero forward progress before drop.
    private let writeTimeout: TimeInterval

    private final class FDBox: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: 1)
        let fd: Int32
        init(_ fd: Int32) { self.fd = fd }
        func retain() { lock.withLock { $0 += 1 } }
        func release() {
            let shouldClose = lock.withLock { count -> Bool in
                count -= 1
                return count == 0
            }
            if shouldClose { close(fd) }
        }
    }

    private final class Connection {
        let fdBox: FDBox
        let readSource: any DispatchSourceRead
        var framer = LineFramer()
        var pendingWrites: [(data: Data, offset: Int, afterSend: (@Sendable () -> Void)?)] = []
        var writeSource: (any DispatchSourceWrite)?
        var writeTimer: (any DispatchSourceTimer)?

        init(fdBox: FDBox, readSource: any DispatchSourceRead) {
            self.fdBox = fdBox
            self.readSource = readSource
        }

        func cancelWriteMachinery() {
            writeTimer?.cancel()
            writeTimer = nil
            writeSource?.cancel()
            writeSource = nil
        }

        func cancelAll() -> [(@Sendable () -> Void)] {
            cancelWriteMachinery()
            readSource.cancel()
            let callbacks = pendingWrites.compactMap(\.afterSend)
            pendingWrites.removeAll()
            return callbacks
        }
    }

    public init(path: String = IPCProtocol.defaultSocketPath(), subscriberSendBuffer: Int32 = 1 << 20,
         writeTimeout: TimeInterval = 1.0,
         reply: @escaping @Sendable (IPCRequest) async -> IPCReply) {
        self.path = path
        self.subscriberSendBuffer = subscriberSendBuffer
        self.writeTimeout = writeTimeout
        self.handle = reply
    }

    /// A handler with nothing to do after its reply.
    public convenience init(path: String = IPCProtocol.defaultSocketPath(), subscriberSendBuffer: Int32 = 1 << 20,
                            writeTimeout: TimeInterval = 1.0,
                            handle: @escaping @Sendable (IPCRequest) async -> IPCResponse) {
        self.init(path: path, subscriberSendBuffer: subscriberSendBuffer, writeTimeout: writeTimeout) { IPCReply(await handle($0)) }
    }

    /// True when something accepts a connection at `path` — a running shell. A stale file (the
    /// shell crashed), a missing one, or a file that is not a socket all answer false. Non-blocking
    /// and immediate: a unix-socket connect either lands in the backlog or is refused.
    public static func isAnswering(path: String) -> Bool {
        guard var addr = socketAddress(path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        // A full backlog (EAGAIN) is still a live listener.
        return rc == 0 || errno == EINPROGRESS || errno == EAGAIN
    }

    private static func socketAddress(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let ok = path.utf8CString.withUnsafeBufferPointer { src -> Bool in
            guard src.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
            withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyMemory(from: UnsafeRawBufferPointer(src)) }
            return true
        }
        return ok ? addr : nil
    }

    public func start() throws {
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        // #131, M2 design: probe before unlink. Only a file nobody answers on is ours to replace.
        if Self.isAnswering(path: path) { throw IPCServerError.alreadyRunning(path) }
        unlink(path)
        guard var addr = Self.socketAddress(path) else { throw POSIXError(.ENAMETOOLONG) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            let e = errno; close(fd); throw POSIXError(.init(rawValue: e) ?? .EIO)
        }
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptOne() }
        source.setCancelHandler { close(fd) }
        source.resume()
        acceptSource = source
        Self.log.info("ipc listening at \(self.path, privacy: .public)")
    }

    public func stop() {
        queue.sync {
            acceptSource?.cancel()
            acceptSource = nil
            listenFD = -1
            // Cancel handlers close listenFD and each client fd (#157, #244) after kqueue
            // deregistration finishes, so nothing closes a reused descriptor number.
            var callbacks: [(@Sendable () -> Void)] = []
            for (_, conn) in readers {
                callbacks.append(contentsOf: conn.cancelAll())
            }
            readers = [:]
            subscribers = []
            unlink(path)
            for cb in callbacks { cb() }
        }
    }

    // MARK: queue only

    private func acceptOne() {
        while listenFD >= 0 {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { return }
            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let fdBox = FDBox(fd)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.readSome(fd) }
            source.setCancelHandler { fdBox.release() }
            // The registration is what makes the connection live: `readSome` and `send` both refuse
            // fds they don't know. (Regression guard: an "autofix" once deleted this line while adding
            // SO_NOSIGPIPE above, which turned every spacialctl call into an eternal hang —
            // `IPCServerTests.roundTrip` pins it, with a recv timeout so the failure is loud.)
            readers[fd] = Connection(fdBox: fdBox, readSource: source)
            source.resume()
        }
    }

    private func readSome(_ fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 8192)
        let n = read(fd, &buf, buf.count)
        if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { return }
        guard n > 0 else { return dropConnection(fd) }
        guard let conn = readers[fd] else { return }
        guard !subscribers.contains(fd) else { return }
        let outcome = conn.framer.push(Data(buf[0..<n]))
        guard case .lines(let lines) = outcome else { return dropConnection(fd) }
        for line in lines {
            let request = try? IPCCodec.decoder.decode(IPCRequest.self, from: line)
            if let request, request.cmd == "subscribe" {
                subscribe(fd, id: request.id)
                return
            }
            Task { [handle] in
                // #148: one root span per request. `cmd` is one of a handful of verbs; the args
                // (a command name at most) are not recorded.
                let span = Telemetry.tracer().spanBuilder(spanName: "ipc.request").setNoParent().startSpan()
                span.setAttribute(key: "ipc.cmd", value: request?.cmd ?? "invalid")
                let reply: IPCReply =
                    if let request { await handle(request) } else { IPCReply(.failure(id: 0, "invalid request")) }
                span.end()
                self.send(reply.response, to: fd, then: reply.afterSend)
            }
        }
    }

    /// `then` runs on the IPC queue once the reply is written — or would have been, had the client
    /// gone: a `quit` whose caller hung up still quits.
    private nonisolated func send(_ response: IPCResponse, to fd: Int32, then: (@Sendable () -> Void)? = nil) {
        let data = try? IPCCodec.line(response)
        queue.async {
            guard let data, let conn = self.readers[fd] else {
                then?()
                return
            }
            if self.subscribers.contains(fd) {
                self.writeOrDrop(data, to: fd)
                then?()
                return
            }
            conn.pendingWrites.append((data: data, offset: 0, afterSend: then))
            self.flushWrites(fd)
        }
    }

    private func flushWrites(_ fd: Int32) {
        guard let conn = readers[fd], !subscribers.contains(fd) else { return }
        var madeProgress = false
        while !conn.pendingWrites.isEmpty {
            let current = conn.pendingWrites[0]
            let remaining = current.data.count - current.offset
            let n = current.data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return write(fd, base.advanced(by: current.offset), remaining)
            }
            if n > 0 {
                madeProgress = true
                let newOffset = current.offset + n
                if newOffset >= current.data.count {
                    conn.pendingWrites.removeFirst()
                    current.afterSend?()
                    guard readers[fd] != nil else { return }
                } else {
                    conn.pendingWrites[0].offset = newOffset
                }
            } else if n < 0 && errno == EINTR {
                continue
            } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                break
            } else {
                dropConnection(fd)
                return
            }
        }
        if conn.pendingWrites.isEmpty {
            conn.cancelWriteMachinery()
        } else if conn.writeSource == nil {
            conn.fdBox.retain()
            let ws = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            ws.setEventHandler { [weak self] in self?.flushWrites(fd) }
            ws.setCancelHandler { [fdBox = conn.fdBox] in fdBox.release() }
            conn.writeSource = ws
            ws.resume()
            armWriteTimer(fd, on: conn)
        } else if madeProgress {
            armWriteTimer(fd, on: conn)
        }
    }

    private func armWriteTimer(_ fd: Int32, on conn: Connection) {
        conn.writeTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + writeTimeout)
        timer.setEventHandler { [weak self] in
            guard let self, self.readers[fd] === conn else { return }
            Self.log.info("ipc client dropped (write stalled)")
            self.dropConnection(fd)
        }
        conn.writeTimer = timer
        timer.resume()
    }

    private func dropConnection(_ fd: Int32) {
        subscribers.remove(fd)
        guard let conn = readers.removeValue(forKey: fd) else { return }
        let callbacks = conn.cancelAll()
        for cb in callbacks { cb() }
    }

    // MARK: subscribe (#117)

    /// Called with every snapshot the store publishes; returns at once. Stale or repeated
    /// generations are ignored, so a late hop cannot rewind the diff base.
    public func publish(_ snapshot: ShellSnapshot) {
        queue.async {
            if let last = self.lastSnapshot, snapshot.generation <= last.generation { return }
            let previous = self.lastSnapshot
            self.lastSnapshot = snapshot
            guard !self.subscribers.isEmpty else { return }
            guard let previous else {
                guard let line = try? IPCCodec.line(ShellEvents.baseline(snapshot)) else { return }
                for fd in self.subscribers { self.writeOrDrop(line, to: fd) }
                return
            }
            var data = Data()
            for event in ShellEvents.diff(from: previous, to: snapshot) {
                if let line = try? IPCCodec.line(event) { data.append(line) }
            }
            guard !data.isEmpty else { return }
            for fd in self.subscribers { self.writeOrDrop(data, to: fd) }
        }
    }

    private func subscribe(_ fd: Int32, id: Int) {
        let span = Telemetry.tracer().spanBuilder(spanName: "ipc.request").setNoParent().startSpan()
        span.setAttribute(key: "ipc.cmd", value: "subscribe")
        defer { span.end() }
        guard let conn = readers[fd], !subscribers.contains(fd) else { return }
        conn.cancelWriteMachinery()
        var size = subscriberSendBuffer
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout.size(ofValue: size)))
        subscribers.insert(fd)
        var data = (try? IPCCodec.line(IPCResponse.ok(id: id))) ?? Data()
        if let last = lastSnapshot, let line = try? IPCCodec.line(ShellEvents.baseline(last)) { data.append(line) }
        writeOrDrop(data, to: fd)
    }

    /// Never blocks: the fd is non-blocking, and anything short of the whole buffer drops the client.
    private func writeOrDrop(_ data: Data, to fd: Int32) {
        let n = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if n != data.count {
            Self.log.info("ipc subscriber dropped (slow or gone)")
            dropConnection(fd)
        }
    }
}
