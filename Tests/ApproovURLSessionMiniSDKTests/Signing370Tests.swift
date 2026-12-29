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

import XCTest
import Foundation
import CryptoKit
import Approov
@testable import ApproovURLSessionPackage
import MockSDKTestSupport

/// Message signing: the derived components from the URL as it is sent, and created and expires from the
/// Approov servers' clock.
final class Signing370Tests: XCTestCase {
    private let validInitialConfig = testAccountID
    private var base: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        base = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
        try ApproovService.initialize(config: validInitialConfig, comment: nil)
    }

    override func tearDown() {
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    private func sign(_ url: String) throws -> URLRequest {
        return try ApproovService.signRequest(URLRequest(url: try XCTUnwrap(URL(string: url))))
    }

    // the members of a Signature or Signature-Input dictionary, in order, with their values as sent
    private func members(_ header: String?) -> [(String, String)] {
        guard let header else { return [] }
        var result: [(String, String)] = []
        var depth = 0, start = header.startIndex
        for index in header.indices {
            let c = header[index]
            if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
            if c == "," && depth == 0 {
                result.append(split(String(header[start..<index])))
                start = header.index(after: index)
            }
        }
        result.append(split(String(header[start...])))
        return result
    }

    private func split(_ member: String) -> (String, String) {
        let trimmed = member.trimmingCharacters(in: .whitespaces)
        let equals = trimmed.firstIndex(of: "=")!
        return (String(trimmed[..<equals]), String(trimmed[trimmed.index(after: equals)...]))
    }

    func testTheInstallSignatureVerifiesOverTheURLAsSent() throws {
        let url = base + "/p%20a%7Ct%C3%A9?q=%25x%7Cy&z=%20#frag"
        let request = try sign(url)
        let input = try XCTUnwrap(members(request.value(forHTTPHeaderField: "Signature-Input")).first).1
        let sent = try XCTUnwrap(request.url?.absoluteString.components(separatedBy: "#").first)
        let token = try XCTUnwrap(request.value(forHTTPHeaderField: "Approov-Token"))
        let trace = try XCTUnwrap(request.value(forHTTPHeaderField: "Approov-TraceID"))
        let signatureBase = """
            "@method": GET
            "@target-uri": \(sent)
            "approov-token": \(token)
            "approov-traceid": \(trace)
            "approov-status": SUCCESS
            "@signature-params": \(input)
            """
        let signatureValue = try XCTUnwrap(members(request.value(forHTTPHeaderField: "Signature")).first).1
        let raw = try XCTUnwrap(Data(base64Encoded: String(signatureValue.dropFirst().dropLast())))
        let key = try P256.Signing.PublicKey(derRepresentation: try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(Approov.getInstallPublicKey()))))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: raw)
        XCTAssertTrue(key.isValidSignature(signature, for: Data(signatureBase.utf8)), "the signature does not cover:\n\(signatureBase)")
    }

    func testDerivedComponentsComeFromTheURLAsSent() throws {
        let provider = ApproovURLSessionComponentProvider(request: URLRequest(url: try XCTUnwrap(URL(string: "https://API.Example.com:8443/p%20a?q=%25x%7Cy#frag"))))
        XCTAssertEqual(provider.getTargetUri(), "https://API.Example.com:8443/p%20a?q=%25x%7Cy")
        XCTAssertEqual(provider.getAuthority(), "api.example.com:8443")
        XCTAssertEqual(provider.getPath(), "/p%20a")
        XCTAssertEqual(provider.getQuery(), "?q=%25x%7Cy")
        XCTAssertEqual(provider.getRequestTarget(), "/p%20a?q=%25x%7Cy")
        let defaultPort = ApproovURLSessionComponentProvider(request: URLRequest(url: try XCTUnwrap(URL(string: "https://api.example.com:443/"))))
        XCTAssertEqual(defaultPort.getAuthority(), "api.example.com")
        // the target URI keeps an explicit default port, as URLSession sends it (Host: api.example.com:443)
        XCTAssertEqual(defaultPort.getTargetUri(), "https://api.example.com:443/")
        let targetUris = [
            ("https://api.example.com:443/v1?a=1", "https://api.example.com:443/v1?a=1"),
            ("http://api.example.com:80/v1", "http://api.example.com:80/v1"),
            ("https://api.example.com:8443/v1", "https://api.example.com:8443/v1"),
            ("http://api.example.com:443/v1", "http://api.example.com:443/v1"),
            ("https://api.example.com/v1%2Fx?q=a%20b#frag", "https://api.example.com/v1%2Fx?q=a%20b"),
            // an empty path is sent as "/"
            ("https://api.example.com", "https://api.example.com/"),
            ("https://api.example.com?a=1#frag", "https://api.example.com/?a=1"),
            ("https://api.example.com:443?a=1", "https://api.example.com:443/?a=1"),
        ]
        for (sent, signed) in targetUris {
            let sentProvider = ApproovURLSessionComponentProvider(request: URLRequest(url: try XCTUnwrap(URL(string: sent))))
            XCTAssertEqual(sentProvider.getTargetUri(), signed, sent)
        }
        let emptyPath = ApproovURLSessionComponentProvider(request: URLRequest(url: try XCTUnwrap(URL(string: "https://api.example.com?a=1"))))
        XCTAssertEqual(emptyPath.getPath(), "/")
        XCTAssertEqual(emptyPath.getRequestTarget(), "/?a=1")
        XCTAssertEqual(emptyPath.getQuery(), "?a=1")
    }

    // URLSession never sends the userinfo, so @target-uri does not carry it. An "@" in the path or query stays.
    func testTheTargetUriDropsTheUserinfo() throws {
        let targetUris = [
            ("https://u:p%40x@api.example.com:8443/v1?a=1#f", "https://api.example.com:8443/v1?a=1"),
            ("https://user@api.example.com/v1", "https://api.example.com/v1"),
            ("https://u:p@api.example.com:443/v1", "https://api.example.com:443/v1"),
            ("https://u@api.example.com/a@b?e=x@y", "https://api.example.com/a@b?e=x@y"),
            ("https://api.example.com/a@b?e=x@y#f@g", "https://api.example.com/a@b?e=x@y"),
            // an empty path is sent as "/"
            ("https://u:p@api.example.com", "https://api.example.com/"),
            ("https://u:p@api.example.com?a=1", "https://api.example.com/?a=1"),
            ("https://u:p@api.example.com?e=x@y", "https://api.example.com/?e=x@y"),
        ]
        for (sent, signed) in targetUris {
            let provider = ApproovURLSessionComponentProvider(request: URLRequest(url: try XCTUnwrap(URL(string: sent))))
            XCTAssertEqual(provider.getTargetUri(), signed, sent)
        }
    }

    // RFC 9421 section 2.2.7: @query is "?" and the query as sent, and "?" alone when there is no query
    func testTheQueryComponentStartsWithAQuestionMark() throws {
        let queries = [
            ("https://api.example.com/v1?q=%25x%7Cy", "?q=%25x%7Cy"),
            ("https://api.example.com/v1?a=1&b=x+y&c=%20#frag", "?a=1&b=x+y&c=%20"),
            ("https://api.example.com/v1", "?"),
            ("https://api.example.com/v1#frag", "?"),
            ("https://api.example.com/v1?", "?"),
            ("https://api.example.com", "?"),
            ("https://api.example.com?a=1", "?a=1"),
        ]
        for (sent, signed) in queries {
            let provider = ApproovURLSessionComponentProvider(request: URLRequest(url: try XCTUnwrap(URL(string: sent))))
            XCTAssertEqual(provider.getQuery(), signed, sent)
            XCTAssertFalse(provider.getRequestTarget().contains("??"), sent)
        }
    }

    // @request-target keeps the query only when there is one, with one "?"
    func testTheRequestTargetDoesNotChangeWithTheQueryComponent() throws {
        let targets = [
            ("https://api.example.com/path?q=%25x%7Cy", "/path?q=%25x%7Cy"),
            ("https://api.example.com/path", "/path"),
            ("https://api.example.com/path#frag", "/path"),
            ("https://api.example.com?a=1", "/?a=1"),
        ]
        for (sent, signed) in targets {
            let provider = ApproovURLSessionComponentProvider(request: URLRequest(url: try XCTUnwrap(URL(string: sent))))
            XCTAssertEqual(provider.getRequestTarget(), signed, sent)
        }
    }

    func testTheSignatureBaseCarriesTheQueryComponent() throws {
        let parameters = SignatureParameters()
            .addComponentIdentifier(ApproovURLSessionComponentProvider.DC_METHOD)
            .addComponentIdentifier(ApproovURLSessionComponentProvider.DC_QUERY)
        let bases = [
            ("https://api.example.com/v1?q=%25x%7Cy", "\"@query\": ?q=%25x%7Cy"),
            ("https://api.example.com/v1", "\"@query\": ?"),
        ]
        for (sent, line) in bases {
            let provider = ApproovURLSessionComponentProvider(request: URLRequest(url: try XCTUnwrap(URL(string: sent))))
            let lines = try SignatureBaseBuilder(sigParams: parameters, ctx: provider).createSignatureBase()
                .components(separatedBy: "\n")
            XCTAssertEqual(lines.count, 3, sent)
            guard lines.count == 3 else { continue }
            XCTAssertEqual(lines[0], "\"@method\": GET", sent)
            XCTAssertEqual(lines[1], line, sent)
        }
    }

    func testSignatureTimesFollowTheApproovServersClock() throws {
        MockSDKAttesterProxyController.setServerTimeOffsetMS(3_600_000)
        let request = try sign(base + "/a")
        let input = try XCTUnwrap(members(request.value(forHTTPHeaderField: "Signature-Input")).first).1
        let created = try XCTUnwrap(input.components(separatedBy: ";created=").last?.components(separatedBy: ";").first.flatMap { Int64($0) })
        let device = Int64(Date().timeIntervalSince1970)
        XCTAssertLessThan(abs(created - device - 3_600), 5, "created \(created) is not the servers' time")
        let server = try ApproovService.getServerAdjustedCurrentTimeMS()
        XCTAssertLessThan(abs(server / 1000 - device - 3_600), 5)
    }

    func testServerTimeNeedsProtection() throws {
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        try ApproovService.initialize(config: "", comment: nil)
        XCTAssertThrowsError(try ApproovService.getServerAdjustedCurrentTimeMS()) { error in
            XCTAssertEqual(error.localizedDescription, "getServerAdjustedCurrentTimeMS: SDK not initialized")
        }
    }
}
