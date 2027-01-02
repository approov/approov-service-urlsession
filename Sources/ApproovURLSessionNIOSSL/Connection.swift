// MIT License
//
// Copyright (c) 2026-present, Approov Ltd.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files
// (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge,
// publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so,
// subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
// MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR
// ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH
// THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Network
import NIOCore
import NIOHTTP1
import NIOHTTP2
import NIOSSL
import NIOTLS
import NIOTransportServices

/// One connection of a session. Everything here runs on the event loop.
final class Connection: @unchecked Sendable {
    private enum State { case opening, open, closed }
    /// The receive window of an HTTP/2 stream, in bytes.
    private static let streamWindow = 1 << 21

    /// A later connection has a higher number.
    let id: Int
    /// The longest time without progress while the connection opens.
    let timeout: TimeAmount
    private weak var pool: ConnectionPool?
    private let loop: EventLoop
    private var state = State.opening
    /// The request that the connection was opened for, until it is sent.
    var opener: RequestOperation?
    /// The result of the connection check, or nil before it.
    var isAccepted: Bool?
    /// The count of the changes before the connection check.
    var generation = 0
    var channel: Channel?
    /// A retired connection gets no new request, and closes after its open ones.
    private(set) var isRetired = false
    private(set) var isHTTP1 = false
    private var tlsVersion = ""
    // the HTTP/2 streams, or nil for HTTP/1.1, which has one reader for all its requests
    private var multiplexer: NIOHTTP2Handler.StreamMultiplexer?
    private var reader: ResponseReader?
    private var readers: [ResponseReader] = []
    // the requests that have a place here while they are processed
    private var reserved: [RequestOperation] = []
    // the requests that the server permits at the same time; with HTTP/2, one until its settings arrive
    private var limit = 1
    private var hasSettings = false
    private var isUsed = false
    // an HTTP/1.1 response is complete, but the bytes that came with it are not all read or the request is not all sent
    private var isSettling = false
    private var isReading = false
    private var openTimer: Scheduled<Void>?
    private var idleTimer: Scheduled<Void>?
    // the time when the last request ended, or nil while there is a request
    private var idleSince: UInt64?
    private var idleTimeout: TimeInterval

    init(id: Int, pool: ConnectionPool, timeout: TimeAmount) {
        self.id = id
        self.pool = pool
        self.timeout = timeout
        loop = pool.loop
        idleTimeout = pool.idleTimeout
        progress()
    }

    var isOpen: Bool { state == .open }
    var isClosed: Bool { state == .closed }
    var canSend: Bool { isOpen && !isRetired && !isSettling && readers.count + reserved.count < limit && channel?.isActive == true }
    /// Tells if the connection was idle for too long. A timer does not show this after the device sleeps.
    var isExpired: Bool {
        guard let idleSince, let pool else { return false }
        return Double(pool.clock() &- idleSince) >= idleTimeout * 1_000_000_000
    }

    // MARK: opening

    /// Starts the time without progress again, for the connection and the request that opens it.
    func progress() {
        guard state == .opening else { return }
        openTimer?.cancel()
        openTimer = loop.scheduleTask(in: timeout) { [weak self] in self?.close(TransportError.timedOut) }
        opener?.progress()
    }

    // the TLS handshake is complete
    fileprivate func open(_ channel: Channel, _ tls: NIOSSLClientHandler, alpn: String?, mode: HTTPMode) {
        do {
            // TCP without another TLS layer below this one
            if #available(iOS 17, macOS 14, *) {
                guard let nw = try channel.syncOptions?.getOption(NIOTSChannelOptions.connection),
                      nw.parameters.defaultProtocolStack.transportProtocol is NWProtocolTCP.Options,
                      nw.parameters.defaultProtocolStack.applicationProtocols.isEmpty,
                      nw.metadata(definition: NWProtocolTLS.definition) == nil
                else { throw TransportError.unexpectedConnection }
            }
            let selected = alpn ?? "http/1.1"
            guard isAccepted == true else { throw TransportError.refused }
            guard mode.protocols.contains(selected) else { throw TransportError.unsupportedTLS }
            switch tls.tlsVersion {
            case .tlsv12: tlsVersion = "1.2"
            case .tlsv13: tlsVersion = "1.3"
            default: throw TransportError.unsupportedTLS
            }
            isHTTP1 = selected != "h2"
            let pipeline = channel.pipeline.syncOperations
            if isHTTP1 {
                try pipeline.addHTTPClientHandlers()
                let reader = ResponseReader(self)
                try pipeline.addHandler(reader)
                self.reader = reader
            } else {
                try pipeline.addHandler(FrameSplitter())
                // the windows of URLSession
                var connection = NIOHTTP2Handler.ConnectionConfiguration(), streams = NIOHTTP2Handler.StreamConfiguration()
                connection.initialSettings.append(HTTP2Setting(parameter: .initialWindowSize, value: Self.streamWindow))
                connection.targetWindowSize = 10 << 20
                streams.targetWindowSize = Self.streamWindow
                // the handler can send the HTTP/2 preface when it is added
                multiplexer = try pipeline.configureHTTP2Pipeline(
                    mode: .client, connectionConfiguration: connection, streamConfiguration: streams,
                    inboundStreamInitializer: { stream in stream.close() })
                try pipeline.addHandler(FrameReader(self))
            }
            state = .open
            openTimer?.cancel()
            opener?.progress()
            pool?.opened(self)
        } catch { close(error) }
    }

    // MARK: requests

    /// Keeps a place for a request until it is sent or released. The idle time continues, because the server sees no request.
    func reserve(_ operation: RequestOperation) {
        reserved.append(operation)
        operation.connection = self
        operation.isOnUsedConnection = isUsed
    }

    func release(_ operation: RequestOperation) {
        reserved.removeAll { $0 === operation }
        operation.connection = nil
    }

    func send(_ operation: RequestOperation, _ message: Message) {
        operation.message = message
        idleSince = nil
        idleTimer?.cancel()
        operation.connection = self
        operation.lastConnection = id
        operation.isOnUsedConnection = isUsed
        isUsed = true
        if let reader {
            readers = [reader]
            reader.start(operation)
            channel.map { reader.write(to: $0) }
            return
        }
        let reader = ResponseReader(self)
        readers.append(reader)
        reader.start(operation)
        multiplexer?.createStreamChannel { stream in
            stream.eventLoop.makeCompletedFuture {
                let handlers = stream.pipeline.syncOperations
                try handlers.addHandler(HTTP2FramePayloadToHTTP1ClientCodec(httpProtocol: .https))
                try handlers.addHandler(reader)
            }
        }.whenComplete { result in
            switch result {
            // the request can have ended before its stream is open
            case .success(let stream): reader.operation === operation ? reader.write(to: stream) : stream.close(promise: nil)
            case .failure(let error): reader.fail(operation, error)
            }
        }
    }

    /// Ends the work for a request that is cancelled or has failed.
    func abandon(_ operation: RequestOperation) {
        if reserved.contains(where: { $0 === operation }) {
            // the server got nothing, so the connection stays
            release(operation)
            rest()
            pool?.serve()
            return
        }
        guard let reader = readers.first(where: { $0.operation === operation }) else { return }
        end(reader)
        if isHTTP1 {
            close()
        } else {
            // this resets the stream, but not while it gives data to the reader, because it can then send a frame after the reset
            let stream = reader.stream
            loop.execute { stream?.close(promise: nil) }
            rest()
            pool?.serve()
        }
    }

    /// Stops or continues the reads for a request: with HTTP/1.1 on the connection, and with HTTP/2 on the stream.
    func setReads(_ isOn: Bool, for operation: RequestOperation) {
        guard let reader = readers.first(where: { $0.operation === operation }) else { return }
        Self.setReads(isOn, on: isHTTP1 ? channel : reader.stream)
    }

    private static func setReads(_ isOn: Bool, on channel: Channel?) {
        // this fails only if the channel is closed
        try? channel?.syncOptions?.setOption(ChannelOptions.autoRead, value: isOn)
        // a stream of HTTP/2 does not read again by itself
        if isOn { channel?.read() }
    }

    // takes a reader from its request
    private func end(_ reader: ResponseReader) {
        readers.removeAll { $0 === reader }
        if isHTTP1, reader.operation?.isSuspended == true {
            // the next request uses the connection; not now, because this can be inside a read
            let channel = self.channel
            loop.execute { Self.setReads(true, on: channel) }
        }
        reader.operation?.connection = nil
        reader.operation = nil
    }

    // a request got the head of its response
    fileprivate func received(_ head: HTTPResponseHead, for operation: RequestOperation) {
        do {
            try operation.events?.head(ResponseHead(url: operation.message?.url, status: Int(head.status.code),
                                                    headers: head.headers.map { ($0.name, $0.value) },
                                                    tlsVersion: tlsVersion, httpVersion: isHTTP1 ? "http/1.1" : "h2"))
        } catch { operation.finish(.failure(error)) }
    }

    // a request got its complete response
    fileprivate func completed(_ reader: ResponseReader, _ operation: RequestOperation, _ head: HTTPResponseHead) {
        end(reader)
        operation.finish(.success(()))
        if isHTTP1 {
            idleTimeout = min(pool?.idleTimeout ?? 0, Self.keepAliveTime(head.headers) ?? .infinity)
            // the server does not need the rest of the body, and the next request cannot come after a part of one
            guard Self.canKeep(head), idleTimeout > 0, reader.isEndSent else { return close() }
            isSettling = true
            // the server can answer early, and then not read the rest of the request
            startIdleTimer()
        } else {
            if !reader.isWritten {
                // the server does not need the rest of the body; this has no effect if the stream is already closed
                let stream = reader.stream
                loop.execute { stream?.close(promise: nil) }
            }
            rest()
            pool?.serve()
        }
    }

    // makes an HTTP/1.1 connection ready for the next request
    fileprivate func settle() {
        guard isSettling, !isReading, !isClosed, reader?.isWritten == true else { return }
        isSettling = false
        rest()
        pool?.serve()
    }

    // the connection lost a request, and continues if it is one of HTTP/2
    fileprivate func failed(_ reader: ResponseReader, _ operation: RequestOperation, _ error: Error) {
        if isHTTP1 { return close(error) }
        end(reader)
        let isRefused = (error as? NIOHTTP2Errors.StreamClosed)?.errorCode == .refusedStream
        // the server wants no more requests here
        if isRefused { retire() }
        pool?.lost(operation, error, isUnprocessed: isRefused)
        rest()
        pool?.serve()
    }

    private static func canKeep(_ head: HTTPResponseHead) -> Bool {
        guard head.version.major == 1, head.version.minor >= 1, head.isKeepAlive else { return false }
        let coding = head.headers[canonicalForm: "transfer-encoding"].last?.lowercased()
        return coding == "chunked" || (coding == nil && head.headers.contains(name: "content-length"))
            || head.status == .noContent || head.status == .notModified
    }

    private static func keepAliveTime(_ headers: HTTPHeaders) -> TimeInterval? {
        for parameter in headers[canonicalForm: "keep-alive"] {
            let pair = parameter.split(separator: "=").map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2, pair[0].lowercased() == "timeout", let seconds = UInt32(pair[1]) { return TimeInterval(seconds) }
        }
        return nil
    }

    // MARK: HTTP/1.1 bytes

    fileprivate func read(_ buffer: ByteBuffer, _ forward: (ByteBuffer) -> Void) {
        guard isHTTP1, isOpen else { return forward(buffer) }
        guard let operation = reader?.operation else {
            // the server sends something without a request
            return close()
        }
        operation.isAnswered = true
        // the last byte goes alone, which shows if the response was complete before it
        isReading = true
        var last = buffer
        if let first = last.readSlice(length: max(buffer.readableBytes - 1, 0)), first.readableBytes > 0 {
            forward(first)
            guard !isClosed else { return }
            if isSettling { return close() }
        }
        if last.readableBytes > 0 { forward(last) }
        isReading = false
        settle()
    }

    // MARK: HTTP/2 frames

    fileprivate func read(_ frame: HTTP2Frame) {
        switch frame.payload {
        case .goAway(let last, _, _):
            retire()
            // the server did not process the later streams, and SwiftNIO closes them after this call
            for reader in readers {
                guard let operation = reader.operation,
                      let id = try? reader.stream?.syncOptions?.getOption(HTTP2StreamChannelOptions.streamID), id > last else { continue }
                end(reader)
                pool?.lost(operation, TransportError.connectionLost, isUnprocessed: true)
            }
            rest()
        case .settings(.settings(let settings)):
            if let value = settings.last(where: { $0.parameter == .maxConcurrentStreams })?.value {
                limit = value
            } else if !hasSettings {
                // the value that SwiftNIO uses
                limit = 100
            }
            hasSettings = true
            pool?.serve()
        default: break
        }
    }

    // MARK: the end

    /// Starts the idle time of a connection without requests, or closes it if it is retired.
    func rest() {
        // a new connection has no idle time before its first request
        guard isOpen, readers.isEmpty, isUsed || reserved.isEmpty, !isSettling, idleSince == nil, let pool else { return }
        // the pins can have changed since the connection opened
        if isRetired || generation != pool.check.generation() { return close() }
        idleSince = pool.clock()
        startIdleTimer()
    }

    private func startIdleTimer() {
        idleTimer?.cancel()
        idleTimer = loop.scheduleTask(in: .nanoseconds(Int64(idleTimeout * 1_000_000_000))) { [weak self] in
            guard let self, self.readers.isEmpty else { return }
            self.close()
        }
    }

    /// Gives the connection no new request. Its open ones complete.
    func retire() {
        guard !isRetired, !isClosed else { return }
        isRetired = true
        if isOpen, readers.isEmpty, !isSettling { close() }
    }

    func close(_ error: Error = TransportError.connectionLost) {
        guard !isClosed else { return }
        let wasOpening = state == .opening
        state = .closed
        isRetired = true
        openTimer?.cancel()
        idleTimer?.cancel()
        channel?.close(promise: nil)
        channel = nil
        multiplexer = nil
        if wasOpening {
            pool?.failedToOpen(self, error)
            return
        }
        let open = readers
        let operations = open.compactMap { $0.operation }
        open.forEach(end)
        // these requests look for another connection after their processing
        reserved.forEach(release)
        reader = nil
        for operation in operations { pool?.lost(operation, error, isUnprocessed: false) }
        pool?.closed(self)
    }
}

/// Starts HTTP on a connection after the TLS handshake, and sees each byte that the server sends.
final class ConnectionHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    private let connection: Connection
    private let tls: NIOSSLClientHandler
    private let mode: HTTPMode

    init(_ connection: Connection, _ tls: NIOSSLClientHandler, _ mode: HTTPMode) {
        self.connection = connection
        self.tls = tls
        self.mode = mode
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case let TLSUserEvent.handshakeCompleted(alpn) = event, !connection.isOpen, !connection.isClosed {
            connection.open(context.channel, tls, alpn: alpn, mode: mode)
        } else if event is NIOTSNetworkEvents.BetterPathAvailable {
            connection.retire()
        } else if let event = event as? NIOTSNetworkEvents.ViabilityUpdate, !event.isViable, context.channel.isActive {
            // the connection cannot send or receive, so its requests do not wait for their timeout
            connection.close()
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        connection.read(unwrapInboundIn(data)) { context.fireChannelRead(wrapInboundOut($0)) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        // a response without a length is complete now
        context.fireChannelInactive()
        connection.close()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        connection.close(error)
    }
}

// Gives the bytes of the server to the HTTP/2 handler, so that one buffer never contains bytes of two frames. The parser of
// the handler keeps the bytes after a frame in its buffer. If a stream still holds the frame, the parser copies that buffer
// and makes it larger for each frame.
private final class FrameSplitter: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    private static let headerSize = 9
    // the part of a header that is here
    private var header = ByteBuffer()
    // the bytes of the payload that are not here yet
    private var rest = 0

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        while buffer.readableBytes > 0 {
            if rest > 0 {
                guard let part = buffer.readSlice(length: min(rest, buffer.readableBytes)) else { return }
                rest -= part.readableBytes
                context.fireChannelRead(wrapInboundOut(part))
                continue
            }
            guard var part = buffer.readSlice(length: min(Self.headerSize - header.readableBytes, buffer.readableBytes)) else { return }
            header.writeBuffer(&part)
            // the first 3 bytes are the length of the payload
            guard header.readableBytes == Self.headerSize, let length = header.getBytes(at: header.readerIndex, length: 3) else { continue }
            let complete = header
            header = ByteBuffer()
            rest = length.reduce(0) { $0 << 8 | Int($1) }
            context.fireChannelRead(wrapInboundOut(complete))
        }
    }
}

// sees the HTTP/2 frames of the connection, and the errors that end it
private final class FrameReader: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame
    private let connection: Connection

    init(_ connection: Connection) { self.connection = connection }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) { connection.read(unwrapInboundIn(data)) }

    func errorCaught(context: ChannelHandlerContext, error: Error) { connection.close(error) }
}

// sends a request, and gives the parts of its response to the app
private final class ResponseReader: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    private let connection: Connection
    /// The request, or nil if it has ended.
    var operation: RequestOperation?
    /// The HTTP/2 stream of the request.
    private(set) var stream: Channel?
    /// The request that is sent last, which can end before it is written.
    private var sent: RequestOperation?
    /// The end of the request is given to the channel, which can still have to write it.
    private(set) var isEndSent = false
    private(set) var isWritten = false
    private var head: HTTPResponseHead?

    init(_ connection: Connection) { self.connection = connection }

    func start(_ operation: RequestOperation) {
        self.operation = operation
        sent = operation
        isEndSent = false
        isWritten = false
        head = nil
    }

    func write(to channel: Channel) {
        guard let operation, let message = operation.message else { return }
        if !connection.isHTTP1 { stream = channel }
        switch message.body {
        case .data(let data):
            channel.write(HTTPClientRequestPart.head(message.head), promise: nil)
            send(data, from: 0, for: operation, to: channel)
        case .stream(let length):
            // the pool got the stream before the processing
            guard let body = operation.useBody() else { return operation.finish(.failure(URLError(.requestBodyStreamExhausted))) }
            var head = message.head
            // SwiftNIO does not add this for each method
            if length == nil, connection.isHTTP1 { head.headers.add(name: "Transfer-Encoding", value: "chunked") }
            channel.writeAndFlush(HTTPClientRequestPart.head(head), promise: nil)
            send(body, sent: 0, of: length, for: operation, to: channel)
        }
    }

    // sends the rest of a body in memory
    private func send(_ data: Data, from start: Int, for operation: RequestOperation, to channel: Channel) {
        let part = data.dropFirst(start).prefix(BodyStream.partSize), total = start + part.count
        if !part.isEmpty {
            send(part, total: total, of: data.count, for: operation, to: channel) {
                if total < data.count { self.send(data, from: total, for: operation, to: channel) }
            }
        }
        // the end goes out with the last part
        if total == data.count { sendEnd(for: operation, to: channel) } else { channel.flush() }
    }

    // sends the rest of a stream, and reads each part when the one before it is written
    private func send(_ body: BodyStream, sent: Int, of length: Int?, for operation: RequestOperation, to channel: Channel) {
        body.read { result in
            channel.eventLoop.execute {
                guard self.operation === operation else { return }
                switch result {
                case .success(let part?):
                    let total = sent + part.count
                    // more bytes than the length would become the start of the next request
                    guard total <= length ?? .max else { return operation.finish(.failure(URLError(.requestBodyStreamExhausted))) }
                    self.send(part, total: total, of: length, for: operation, to: channel) {
                        self.send(body, sent: total, of: length, for: operation, to: channel)
                    }
                    channel.flush()
                case .success(nil):
                    // the app can close the stream of a cancelled task, and then the body is not complete
                    guard operation.events?.flow.isCancelled() == false else { return operation.finish(.failure(CancellationError())) }
                    guard sent == length ?? sent else { return operation.finish(.failure(URLError(.requestBodyStreamExhausted))) }
                    self.sendEnd(for: operation, to: channel)
                case .failure(let error):
                    // URLSession gives the error of the stream only with HTTP/1.1
                    operation.finish(.failure(self.connection.isHTTP1 ? BodyError(cause: error) : TransportError.connectionLost))
                }
            }
        }
    }

    // writes one part without a flush, and continues when it is written
    private func send(_ part: Data, total: Int, of length: Int?, for operation: RequestOperation, to channel: Channel,
                      then next: @escaping @Sendable () -> Void) {
        let written = channel.eventLoop.makePromise(of: Void.self)
        written.futureResult.whenComplete { result in
            switch result {
            case .success:
                guard self.operation === operation else { return }
                operation.sent(part.count, total: total, of: length)
                next()
            case .failure(let error): self.fail(operation, error)
            }
        }
        channel.write(HTTPClientRequestPart.body(.byteBuffer(ByteBuffer(bytes: part))), promise: written)
    }

    private func sendEnd(for operation: RequestOperation, to channel: Channel) {
        isEndSent = true
        channel.writeAndFlush(HTTPClientRequestPart.end(nil)).whenComplete { result in
            switch result {
            case .success:
                guard self.sent === operation else { return }
                self.sent = nil
                self.isWritten = true
                self.connection.settle()
            case .failure(let error): self.fail(operation, error)
            }
        }
    }

    /// Fails a request, if it is still the one of this reader.
    func fail(_ operation: RequestOperation?, _ error: Error) {
        guard let operation, self.operation === operation else { return }
        connection.failed(self, operation, error)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard let operation else { return }
        operation.isAnswered = true
        switch unwrapInboundIn(data) {
        case .head(let response):
            // the final response comes after each informational response
            if (100..<200).contains(response.status.code) { return }
            guard head == nil else { return operation.finish(.failure(TransportError.badResponse)) }
            head = response
            connection.received(response, for: operation)
        case .body(let chunk):
            // only the body is progress, as for any URLSession
            operation.progress()
            operation.events?.body(Data(chunk.readableBytesView))
        case .end:
            guard let head else { return operation.finish(.failure(TransportError.badResponse)) }
            connection.completed(self, operation, head)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        // the connection fails the requests of HTTP/1.1
        if !connection.isHTTP1 { fail(operation, TransportError.connectionLost) }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) { fail(operation, error) }
}
#endif
