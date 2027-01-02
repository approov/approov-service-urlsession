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
import XCTest
@testable import ApproovURLSessionPackage
import NIOSSL
import NIOHTTP1
@testable import ApproovURLSessionNIOSSL

final class TransportTests: NIOSSLTestCase, @unchecked Sendable {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try initialize()
    }

    func testTLS13POST() async throws {
        let s = try await Loopback.start()
        defer { s.server.close(promise: nil) }
        changePins([wrongPin, Fixture.pin])
        let r = try await s.transport().send(s.request(post: true))
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.body, Data("ok".utf8))
        XCTAssertEqual(r.tlsVersion, "1.3")
        XCTAssertEqual(r.httpVersion, "http/1.1")
        let bytes = String(decoding: s.capture.received, as: UTF8.self)
        XCTAssertTrue(bytes.hasPrefix("POST /v1/a%2Fb?x=1&x=%2B HTTP/1.1\r\n"))
        XCTAssertTrue(bytes.lowercased().contains("approov-token: synthetic-value\r\n"))
        XCTAssertTrue(bytes.hasSuffix("\r\n\r\nsample-body"))
        XCTAssertEqual(s.capture.connections, 1)
    }

    func testTLS12GET() async throws {
        let s = try await Loopback.start(version: .tlsv12)
        defer { s.server.close(promise: nil) }
        let r = try await s.transport().send(s.request())
        XCTAssertEqual(r.tlsVersion, "1.2")
        XCTAssertEqual(r.httpVersion, "http/1.1")
        XCTAssertTrue(String(decoding: s.capture.received, as: UTF8.self).lowercased()
            .contains("approov-token: synthetic-value\r\n"))
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(s.capture.connections, 1)
    }

    private enum Rejection: String, CaseIterable { case pin, hostname, root }

    private func assertBlocked(_ s: Loopback, _ transport: Transport, expecting: TransportError, _ name: String = "") async {
        defer { s.server.close(promise: nil) }
        do {
            _ = try await transport.send(s.request(post: true))
            XCTFail("the request was sent \(name)")
        } catch { XCTAssertEqual(error as? TransportError, expecting, name) }
        await fulfillment(of: [s.capture.closed], timeout: 4)
        XCTAssertEqual(s.capture.connections, 1, name)
        XCTAssertEqual(s.capture.received.count, 0, name)
        XCTAssertTrue(s.capture.heads.isEmpty, name)
    }

    func testARefusedConnectionGetsNoHTTPBytes() async throws {
        for version in [TLSVersion.tlsv12, .tlsv13] {
            for http2 in [true, false] {
                for rejection in Rejection.allCases {
                    trust(rejection == .root ? Fixture.other : Fixture.root)
                    changePins([rejection == .pin ? wrongPin : Fixture.pin])
                    let leaf = rejection == .hostname ? Fixture.wrong : Fixture.good
                    let s = try await Loopback.start(version: version, chain: [leaf, Fixture.intermediate], http2: http2)
                    await assertBlocked(s, try s.transport(mode: http2 ? .http2 : .http1), expecting: .refused, "\(version) \(http2) \(rejection)")
                }
            }
        }
    }

    func testTheCurrentPinsApplyToEachRequest() async throws {
        let s = try await Loopback.start()
        defer { s.server.close(promise: nil) }
        _ = try await s.transport().send(s.request())
        await fulfillment(of: [s.capture.closed], timeout: 4)
        let before = s.capture.received
        XCTAssertFalse(before.isEmpty)
        changePins([wrongPin])
        do {
            _ = try await s.transport().send(s.request(post: true))
            XCTFail("the earlier pin was used")
        } catch { XCTAssertEqual(error as? TransportError, .refused) }
        await fulfillment(of: [s.capture.secondClosed], timeout: 4)
        XCTAssertEqual(s.capture.connections, 2)
        XCTAssertEqual(s.capture.received, before)
    }

    func testRedirectReturnedWithoutFollowing() async throws {
        let s = try await Loopback.start(answer: Answer(status: 302, headers: [("Location", "/other")], parts: []))
        defer { s.server.close(promise: nil) }
        let r = try await s.transport().send(s.request())
        XCTAssertEqual(r.status, 302)
        XCTAssertEqual(s.capture.connections, 1)
        XCTAssertFalse(String(decoding: s.capture.received, as: UTF8.self).contains("/other"))
    }

    func testHandshakeTimeout() async throws {
        let s = try await Loopback.start(stall: true)
        defer { s.server.close(promise: nil) }
        do {
            var request = s.request()
            request.timeoutInterval = 1
            _ = try await s.transport().send(request)
            XCTFail("Stalled handshake succeeded")
        } catch { XCTAssertEqual(error as? TransportError, .timedOut) }
        await fulfillment(of: [s.capture.closed], timeout: 4)
        XCTAssertFalse(s.capture.received.isEmpty)
        XCTAssertNil(s.capture.received.range(of: Data("synthetic-value".utf8)))
    }

    // data arrives all the time, but the complete request takes too long
    func testTheLimitForTheCompleteRequest() async throws {
        let s = try await Loopback.start(answer: Answer(parts: Array(repeating: "a", count: 40), pause: 0.1))
        defer { s.server.close(promise: nil) }
        let start = Date()
        do {
            _ = try await s.transport().send(s.request(), limit: 1)
            XCTFail("the request has no limit")
        } catch { XCTAssertEqual(error as? TransportError, .timedOut) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testTheLanguageHeader() {
        for (language, header) in [("en-GB", "en-GB,en;q=0.9"), ("fr-CA", "fr-CA,fr;q=0.9"), ("zh-Hans-CN", "zh-CN,zh-Hans;q=0.9"),
                                   ("es-419", "es-419,es;q=0.9"), ("de", "de")] {
            XCTAssertEqual(DefaultHeaders.acceptLanguage(language), header)
        }
    }

    func testCancelDuringHandshake() async throws {
        let s = try await Loopback.start(stall: true)
        defer { s.server.close(promise: nil) }
        let task = Task { try await s.transport().send(s.request()) }
        await fulfillment(of: [s.capture.accepted], timeout: 4)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled request succeeded")
        } catch { XCTAssertTrue(error is CancellationError) }
        await fulfillment(of: [s.capture.closed], timeout: 4)
        XCTAssertNil(s.capture.received.range(of: Data("synthetic-value".utf8)))
    }

    func testTheServerOfAURL() throws {
        func server(_ text: String) throws -> Server {
            return try Server(XCTUnwrap(URLComponents(url: XCTUnwrap(URL(string: text), text), resolvingAgainstBaseURL: true), text))
        }
        for (url, host, port, name, hostInURL) in [
            ("https://Example.COM", "example.com", 443, "example.com", "example.com"), ("https://a_b.test.:8443/", "a_b.test.", 8443, "a_b.test", "a_b.test."),
            ("https://127.0.0.1/", "127.0.0.1", 443, nil, "127.0.0.1"), ("https://[::1]:1/", "::1", 1, nil, "[::1]"),
            ("https://xn--bcher-kva.test/", "xn--bcher-kva.test", 443, "xn--bcher-kva.test", "xn--bcher-kva.test")]
            as [(String, String, Int, String?, String)] {
            let server = try server(url)
            XCTAssertEqual(server.host, host)
            XCTAssertEqual(server.port, port, url)
            XCTAssertEqual(server.nameForTLS, name, url)
            XCTAssertEqual(server.hostInURL, hostInURL)
        }
        // URL accepts other characters in a host from iOS 17
        if #available(iOS 17, *) { XCTAssertEqual(try server("https://b\u{FC}cher.test/").host, "xn--bcher-kva.test") }
        let long = String(repeating: "a", count: 64)
        for (url, code) in [("https:///path", .cannotConnectToHost), ("https://a.test:0/", .cannotConnectToHost), ("https://a.test:65536/", .cannotConnectToHost),
                            ("https://a.test:99999999999999999999/", .cannotConnectToHost), ("https://a%20b/", .cannotFindHost), ("https://a%25lo0/", .cannotFindHost),
                            ("https://a..test/", .cannotFindHost), ("https://\(long).test/", .cannotFindHost)] as [(String, URLError.Code)] {
            XCTAssertThrowsError(try server(url), url) { XCTAssertEqual(($0 as? URLError)?.code, code, url) }
        }
    }

    func testAMessageThatIsNotSupported() throws {
        let client = try Transport(check: IndependentCheck(accepts: { _, _, _ in true }, generation: { 0 }))
        for url in ["http://localhost/", "https://user@localhost/"] {
            XCTAssertThrowsError(try client.makeMessage(URLRequest(url: URL(string: url)!)))
        }
        var request = URLRequest(url: URL(string: "https://localhost/")!)
        request.setValue("other.invalid", forHTTPHeaderField: "Host")
        XCTAssertThrowsError(try client.makeMessage(request))
    }

    func testTheHeadersOfTheConnection() throws {
        let client = try Transport(check: IndependentCheck(accepts: { _, _, _ in true }, generation: { 0 }))
        func sent(_ name: String, _ value: String, _ url: String = "https://localhost:8443/") throws -> [String] {
            var request = URLRequest(url: URL(string: url)!)
            request.setValue(value, forHTTPHeaderField: name)
            return try client.makeMessage(request).head.headers[name]
        }
        for (name, value) in [("Connection", "close"), ("Keep-Alive", "timeout=5"), ("Proxy-Connection", "keep-alive")] {
            XCTAssertEqual(try sent(name, value), [], name)
        }
        for (name, value) in [("Host", "localhost:8443"), ("TE", "trailers"), ("Trailer", "X-Sum"), ("X-Own", "a\tb")] {
            XCTAssertEqual(try sent(name, value), [value], name)
        }
        XCTAssertEqual(try sent("Host", "localhost", "https://localhost/"), ["localhost"])
        XCTAssertEqual(try sent("Host", "[::1]", "https://[::1]/"), ["[::1]"])
        for (name, value) in [("Host", "localhost"), ("Host", "other.test:8443"), ("TE", "gzip"), ("TE", "trailers, gzip"), ("Expect", "100-continue"),
                              ("Upgrade", "h2c"), ("Proxy-Authorization", "own"), ("Transfer-Encoding", "chunked"), ("X-Own", "\u{E9}"),
                              ("X-Own", "a\u{1}b")] {
            XCTAssertThrowsError(try sent(name, value), "\(name) \(value)")
        }
    }

    func testTheMethodOfAMessage() throws {
        let client = try Transport(check: IndependentCheck(accepts: { _, _, _ in true }, generation: { 0 }))
        func request(_ method: String, _ body: String?) -> URLRequest {
            var request = URLRequest(url: URL(string: "https://localhost/")!)
            request.httpMethod = method
            request.httpBody = body.map { Data($0.utf8) }
            return request
        }
        func message(_ method: String, _ body: String?) throws -> Message { return try client.makeMessage(request(method, body)) }
        for method in ["POST", "PUT", "PATCH", "DELETE", "OPTIONS", "patch", "X-OWN"] {
            for body in [nil, "", "body"] {
                let head = try message(method, body).head
                // URLRequest can change the case of a method
                XCTAssertEqual(head.method.rawValue, request(method, body).httpMethod)
                XCTAssertEqual(head.headers["content-length"], [String(body?.utf8.count ?? 0)], method)
            }
        }
        for method in ["GET", "HEAD"] {
            for body in [nil, ""] { XCTAssertEqual(try message(method, body).head.headers["content-length"], [], method) }
            XCTAssertThrowsError(try message(method, "body"), method)
            for (length, isAccepted) in [("0", true), ("4", false), ("x", false)] {
                var sized = request(method, nil)
                sized.setValue(length, forHTTPHeaderField: "Content-Length")
                if isAccepted {
                    XCTAssertEqual(try client.makeMessage(sized).head.headers["content-length"], [length], method)
                } else {
                    XCTAssertThrowsError(try client.makeMessage(sized), "\(method) \(length)")
                }
            }
        }
        for method in ["CONNECT", "TRACE", "A B", "A\r\nB", "A/B"] { XCTAssertThrowsError(try message(method, nil), method) }
    }

    private func checkH2(_ version: TLSVersion, expected: String, mode: HTTPMode) async throws {
        let s = try await Loopback.start(version: version, http2: true)
        defer { s.server.close(promise: nil) }
        let response = try await s.transport(mode: mode).send(s.request(post: true))
        XCTAssertEqual(response.httpVersion, "h2")
        XCTAssertEqual(response.tlsVersion, expected)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.body, Data("ok".utf8))
        XCTAssertEqual(s.capture.connections, 1)
        XCTAssertTrue(s.capture.received.starts(with: Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)))
        XCTAssertEqual(s.capture.heads.count, 1)
        let head = try XCTUnwrap(s.capture.heads.first)
        XCTAssertEqual(head.method, .POST)
        XCTAssertEqual(head.uri, "/v1/a%2Fb?x=1&x=%2B")
        XCTAssertEqual(head.headers["approov-token"], ["synthetic-value"])
        XCTAssertTrue(head.headers["connection"].isEmpty)
        XCTAssertEqual(s.capture.decodedBody, Data("sample-body".utf8))
    }

    func testH2TLS13POST() async throws {
        try await checkH2(.tlsv13, expected: "1.3", mode: .http2)
    }

    func testH2TLS12POST() async throws {
        try await checkH2(.tlsv12, expected: "1.2", mode: .http2)
    }

    func testALPNSelectsHTTP2() async throws {
        try await checkH2(.tlsv13, expected: "1.3", mode: .negotiate)
    }

    func testALPNSelectsHTTP1() async throws {
        let s = try await Loopback.start()
        defer { s.server.close(promise: nil) }
        let response = try await s.transport(mode: .negotiate).send(s.request())
        XCTAssertEqual(response.httpVersion, "http/1.1")
        XCTAssertEqual(response.status, 200)
    }

    func testH2RequiresALPNSendsZeroBytes() async throws {
        let s = try await Loopback.start(advertise: false)
        await assertBlocked(s, try s.transport(mode: .http2), expecting: .unsupportedTLS)
    }

}
#endif
