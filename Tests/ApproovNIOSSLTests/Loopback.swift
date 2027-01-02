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
import NIOCore
import NIOHTTP1
import NIOHTTP2
import NIOPosix
import NIOSSL
import XCTest
@testable import ApproovURLSessionNIOSSL
@testable import ApproovURLSessionPackage

/// A complete response of the transport.
struct TransportResponse: Sendable {
    let head: ResponseHead
    let body: Data
    var url: URL? { head.url }
    var status: Int { head.status }
    var headers: [(String, String)] { head.headers }
    var tlsVersion: String { head.tlsVersion }
    var httpVersion: String { head.httpVersion }
}

// collects the parts of a response
private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var head: ResponseHead?
    private var body = Data()
    var response: TransportResponse? { lock.withLock { head.map { TransportResponse(head: $0, body: body) } } }
    func set(_ head: ResponseHead) { lock.withLock { self.head = head } }
    func append(_ data: Data) { lock.withLock { body.append(data) } }
}

extension Transport {
    /// Sends a request, and gets the complete response.
    func send(_ request: URLRequest, limit: TimeInterval = 604_800, process: @escaping IndependentProcessing = { $0 }) async throws -> TransportResponse {
        let collected = Collected()
        let events = RequestEvents(head: { collected.set($0) }, body: { collected.append($0) },
                                   needsBody: { _ in }, sent: { _, _, _ in }, flow: IndependentFlow())
        try await send(request, limit: limit, events: events, process: process)
        return try XCTUnwrap(collected.response)
    }
}

/// What the test server answers.
struct Answer {
    var status = 200
    /// Sends a 103 response first.
    var isEarly = false
    var headers: [(String, String)] = []
    var parts = ["ok"]
    /// Sent in place of the parts.
    var bytes: [UInt8]?
    /// Sends a body of this size in place of the parts, each part of it when the one before is written.
    var size: Int?
    /// The time before each part of the body.
    var pause: TimeInterval = 0
    /// If this is false, the server waits after the last part, and the body is not complete.
    var isComplete = true
    /// The server closes the connection after the last part.
    var closes = false
    /// The server closes the connection when it has the request, after the pause.
    var isMissing = false
    /// Sent in place of an HTTP/1.1 response.
    var raw: String?
    /// The version of an HTTP/1 response.
    var version = "1.1"
    /// Sends the body of an HTTP/1.1 response in chunks, without a length.
    var isChunked = false
    /// Bytes that the server sends after an HTTP/1.1 response, in the same write.
    var extra = ""
    /// Resets the HTTP/2 stream in place of an answer.
    var reset: HTTP2ErrorCode?
    /// Sends no answer, and leaves the connection open.
    var isSilent = false
    /// Sends a GOAWAY frame with this last stream before the answer.
    var goAway: HTTP2StreamID?

    /// Sends the length of the body, also in the answer to HEAD, which has no body.
    var hasLength = true

    var length: Int { size ?? bytes?.count ?? parts.reduce(isComplete ? 0 : 10) { $0 + $1.utf8.count } }
    var hasBody: Bool { status != 204 && status != 304 }
}

/// A complete request that the test server got.
struct ServerRequest {
    /// The connection, counted from 0.
    let connection: Int
    /// The request on that connection, counted from 0.
    let number: Int
    let head: HTTPRequestHead
    let body: String
    let time = Date()
}

/// What the test server got. It counts the decrypted bytes before any HTTP parsing.
final class Capture: @unchecked Sendable {
    let accepted = XCTestExpectation(description: "TCP accepted")
    let closed = XCTestExpectation(description: "peer closed")
    let secondClosed = XCTestExpectation(description: "second peer closed")
    private let lock = NSLock()
    private var bytes = Data()
    private var channels = [Channel]()
    private var closes = Set<Int>()
    private var all = [ServerRequest]()
    private var mixed = false
    private var sent = 0
    private var settings = [HTTP2Setting]()
    private var increments = 0

    var requests: [ServerRequest] { lock.withLock { all } }
    var heads: [HTTPRequestHead] { requests.map { $0.head } }
    var decodedBody: Data { Data(requests.map { $0.body }.joined().utf8) }
    var received: Data { lock.withLock { bytes } }
    var connections: Int { lock.withLock { channels.count } }
    /// The connections that are closed.
    var closedConnections: Set<Int> { lock.withLock { closes } }
    /// Tells if an HTTP/1.1 request came before the answer to the one before it.
    var isPipelined: Bool {
        get { lock.withLock { mixed } }
        set { lock.withLock { mixed = newValue } }
    }
    /// The written bytes of the bodies that have a size.
    var sentCount: Int { lock.withLock { sent } }
    func addSent(_ count: Int) { lock.withLock { sent += count } }
    /// The HTTP/2 settings that the clients announced.
    var clientSettings: [HTTP2Setting] { lock.withLock { settings } }
    /// The bytes that the clients added to the windows of their HTTP/2 connections.
    var connectionWindow: Int { lock.withLock { increments } }
    func addFrame(_ frame: HTTP2Frame) {
        lock.withLock {
            switch frame.payload {
            case .settings(.settings(let new)): settings += new
            case .windowUpdate(let increment) where frame.streamID == .rootStream: increments += increment
            default: break
            }
        }
    }
    func channel(_ connection: Int) -> Channel { lock.withLock { channels[connection] } }

    func record(_ channel: Channel, _ head: HTTPRequestHead, _ body: String) -> ServerRequest {
        lock.withLock {
            let connection = channels.firstIndex { $0 === channel } ?? -1
            let request = ServerRequest(connection: connection, number: all.filter { $0.connection == connection }.count, head: head, body: body)
            all.append(request)
            return request
        }
    }
    func connected(_ channel: Channel) {
        if lock.withLock({ channels.append(channel); return channels.count == 1 }) { accepted.fulfill() }
    }
    func append(_ buffer: ByteBuffer) {
        lock.withLock { bytes.append(contentsOf: buffer.readableBytesView) }
    }
    func disconnected(_ channel: Channel) {
        let n = lock.withLock { () -> Int in
            if let index = channels.firstIndex(where: { $0 === channel }) { closes.insert(index) }
            return closes.count
        }
        if n == 1 { closed.fulfill() }
        if n == 2 { secondClosed.fulfill() }
    }
}

typealias Respond = @Sendable (ServerRequest) -> Answer
/// Tells if the server answers a request when it has the head, and not when the request is complete.
typealias AnswersHead = @Sendable (HTTPRequestHead) -> Bool

// sends the parts of a body, with a pause before each
private func send(_ answer: Answer, isHead: Bool, on loop: EventLoop, part: @escaping (String) -> Void, end: @escaping () -> Void) {
    if answer.bytes != nil || answer.size != nil { return end() }
    var parts = answer.hasBody && !isHead ? answer.parts[...] : []
    func next() {
        guard let first = parts.popFirst() else { return end() }
        guard answer.pause > 0 else { part(first); return next() }
        loop.scheduleTask(in: .milliseconds(Int64(answer.pause * 1000))) { part(first); next() }
    }
    next()
}

// sends a body of a size, and waits for each part
private func send(size: Int, _ capture: Capture, on loop: EventLoop, write: @escaping (ByteBuffer, EventLoopPromise<Void>) -> Void,
                  end: @escaping () -> Void = {}) {
    guard size > 0 else { return end() }
    let part = ByteBuffer(repeating: 97, count: min(size, 1 << 16)), written = loop.makePromise(of: Void.self)
    written.futureResult.whenSuccess {
        capture.addSent(part.readableBytes)
        loop.execute { send(size: size - part.readableBytes, capture, on: loop, write: write, end: end) }
    }
    write(part, written)
}

private func close(_ channel: Channel, after pause: TimeInterval) {
    channel.eventLoop.scheduleTask(in: .milliseconds(Int64(pause * 1000))) { channel.close(promise: nil) }
}

private final class Recorder: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    let capture: Capture
    // nil for HTTP/2
    let respond: Respond?
    let answersHead: AnswersHead
    // the bytes that are not parsed
    private var bytes = Data()
    // the request whose body is not complete
    private var head: HTTPRequestHead?
    private var body = Data()
    // the rest of a body with a length, or nil for a body in chunks
    private var rest: Int?
    private var isAnswered = false
    private var isAnswering = false

    init(_ capture: Capture, _ respond: Respond?, _ answersHead: @escaping AnswersHead) {
        self.capture = capture
        self.respond = respond
        self.answersHead = answersHead
    }
    func channelActive(context: ChannelHandlerContext) {
        capture.connected(context.channel)
        context.fireChannelActive()
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        capture.append(buffer)
        guard respond != nil else {
            context.fireChannelRead(data)
            return
        }
        if isAnswering, head == nil { capture.isPipelined = true }
        bytes.append(contentsOf: buffer.readableBytesView)
        answerNext(context)
    }
    private func answerNext(_ context: ChannelHandlerContext) {
        guard let respond else { return }
        while true {
            if head == nil {
                guard !isAnswering, let next = takeHead() else { return }
                head = next
                body = Data()
                let isChunked = next.headers.first(name: "transfer-encoding") == "chunked"
                rest = isChunked ? nil : next.headers.first(name: "content-length").flatMap { Int($0) } ?? 0
                isAnswered = answersHead(next)
                if isAnswered { answer(respond(capture.record(context.channel, next, "")), next, context) }
            }
            guard takeBody(), let complete = head else { return }
            head = nil
            if !isAnswered { answer(respond(capture.record(context.channel, complete, String(decoding: body, as: UTF8.self))), complete, context) }
        }
    }
    private func answer(_ answer: Answer, _ head: HTTPRequestHead, _ context: ChannelHandlerContext) {
        isAnswering = true
        write(answer, isHead: head.method == .HEAD, context)
    }
    // takes the bytes before a separator, and removes the separator
    private func take(until separator: String) -> String? {
        guard let end = bytes.range(of: Data(separator.utf8)) else { return nil }
        let text = String(decoding: bytes[..<end.lowerBound], as: UTF8.self)
        bytes = Data(bytes[end.upperBound...])
        return text
    }
    private func takeHead() -> HTTPRequestHead? {
        guard var lines = take(until: "\r\n\r\n")?.components(separatedBy: "\r\n") else { return nil }
        let first = lines.removeFirst().components(separatedBy: " ")
        guard first.count == 3 else { return nil }
        let headers = HTTPHeaders(lines.compactMap { line in
            line.firstIndex(of: ":").map { (String(line[..<$0]), line[line.index(after: $0)...].trimmingCharacters(in: .whitespaces)) }
        })
        return HTTPRequestHead(version: .http1_1, method: HTTPMethod(rawValue: first[0]), uri: first[1], headers: headers)
    }
    // tells if the body is complete
    private func takeBody() -> Bool {
        if let count = rest {
            let part = bytes.prefix(count)
            body.append(part)
            bytes = Data(bytes.dropFirst(part.count))
            rest = count - part.count
            return rest == 0
        }
        while let end = bytes.range(of: Data("\r\n".utf8)) {
            let size = Int(String(decoding: bytes[..<end.lowerBound], as: UTF8.self), radix: 16) ?? 0
            let content = bytes[end.upperBound...]
            guard content.count >= size + 2 else { return false }
            body.append(content.prefix(size))
            bytes = Data(content.dropFirst(size + 2))
            if size == 0 { return true }
        }
        return false
    }
    private func write(_ answer: Answer, isHead: Bool, _ context: ChannelHandlerContext) {
        if answer.isMissing { return close(context.channel, after: answer.pause) }
        if answer.isSilent { return }
        func write(_ text: String) { context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: text)), promise: nil) }
        if let raw = answer.raw {
            write(raw)
            return context.close(promise: nil)
        }
        var out = answer.isEarly ? "HTTP/1.1 103 Early Hints\r\nLink: </a>; rel=preload\r\n\r\n" : ""
        out += "HTTP/\(answer.version) \(answer.status) Status\r\n"
        if answer.isChunked { out += "Transfer-Encoding: chunked\r\n" } else if answer.hasBody, answer.hasLength { out += "Content-Length: \(answer.length)\r\n" }
        for (name, value) in answer.headers { out += "\(name): \(value)\r\n" }
        out += "\r\n"
        // without a pause, the complete response is in one write
        send(answer, isHead: isHead, on: context.eventLoop, part: { part in
            out += answer.isChunked ? String(part.utf8.count, radix: 16) + "\r\n\(part)\r\n" : part
            if answer.pause > 0 { write(out); out = "" }
        }, end: {
            if answer.isComplete { self.isAnswering = false }
            write(out + (answer.isChunked && !isHead ? "0\r\n\r\n" : "") + answer.extra)
            if let bytes = answer.bytes, !isHead { context.writeAndFlush(self.wrapOutboundOut(ByteBuffer(bytes: bytes)), promise: nil) }
            if let size = answer.size, !isHead {
                send(size: size, self.capture, on: context.eventLoop, write: { context.writeAndFlush(self.wrapOutboundOut($0), promise: $1) })
            }
            if answer.closes { return context.close(promise: nil) }
            self.answerNext(context)
        })
        if answer.pause > 0, !out.isEmpty { write(out); out = "" }
    }
    func channelInactive(context: ChannelHandlerContext) {
        capture.disconnected(context.channel)
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// Records the HTTP/2 frames of a connection.
private final class FrameRecorder: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame
    private let capture: Capture
    init(_ capture: Capture) { self.capture = capture }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        capture.addFrame(unwrapInboundIn(data))
        context.fireChannelRead(data)
    }
}

/// Records the decoded requests of HTTP/2.
private final class StreamRecorder: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    let capture: Capture
    let respond: Respond
    let answersHead: AnswersHead
    private var head: HTTPRequestHead?
    private var body = ""
    init(_ capture: Capture, _ respond: @escaping Respond, _ answersHead: @escaping AnswersHead) {
        self.capture = capture
        self.respond = respond
        self.answersHead = answersHead
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            guard answersHead(head), let parent = context.channel.parent else { return self.head = head }
            answer(respond(capture.record(parent, head, "")), isHead: head.method == .HEAD, context, parent)
        case .body(let part): body += String(buffer: part)
        case .end:
            guard let head, let parent = context.channel.parent else { return }
            answer(respond(capture.record(parent, head, body)), isHead: head.method == .HEAD, context, parent)
        }
    }
    private func answer(_ answer: Answer, isHead: Bool, _ context: ChannelHandlerContext, _ parent: Channel) {
        if answer.isMissing { return close(parent, after: answer.pause) }
        if let last = answer.goAway {
            parent.writeAndFlush(HTTP2Frame(streamID: .rootStream, payload: .goAway(lastStreamID: last, errorCode: .noError, opaqueData: nil)), promise: nil)
        }
        if answer.isSilent { return }
        if let reset = answer.reset {
            // before the codec, which has no reset
            let codec = try? context.pipeline.syncOperations.context(handlerType: HTTP2FramePayloadToHTTP1ServerCodec.self)
            codec?.writeAndFlush(NIOAny(HTTP2Frame.FramePayload.rstStream(reset)), promise: nil)
            return
        }
        if answer.isEarly {
            let early = HTTPResponseHead(version: .http2, status: .custom(code: 103, reasonPhrase: ""), headers: ["link": "</a>; rel=preload"])
            context.writeAndFlush(wrapOutboundOut(.head(early)), promise: nil)
        }
        var headers = HTTPHeaders(answer.hasBody && answer.hasLength ? [("content-length", String(answer.length))] : [])
        for (name, value) in answer.headers { headers.add(name: name, value: value) }
        let head = HTTPResponseHead(version: .http2, status: .init(statusCode: answer.status), headers: headers)
        context.writeAndFlush(wrapOutboundOut(.head(head)), promise: nil)
        if let size = answer.size, !isHead {
            return send(size: size, capture, on: context.eventLoop, write: {
                context.writeAndFlush(self.wrapOutboundOut(.body(.byteBuffer($0))), promise: $1)
            }, end: { context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil) })
        }
        send(answer, isHead: isHead, on: context.eventLoop, part: {
            context.writeAndFlush(self.wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: $0)))), promise: nil)
        }, end: {
            if let bytes = answer.bytes, !isHead { context.writeAndFlush(self.wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: bytes)))), promise: nil) }
            if answer.isComplete { context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil) }
            // the frames go out after this event
            if answer.closes { parent.eventLoop.scheduleTask(in: .milliseconds(20)) { parent.close(promise: nil) } }
        })
    }
}

struct Loopback {
    let server: Channel
    let capture: Capture
    var port: Int { server.localAddress!.port! }

    static func start(version: TLSVersion = .tlsv13, chain: [String] = [Fixture.good, Fixture.intermediate],
                      answer: Answer = Answer(), respond: Respond? = nil, answersHead: @escaping AnswersHead = { _ in false },
                      stall: Bool = false, http2: Bool = false, advertise: Bool = true, streamLimit: Int = 100,
                      handshakeDelay: TimeInterval = 0, address: String = "127.0.0.1") async throws -> Loopback {
        let respond = respond ?? { _ in answer }
        let certificates = try chain.map { NIOSSLCertificateSource.certificate(try NIOSSLCertificate(bytes: Array($0.utf8), format: .pem)) }
        let key = try NIOSSLPrivateKey(bytes: Array(Fixture.key.utf8), format: .pem)
        var config = TLSConfiguration.makeServerConfiguration(certificateChain: certificates,
                                                               privateKey: .privateKey(key))
        config.minimumTLSVersion = version
        config.maximumTLSVersion = version
        config.applicationProtocols = advertise ? [http2 ? "h2" : "http/1.1"] : []
        config.shutdownTimeout = .seconds(1)
        let ctx = try NIOSSLContext(configuration: config)
        let capture = Capture()
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.scheduleTask(in: .milliseconds(Int64(handshakeDelay * 1000))) {
                    let pipeline = channel.pipeline.syncOperations
                    // A stalled endpoint accepts TCP but never answers the TLS ClientHello.
                    if !stall { try pipeline.addHandler(NIOSSLServerHandler(context: ctx)) }
                    try pipeline.addHandler(Recorder(capture, http2 ? nil : respond, answersHead))
                    if http2 {
                        var connection = NIOHTTP2Handler.ConnectionConfiguration()
                        connection.initialSettings = [HTTP2Setting(parameter: .maxConcurrentStreams, value: streamLimit)]
                        _ = try pipeline.configureHTTP2Pipeline(
                            mode: .server, connectionConfiguration: connection, streamConfiguration: .init()
                        ) { stream in
                            stream.eventLoop.makeCompletedFuture {
                                let handlers = stream.pipeline.syncOperations
                                try handlers.addHandler(HTTP2FramePayloadToHTTP1ServerCodec())
                                try handlers.addHandler(StreamRecorder(capture, respond, answersHead))
                            }
                        }
                        try pipeline.addHandler(FrameRecorder(capture))
                    }
                }.futureResult
            }.bind(host: address, port: 0).get()
        return Loopback(server: server, capture: capture)
    }

    /// The transport with the connection check of the package. The action runs before each check.
    func transport(mode: HTTPMode = .http1, idleTimeout: TimeInterval = 30,
                   clock: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC) },
                   beforeCheck: @escaping @Sendable () -> Void = {}) throws -> Transport {
        let check = IndependentCheck(accepts: { chain, host, port in
            beforeCheck()
            return ApproovConnectionCheck.accepts(chain: chain, host: host, port: port)
        }, generation: { ApproovPins.connectionGeneration })
        return try Transport(mode: mode, idleTimeout: idleTimeout, clock: clock, check: check)
    }

    func request(post: Bool = false, host: String = "localhost", path: String = "/v1/a%2Fb?x=1&x=%2B") -> URLRequest {
        var request = URLRequest(url: URL(string: "https://\(host):\(port)\(path)")!)
        request.setValue("synthetic-value", forHTTPHeaderField: "Approov-Token")
        if post {
            request.httpMethod = "POST"
            request.httpBody = Data("sample-body".utf8)
        }
        return request
    }
}
#endif
