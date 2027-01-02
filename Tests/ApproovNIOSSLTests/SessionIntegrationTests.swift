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
import XCTest
import CryptoKit
import MockSDKTestSupport
@testable import ApproovURLSessionPackage
import ApproovURLSessionNIOSSL

/// The requests of a session from makeNIOSSLSession.
final class SessionIntegrationTests: NIOSSLTestCase, @unchecked Sendable {
    private func request(_ s: Loopback) -> URLRequest {
        var request = s.request(post: true)
        request.setValue(nil, forHTTPHeaderField: "Approov-Token")
        request.setValue("placeholder", forHTTPHeaderField: "X-Demo")
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        return request
    }

    func testSignedHTTP2ThroughURLProtocol() async throws {
        try initialize()
        ApproovService.addSubstitutionHeader(header: "X-Demo", prefix: nil)
        let s = try await Loopback.start(http2: true)
        let client = session(s)
        defer { client.invalidateAndCancel(); s.server.close(promise: nil) }
        let (body, response) = try await client.data(for: request(s))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(body, Data("ok".utf8))
        let head = try XCTUnwrap(s.capture.heads.first)
        XCTAssertEqual(head.uri, "/v1/a%2Fb?x=1&x=%2B")
        XCTAssertEqual(head.method.rawValue, "POST")
        XCTAssertEqual(head.headers.first(name: "x-demo"), "demo-value")
        XCTAssertFalse((head.headers.first(name: "approov-token") ?? "").isEmpty)
        let payload = s.capture.decodedBody
        XCTAssertEqual(payload, Data("sample-body".utf8))
        let digest = Data(SHA256.hash(data: payload)).base64EncodedString()
        XCTAssertEqual(head.headers.first(name: "content-digest"), "sha-256=:\(digest):")
        try assertSigned(head)
        XCTAssertEqual(s.capture.connections, 1)
    }

    // the target URI that the server rebuilds is the one that the package signed
    func testTheSignaturesCoverTheURLThatIsSent() async throws {
        try initialize()
        for http2 in [false, true] {
            let s = try await Loopback.start(http2: http2)
            let client = session(s)
            for form in ["https://LocalHost:PORT/a", "HTTPS://localhost:PORT/a", "https://localhost:0PORT/a", "https://localhost:PORT",
                         "https://localhost:PORT?x=1", "https://localhost:PORT/%2f%7e?y=%2f%7e", "https://localhost:PORT/a|b?c=|",
                         "https://localhost:PORT/a?x=1#Part", "https://user:pw@localhost:PORT/a", "HTTPS://LOCALHOST:0PORT?Q=A%2fb#Part"] {
                for post in [false, true] {
                    var request = self.request(s)
                    request.url = try XCTUnwrap(URL(string: form.replacingOccurrences(of: "PORT", with: String(s.port))), form)
                    if !post {
                        request.httpMethod = "GET"
                        request.httpBody = nil
                    }
                    _ = try await client.data(for: request)
                    try assertSigned(XCTUnwrap(s.capture.heads.last), "\(form) \(http2)")
                }
            }
            XCTAssertEqual(s.capture.heads[10 * 2 - 1].uri, "/?Q=A%2fb")
            XCTAssertEqual(s.capture.heads.count, 20)
            client.invalidateAndCancel()
            try await s.server.close().get()
        }
    }

    func testTheFormOfTheURL() throws {
        for (url, sent) in [("https://Example.COM:443/A%2fB?C=%7e", "https://example.com:443/A%2fB?C=%7e"),
                            ("https://example.com:0443", "https://example.com:443"), ("HTTPS://example.com/?", "https://example.com/?"),
                            ("https://example.com//a/../b#C", "https://example.com//a/../b#C"),
                            ("https://user:pw@example.com/a", "https://example.com/a"), ("https://[FE80::1]:0443/", "https://[fe80::1]:443/")] {
            let request = URLRequest(url: try XCTUnwrap(URL(string: url)))
            XCTAssertEqual(IndependentRoute.sentForm(of: request).url?.absoluteString, sent)
        }
    }

    func testTheEncodingOfAResponse() async throws {
        try initialize()
        // "ok" in gzip format
        let bytes = try XCTUnwrap(Data(base64Encoded: "H4sIAAAAAAAC/8vPBgBH3dx5AgAAAA=="))
        for http2 in [false, true] {
            let s = try await Loopback.start(answer: Answer(headers: [("Content-Encoding", "gzip")], bytes: Array(bytes)), http2: http2)
            let client = session(s)
            for encoding in [nil, "gzip, br"] {
                var request = self.request(s)
                request.setValue(encoding, forHTTPHeaderField: "Accept-Encoding")
                let (body, response) = try await client.data(for: request)
                XCTAssertEqual(body, bytes)
                XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Encoding"), "gzip")
                let headers = try XCTUnwrap(s.capture.heads.last).headers
                XCTAssertEqual(headers["accept-encoding"], [encoding ?? "identity"], "\(http2)")
                XCTAssertFalse(headers.first(name: "signature-input")?.contains("accept-encoding") ?? true)
            }
            client.invalidateAndCancel()
            try await s.server.close().get()
        }
    }

    func testHTTP1AndPinReplacementOnSameSession() async throws {
        try initialize()
        let s = try await Loopback.start(version: .tlsv12)
        let client = session(s)
        defer { client.invalidateAndCancel(); s.server.close(promise: nil) }
        _ = try await client.data(for: request(s))
        let first = s.capture.received
        let wire = String(decoding: first, as: UTF8.self).lowercased()
        XCTAssertTrue(wire.contains("approov-token: "))
        XCTAssertTrue(wire.contains("signature-input: "))
        changePins([wrongPin])
        await reject(client, request(s), .serverCertificateUntrusted)
        await fulfillment(of: [s.capture.secondClosed], timeout: 4)
        XCTAssertEqual(s.capture.connections, 2)
        XCTAssertTrue(s.capture.received == first, "Additional HTTP bytes after a pin change")
    }

    private func reject(_ client: URLSession, _ request: URLRequest, _ expected: URLError.Code) async {
        do {
            _ = try await client.data(for: request)
            XCTFail("Expected failure")
        } catch { XCTAssertEqual((error as? URLError)?.code, expected) }
    }

    func testWrongPinHTTP2NoHTTPBytes() async throws {
        try initialize([wrongPin])
        let s = try await Loopback.start(http2: true)
        let client = session(s, mode: .http2)
        defer { client.invalidateAndCancel(); s.server.close(promise: nil) }
        await reject(client, request(s), .serverCertificateUntrusted)
        await fulfillment(of: [s.capture.closed], timeout: 4)
        XCTAssertEqual(s.capture.received.count, 0)
        XCTAssertEqual(s.capture.connections, 1)
    }

    func testGETReturnsRedirectWithoutFollowing() async throws {
        try initialize()
        let s = try await Loopback.start(answer: Answer(status: 302, headers: [("Location", "/other")], parts: []))
        let client = session(s)
        defer { client.invalidateAndCancel(); s.server.close(promise: nil) }
        let url = try XCTUnwrap(s.request().url)
        let (_, response) = try await client.data(from: url)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 302)
        XCTAssertEqual(http.value(forHTTPHeaderField: "Location"), "/other")
        XCTAssertEqual(s.capture.connections, 1)
        XCTAssertTrue(String(decoding: s.capture.received, as: UTF8.self).lowercased().contains("approov-token: "))
    }

    func testCancelOuterTaskDuringHandshake() async throws {
        try initialize()
        let s = try await Loopback.start(stall: true)
        let client = session(s)
        defer { client.invalidateAndCancel(); s.server.close(promise: nil) }
        let done = expectation(description: "cancelled outer URLSession task")
        let task = client.dataTask(with: request(s)) { _, _, error in
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
            done.fulfill()
        }
        task.resume()
        await fulfillment(of: [s.capture.accepted], timeout: 4)
        task.cancel()
        await fulfillment(of: [done, s.capture.closed], timeout: 5)
    }

    func testRefusesHTTPAndUnsupportedMethod() async throws {
        try initialize()
        // these limits are checked before the processing
        ApproovService.setRequestDecider { _ in
            XCTFail("the request was processed")
            return .proceed
        }
        let s = try await Loopback.start()
        let client = session(s)
        defer { client.invalidateAndCancel(); s.server.close(promise: nil) }
        var trace = request(s)
        trace.httpMethod = "TRACE"
        await reject(client, trace, .unsupportedURL)
        let http = URLRequest(url: URL(string: "http://localhost:\(s.port)/")!)
        await reject(client, http, .appTransportSecurityRequiresSecureConnection)
        XCTAssertEqual(s.capture.connections, 0)
    }

    func testRequestsThatTheSessionDoesNotSend() async throws {
        try initialize()
        ApproovService.setRequestDecider { _ in
            XCTFail("the request was processed")
            return .proceed
        }
        for http2 in [false, true] {
            let s = try await Loopback.start(http2: http2)
            let client = session(s)
            for (method, body, code) in [("CONNECT", nil, .unsupportedURL), ("CONNECT", "body", .unsupportedURL),
                                         ("TRACE", nil, .unsupportedURL), ("TRACE", "body", .unsupportedURL),
                                         ("GET", "body", .dataLengthExceedsMaximum), ("HEAD", "body", .dataLengthExceedsMaximum)]
                as [(String, String?, URLError.Code)] {
                var request = self.request(s)
                request.httpMethod = method
                request.httpBody = body.map { Data($0.utf8) }
                await reject(client, request, code)
            }
            XCTAssertEqual(s.capture.connections, 0, "\(http2)")
            XCTAssertTrue(s.capture.requests.isEmpty, "\(http2)")
            client.invalidateAndCancel()
            try await s.server.close().get()
        }
    }
}
#endif
