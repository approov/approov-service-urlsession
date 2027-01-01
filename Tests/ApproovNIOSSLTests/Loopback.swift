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

/// What the test server answers.
struct Answer {
    var status = 200
    /// Sends a 103 response first.
    var isEarly = false
    var headers: [(String, String)] = []
    var parts = ["ok"]
    /// The time before each part of the body.
    var pause: TimeInterval = 0
    /// If this is false, the server waits after the last part, and the body is not complete.
    var isComplete = true
    /// The server closes the connection after the last part.
    var closes = false
    /// The server closes the connection when it has the request.
    var isMissing = false
    /// Sent in place of an HTTP/1.1 response.
    var raw: String?

    var length: Int { parts.reduce(isComplete ? 0 : 10) { $0 + $1.utf8.count } }
}

/// What the test server got. It counts the decrypted bytes before any HTTP parsing.
final class Capture: @unchecked Sendable {
    let accepted = XCTestExpectation(description: "TCP accepted")
    let closed = XCTestExpectation(description: "peer closed")
    let secondClosed = XCTestExpectation(description: "second peer closed")
    private let lock = NSLock()
    private var bytes = Data()
    private var count = 0
    private var closes = 0
    private var decoded = [HTTPRequestHead]()
    private var body = Data()
    var heads: [HTTPRequestHead] { lock.withLock { decoded } }
    var decodedBody: Data { lock.withLock { body } }
    func record(_ head: HTTPRequestHead) { lock.withLock { decoded.append(head) } }
    func record(_ part: ByteBuffer) { lock.withLock { body.append(contentsOf: part.readableBytesView) } }

    var received: Data { lock.withLock { bytes } }
    var connections: Int { lock.withLock { count } }
    func connected() {
        if lock.withLock({ count += 1; return count == 1 }) { accepted.fulfill() }
    }
    func append(_ buffer: ByteBuffer) {
        lock.withLock { bytes.append(contentsOf: buffer.readableBytesView) }
    }
    func disconnected() {
        let n = lock.withLock { closes += 1; return closes }
        if n == 1 { closed.fulfill() }
        if n == 2 { secondClosed.fulfill() }
    }
}

// sends the parts of a body, with a pause before each
private func send(_ answer: Answer, on loop: EventLoop, part: @escaping (String) -> Void, end: @escaping () -> Void) {
    var parts = answer.parts[...]
    func next() {
        guard let first = parts.popFirst() else { return end() }
        loop.scheduleTask(in: .milliseconds(Int64(answer.pause * 1000))) { part(first); next() }
    }
    next()
}

private final class Recorder: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    let capture: Capture
    // nil for HTTP/2
    let answer: Answer?
    var replied = false

    init(_ capture: Capture, _ answer: Answer?) {
        self.capture = capture
        self.answer = answer
    }
    func channelActive(context: ChannelHandlerContext) {
        capture.connected()
        context.fireChannelActive()
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        capture.append(unwrapInboundIn(data))
        guard let answer else {
            context.fireChannelRead(data)
            return
        }
        let text = String(decoding: capture.received, as: UTF8.self)
        guard !replied, text.contains("\r\n\r\n"),
              !text.hasPrefix("POST ") || text.hasSuffix("sample-body") else { return }
        replied = true
        if answer.isMissing { return context.close(promise: nil) }
        if let raw = answer.raw {
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: raw)), promise: nil)
            return context.close(promise: nil)
        }
        var head = answer.isEarly ? "HTTP/1.1 103 Early Hints\r\nLink: </a>; rel=preload\r\n\r\n" : ""
        head += "HTTP/1.1 \(answer.status) Status\r\nContent-Length: \(answer.length)\r\n"
        for (name, value) in answer.headers { head += "\(name): \(value)\r\n" }
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: head + "\r\n")), promise: nil)
        send(answer, on: context.eventLoop, part: {
            context.writeAndFlush(self.wrapOutboundOut(ByteBuffer(string: $0)), promise: nil)
        }, end: { if answer.closes { context.close(promise: nil) } })
    }
    func channelInactive(context: ChannelHandlerContext) {
        capture.disconnected()
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// Records the decoded requests of HTTP/2.
private final class StreamRecorder: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    let capture: Capture
    let answer: Answer
    init(_ capture: Capture, _ answer: Answer) { self.capture = capture; self.answer = answer }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head): capture.record(head)
        case .body(let part): capture.record(part)
        case .end:
            if answer.isMissing { return (context.channel.parent ?? context.channel).close(promise: nil) }
            if answer.isEarly {
                let early = HTTPResponseHead(version: .http2, status: .custom(code: 103, reasonPhrase: ""), headers: ["link": "</a>; rel=preload"])
                context.writeAndFlush(wrapOutboundOut(.head(early)), promise: nil)
            }
            var headers = HTTPHeaders([("content-length", String(answer.length))])
            for (name, value) in answer.headers { headers.add(name: name, value: value) }
            let head = HTTPResponseHead(version: .http2, status: .init(statusCode: answer.status), headers: headers)
            context.writeAndFlush(wrapOutboundOut(.head(head)), promise: nil)
            send(answer, on: context.eventLoop, part: {
                context.writeAndFlush(self.wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: $0)))), promise: nil)
            }, end: { [answer] in
                if answer.isComplete { context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil) }
                if answer.closes { (context.channel.parent ?? context.channel).close(promise: nil) }
            })
        }
    }
}

struct Loopback {
    let server: Channel
    let capture: Capture
    var port: Int { server.localAddress!.port! }

    static func start(version: TLSVersion = .tlsv13, chain: [String] = [Fixture.good, Fixture.intermediate],
                      answer: Answer = Answer(),
                      stall: Bool = false, http2: Bool = false, advertise: Bool = true) async throws -> Loopback {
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
                channel.eventLoop.makeCompletedFuture {
                    let pipeline = channel.pipeline.syncOperations
                    // A stalled endpoint accepts TCP but never answers the TLS ClientHello.
                    if !stall { try pipeline.addHandler(NIOSSLServerHandler(context: ctx)) }
                    try pipeline.addHandler(Recorder(capture, http2 ? nil : answer))
                    if http2 {
                        _ = try pipeline.configureHTTP2Pipeline(
                            mode: .server, connectionConfiguration: .init(), streamConfiguration: .init()
                        ) { stream in
                            stream.eventLoop.makeCompletedFuture {
                                let handlers = stream.pipeline.syncOperations
                                try handlers.addHandler(HTTP2FramePayloadToHTTP1ServerCodec())
                                try handlers.addHandler(StreamRecorder(capture, answer))
                            }
                        }
                    }
                }
            }.bind(host: "127.0.0.1", port: 0).get()
        return Loopback(server: server, capture: capture)
    }

    /// The transport with the connection check of the package.
    func transport(limit: Int = 1024, mode: HTTPMode = .http1) throws -> Transport {
        return try Transport(host: "localhost", port: port, responseLimit: limit, mode: mode) { [port] chain in
            ApproovConnectionCheck.accepts(chain: chain, host: "localhost", port: port)
        }
    }

    func request(post: Bool = false) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://localhost:\(port)/v1/a%2Fb?x=1&x=%2B")!)
        request.setValue("synthetic-value", forHTTPHeaderField: "Approov-Token")
        if post {
            request.httpMethod = "POST"
            request.httpBody = Data("sample-body".utf8)
        }
        return request
    }
}
#endif
