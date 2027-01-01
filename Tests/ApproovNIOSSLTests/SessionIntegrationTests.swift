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
import Approov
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
        // Recreate each signature base from what reached the HTTP/2 server.
        func member(_ header: String, _ key: String) throws -> String {
            let field = try XCTUnwrap(head.headers.first(name: header))
            let entry = try XCTUnwrap(field.components(separatedBy: ", ").first { $0.hasPrefix(key + "=") })
            return String(entry.dropFirst(key.count + 1))
        }
        for name in ["install", "account"] {
            let input = try member("signature-input", name)
            let names = try XCTUnwrap(input.split(separator: ")").first).dropFirst().split(separator: " ")
            var base = ""
            for quoted in names {
                let key = String(quoted.dropFirst().dropLast())
                let value: String
                switch key {
                case "@method": value = head.method.rawValue
                case "@target-uri": value = "https://" + (try XCTUnwrap(head.headers.first(name: "host"))) + head.uri
                default: value = try XCTUnwrap(head.headers.first(name: key))
                }
                base += "\(quoted): \(value)\n"
            }
            base += "\"@signature-params\": \(input)"
            let encoded = String(try member("signature", name).dropFirst().dropLast())
            if name == "install" {
                let der = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(Approov.getInstallPublicKey())))
                let key = try P256.Signing.PublicKey(derRepresentation: der)
                let sig = try P256.Signing.ECDSASignature(rawRepresentation: XCTUnwrap(Data(base64Encoded: encoded)))
                XCTAssertTrue(key.isValidSignature(sig, for: Data(base.utf8)))
            } else {
                XCTAssertTrue(encoded == Approov.getMessageSignature(base))
            }
        }
        XCTAssertEqual(s.capture.connections, 1)
    }

    func testHTTP1AndPinReplacementOnSameSession() async throws {
        try initialize()
        let s = try await Loopback.start(version: .tlsv12)
        let client = session(s)
        defer { client.invalidateAndCancel(); s.server.close(promise: nil) }
        _ = try await client.data(for: request(s))
        await fulfillment(of: [s.capture.closed], timeout: 4)
        let first = s.capture.received
        let wire = String(decoding: first, as: UTF8.self).lowercased()
        XCTAssertTrue(wire.contains("approov-token: "))
        XCTAssertTrue(wire.contains("signature-input: "))
        pins([wrongPin])
        ApproovPins.read()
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

    func testRefusesWrongOriginAndUnsupportedMethod() async throws {
        try initialize()
        let s = try await Loopback.start()
        let client = session(s)
        defer { client.invalidateAndCancel(); s.server.close(promise: nil) }
        var put = request(s)
        put.httpMethod = "PUT"
        await reject(client, put, .unsupportedURL)
        let other = URLRequest(url: URL(string: "https://127.0.0.1:\(s.port)/wrong-origin")!)
        await reject(client, other, .unsupportedURL)
        XCTAssertEqual(s.capture.connections, 0)
    }
}
#endif
