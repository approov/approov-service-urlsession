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
    case unsupportedTLS, connectionLost, badResponse, timedOut
}

/// The error of the processing of a request, which the app gets.
struct ProcessingError: Error {
    let cause: Error
}

/// The error of a body stream, which the app gets.
struct BodyError: Error {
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

struct ResponseHead: Sendable {
    let url: URL?
    let status: Int
    let headers: [(String, String)]
    let tlsVersion: String
    let httpVersion: String
}

/// What happens to one request. The calls come on the event loop, and not after the request has ended.
struct RequestEvents: Sendable {
    /// Gets the head of the response. If it throws, the request fails with that error.
    let head: @Sendable (ResponseHead) throws -> Void
    /// Gets each part of the body of the response.
    let body: @Sendable (Data) -> Void
    /// Gets a body stream that is not open, each time the body is sent.
    let needsBody: @Sendable (@escaping (InputStream) -> Void) -> Void
    /// Gets the sizes of a part of the body that was sent, of the parts so far, and of the body, or -1.
    let sent: @Sendable (Int64, Int64, Int64) -> Void
    let flow: IndependentFlow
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

/// The host and port of a server.
struct Server: Hashable, Sendable {
    /// The host in lowercase. An IPv6 address has no brackets.
    let host: String
    let port: Int

    /// Gets the server of a URL. It throws the error that URLSession gives for a URL without a valid one.
    init(_ url: URLComponents) throws {
        let written: String?
        if #available(iOS 16, *) { written = url.encodedHost } else { written = url.percentEncodedHost }
        // URLComponents gives no port if the number is too large
        guard let host = written?.lowercased(), !host.isEmpty, url.port != nil || url.rangeOfPort == nil,
              (1...65535).contains(url.port ?? 443) else { throw URLError(.cannotConnectToHost) }
        port = url.port ?? 443
        if host.hasPrefix("[") {
            let address = String(host.dropFirst().dropLast()).removingPercentEncoding ?? ""
            guard IPv6Address(address) != nil else { throw URLError(.cannotFindHost) }
            self.host = address
            return
        }
        // Network reads some other characters as the name of an interface
        let labels = Self.withoutLastDot(host).split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 254, labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count)
                && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
        }) else { throw URLError(.cannotFindHost) }
        self.host = host
    }

    private static func withoutLastDot(_ host: String) -> String { return host.hasSuffix(".") ? String(host.dropLast()) : host }

    /// The server name for the TLS handshake, or nil for an IP address.
    var nameForTLS: String? {
        let name = Self.withoutLastDot(host)
        return IPv4Address(name) == nil && IPv6Address(name) == nil ? name : nil
    }

    /// The host as it is in a URL.
    var hostInURL: String { return host.contains(":") ? "[" + host.replacingOccurrences(of: "%", with: "%25") + "]" : host }
}

/// The connections to each server. Everything here runs on the event loop.
final class ServerPools: @unchecked Sendable {
    private let loop: EventLoop
    private let make: @Sendable (Server, NetworkLimits) -> ConnectionPool
    // the pools of a server are in the order of the raw values of their limits
    private var servers: [Server: [ConnectionPool]] = [:]
    private var isEnded = false

    init(loop: EventLoop, make: @escaping @Sendable (Server, NetworkLimits) -> ConnectionPool) {
        self.loop = loop
        self.make = make
    }

    /// Each pool that exists.
    var all: [ConnectionPool] {
        loop.preconditionInEventLoop()
        return servers.values.flatMap { $0 }
    }

    /// Gets the pool for a request, or nil after the end.
    func pool(for server: Server, _ limits: NetworkLimits) -> ConnectionPool? {
        loop.preconditionInEventLoop()
        guard !isEnded else { return nil }
        let pools = servers[server] ?? NetworkLimits.all.map { make(server, $0) }
        servers[server] = pools
        return pools[limits.rawValue]
    }

    func end() {
        isEnded = true
        all.forEach { $0.end() }
    }
}

/// Sends the requests of one session.
final class Transport: Sendable {
    let loop: EventLoop
    /// The connections. A request uses only those of its own server and its own limits.
    private let servers: ServerPools

    init(mode: HTTPMode = .http1, idleTimeout: TimeInterval = 30,
         clock: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC) }, check: IndependentCheck) throws {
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
        servers = ServerPools(loop: loop) { server, limits in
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
                            let tls = try NIOSSLClientHandler(context: context, serverHostname: server.nameForTLS,
                                                              customVerificationCallback: Self.verification(check, server, for: connection))
                            try pipeline.addHandler(tls)
                            try pipeline.addHandler(ConnectionHandler(connection, tls, mode))
                        }
                    }
                    .connect(host: server.host, port: server.port).whenFailure { connection.close($0) }
            }
        }
    }

    deinit { end() }

    /// Closes the connections. The transport sends no more requests.
    func end() {
        let servers = self.servers
        loop.execute { servers.end() }
    }

    // a time that is not positive or not finite is no limit
    private static func amount(_ time: TimeInterval) -> TimeAmount {
        let longest: TimeInterval = 315_360_000
        return .milliseconds(Int64((time > 0 ? min(time, longest) : longest) * 1000))
    }

    /// Sends a request, and returns when the response is complete. The closure processes the request of the app on another
    /// thread when the request has its place on a connection. The timeout of the request is the time without progress, and
    /// the limit is the time for the complete request.
    func send(_ request: URLRequest, limit: TimeInterval, events: RequestEvents, process: @escaping IndependentProcessing) async throws {
        try Task.checkCancellation()
        // the limits of the session, before the request waits
        let written = try makeMessage(request)
        let server = written.server, limits = NetworkLimits(request)
        let operation = RequestOperation(method: written.head.method, hasStream: request.httpBodyStream != nil, loop: loop,
                                         timeout: Transport.amount(request.timeoutInterval), events: events) {
            let processed: URLRequest
            do { processed = try process(request) } catch { throw ProcessingError(cause: error) }
            let message = try self.makeMessage(processed)
            // the connection is for the server of the request of the app
            guard message.server == server else { throw TransportError.unsupportedRequest }
            return message
        }
        try await withTaskCancellationHandler {
            loop.execute {
                guard !operation.finished else { return }
                guard let pool = self.servers.pool(for: server, limits) else { return operation.finish(.failure(CancellationError())) }
                operation.start(limit: Transport.amount(limit))
                pool.submit(operation)
            }
            try await operation.result.futureResult.get()
        } onCancel: {
            loop.execute { operation.finish(.failure(CancellationError())) }
        }
    }

    /// Each pool that exists, for tests. It must be read on the event loop.
    var pools: [ConnectionPool] { return servers.all }

    /// The channels that are not closed, for tests.
    func channelsForTesting() async throws -> [Channel] {
        return try await loop.submit { self.pools.flatMap { $0.connections }.compactMap { $0.channel } }.get()
    }

    // This replaces each check of SwiftNIO SSL, also the one of the host name.
    private static func verification(_ check: IndependentCheck, _ server: Server, for connection: Connection) -> NIOSSLCustomVerificationCallback {
        return { chain, promise in
            // the check can block, so it does not run on the event loop
            DispatchQueue.global(qos: .userInitiated).async {
                // before the check, so that a change during the check makes the connection old
                let generation = check.generation()
                // a certificate that cannot be read has no data, which the check refuses
                let isAccepted = check.accepts(chain.map { Data((try? $0.toDERBytes()) ?? []) }, server.host, server.port)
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
              c.scheme?.lowercased() == "https" else { throw TransportError.unsupportedRequest }
        let server = try Server(c)
        guard c.user == nil, c.password == nil, let method = request.httpMethod, Self.isToken(method),
              // SwiftNIO removes the length of a TRACE request, but not its body
              !["CONNECT", "TRACE"].contains(method)
        else { throw TransportError.unsupportedRequest }
        let path = c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath
        let target = path + (c.percentEncodedQuery.map { "?" + $0 } ?? "")
        let isStream = request.httpBodyStream != nil
        let data = request.httpBody ?? Data()
        let hasBody = !["GET", "HEAD"].contains(method)
        // GET and HEAD have a length only if the app sets it, and a stream only if it is known
        var length = hasBody && !isStream ? data.count : nil
        guard target.hasPrefix("/"), hasBody || (data.isEmpty && !isStream) else { throw TransportError.unsupportedRequest }
        var headers = HTTPHeaders()
        let hostValue = server.hostInURL + (c.port.map { ":\($0)" } ?? "")
        headers.add(name: "Host", value: hostValue)
        for (name, value) in request.allHTTPHeaderFields ?? [:] {
            guard Self.isToken(name), value.utf8.allSatisfy({ (32...126).contains($0) || $0 == 9 }) else { throw TransportError.unsupportedRequest }
            switch name.lowercased() {
            case "connection", "keep-alive", "proxy-connection":
                // the session manages its connections
                continue
            case "host":
                // the signatures cover the host of the URL
                guard value == hostValue else { throw TransportError.unsupportedRequest }
                continue
            case "content-length":
                guard let count = Int(value), count >= 0, String(count) == value, isStream || count == data.count else {
                    throw TransportError.unsupportedRequest
                }
                length = count
                continue
            case "te" where value != "trailers", "transfer-encoding", "upgrade", "expect", "proxy-authorization":
                throw TransportError.unsupportedRequest
            default:
                headers.add(name: name, value: value)
            }
        }
        // after the message signing, which does not cover them
        for (name, value) in DefaultHeaders.current where !headers.contains(name: name) { headers.add(name: name, value: value) }
        if let length { headers.add(name: "Content-Length", value: String(length)) }
        let head = HTTPRequestHead(version: .http1_1, method: HTTPMethod(rawValue: method), uri: target, headers: headers)
        return Message(url: url, server: server, head: head, body: isStream ? .stream(length) : .data(data))
    }
}

/// The body of a message.
enum MessageBody: Sendable {
    case data(Data)
    /// A stream of the app, with its length if that is known.
    case stream(Int?)
}

struct Message: Sendable {
    let url: URL
    let server: Server
    let head: HTTPRequestHead
    let body: MessageBody
}

/// One request, from the call of the app to its result. Everything here runs on the event loop.
final class RequestOperation: @unchecked Sendable {
    let method: HTTPMethod
    /// The body of the request is a stream.
    let hasStream: Bool
    /// Makes the message from the request of the app. It can block.
    let process: @Sendable () throws -> Message
    /// The message that is sent, or nil before the processing.
    var message: Message?
    let result: EventLoopPromise<Void>
    /// What the app gets, or nil after the end.
    private(set) var events: RequestEvents?
    /// The longest time without progress. The wait for a connection is not progress, as for any URLSession.
    let timeout: TimeAmount
    private var progressTimer: Scheduled<Void>?
    private var deadline = NIODeadline.now()
    private var limitTimer: Scheduled<Void>?
    private(set) var finished = false
    /// The app does not want more of the response now.
    private(set) var isSuspended = false
    /// The last body stream that the app gave.
    private var body: BodyStream?
    private var isBodyUsed = false
    // counts how many times the app was asked for a stream
    private var bodyCount = 0
    private var isWaitingForBody = false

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

    init(method: HTTPMethod, hasStream: Bool, loop: EventLoop, timeout: TimeAmount, events: RequestEvents,
         process: @escaping @Sendable () throws -> Message) {
        self.method = method
        self.hasStream = hasStream
        self.process = process
        result = loop.makePromise(of: Void.self)
        self.timeout = timeout
        self.events = events
    }

    private func timer(_ time: TimeAmount) -> Scheduled<Void> {
        return result.futureResult.eventLoop.scheduleTask(in: time) { self.finish(.failure(TransportError.timedOut)) }
    }

    func start(limit: TimeAmount) {
        limitTimer = timer(limit)
        progress()
        let loop = result.futureResult.eventLoop
        events?.flow.start { [weak self] isSuspended in loop.execute { self?.suspend(isSuspended) } }
    }

    private func suspend(_ isSuspended: Bool) {
        guard !finished, self.isSuspended != isSuspended else { return }
        self.isSuspended = isSuspended
        // the time does not count while the app reads
        progress()
        connection?.setReads(!isSuspended, for: self)
    }

    /// The request cannot be sent before the app gives a body stream: there is none yet, or the last one is used.
    var needsBody: Bool { return hasStream && (body == nil || isBodyUsed) }

    /// Asks the app for a body stream, and keeps it without opening it. The time does not count until the app gives it.
    func getBody(_ completion: @escaping () -> Void) {
        let loop = result.futureResult.eventLoop, completion = NIOLoopBound(completion, eventLoop: loop)
        // a request that is sent again can have an old one
        body?.close()
        body = nil
        isBodyUsed = false
        bodyCount += 1
        let number = bodyCount
        isWaitingForBody = true
        progress()
        events?.needsBody { stream in
            let body = BodyStream(stream)
            loop.execute {
                guard !self.finished, self.bodyCount == number, self.body == nil else { return body.close() }
                self.body = body
                self.isWaitingForBody = false
                self.progress()
                completion.value()
            }
        }
    }

    /// Gives the body stream for one use, or nil if there is none.
    func useBody() -> BodyStream? {
        guard !needsBody else { return nil }
        isBodyUsed = true
        return body
    }

    /// A part of the body was sent.
    func sent(_ count: Int, total: Int, of length: Int?) {
        progress()
        events?.sent(Int64(count), Int64(total), Int64(length ?? -1))
    }

    /// Starts the time without progress again.
    func progress() { startTimer(timeout) }

    private func startTimer(_ time: TimeAmount) {
        progressTimer?.cancel()
        deadline = .now() + time
        progressTimer = finished || isSuspended || isWaitingForBody ? nil : timer(time)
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

    func finish(_ outcome: Result<Void, Error>) {
        result.futureResult.eventLoop.preconditionInEventLoop()
        guard !finished else { return }
        finished = true
        progressTimer?.cancel()
        limitTimer?.cancel()
        // these refer to the app side of the request, which refers to this object
        events?.flow.end()
        events = nil
        body?.close()
        body = nil
        result.completeWith(outcome)
        pool?.remove(self)
        connection?.abandon(self)
    }
}
#endif
