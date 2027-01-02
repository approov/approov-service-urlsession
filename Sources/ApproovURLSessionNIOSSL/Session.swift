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

extension ApproovService {
    /**
     * Makes a URLSession that sends its requests with SwiftNIO and SwiftNIO SSL. The package protects each request, and
     * checks each connection, as for a session from makeSession.
     *
     * The session has these limits:
     * - It sends https requests to any host. An http request fails. The system loads other URLs, such as data: and file:,
     *   as for any URLSession.
     * - It removes a user name and a password from the URL of a request.
     * - It supports each method except CONNECT and TRACE. A GET or HEAD request with a body fails.
     * - WebSocket tasks and background tasks fail. The session does not use the protocol of Apple for uploads that can
     *   continue after an interruption.
     * - It follows redirects to https URLs only. A redirect to any other URL fails.
     * - It has no cookies, no cache, no proxy, no HTTP authentication and no delegate of the session. A delegate of a task
     *   can follow, change or stop a redirect.
     * - It asks for a response without compression, unless the app sets Accept-Encoding. It does not decompress a response.
     * - Header values must be ASCII. A request fails if it sets Expect, Upgrade, Proxy-Authorization or Transfer-Encoding,
     *   a TE that is not trailers, or a Host that is not the one of its URL. The session manages its connections, so it
     *   does not send Connection, Keep-Alive and Proxy-Connection.
     * - It does not add a Content-Type to a POST request that does not have one.
     * - A response that is not correct HTTP fails.
     *
     * The package processes a request when it has a connection, immediately before it sends the request. If the
     * connection is lost or the pins change before or after that, it can process the request again, and the request
     * decider can run more than once for one request. The request for the target of a redirect is a new request, which the
     * package processes too. The exception is a download from resume data. The target of its redirect gets no protection.
     *
     * If the body is a stream, the package gets the stream from the app before it processes the request.
     *
     * If no connection opens, the request fails with the error of the connection, such as cannotConnectToHost, and the
     * request decider can be skipped. If the package refuses the certificate of the server, it can process the request
     * first, to get new pins. If that processing fails, for example because the request decider stops the request, the
     * request fails with the error of the processing. The server gets no request in these cases.
     *
     * The timeoutInterval of a request is the time without progress, as for any URLSession.
     *
     * This method never fails. Your app can call it before initialize, and requests after initialize are then
     * protected.
     *
     * @param mode is the HTTP version, which the server selects by default
     * @return the session
     */
    public static func makeNIOSSLSession(mode: HTTPMode = .negotiate) -> URLSession {
        return makeIndependentSession { check in
            SessionTransport(transport: Result { try Transport(mode: mode, check: check) })
        }
    }
}

// gives the responses and errors of the transport in the form of URLSession
struct SessionTransport: IndependentTransport {
    // the error is the one of each request
    let transport: Result<Transport, Error>

    func end() { try? transport.get().end() }

    func send(_ request: URLRequest, limit: TimeInterval, client: IndependentClient, process: @escaping IndependentProcessing) async throws {
        guard let url = request.url else { throw URLError(.badURL) }
        do {
            let events = RequestEvents(head: { client.response(try Self.response(from: $0, url: url)) }, body: client.data,
                                       needsBody: client.needsBody, sent: client.sent, flow: client.flow)
            try await transport.get().send(request, limit: limit, events: events, process: process)
        } catch let error as ProcessingError {
            throw error.cause
        } catch let error as BodyError {
            throw error.cause
        } catch let error as URLError {
            throw error
        } catch ChannelError.connectTimeout, TransportError.timedOut {
            throw URLError(.timedOut)
        } catch let error as NWError {
            switch error {
            case .dns: throw URLError(.cannotFindHost)
            case .posix(.ENETDOWN), .posix(.ENETUNREACH): throw URLError(.notConnectedToInternet)
            case .posix(.ETIMEDOUT): throw URLError(.timedOut)
            default: throw URLError(.cannotConnectToHost)
            }
        } catch TransportError.unsupportedRequest {
            throw URLError(.unsupportedURL)
        } catch TransportError.refused {
            throw URLError(.serverCertificateUntrusted)
        } catch TransportError.connectionLost {
            throw URLError(.networkConnectionLost)
        } catch TransportError.badResponse {
            throw URLError(.cannotParseResponse)
        } catch is CancellationError {
            throw URLError(.cancelled)
        } catch {
            // the error of SwiftNIO is left out, because it can have data of the request
            throw URLError(.secureConnectionFailed)
        }
    }

    private static func response(from head: ResponseHead, url: URL) throws -> HTTPURLResponse {
        let isHTTP2 = head.httpVersion == "h2"
        var headers: [String: String] = [:]
        for (name, value) in head.headers {
            let key = name.lowercased()
            // SwiftNIO keeps the spaces after a value, which are not part of it with HTTP/1.1
            let value = isHTTP2 ? value : value.trimmingCharacters(in: .whitespaces)
            headers[key] = headers[key].map { $0 + ", " + value } ?? value
        }
        guard let response = HTTPURLResponse(url: head.url ?? url, statusCode: head.status, httpVersion: isHTTP2 ? "HTTP/2" : "HTTP/1.1",
                                             headerFields: headers) else { throw URLError(.badServerResponse) }
        return response
    }
}
#endif
