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
import ApproovURLSessionPackage
import Network
import NIOCore
import NIOHTTP1
import NIOSSL
import NIOTransportServices

enum TransportError: Error, Equatable {
    case unsupportedRequest, unexpectedConnection, refused
    case unsupportedTLS, connectionLost, badResponse, responseTooLarge, timedOut
}

/// The error of the processing of a request, which the app gets.
struct ProcessingError: Error {
    let cause: Error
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
    let url: URL?
    let status: Int
    let headers: [(String, String)]
    let body: Data
    let tlsVersion: String
    let httpVersion: String
}

/// The networks that a request does not permit.
struct NetworkLimits: OptionSet, Sendable {
    let rawValue: Int
    static let cellular = NetworkLimits(rawValue: 1), expensive = NetworkLimits(rawValue: 2), constrained = NetworkLimits(rawValue: 4)
    /// Each set of limits, in the order of the raw values.
    static let all = (0..<8).map { NetworkLimits(rawValue: $0) }
}

extension NetworkLimits {
    init(_ request: URLRequest) {
        self = []
        if !request.allowsCellularAccess { insert(.cellular) }
        if !request.allowsExpensiveNetworkAccess { insert(.expensive) }
        if !request.allowsConstrainedNetworkAccess { insert(.constrained) }
    }

    @Sendable func apply(to parameters: NWParameters) {
        if contains(.cellular) { parameters.prohibitedInterfaceTypes = [.cellular] }
        parameters.prohibitExpensivePaths = contains(.expensive)
        parameters.prohibitConstrainedPaths = contains(.constrained)
    }
}

/// Sends the requests of one session to one host.
final class Transport: Sendable {
    let host: String
    let port: Int
    let loop: EventLoop
    /// The connections for each set of limits, by its raw value. A request uses only those of its own limits.
    let pools: [ConnectionPool]

    init(host: String, port: Int = 443, responseLimit: Int = 1_048_576, mode: HTTPMode = .http1,
         idleTimeout: TimeInterval = 30, clock: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC) },
         check: IndependentCheck) throws {
        let dns = host.lowercased()
        let labels = dns.split(separator: ".", omittingEmptySubsequences: false)
        guard dns.utf8.count <= 253, dns.utf8.contains(where: { (97...122).contains($0) }),
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                    && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }),
              (1...65535).contains(port), responseLimit > 0 else { throw TransportError.unsupportedRequest }
        self.host = dns
        self.port = port
        var config = TLSConfiguration.makeClientConfiguration()
        // SwiftNIO SSL asks the callback of the handler about the certificates only with this value
        config.certificateVerification = .fullVerification
        config.minimumTLSVersion = .tlsv12
        config.applicationProtocols = mode.protocols
        config.shutdownTimeout = .seconds(1)
        // the sessions of TLS are not resumed, because a resumed one does not ask for the check
        let context = try NIOSSLContext(configuration: config)
        let loop = NIOTSEventLoopGroup.singleton.next()
        self.loop = loop
        pools = NetworkLimits.all.map { limits in
            ConnectionPool(loop: loop, check: check, mode: mode, idleTimeout: idleTimeout, clock: clock) { connection in
                NIOTSConnectionBootstrap(group: loop)
                    .tcpOptions(NWProtocolTCP.Options())
                    .configureNWParameters(limits.apply)
                    .channelOption(NIOTSChannelOptions.waitForActivity, value: false)
                    .connectTimeout(connection.timeout)
                    .channelInitializer { channel in
                        loop.makeCompletedFuture {
                            guard !connection.isClosed else { throw CancellationError() }
                            connection.channel = channel
                            let pipeline = channel.pipeline.syncOperations
                            let tls = try NIOSSLClientHandler(context: context, serverHostname: dns,
                                                              customVerificationCallback: Self.verification(check, for: connection))
                            try pipeline.addHandler(tls)
                            try pipeline.addHandler(ConnectionHandler(connection, tls, mode, responseLimit))
                        }
                    }
                    .connect(host: dns, port: port).whenFailure { connection.close($0) }
            }
        }
    }

    deinit { end() }

    /// Closes the connections. The transport sends no more requests.
    func end() {
        let pools = self.pools
        loop.execute { pools.forEach { $0.end() } }
    }

    // a time that is not positive or not finite is no limit
    private static func amount(_ time: TimeInterval) -> TimeAmount {
        let longest: TimeInterval = 315_360_000
        return .milliseconds(Int64((time > 0 ? min(time, longest) : longest) * 1000))
    }

    /// Sends a request, and gets the complete response. The closure processes the request of the app on another thread when
    /// the request has its place on a connection. The timeout of the request is the time without progress, and the limit is
    /// the time for the complete request.
    func send(_ request: URLRequest, limit: TimeInterval = 604_800, process: @escaping IndependentProcessing = { $0 }) async throws -> TransportResponse {
        try Task.checkCancellation()
        // the limits of the session, before the request waits
        let written = try makeMessage(request)
        let pool = pools[NetworkLimits(request).rawValue]
        let operation = RequestOperation(method: written.head.method, loop: loop, timeout: Transport.amount(request.timeoutInterval)) {
            let processed: URLRequest
            do { processed = try process(request) } catch { throw ProcessingError(cause: error) }
            return try self.makeMessage(processed)
        }
        return try await withTaskCancellationHandler {
            loop.execute {
                guard !operation.finished else { return }
                operation.start(limit: Transport.amount(limit))
                pool.submit(operation)
            }
            return try await operation.result.futureResult.get()
        } onCancel: {
            loop.execute { operation.finish(.failure(CancellationError())) }
        }
    }

    /// The channels that are not closed, for tests.
    func channelsForTesting() async throws -> [Channel] {
        return try await loop.submit { self.pools.flatMap { $0.connections }.compactMap { $0.channel } }.get()
    }

    // This replaces each check of SwiftNIO SSL, also the one of the host name.
    private static func verification(_ check: IndependentCheck, for connection: Connection) -> NIOSSLCustomVerificationCallback {
        return { chain, promise in
            // the check can block, so it does not run on the event loop
            DispatchQueue.global(qos: .userInitiated).async {
                // before the check, so that a change during the check makes the connection old
                let generation = check.generation()
                // a certificate that cannot be read has no data, which the check refuses
                let isAccepted = check.accepts(chain.map { Data((try? $0.toDERBytes()) ?? []) })
                promise.futureResult.eventLoop.execute {
                    connection.generation = generation
                    connection.isAccepted = isAccepted
                    connection.progress()
                    promise.succeed(isAccepted ? .certificateVerified : .failed)
                }
            }
        }
    }

    // a token of HTTP, such as a method or the name of a header
    private static func isToken(_ text: String) -> Bool {
        return !text.isEmpty && text.utf8.allSatisfy { (33...126).contains($0) && !"()<>@,;:\\\"/[]?={}".utf8.contains($0) }
    }

    func makeMessage(_ request: URLRequest) throws -> Message {
        guard let url = request.url, let c = URLComponents(url: url, resolvingAgainstBaseURL: true),
              c.scheme?.lowercased() == "https", c.host?.lowercased() == host,
              (c.port ?? 443) == port, c.user == nil, c.password == nil,
              request.httpBodyStream == nil, let method = request.httpMethod, Self.isToken(method),
              // SwiftNIO removes the length of a TRACE request, but not its body
              !["CONNECT", "TRACE"].contains(method)
        else { throw TransportError.unsupportedRequest }
        let path = c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath
        let target = path + (c.percentEncodedQuery.map { "?" + $0 } ?? "")
        let body = request.httpBody ?? Data()
        let hasLength = !["GET", "HEAD"].contains(method)
        guard target.hasPrefix("/"), body.count <= 1_048_576, hasLength || body.isEmpty else { throw TransportError.unsupportedRequest }
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: port == 443 && c.port == nil ? host : "\(host):\(port)")
        let reserved = ["host", "connection", "transfer-encoding", "upgrade", "expect",
                        "proxy-authorization", "proxy-connection", "te", "trailer", "keep-alive"]
        for (name, value) in request.allHTTPHeaderFields ?? [:] {
            guard !reserved.contains(name.lowercased()), Self.isToken(name),
                  value.utf8.allSatisfy({ (32...126).contains($0) })
            else { throw TransportError.unsupportedRequest }
            if name.lowercased() == "content-length" {
                guard hasLength, value == String(body.count) else { throw TransportError.unsupportedRequest }
                continue
            }
            headers.add(name: name, value: value)
        }
        // after the message signing, which does not cover them
        for (name, value) in DefaultHeaders.current where !headers.contains(name: name) { headers.add(name: name, value: value) }
        if hasLength { headers.add(name: "Content-Length", value: String(body.count)) }
        let head = HTTPRequestHead(version: .http1_1, method: HTTPMethod(rawValue: method), uri: target, headers: headers)
        return Message(url: url, head: head, body: body)
    }
}

struct Message: Sendable {
    let url: URL
    let head: HTTPRequestHead
    let body: Data
}

/// One request, from the call of the app to its result. Everything here runs on the event loop.
final class RequestOperation: @unchecked Sendable {
    let method: HTTPMethod
    /// Makes the message from the request of the app. It can block.
    let process: @Sendable () throws -> Message
    /// The message that is sent, or nil before the processing.
    var message: Message?
    let result: EventLoopPromise<TransportResponse>
    /// The longest time without progress. The wait for a connection is not progress, as for any URLSession.
    let timeout: TimeAmount
    private var progressTimer: Scheduled<Void>?
    private var deadline = NIODeadline.now()
    private var limitTimer: Scheduled<Void>?
    private(set) var finished = false

    weak var pool: ConnectionPool?
    /// The connection that opens for this request.
    var opening: Connection?
    /// The connection that the request is sent on, or has a place on.
    var connection: Connection?
    /// The connection had another request before.
    var isOnUsedConnection = false
    /// A byte of the response has arrived.
    var isAnswered = false
    var isSentAgain = false
    /// The number of the connection that the request was sent on last.
    var lastConnection = 0
    /// The number of the first connection that the request can use.
    var oldestConnection = 0

    /// How many new connections the request lost during its processing.
    var lostPlaces = 0
    /// The processing is complete at least once, so the package has the pins of a token fetch.
    var isProcessed = false

    init(method: HTTPMethod, loop: EventLoop, timeout: TimeAmount, process: @escaping @Sendable () throws -> Message) {
        self.method = method
        self.process = process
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
    func progress() { startTimer(timeout) }

    private func startTimer(_ time: TimeAmount) {
        progressTimer?.cancel()
        deadline = .now() + time
        progressTimer = finished ? nil : timer(time)
    }

    /// Runs the processing on another thread, whose time is not time without progress. Then calls back on the event loop,
    /// if the request has not finished.
    func run(_ completion: @escaping (Result<Message, Error>) -> Void) {
        progressTimer?.cancel()
        let left = deadline - .now()
        let completion = NIOLoopBound(completion, eventLoop: result.futureResult.eventLoop)
        // the processing can block, so it does not run on the event loop
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let message = Result { try process() }
            result.futureResult.eventLoop.execute {
                guard !self.finished else { return }
                self.startTimer(left)
                completion.value(message)
            }
        }
    }

    func finish(_ outcome: Result<TransportResponse, Error>) {
        result.futureResult.eventLoop.preconditionInEventLoop()
        guard !finished else { return }
        finished = true
        progressTimer?.cancel()
        limitTimer?.cancel()
        result.completeWith(outcome)
        pool?.remove(self)
        connection?.abandon(self)
    }
}
#endif
