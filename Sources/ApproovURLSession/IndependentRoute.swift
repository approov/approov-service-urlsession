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

#if os(iOS) && !targetEnvironment(macCatalyst) && SWIFT_PACKAGE
import Foundation

/// The connection check for a transport that opens its connections itself.
package struct IndependentCheck: Sendable {
    /// Decides if a connection is accepted. It gets the DER form of each certificate, in the order that the server
    /// sent them, and the host and port of the connection. It can block.
    package let accepts: @Sendable ([Data], String, Int) -> Bool
    /// Counts the changes after which a connection that is open gets no new request.
    package let generation: @Sendable () -> Int

    package init(accepts: @escaping @Sendable ([Data], String, Int) -> Bool, generation: @escaping @Sendable () -> Int) {
        self.accepts = accepts
        self.generation = generation
    }
}

/// Adds the protection of the package to a request. It can block.
package typealias IndependentProcessing = @Sendable (URLRequest) throws -> URLRequest

/// Stops and continues the transfer of a response, and tells if the request is cancelled. The transport that sends the
/// request follows it.
package final class IndependentFlow: @unchecked Sendable {
    /// Tells if the app cancelled the task, or if the task ended. The cancellation of the request can come later.
    package let isCancelled: @Sendable () -> Bool
    // the lock is held during the call, so that the calls are in order; a call must not wait
    private let lock = NSLock()
    private var isSuspended = false
    private var change: (@Sendable (Bool) -> Void)?

    package init(isCancelled: @escaping @Sendable () -> Bool = { false }) { self.isCancelled = isCancelled }

    /// Calls the closure with true when the transfer must stop, and with false when it continues.
    package func start(_ change: @escaping @Sendable (Bool) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        self.change = change
        if isSuspended { change(true) }
    }

    /// Releases the closure, when the request ends.
    package func end() {
        lock.lock()
        change = nil
        lock.unlock()
    }

    func set(isSuspended: Bool) {
        lock.lock()
        defer { lock.unlock() }
        self.isSuspended = isSuspended
        change?(isSuspended)
    }
}

/// The app side of one request. The calls come one at a time and in order.
package struct IndependentClient: Sendable {
    /// Gets the response when its head arrives.
    package let response: @Sendable (HTTPURLResponse) -> Void
    /// Gets each part of the body of the response.
    package let data: @Sendable (Data) -> Void
    /// Gets a body stream that is not open, each time the body is sent. If there is none, the request is cancelled.
    package let needsBody: @Sendable (@escaping (InputStream) -> Void) -> Void
    /// Gets the sizes of a part of the body that was sent, of the parts so far, and of the body. The last one is -1 if it
    /// is not known.
    package let sent: @Sendable (Int64, Int64, Int64) -> Void
    package let flow: IndependentFlow
}

/// Sends the requests of one session.
package protocol IndependentTransport: Sendable {
    /// Sends a request, and returns when the response is complete. The transport processes the request of the app each time
    /// immediately before it sends it. The limit is the longest time for the complete request.
    func send(_ request: URLRequest, limit: TimeInterval, client: IndependentClient, process: @escaping IndependentProcessing) async throws
    /// Closes the connections. The transport sends no more requests.
    func end()
}

/// Sends the requests of a session with the transport of the optional product.
struct IndependentRoute: Sendable {
    let resourceTimeout: TimeInterval
    let transport: any IndependentTransport

    /// Writes the URL of a request as the transport sends it, because the signatures cover the URL: the scheme and the
    /// host in lowercase, the port without leading zeros, and no user name or password. The rest of the URL does not change.
    static func sentForm(of request: URLRequest) -> URLRequest {
        guard let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return request }
        let host = parts.host?.lowercased(), port = parts.port
        parts.scheme = parts.scheme?.lowercased()
        parts.host = host
        parts.port = port
        parts.user = nil
        parts.password = nil
        guard let sent = parts.url, sent.absoluteString != url.absoluteString else { return request }
        var request = request
        request.url = sent
        return request
    }

    func validate(_ request: URLRequest) throws {
        let scheme = request.url?.scheme?.lowercased()
        if scheme == "http" { throw URLError(.appTransportSecurityRequiresSecureConnection) }
        guard scheme == "https", let method = request.httpMethod, !["CONNECT", "TRACE"].contains(method) else {
            throw URLError(.unsupportedURL)
        }
        if ["GET", "HEAD"].contains(method), request.httpBody?.isEmpty == false || request.httpBodyStream != nil { throw URLError(.dataLengthExceedsMaximum) }
    }

    /// Sends a request and follows its redirects. The closure for the processing also gets the information if the URL is
    /// the one that the app wrote. The closure for a redirect gets the time that is left, and gives the request to send
    /// next, or nil to keep the redirect response. The client gets only the response that is not followed. If processesTargets
    /// is false, the targets of redirects are not processed.
    func execute(_ request: URLRequest, appURL: URL?, processesTargets: Bool = true, client: IndependentClient,
                 process: @escaping @Sendable (URLRequest, Bool) throws -> URLRequest,
                 redirect: (HTTPURLResponse, URLRequest, TimeInterval) async throws -> URLRequest?) async throws {
        // the time does not count while the device sleeps, as in the transport
        let end = ProcessInfo.processInfo.systemUptime + resourceTimeout
        func timeLeft() throws -> TimeInterval {
            let left = end - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { throw URLError(.timedOut) }
            return left
        }
        var request = request
        var count = 0
        while true {
            let isAppURL = count == 0 || (appURL != nil && request.url?.absoluteString == appURL?.absoluteString)
            let isProcessed = count == 0 || processesTargets
            let held = HeldRedirect()
            try await send(request, limit: timeLeft(), client: held.client(before: client)) { isProcessed ? try process($0, isAppURL) : $0 }
            // the client already has any other response
            guard let response = held.response else { return }
            guard let target = try Self.redirected(request, by: response) else { return held.give(to: client) }
            guard count < Self.redirectLimit else { throw URLError(.httpTooManyRedirects) }
            count += 1
            guard let next = try await redirect(response, target, timeLeft()) else { return held.give(to: client) }
            request = next
        }
    }

    private func send(_ request: URLRequest, limit: TimeInterval, client: IndependentClient, process: @escaping IndependentProcessing) async throws {
        try Task.checkCancellation()
        try validate(request)
        do {
            try await transport.send(Self.sentForm(of: request), limit: limit, client: client, process: process)
        } catch let error as URLError where error.code == .serverCertificateUntrusted {
            throw ApproovRequestPathError.refusedConnection(to: request.url, cause: nil)
        }
    }
}

/// The redirects, with the rules of URLSession.
extension IndependentRoute {
    /// The number of redirects that a request follows.
    static let redirectLimit = 20

    /// Gets the Location of a redirect response, or nil if the response is not a redirect.
    static func location(of response: HTTPURLResponse) -> String? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode), let location = response.value(forHTTPHeaderField: "Location"),
              !location.isEmpty else { return nil }
        return location
    }

    /// Builds the request for the target of a redirect, from the request of the app and not from the processed one. It is
    /// nil if the response is not a redirect. It throws the error of URLSession if the Location is not a URL.
    static func redirected(_ request: URLRequest, by response: HTTPURLResponse) throws -> URLRequest? {
        var next = ApproovService.stripProtection(request)
        let status = response.statusCode
        guard let url = next.url, let location = location(of: response) else { return nil }
        guard let target = target(of: location, from: url) else { throw URLError(.cannotFindHost) }
        if status == 303 || (status < 303 && next.httpMethod == "POST") {
            next.httpMethod = "GET"
            // this also removes a stream
            next.httpBody = nil
            for name in ["Content-Length", "Content-Type"] { next.setValue(nil, forHTTPHeaderField: name) }
        }
        next.url = target
        next.setValue(nil, forHTTPHeaderField: "Authorization")
        if origin(of: url) != origin(of: target) {
            // a Host that the app sets is the one of the old server
            for name in ["Origin", "Host"] { next.setValue(nil, forHTTPHeaderField: name) }
        }
        return next
    }

    private static func origin(of url: URL) -> [String] {
        return [url.scheme?.lowercased() ?? "", url.host?.lowercased() ?? "", String(url.port ?? 443)]
    }

    /// Gets the URL of a Location header, or nil if the header is not a URL.
    static func target(of location: String, from url: URL) -> URL? {
        var text = location
        if text.hasPrefix("/"), !text.hasPrefix("//"), var root = URLComponents(url: url, resolvingAgainstBaseURL: true) {
            // URLSession keeps the dot segments of a complete path, but URL removes them from a relative URL
            root.percentEncodedPath = ""
            root.percentEncodedQuery = nil
            root.fragment = nil
            text = (root.string ?? "") + text
        }
        guard let resolved = URL(string: text, relativeTo: url) ?? URL(string: encoded(text), relativeTo: url),
              var parts = URLComponents(url: resolved, resolvingAgainstBaseURL: true) else { return nil }
        if parts.host != nil, parts.percentEncodedPath.isEmpty { parts.percentEncodedPath = "/" }
        if parts.fragment == nil {
            parts.percentEncodedFragment = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedFragment
        }
        return parts.url
    }

    // URL encodes the characters that a URL does not permit from iOS 17
    private static func encoded(_ text: String) -> String {
        var allowed = CharacterSet(charactersIn: "!#$%&'()*+,-./:;=?@[]_~")
        allowed.insert(charactersIn: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }
}

/// Keeps a redirect response in memory until the redirect is decided. The transport writes it before it returns, and the
/// route reads it after that.
private final class HeldRedirect: @unchecked Sendable {
    private(set) var response: HTTPURLResponse?
    private var data = Data()

    /// Makes a client that gives each response that is not a redirect to the client of the app.
    func client(before client: IndependentClient) -> IndependentClient {
        return IndependentClient(response: { [self] in
            if IndependentRoute.location(of: $0) == nil { client.response($0) } else { response = $0 }
        }, data: { [self] in
            if response == nil { client.data($0) } else { data.append($0) }
        }, needsBody: client.needsBody, sent: client.sent, flow: client.flow)
    }

    func give(to client: IndependentClient) {
        response.map(client.response)
        if !data.isEmpty { client.data(data) }
    }
}

/// The answer of the app to a redirect. Only the first one counts.
private final class RedirectAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<URLRequest?, Error>?
    private var continuation: CheckedContinuation<URLRequest?, Error>?

    func give(_ answer: Result<URLRequest?, Error>) {
        lock.lock()
        guard result == nil else { return lock.unlock() }
        result = answer
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: answer)
    }

    /// Waits for the answer. A cancel and the end of the time also end the wait.
    func wait(atMost time: TimeInterval) async throws -> URLRequest? {
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(time * 1_000_000_000))
            give(.failure(URLError(.timedOut)))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting in
                lock.lock()
                if let result {
                    lock.unlock()
                    waiting.resume(with: result)
                } else {
                    continuation = waiting
                    lock.unlock()
                }
            }
        } onCancel: { give(.failure(CancellationError())) }
    }
}

extension ApproovService {
    package static func makeIndependentSession(transport: (IndependentCheck) -> any IndependentTransport) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let context = ApproovSessionContext(configuration: configuration, delegate: nil)
        let check = IndependentCheck(accepts: { ApproovConnectionCheck.accepts(chain: $0, host: $1, port: $2) },
                                     generation: { ApproovPins.connectionGeneration })
        context.independent = IndependentRoute(resourceTimeout: configuration.timeoutIntervalForResource, transport: transport(check))
        return makeProtectedSession(context, delegateQueue: nil)
    }
}

/// One request with its redirects.
final class IndependentExchange: ApproovExchange {
    private let job: Task<Void, Never>
    private let flow: IndependentFlow
    private let receiver: Receiver

    // holds the handler until the exchange is cancelled
    private final class Receiver: @unchecked Sendable {
        private let lock = NSLock()
        private weak var current: ApproovExchangeHandler?

        init(_ handler: ApproovExchangeHandler) { current = handler }

        var handler: ApproovExchangeHandler? {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func end() {
            lock.lock()
            current = nil
            lock.unlock()
        }
    }

    init(route: IndependentRoute, request: URLRequest, appURL: URL?, processesTargets: Bool,
         process: @escaping @Sendable (URLRequest, Bool) throws -> URLRequest, handler: ApproovExchangeHandler) {
        let receiver = Receiver(handler)
        let flow = IndependentFlow(isCancelled: { receiver.handler?.isCancelled ?? true })
        self.receiver = receiver
        self.flow = flow
        let client = IndependentClient(response: { receiver.handler?.exchangeReceived(response: $0, isCacheable: false) },
                                       data: { receiver.handler?.exchangeReceived(data: $0) },
                                       needsBody: { answer in receiver.handler?.exchangeNeedsNewBody { $0.map(answer) } },
                                       sent: { receiver.handler?.exchangeSent(bytes: $0, total: $1, expected: $2) }, flow: flow)
        job = Task.detached {
            do {
                try await route.execute(request, appURL: appURL, processesTargets: processesTargets, client: client,
                                        process: process) { response, target, time in
                    let answer = RedirectAnswer()
                    guard let handler = receiver.handler else { throw CancellationError() }
                    handler.exchangeRedirected(response: response, to: target) { answer.give(.success($0)) }
                    return try await answer.wait(atMost: time)
                }
                receiver.handler?.exchangeEnded(error: nil)
            } catch { receiver.handler?.exchangeEnded(error: error) }
        }
    }

    func cancel() {
        receiver.end()
        job.cancel()
    }

    func suspend() { flow.set(isSuspended: true) }
    func resume() { flow.set(isSuspended: false) }
}
#endif
