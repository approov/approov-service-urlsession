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

/// A finished request for the transport of the optional product, with the check of its connection.
package struct IndependentRequest: Sendable {
    package let request: URLRequest
    /// Decides if the connection is accepted. It gets the DER form of each certificate, in the order that the server
    /// sent them. It can block.
    package let accepts: @Sendable ([Data]) -> Bool
    /// The longest time for the complete request.
    package let resourceTimeout: TimeInterval
}

/// Sends the requests of a session to one host with the transport of the optional product.
struct IndependentRoute: Sendable {
    typealias Send = @Sendable (IndependentRequest) async throws -> (HTTPURLResponse, Data)
    let host: String
    let port: Int
    let resourceTimeout: TimeInterval
    let send: Send

    func validate(_ request: URLRequest) throws {
        guard let url = request.url, url.scheme?.lowercased() == "https",
              url.host?.lowercased() == host, (url.port ?? 443) == port,
              url.user == nil, url.password == nil,
              request.httpBodyStream == nil, let method = request.httpMethod,
              method == "POST" || (method == "GET" && request.httpBody == nil) else {
            throw URLError(.unsupportedURL)
        }
    }

    func execute(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
        try Task.checkCancellation()
        try validate(request)
        do {
            return try await send(IndependentRequest(request: request, accepts: { [host, port] chain in
                ApproovConnectionCheck.accepts(chain: chain, host: host, port: port)
            }, resourceTimeout: resourceTimeout))
        } catch let error as URLError where error.code == .serverCertificateUntrusted {
            throw ApproovRequestPathError.refusedConnection(to: request.url, cause: nil)
        }
    }
}

extension ApproovService {
    package static func makeIndependentSession(host: String, port: Int,
        send: @escaping @Sendable (IndependentRequest) async throws -> (HTTPURLResponse, Data)) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let context = ApproovSessionContext(configuration: configuration, delegate: nil)
        context.independent = IndependentRoute(host: host.lowercased(), port: port,
                                               resourceTimeout: configuration.timeoutIntervalForResource, send: send)
        return makeProtectedSession(context, delegateQueue: nil)
    }
}

/// One request, whose response comes complete.
final class IndependentExchange: ApproovExchange {
    private let job: Task<Void, Never>

    init(route: IndependentRoute, request: URLRequest, handler: ApproovExchangeHandler) {
        job = Task.detached { [weak handler] in
            do {
                let (response, data) = try await route.execute(request)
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
