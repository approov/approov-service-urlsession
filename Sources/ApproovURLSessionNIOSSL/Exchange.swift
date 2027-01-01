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

/// Adds the HTTP handlers, and sends the request, only after the connection is accepted.
final class Exchange: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let operation: RequestOperation
    private let tls: NIOSSLClientHandler
    private let message: Message
    private let limit: Int
    private let mode: HTTPMode
    private var authenticated = false

    init(_ operation: RequestOperation, _ tls: NIOSSLClientHandler, _ message: Message, _ limit: Int, _ mode: HTTPMode) {
        self.mode = mode
        self.operation = operation
        self.tls = tls
        self.message = message
        self.limit = limit
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard !operation.finished, !authenticated,
              case let TLSUserEvent.handshakeCompleted(alpn) = event else { return }
        do {
            // TCP without another TLS layer below this one
            if #available(iOS 17, macOS 14, *) {
                guard let nw = try context.channel.syncOptions?.getOption(NIOTSChannelOptions.connection),
                      nw.parameters.defaultProtocolStack.transportProtocol is NWProtocolTCP.Options,
                      nw.parameters.defaultProtocolStack.applicationProtocols.isEmpty,
                      nw.metadata(definition: NWProtocolTLS.definition) == nil
                else { throw TransportError.unexpectedConnection }
            }
            let selected = alpn ?? "http/1.1"
            guard operation.isAccepted == true else { throw TransportError.refused }
            guard mode.protocols.contains(selected) else { throw TransportError.unsupportedTLS }
            let version: String
            switch tls.tlsVersion {
            case .tlsv12: version = "1.2"
            case .tlsv13: version = "1.3"
            default: throw TransportError.unsupportedTLS
            }
            authenticated = true
            operation.progress()
            let channel = context.channel
            let pipeline = channel.pipeline.syncOperations
            let request = ValidatedRequest(operation: operation, message: message, limit: limit,
                                           tlsVersion: version, httpVersion: selected)
            if selected == "h2" {
                // the handler can send the HTTP/2 preface when it is added
                let mux = try pipeline.configureHTTP2Pipeline(
                    mode: .client, connectionConfiguration: .init(), streamConfiguration: .init(),
                    inboundStreamInitializer: { stream in stream.close() })
                mux.createStreamChannel { stream in
                    stream.eventLoop.makeCompletedFuture {
                        guard !request.operation.finished else { throw CancellationError() }
                        let handlers = stream.pipeline.syncOperations
                        try handlers.addHandler(HTTP2FramePayloadToHTTP1ClientCodec(httpProtocol: .https))
                        try handlers.addHandler(ResponseReader(request))
                    }
                }.whenComplete { result in
                    switch result {
                    case .success(let stream): request.write(to: stream)
                    case .failure(let error): request.operation.finish(.failure(error))
                    }
                }
            } else {
                try pipeline.addHTTPClientHandlers()
                try pipeline.addHandler(ResponseReader(request))
                request.write(to: channel)
            }
        } catch { operation.finish(.failure(error)) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        context.fireChannelInactive()
        operation.finish(.failure(TransportError.connectionLost))
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        operation.finish(.failure(error))
    }
}

private struct ValidatedRequest: Sendable {
    let operation: RequestOperation
    let message: Message
    let limit: Int
    let tlsVersion: String
    let httpVersion: String

    func write(to channel: Channel) {
        guard !operation.finished else { return }
        operation.isSent = true
        channel.write(HTTPClientRequestPart.head(message.head), promise: nil)
        // in parts, so that a slow upload shows progress
        var body = ByteBuffer(bytes: message.body)
        while body.readableBytes > 0, let part = body.readSlice(length: min(1 << 16, body.readableBytes)) {
            let written = channel.eventLoop.makePromise(of: Void.self)
            written.futureResult.whenSuccess { operation.progress() }
            channel.write(HTTPClientRequestPart.body(.byteBuffer(part)), promise: written)
        }
        channel.writeAndFlush(HTTPClientRequestPart.end(nil)).whenFailure { operation.finish(.failure($0)) }
    }
}

private final class ResponseReader: ChannelInboundHandler {
    typealias InboundIn = HTTPClientResponsePart
    private let request: ValidatedRequest
    private var operation: RequestOperation { request.operation }
    private var head: HTTPResponseHead?
    private var bytes = Data()

    init(_ request: ValidatedRequest) { self.request = request }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !operation.finished else { return }
        operation.progress()
        switch unwrapInboundIn(data) {
        case .head(let response):
            // the final response comes after each informational response
            if (100..<200).contains(response.status.code) { return }
            guard head == nil else {
                operation.finish(.failure(TransportError.badResponse))
                return
            }
            head = response
        case .body(let chunk):
            guard chunk.readableBytes <= request.limit - bytes.count else {
                operation.finish(.failure(TransportError.responseTooLarge))
                return
            }
            bytes.append(contentsOf: chunk.readableBytesView)
        case .end:
            guard let head else {
                operation.finish(.failure(TransportError.badResponse))
                return
            }
            operation.finish(.success(TransportResponse(status: Int(head.status.code),
                headers: head.headers.map { ($0.name, $0.value) }, body: bytes, tlsVersion: request.tlsVersion,
                httpVersion: request.httpVersion)))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        operation.finish(.failure(TransportError.connectionLost))
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        operation.finish(.failure(error))
    }
}
#endif
