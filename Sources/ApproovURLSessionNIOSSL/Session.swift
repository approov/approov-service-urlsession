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
     * - It sends http and https requests to one host and port only, and only with https. The host is a DNS name, not an
     *   IP address. The system loads other URLs, such as data: and file:, as for any URLSession.
     * - It supports data tasks with each method except CONNECT and TRACE. Any other task fails.
     * - The body of a request and the body of a response are in memory, and each has at most 1 MiB. A body stream is not
     *   supported. The app gets the body of the response in one part, when it is complete.
     * - It does not follow a redirect. The app gets the redirect response.
     * - It has no cookies, no cache, no proxy, no HTTP authentication and no delegate.
     * - It asks for a response without compression, unless the app sets Accept-Encoding. It does not decompress a response.
     * - Header values must be ASCII. A request that sets a header of the connection, such as Host, fails.
     * - It does not add a Content-Type to a POST request that does not have one.
     * - A response that is not correct HTTP fails.
     *
     * The package processes a request when it has a connection, immediately before it sends the request. If the
     * connection is lost or the pins change before or after that, it can process the request again, and the request
     * decider can run more than once for one request.
     *
     * If no connection opens, the request fails with the error of the connection, such as cannotConnectToHost, and the
     * request decider can be skipped. If the package refuses the certificate of the server, it can process the request
     * first, to get new pins. If that processing fails, for example because the request decider stops the request, the
     * request fails with the error of the processing. The server gets no request in these cases.
     *
     * The timeoutInterval of a request is the time without progress, as for any URLSession.
     *
     * This method never fails. Your app can call it before initialize, and requests after initialize are then
     * protected. If the host is not valid, each request fails.
     *
     * @param host is the host that the session sends requests to
     * @param port is the port of the host
     * @param mode is the HTTP version, which the server selects by default
     * @return the session
     */
    public static func makeNIOSSLSession(host: String, port: Int = 443, mode: HTTPMode = .negotiate) -> URLSession {
        return makeIndependentSession(host: host, port: port) { check in
            SessionTransport(transport: Result { try Transport(host: host, port: port, mode: mode, check: check) })
        }
    }
}

// gives the responses and errors of the transport in the form of URLSession
struct SessionTransport: IndependentTransport {
    // the error is the one of each request
    let transport: Result<Transport, Error>

    func end() { try? transport.get().end() }

    func send(_ request: URLRequest, limit: TimeInterval, process: @escaping IndependentProcessing) async throws -> (HTTPURLResponse, Data) {
        guard let url = request.url else { throw URLError(.badURL) }
        do {
            let result = try await transport.get().send(request, limit: limit, process: process)
            var headers: [String: String] = [:]
            for (name, value) in result.headers {
                let key = name.lowercased()
                headers[key] = headers[key].map { $0 + ", " + value } ?? value
            }
            guard let response = HTTPURLResponse(url: result.url ?? url, statusCode: result.status,
                    httpVersion: result.httpVersion == "h2" ? "HTTP/2" : "HTTP/1.1",
                    headerFields: headers) else { throw URLError(.badServerResponse) }
            return (response, result.body)
        } catch let error as ProcessingError {
            throw error.cause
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
        } catch TransportError.responseTooLarge {
            throw URLError(.dataLengthExceedsMaximum)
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
}
#endif
