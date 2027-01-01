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
    /// sent them. It can block.
    package let accepts: @Sendable ([Data]) -> Bool
    /// Counts the changes after which a connection that is open gets no new request.
    package let generation: @Sendable () -> Int

    package init(accepts: @escaping @Sendable ([Data]) -> Bool, generation: @escaping @Sendable () -> Int) {
        self.accepts = accepts
        self.generation = generation
    }
}

/// Adds the protection of the package to a request. It can block.
package typealias IndependentProcessing = @Sendable (URLRequest) throws -> URLRequest

/// Sends the requests of one session.
package protocol IndependentTransport: Sendable {
    /// Sends a request. The transport processes the request of the app each time immediately before it sends it. The limit
    /// is the longest time for the complete request.
    func send(_ request: URLRequest, limit: TimeInterval, process: @escaping IndependentProcessing) async throws -> (HTTPURLResponse, Data)
    /// Closes the connections. The transport sends no more requests.
    func end()
}

/// Sends the requests of a session to one host with the transport of the optional product.
struct IndependentRoute: Sendable {
    let host: String
    let port: Int
    let resourceTimeout: TimeInterval
    let transport: any IndependentTransport

    /// Writes the URL of a request as the transport sends it, because the signatures cover the URL: the scheme and the
    /// host in lowercase, and the port without leading zeros. The rest of the URL does not change.
    static func sentForm(of request: URLRequest) -> URLRequest {
        guard let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return request }
        let host = parts.host?.lowercased(), port = parts.port
        parts.scheme = parts.scheme?.lowercased()
        parts.host = host
        parts.port = port
        guard let sent = parts.url, sent.absoluteString != url.absoluteString else { return request }
        var request = request
        request.url = sent
        return request
    }

    func validate(_ request: URLRequest) throws {
        guard let url = request.url, url.scheme?.lowercased() == "https",
              url.host?.lowercased() == host, (url.port ?? 443) == port,
              url.user == nil, url.password == nil,
              request.httpBodyStream == nil, let method = request.httpMethod, !["CONNECT", "TRACE"].contains(method) else {
            throw URLError(.unsupportedURL)
        }
        if ["GET", "HEAD"].contains(method), request.httpBody?.isEmpty == false { throw URLError(.dataLengthExceedsMaximum) }
    }

    func execute(_ request: URLRequest, process: @escaping IndependentProcessing) async throws -> (HTTPURLResponse, Data) {
        try Task.checkCancellation()
        try validate(request)
        do {
            return try await transport.send(Self.sentForm(of: request), limit: resourceTimeout, process: process)
        } catch let error as URLError where error.code == .serverCertificateUntrusted {
            throw ApproovRequestPathError.refusedConnection(to: request.url, cause: nil)
        }
    }
}

extension ApproovService {
    package static func makeIndependentSession(host: String, port: Int,
                                               transport: (IndependentCheck) -> any IndependentTransport) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let context = ApproovSessionContext(configuration: configuration, delegate: nil)
        let check = IndependentCheck(accepts: { ApproovConnectionCheck.accepts(chain: $0, host: host.lowercased(), port: port) },
                                     generation: { ApproovPins.connectionGeneration })
        context.independent = IndependentRoute(host: host.lowercased(), port: port,
                                               resourceTimeout: configuration.timeoutIntervalForResource, transport: transport(check))
        return makeProtectedSession(context, delegateQueue: nil)
    }
}

/// One request, whose response comes complete.
final class IndependentExchange: ApproovExchange {
    private let job: Task<Void, Never>

    init(route: IndependentRoute, request: URLRequest, process: @escaping IndependentProcessing, handler: ApproovExchangeHandler) {
        job = Task.detached { [weak handler] in
            do {
                let (response, data) = try await route.execute(request, process: process)
                guard !Task.isCancelled, let handler else { return }
                handler.exchangeReceived(response: response, isCacheable: false)
                if !data.isEmpty { handler.exchangeReceived(data: data) }
                handler.exchangeEnded(error: nil)
            } catch {
                if !Task.isCancelled { handler?.exchangeEnded(error: error) }
            }
        }
    }

    func cancel() { job.cancel() }
    // the response comes in one part, so there is nothing to stop
    func suspend() {}
    func resume() {}
}
#endif
