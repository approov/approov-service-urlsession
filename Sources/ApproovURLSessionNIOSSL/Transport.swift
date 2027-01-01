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
import NIOSSL
import NIOTransportServices

enum TransportError: Error, Equatable {
    case unsupportedRequest, unexpectedConnection, refused
    case unsupportedTLS, connectionLost, badResponse, responseTooLarge, timedOut
}

/// The HTTP versions that a session from makeNIOSSLSession offers to the server.
public enum HTTPMode: Sendable {
    case http1, http2, negotiate
    var protocols: [String] {
        switch self {
        case .http1: return ["http/1.1"]
        case .http2: return ["h2"]
        case .negotiate: return ["h2", "http/1.1"]
        }
    }
}

struct TransportResponse: Sendable {
    let status: Int
    let headers: [(String, String)]
    let body: Data
    let tlsVersion: String
    let httpVersion: String
}

/// Sends requests to one host. Each request has its own connection, and is sent once.
struct Transport: Sendable {
    let host: String
    let port: Int
    let accepts: @Sendable ([Data]) -> Bool
    let context: NIOSSLContext
    let responseLimit: Int
    let mode: HTTPMode

    init(host: String, port: Int = 443, responseLimit: Int = 1_048_576, mode: HTTPMode = .http1,
         accepts: @escaping @Sendable ([Data]) -> Bool) throws {
        let dns = host.lowercased()
        let labels = dns.split(separator: ".", omittingEmptySubsequences: false)
        guard dns.utf8.count <= 253, dns.utf8.contains(where: { (97...122).contains($0) }),
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                    && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }),
              (1...65535).contains(port), responseLimit > 0 else { throw TransportError.unsupportedRequest }
        self.mode = mode
        self.host = dns
        self.port = port
        self.responseLimit = responseLimit
        self.accepts = accepts
        var config = TLSConfiguration.makeClientConfiguration()
        // SwiftNIO SSL asks the callback of the handler about the certificates only with this value
        config.certificateVerification = .fullVerification
        config.minimumTLSVersion = .tlsv12
        config.applicationProtocols = mode.protocols
        config.shutdownTimeout = .seconds(1)
        context = try NIOSSLContext(configuration: config)
    }

    // a time that is not positive or not finite is no limit
    private static func amount(_ time: TimeInterval) -> TimeAmount {
        let longest: TimeInterval = 315_360_000
        return .milliseconds(Int64((time > 0 ? min(time, longest) : longest) * 1000))
    }

    /// Sends a finished request, and gets the complete response. The timeout of the request is the time without
    /// progress, and the limit is the time for the complete request.
    func send(_ request: URLRequest, limit: TimeInterval = 604_800) async throws -> TransportResponse {
        try Task.checkCancellation()
        let message = try makeMessage(request)
        let loop = NIOTSEventLoopGroup.singleton.next()
        let operation = RequestOperation(loop: loop, timeout: Transport.amount(request.timeoutInterval))
        return try await withTaskCancellationHandler {
            loop.execute {
                guard !operation.finished else { return }
                operation.start(limit: Transport.amount(limit))
                NIOTSConnectionBootstrap(group: loop)
                    .tcpOptions(NWProtocolTCP.Options())
                    .channelOption(NIOTSChannelOptions.waitForActivity, value: false)
                    .connectTimeout(operation.timeout)
                    .channelInitializer { channel in
                        loop.makeCompletedFuture {
                            guard !operation.finished else { throw CancellationError() }
                            operation.channel = channel
                            let pipeline = channel.pipeline.syncOperations
                            let tls = try NIOSSLClientHandler(context: context, serverHostname: host,
                                                              customVerificationCallback: verification(for: operation))
                            try pipeline.addHandler(tls)
                            try pipeline.addHandler(Exchange(operation, tls, message, responseLimit, mode))
                        }
                    }
                    .connect(host: host, port: port).whenFailure { operation.finish(.failure($0)) }
            }
            return try await operation.result.futureResult.get()
        } onCancel: {
            loop.execute { operation.finish(.failure(CancellationError())) }
        }
    }

    // This replaces each check of SwiftNIO SSL, also the one of the host name.
    private func verification(for operation: RequestOperation) -> NIOSSLCustomVerificationCallback {
        return { chain, promise in
            // the check can block, so it does not run on the event loop
            DispatchQueue.global(qos: .userInitiated).async {
                // a certificate that cannot be read has no data, which the check refuses
                let isAccepted = self.accepts(chain.map { Data((try? $0.toDERBytes()) ?? []) })
                promise.futureResult.eventLoop.execute {
                    operation.isAccepted = isAccepted
                    operation.progress()
                    promise.succeed(isAccepted ? .certificateVerified : .failed)
                }
            }
        }
    }

    func makeMessage(_ request: URLRequest) throws -> Message {
        guard let url = request.url, let c = URLComponents(url: url, resolvingAgainstBaseURL: true),
              c.scheme?.lowercased() == "https", c.host?.lowercased() == host,
              (c.port ?? 443) == port, c.user == nil, c.password == nil,
              request.httpBodyStream == nil, let method = request.httpMethod,
              ["GET", "POST"].contains(method), method == "POST" || request.httpBody == nil
        else { throw TransportError.unsupportedRequest }
        let path = c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath
        let target = path + (c.percentEncodedQuery.map { "?" + $0 } ?? "")
        let body = request.httpBody ?? Data()
        guard target.hasPrefix("/"), body.count <= 1_048_576 else { throw TransportError.unsupportedRequest }
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: port == 443 && c.port == nil ? host : "\(host):\(port)")
        headers.add(name: "Connection", value: "close")
        let reserved = ["host", "connection", "transfer-encoding", "upgrade", "expect",
                        "proxy-authorization", "proxy-connection", "te", "trailer", "keep-alive"]
        for (name, value) in request.allHTTPHeaderFields ?? [:] {
            guard !reserved.contains(name.lowercased()), !name.isEmpty,
                  name.utf8.allSatisfy({ (33...126).contains($0) && !"()<>@,;:\\\"/[]?={}".utf8.contains($0) }),
                  value.utf8.allSatisfy({ (32...126).contains($0) })
            else { throw TransportError.unsupportedRequest }
            if name.lowercased() == "content-length" {
                guard method == "POST", value == String(body.count) else { throw TransportError.unsupportedRequest }
                continue
            }
            headers.add(name: name, value: value)
        }
        // after the message signing, which does not cover them
        for (name, value) in DefaultHeaders.current where !headers.contains(name: name) { headers.add(name: name, value: value) }
        if method == "POST" { headers.add(name: "Content-Length", value: String(body.count)) }
        let head = HTTPRequestHead(version: .http1_1, method: method == "GET" ? .GET : .POST,
                                   uri: target, headers: headers)
        return Message(head: head, body: body)
    }
}

struct Message: Sendable {
    let head: HTTPRequestHead
    let body: Data
}

/// One request. Its state changes only on its event loop.
final class RequestOperation: @unchecked Sendable {
    let result: EventLoopPromise<TransportResponse>
    /// The longest time without progress.
    let timeout: TimeAmount
    private var progressTimer: Scheduled<Void>?
    private var limitTimer: Scheduled<Void>?
    var channel: Channel?
    private(set) var finished = false
    /// The result of the connection check, or nil before it.
    var isAccepted: Bool?
    /// The request goes out from now on, so a failure is not one of TLS.
    var isSent = false

    init(loop: EventLoop, timeout: TimeAmount) {
        result = loop.makePromise(of: TransportResponse.self)
        self.timeout = timeout
    }

    private func timer(_ time: TimeAmount) -> Scheduled<Void> {
        return result.futureResult.eventLoop.scheduleTask(in: time) { self.finish(.failure(TransportError.timedOut)) }
    }

    func start(limit: TimeAmount) {
        limitTimer = timer(limit)
        progress()
    }

    /// Starts the time without progress again.
    func progress() {
        progressTimer?.cancel()
        progressTimer = finished ? nil : timer(timeout)
    }

    // the error for the app does not depend on the layer that failed
    private func reported(_ error: Error) -> Error {
        if isAccepted == false { return TransportError.refused }
        guard isSent, !(error is TransportError), !(error is CancellationError) else { return error }
        if let error = error as? HTTPParserError, error != .invalidEOFState { return TransportError.badResponse }
        return TransportError.connectionLost
    }

    func finish(_ outcome: Result<TransportResponse, Error>) {
        result.futureResult.eventLoop.preconditionInEventLoop()
        guard !finished else { return }
        finished = true
        progressTimer?.cancel()
        limitTimer?.cancel()
        channel?.close(promise: nil)
        channel = nil
        result.completeWith(outcome.mapError(reported))
    }
}
#endif
