//
//  HttpServer.swift
//  Swifter
//
//  Copyright (c) 2014-2016 Damian Kołakowski. All rights reserved.
//

import Foundation
import Dispatch
#if canImport(Darwin)
import Darwin
#elseif os(Linux)
import Glibc
#endif

public protocol HttpServerIODelegate: AnyObject {
    func socketConnectionReceived(_ socket: SecureSocket)
}

open class HttpServerIO: @unchecked Sendable {
    public weak var delegate: HttpServerIODelegate?
    public var name = "Swifter"
    public var globalHeaders = HttpResponseHeaders()
    public var requestBodyLimit: RequestBodyLimit = .unlimited
    public let metrics = ConnectionMetrics()
    public var secureSocketFactory: ((Socket) -> SecureSocket?) = { DefaultSecureSocket($0) }
    /// Per-server configuration: default max WebSocket frame size.
    public var maxWebSocketFrameSize: DataSize = WebSocketSession.defaultMaxFrameSize
    /// Per-server socket send/receive timeout (seconds).
    public var socketTimeoutSeconds: Int = 60
    /// Maximum number of request headers allowed per request. Protects against
    /// header-flood attacks. Default: 100.
    public var maxRequestHeaderCount: Int = 100
    let instantRequestHandler = HttpInstantResponseHandler()
    public var globalErrorHandler: HttpGlobalErrorHandler? {
        set {
            self.instantRequestHandler.errorHandler = newValue
        }
        get { return nil }
    }

    private var socket = Socket(socketFileDescriptor: -1)
    /// Guards `socket` and `wakeupPipe`. The accept loop replaces the listening
    /// socket when the OS invalidates it, so reads from other threads (`port`,
    /// `isIPv4()`, `stop()`) must be synchronized.
    private let listenerLock = NSLock()
    /// Serializes `start()`/`stop()` so transitions and the accept-loop handshake
    /// cannot corrupt each other. Recursive because `start()` calls `stop()`.
    private let lifecycleLock = NSRecursiveLock()
    private var wakeupPipe: WakeupPipe?
    /// Signals when the accept loop has fully exited, so `stop()` can close the
    /// listener without racing the loop.
    private var listenerLoopDone: DispatchSemaphore?
    private var sockets = Set<Socket>()
    private static let listenRecoveryAttempts = 30
    private static let listenerPollTimeoutMilliseconds: Int32 = 1_000

    public enum HttpServerIOState: Int32 {
        case starting
        case running
        case stopping
        case stopped
    }

    private var stateValue: Int32 = HttpServerIOState.stopped.rawValue

    public private(set) var state: HttpServerIOState {
        get {
            return HttpServerIOState(rawValue: self.stateValue)!
        }
        set(state) {
            #if !os(Linux)
            OSAtomicCompareAndSwapInt(self.state.rawValue, state.rawValue, &self.stateValue)
            #else
            self.stateValue = state.rawValue
            #endif
        }
    }

    public var operating: Bool { return self.state == .running }

    /// String representation of the IPv4 address to receive requests from.
    /// It's only used when the server is started with `forceIPv4` option set to true.
    /// Otherwise, `listenAddressIPv6` will be used.
    public var listenAddressIPv4: String?

    /// String representation of the IPv6 address to receive requests from.
    /// It's only used when the server is started with `forceIPv4` option set to false.
    /// Otherwise, `listenAddressIPv4` will be used.
    public var listenAddressIPv6: String?

    private let queue = DispatchQueue(label: "swifter.httpserverio.clientsockets")

    public var port: Int {
        get throws {
            self.listenerLock.lock()
            defer { self.listenerLock.unlock() }
            return Int(try self.socket.port)
        }
    }

    public func isIPv4() throws -> Bool {
        self.listenerLock.lock()
        defer { self.listenerLock.unlock() }
        return try self.socket.isIPv4()
    }

    public func close(socketID: UUID) {
        self.sockets.first { $0.id == socketID }?.close()
    }

    deinit {
        stop()
    }

    @available(macOS 10.15, iOS 13.0, *)
    public func start(_ port: in_port_t = 8080, forceIPv4: Bool = false, priority: DispatchQoS.QoSClass = DispatchQoS.QoSClass.background) throws {
        self.lifecycleLock.lock()
        defer { self.lifecycleLock.unlock() }
        guard !self.operating else { return }
        let queuePriority = QueuePriority(priority)
        self.stop()
        self.state = .starting
        let address = forceIPv4 ? self.listenAddressIPv4 : self.listenAddressIPv6
        let listener = try Socket.tcpSocketForListen(port, forceIPv4, SOMAXCONN, address)
        let wakeupPipe: WakeupPipe
        do {
            // A non-blocking listener plus `poll` lets the loop notice invalidation
            // (e.g. after the app resumes from suspension) and lets `stop()` wake it
            // deterministically instead of relying on `close(2)`.
            listener.setNonBlocking()
            wakeupPipe = try WakeupPipe()
        } catch {
            listener.close()
            self.state = .stopped
            throw error
        }
        self.listenerLock.lock()
        self.socket = listener
        self.wakeupPipe = wakeupPipe
        self.listenerLock.unlock()
        let loopDone = DispatchSemaphore(value: 0)
        self.listenerLoopDone = loopDone
        self.state = .running
        DispatchQueue.global(qos: queuePriority.value).async { [weak self] in
            if let strongSelf = self {
                strongSelf.runAcceptLoop(port: port, address: address, forceIPv4: forceIPv4, queuePriority: queuePriority)
            }
            loopDone.signal()
            if let strongSelf = self, strongSelf.operating {
                strongSelf.stop()
            }
        }
    }

    private func runAcceptLoop(port: in_port_t, address: String?, forceIPv4: Bool, queuePriority: QueuePriority) {
        while self.operating {
            switch self.waitForListenerActivity() {
            case .wakeup:
                // Either a stop request or an external invalidation asking us to
                // re-check the listener (e.g. after the app resumes from suspension).
                guard self.operating else { return }
                guard self.recheckAndRecoverListeningSocket(port: port, address: address, forceIPv4: forceIPv4) else { return }
            case .idle:
                guard self.operating else { return }
                guard self.recheckAndRecoverListeningSocket(port: port, address: address, forceIPv4: forceIPv4) else { return }
            case .invalid:
                guard self.recoverListeningSocket(port: port, address: address, forceIPv4: forceIPv4) else { return }
            case .connection:
                if !self.acceptPendingConnections(queuePriority: queuePriority) {
                    guard self.operating, self.recoverListeningSocket(port: port, address: address, forceIPv4: forceIPv4) else { return }
                }
            }
        }
    }

    private enum ListenerActivity {
        case connection
        case wakeup
        case invalid
        case idle
    }

    private func waitForListenerActivity() -> ListenerActivity {
        self.listenerLock.lock()
        let listenerDescriptor = self.socket.socketFileDescriptor
        let wakeDescriptor = self.wakeupPipe?.wakeDescriptor ?? -1
        self.listenerLock.unlock()

        var descriptors = [
            pollfd(fd: listenerDescriptor, events: Int16(POLLIN), revents: 0),
            pollfd(fd: wakeDescriptor, events: Int16(POLLIN), revents: 0)
        ]
        let ready = descriptors.withUnsafeMutableBufferPointer { buffer -> Int32 in
            poll(buffer.baseAddress!, nfds_t(buffer.count), Self.listenerPollTimeoutMilliseconds)
        }
        if ready <= 0 {
            return .idle
        }

        if Int16(descriptors[1].revents) != 0 {
            self.wakeupPipe?.drain()
            return .wakeup
        }

        let listenerEvents = Int16(descriptors[0].revents)
        if listenerEvents & Int16(POLLNVAL) != 0
            || listenerEvents & Int16(POLLERR) != 0
            || listenerEvents & Int16(POLLHUP) != 0 {
            return .invalid
        }
        if listenerEvents & Int16(POLLIN) != 0 {
            return .connection
        }
        return .idle
    }

    /// Accepts every client that is currently pending. Returns `false` when the
    /// listening socket has become unusable and needs to be recreated.
    private func acceptPendingConnections(queuePriority: QueuePriority) -> Bool {
        while self.operating {
            self.listenerLock.lock()
            let listener = self.socket
            self.listenerLock.unlock()

            let client: Socket
            do {
                client = try listener.acceptClientSocket()
            } catch let SocketError.acceptRetryable(code, _) {
                if code == EAGAIN || code == EWOULDBLOCK || code == EINTR {
                    // No client pending right now; go back to waiting.
                    return true
                }
                // Out of descriptors / buffers: back off instead of spinning.
                Thread.sleep(forTimeInterval: 0.05)
                return true
            } catch {
                return false
            }
            DispatchQueue.global(qos: queuePriority.value).async { [weak self] in
                guard let strongSelf = self else { return }
                guard strongSelf.operating else { return }
                strongSelf.queue.sync {
                    _ = strongSelf.sockets.insert(client)
                }
                strongSelf.metrics.notify(.connected(socketID: client.id))
                strongSelf.handleConnection(client)
                strongSelf.metrics.notify(.disconnected(socketID: client.id))
                strongSelf.queue.sync {
                    _ = strongSelf.sockets.remove(client)
                }
            }
        }
        return false
    }

    private func recheckAndRecoverListeningSocket(port: in_port_t, address: String?, forceIPv4: Bool) -> Bool {
        self.listenerLock.lock()
        let listener = self.socket
        self.listenerLock.unlock()
        if listener.isValidSocket() {
            return true
        }
        return self.recoverListeningSocket(port: port, address: address, forceIPv4: forceIPv4)
    }

    private func recoverListeningSocket(port: in_port_t, address: String?, forceIPv4: Bool) -> Bool {
        self.listenerLock.lock()
        let previous = self.socket
        self.socket = Socket(socketFileDescriptor: -1)
        self.listenerLock.unlock()

        if previous.isValidSocket() {
            previous.close()
        } else {
            // The OS may already have closed this descriptor and recycled the number;
            // never issue `close(2)` on it again.
            previous.invalidate()
        }

        for _ in 0..<Self.listenRecoveryAttempts {
            guard self.operating else { return false }
            guard let replacement = try? Socket.tcpSocketForListen(port, forceIPv4, SOMAXCONN, address) else {
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            replacement.setNonBlocking()
            self.listenerLock.lock()
            if self.operating {
                self.socket = replacement
                self.listenerLock.unlock()
                return true
            }
            self.listenerLock.unlock()
            replacement.invalidate()
            return false
        }
        return false
    }

    private func closeCurrentListeningSocket() {
        self.listenerLock.lock()
        let current = self.socket
        self.socket = Socket(socketFileDescriptor: -1)
        self.listenerLock.unlock()
        if current.isValidSocket() {
            current.close()
        } else {
            current.invalidate()
        }
    }

    /// Closes the active listening descriptor and asks the accept loop to recover,
    /// mirroring the way the OS invalidates a socket while the app is suspended.
    /// Exposed for tests via `@testable import`.
    func invalidateListeningSocketForTesting() {
        self.closeCurrentListeningSocket()
        self.wakeupPipe?.signal()
    }

    private final class QueuePriority: @unchecked Sendable {
        let value: DispatchQoS.QoSClass

        init(_ value: DispatchQoS.QoSClass) {
            self.value = value
        }
    }

    public func stop() {
        self.lifecycleLock.lock()
        defer { self.lifecycleLock.unlock() }
        guard self.operating else { return }
        self.state = .stopping
        // Wake the accept loop so it exits promptly instead of waiting for the poll timeout.
        self.wakeupPipe?.signal()
        self.queue.sync {
            // Shutdown connected peers because they can live in 'keep-alive' or 'websocket' loops.
            for socket in self.sockets {
                socket.close()
            }
            self.sockets.removeAll(keepingCapacity: true)
        }
        // Wait for the accept loop to finish before touching the listener, so it is
        // never closed from a thread that is concurrently calling `poll`/`accept` on it.
        self.listenerLoopDone?.wait()
        self.listenerLoopDone = nil
        self.closeCurrentListeningSocket()
        self.wakeupPipe?.closeDescriptors()
        self.wakeupPipe = nil
        self.state = .stopped
    }

    open func dispatch(_ request: HttpRequest, _ responseHeaders: HttpResponseHeaders) async -> ([String: String], HttpRequestHandler) {
        return ([:], { _, _ in HttpResponse.notFound() })
    }

    private func handleConnection(_ socket: Socket) {
        // Apply per-server socket timeouts before wrapping the socket.
        socket.setTimeouts(seconds: self.socketTimeoutSeconds)

        guard let tlsSocket = secureSocketFactory(socket) else {
            print("Closing connection. SecureSocket in nil")
            socket.close()
            return
        }

        let parser = HttpParser(bodyLimit: requestBodyLimit, maxHeadersCount: self.maxRequestHeaderCount)
        while self.operating {
            var request: HttpRequest
            do {
                request = try parser.readHttpRequest(tlsSocket)
            } catch HttpParserError.uriTooLong {
                self.sendErrorAndClose(tlsSocket, .uriTooLong())
                break
            } catch HttpParserError.headersTooLarge {
                self.sendErrorAndClose(tlsSocket, .requestHeaderFieldsTooLarge())
                break
            } catch HttpParserError.negativeContentLength {
                self.sendErrorAndClose(tlsSocket, .badRequest())
                break
            } catch HttpParserError.invalidChunkSize, HttpParserError.unsupportedTransferEncoding {
                self.sendErrorAndClose(tlsSocket, .badRequest())
                break
            } catch {
                // Any other parse error: close the connection silently.
                break
            }

            // Provide server config to handlers (so websocket() can pick up config)
            request.serverMaxWebSocketFrameSize = self.maxWebSocketFrameSize
            self.metrics.notify(.traffic(socketID: socket.id))
            let responseHeaders = HttpResponseHeaders()
            let response = self.executeHandler(request, responseHeaders)
            request.partialSummary.responseCode = response.statusCode
            var keepConnection = false
            do {
                if self.operating {
                    keepConnection = try self.respond(tlsSocket,
                                                      request: request,
                                                      response: response,
                                                      customHeaders: responseHeaders)
                }
            } catch {
                print("Failed to send response: \(error)")
                break
            }
            if let session = response.socketSession() {
                self.delegate?.socketConnectionReceived(tlsSocket)
                self.metrics.notify(.webSocketSessionStarted(socketID: socket.id))
                session(tlsSocket)
                break
            }
            if !keepConnection { break }
        }
        tlsSocket.close()
    }

    private func sendErrorAndClose(_ socket: SecureSocket, _ response: HttpResponse) {
        let fakeReq = HttpRequest(socketID: socket.id)
        fakeReq.connectionStrategy = .forceCloseOnFinish
        _ = try? self.respond(socket,
                              request: fakeReq,
                              response: response,
                              customHeaders: HttpResponseHeaders())
    }

    /// Bridges the synchronous, blocking connection loop into the async handler pipeline.
    ///
    /// The connection loop runs on a dedicated `DispatchQueue.global` worker which performs
    /// blocking socket I/O. User handlers, however, are `async`. We launch a detached Task on
    /// the cooperative pool, then block the dispatch worker on a semaphore until the async
    /// pipeline completes. This avoids polluting the cooperative pool with blocking I/O while
    /// still allowing handlers to suspend freely.
    private func executeHandler(_ request: HttpRequest,
                                _ headers: HttpResponseHeaders) -> HttpResponse {
        let semaphore = DispatchSemaphore(value: 0)
        let box = HandlerResponseBox()
        // `HttpRequest` and `HttpResponseHeaders` are reference types not declared `Sendable`,
        // but each request flows through exactly one handler chain at a time. The semaphore
        // establishes a happens-before relationship between the writes inside the detached
        // task and the read on the connection thread, so transferring them across the
        // boundary inside `UnsafeTransfer` is safe in practice.
        let transfer = UnsafeTransfer(request: request, headers: headers)
        Task.detached(priority: .userInitiated) { [self] in
            defer { semaphore.signal() }
            let request = transfer.request
            let headers = transfer.headers
            let (params, handler) = await self.dispatch(request, headers)
            request.pathParams = HttpRequestParams(params)
            let response = await self.instantRequestHandler.watch(request, headers, handler)
            box.store(response)
        }
        semaphore.wait()
        return box.load() ?? .internalServerError(.text("Unexpected handler execution failure"))
    }

    private struct UnsafeTransfer: @unchecked Sendable {
        let request: HttpRequest
        let headers: HttpResponseHeaders
    }

    private final class HandlerResponseBox: @unchecked Sendable {
        private let lock = NSLock()
        private var response: HttpResponse?

        func store(_ response: HttpResponse) {
            self.lock.lock()
            self.response = response
            self.lock.unlock()
        }

        func load() -> HttpResponse? {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.response
        }
    }

    private struct InnerWriteContext: HttpResponseBodyWriter {
        let socket: SecureSocket

        func write(_ file: String.File) throws {
            try self.socket.writeFile(file)
        }

        func write(_ data: [UInt8]) throws {
            try self.write(ArraySlice(data))
        }

        func write(_ data: ArraySlice<UInt8>) throws {
            try self.socket.writeUInt8(data)
        }

        func write(_ data: NSData) throws {
            try self.socket.writeData(data)
        }

        func write(_ data: Data) throws {
            try self.socket.writeData(data)
        }
    }

    private func respond(_ socket: SecureSocket,
                         request: HttpRequest,
                         response: HttpResponse,
                         customHeaders: HttpResponseHeaders) throws -> Bool {
        guard self.operating else { return false }

        // Some web-socket clients (like Jetfire) expects to have header section in a single packet.
        // We can't promise that but make sure we invoke "write" only once for response header section.

        var responseHeader = String()

        responseHeader.append("HTTP/1.1 \(response.statusCode) \(response.reasonPhrase)\r\n")

        let packet = response.packet()

        if case .fixedSize(let length) = packet.rawBody?.length {
            responseHeader.append("Content-Length: \(length)\r\n")
        }

        var keepAlive: Bool
        switch self.connectionHeader(request: request, packet: packet) {
        case .close:
            responseHeader.append("Connection: close\r\n")
            keepAlive = false
        case .keepAlive:
            responseHeader.append("Connection: keep-alive\r\n")
            keepAlive = true
        case .none:
            keepAlive = true
        }
        // combine auto-headers and overwitten by handler
        var sendHeaders = [String]()
        customHeaders.raw.forEach { header in
            responseHeader.append("\(header.name): \(header.value)\r\n")
            sendHeaders.append(header.name.lowercased())
        }
        response.responseHeaders.raw.forEach { header in
            if !sendHeaders.contains(header.name.lowercased()) {
                responseHeader.append("\(header.name): \(header.value)\r\n")
            }
        }
        self.globalHeaders.raw.forEach { header in
            if !sendHeaders.contains(header.name.lowercased()) {
                responseHeader.append("\(header.name): \(header.value)\r\n")
            }
        }
        if !sendHeaders.contains("Server".lowercased()) {
            responseHeader.append("Server: \(self.name)\r\n")
        }
        responseHeader.append("\r\n")

        socket.raw.transferCounter.startCounting()
        defer {
            request.partialSummary.responseSize = socket.raw.transferCounter.transfer
        }
        try socket.writeUTF8(responseHeader)

        if let writeClosure = packet.rawBody?.write {
            let context = InnerWriteContext(socket: socket)
            try writeClosure(context)
        }
        return keepAlive ?? true
    }

    enum ConnectionHeader {
        case close
        case keepAlive
        case none
    }

    private func connectionHeader(request: HttpRequest, packet: HttpResponsePacket) -> ConnectionHeader {
        switch request.connectionStrategy {
        case .forceKeepAlive:
            return .keepAlive
        case .forceCloseOnFinish:
            return .close
        case .auto:
            guard request.clientSupportsKeepAlive else {
                return .close
            }
            switch packet.connection {
            case .keepAlive:
                return .keepAlive
            case .closeConection:
                return .close
            }
        case .webSockets:
            return .none
        }
    }
}
