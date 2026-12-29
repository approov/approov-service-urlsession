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
import CryptoKit
import Foundation
import Approov
@testable import ApproovURLSessionPackage
import MockSDKTestSupport

/// Message signing: on by default, two signatures over the same components, and never a failed request.
final class MessageSigning400Tests: XCTestCase {
    private var base: String!
    private var lines: [(ApproovLogLevel, String)] = []
    private let lock = NSLock()
    private let body = Data("{\"amount\":42}".utf8)

    override func setUpWithError() throws {
        try super.setUpWithError()
        base = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.debug)
        try ApproovService.initialize(config: testAccountID, comment: nil)
        ApproovService.logSink = { [weak self] level, line in
            guard let self else { return }
            self.lock.lock(); self.lines.append((level, line)); self.lock.unlock()
        }
    }

    override func tearDown() {
        ApproovService.logSink = nil
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    // MARK: helpers

    private func request(_ headers: [String: String] = [:], path: String = "/a") throws -> URLRequest {
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + path)))
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    private func levels(containing text: String) -> [ApproovLogLevel] {
        lock.lock(); defer { lock.unlock() }
        return lines.filter { $0.1.contains(text) }.map { $0.0 }
    }

    private func nextToken(_ status: String = "SUCCESS", token: String? = nil) {
        let value = token.map { ", \"token\": \"\($0)\"" } ?? ""
        MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            "{\"operation\": \"fetchApproovToken\", \"response\": {\"status\": \"\(status)\"\(value)}}")
    }

    private func token(claims: String) -> String {
        let part = { (text: String) in
            Data(text.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return part("{\"alg\":\"HS256\"}") + "." + part(claims) + ".c2ln"
    }

    private func breakSignatures(install: Bool = false, account: Bool = false) {
        ApproovMessageSigning.installSignatureForTesting = install ? { _ in "not-base64" } : nil
        ApproovMessageSigning.accountSignatureForTesting = account ? { _ in "not-base64" } : nil
    }

    // the value of one member of a dictionary header, or nil if it has no such member
    private func member(_ name: String, of field: String, in request: URLRequest) -> String? {
        guard let value = request.value(forHTTPHeaderField: field) else { return nil }
        let text = ", " + value
        guard let start = text.range(of: ", \(name)=")?.upperBound else { return nil }
        let end = text.range(of: ", (install|account)=", options: .regularExpression, range: start..<text.endIndex)?.lowerBound
        return String(text[start..<(end ?? text.endIndex)])
    }

    // the names of the components that both signatures cover, once both signatures verify over them
    private func verifiedComponents(_ request: URLRequest, file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        var covered: [[String]] = []
        for name in ["install", "account"] {
            let input = try XCTUnwrap(member(name, of: "Signature-Input", in: request), name, file: file, line: line)
            let list = try XCTUnwrap(input.components(separatedBy: ")").first).dropFirst()
            let components = list.components(separatedBy: " ").map { String($0.dropFirst().dropLast()) }
            var message = ""
            for component in components {
                let value: String?
                switch component {
                case "@method": value = request.httpMethod
                case "@target-uri": value = request.url?.absoluteString
                default: value = request.value(forHTTPHeaderField: component)
                }
                message += "\"\(component)\": \(try XCTUnwrap(value, component, file: file, line: line))\n"
            }
            message += "\"@signature-params\": \(input)"
            let value = try XCTUnwrap(member(name, of: "Signature", in: request), name, file: file, line: line)
            let signature = try XCTUnwrap(Data(base64Encoded: String(value.dropFirst().dropLast())), file: file, line: line)
            if name == "install" {
                let der = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(Approov.getInstallPublicKey())))
                let key = try P256.Signing.PublicKey(derRepresentation: der)
                XCTAssertTrue(key.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: signature), for: Data(message.utf8)),
                              "the install signature does not cover:\n\(message)", file: file, line: line)
            } else {
                XCTAssertEqual(signature.base64EncodedString(), Approov.getMessageSignature(message),
                               "the account signature does not cover:\n\(message)", file: file, line: line)
            }
            covered.append(components)
        }
        XCTAssertEqual(covered[0], covered[1], file: file, line: line)
        return covered[0]
    }

    // MARK: the setting

    func testSigningIsOnByDefaultAndTheSettingTurnsItOff() throws {
        XCTAssertTrue(ApproovService.isMessageSigningEnabled())
        XCTAssertNotNil(try ApproovService.signRequest(request()).value(forHTTPHeaderField: "Signature"))
        ApproovService.setMessageSigningEnabled(false)
        XCTAssertFalse(ApproovService.isMessageSigningEnabled())
        let unsigned = try ApproovService.signRequest(request(["Content-Digest": "app-digest", "Signature": "app-signature"]))
        XCTAssertNotNil(unsigned.value(forHTTPHeaderField: "Approov-Token"))
        XCTAssertNil(unsigned.value(forHTTPHeaderField: "Signature-Input"))
        XCTAssertEqual(unsigned.value(forHTTPHeaderField: "Signature"), "app-signature")
        XCTAssertEqual(unsigned.value(forHTTPHeaderField: "Content-Digest"), "app-digest")
        ApproovService.setMessageSigningEnabled(true)
        XCTAssertNotNil(try ApproovService.signRequest(request()).value(forHTTPHeaderField: "Signature-Input"))
    }

    // MARK: the components

    func testBothSignaturesCoverTheSameComponents() throws {
        XCTAssertEqual(try verifiedComponents(try ApproovService.signRequest(request(path: "/a?q=1"))),
                       ["@method", "@target-uri", "approov-token", "approov-traceid", "approov-status"])
        var sent = try request(["Authorization": "Bearer a", "Content-Type": "application/json", "Content-Length": "13", "X-Other": "1"])
        sent.httpMethod = "POST"
        sent.httpBody = body
        let signed = try ApproovService.signRequest(sent)
        XCTAssertEqual(try verifiedComponents(signed),
                       ["@method", "@target-uri", "approov-token", "approov-traceid", "approov-status",
                        "authorization", "content-length", "content-type", "content-digest"])
        XCTAssertEqual(signed.value(forHTTPHeaderField: "Content-Digest"),
                       "sha-256=:" + Data(SHA256.hash(data: body)).base64EncodedString() + ":")
    }

    func testTheParametersOfEachSignature() throws {
        let signed = try ApproovService.signRequest(request())
        for (name, algorithm) in [("install", "ecdsa-p256-sha256"), ("account", "hmac-sha256")] {
            let input = try XCTUnwrap(member(name, of: "Signature-Input", in: signed))
            let parameters = try XCTUnwrap(input.components(separatedBy: ")").last).components(separatedBy: ";").dropFirst()
            XCTAssertEqual(Set(parameters.map { $0.components(separatedBy: "=")[0] }), ["alg", "created", "expires"], name)
            XCTAssertTrue(parameters.contains("alg=\"\(algorithm)\""), name)
            let time = { (key: String) in parameters.first { $0.hasPrefix(key + "=") }.flatMap { Int64($0.dropFirst(key.count + 1)) } }
            XCTAssertEqual(try XCTUnwrap(time("expires")) - XCTUnwrap(time("created")), 15, name)
        }
    }

    func testOnlyATraceOrStatusHeaderOfThePackageIsCovered() throws {
        ApproovService.setTraceIDHeader(header: nil)
        ApproovService.setStatusHeader(header: nil)
        let signed = try ApproovService.signRequest(request(["Approov-TraceID": "app-trace", "Approov-Status": "app-status"]))
        XCTAssertEqual(signed.value(forHTTPHeaderField: "Approov-TraceID"), "app-trace")
        XCTAssertEqual(try verifiedComponents(signed), ["@method", "@target-uri", "approov-token"])
    }

    func testAComponentIsCoveredOnlyOnce() throws {
        ApproovService.setTokenHeader(header: "Authorization", prefix: "Bearer ")
        XCTAssertEqual(try verifiedComponents(try ApproovService.signRequest(request())),
                       ["@method", "@target-uri", "authorization", "approov-traceid", "approov-status"])
    }

    // MARK: which request is signed

    func testOnlyARequestWithTheTokenOfThePackageIsSigned() throws {
        let headers = ["Approov-Token": "app-token", "Signature": "app-signature", "Signature-Input": "app-input",
                       "Content-Digest": "app-digest"]
        for status in ["NO_NETWORK", "UNPROTECTED_URL", "NO_APPROOV_SERVICE", "UNKNOWN_URL"] {
            nextToken(status)
            let sent = try ApproovService.signRequest(request(headers))
            for (name, value) in headers {
                XCTAssertEqual(sent.value(forHTTPHeaderField: name), value, "\(status): \(name)")
            }
        }
    }

    // MARK: headers of the app

    func testThePackageReplacesTheSignatureHeadersOfTheApp() throws {
        var sent = try request(["Signature": "old=:b2xk:", "Signature-Input": "old=()", "Content-Digest": "sha-256=:b2xk:"])
        sent.httpMethod = "POST"
        sent.httpBody = body
        let signed = try ApproovService.signRequest(sent)
        XCTAssertTrue(try verifiedComponents(signed).contains("content-digest"))
        for name in ["Signature", "Signature-Input", "Content-Digest"] {
            XCTAssertFalse(signed.value(forHTTPHeaderField: name)?.contains("old") ?? true, name)
            XCTAssertFalse(signed.value(forHTTPHeaderField: name)?.contains("b2xk") ?? true, name)
        }
    }

    func testTheHeadersOfTheAppStayIfThePackageAddsNone() throws {
        breakSignatures(install: true, account: true)
        let headers = ["Signature": "app-signature", "Signature-Input": "app-input", "Content-Digest": "app-digest"]
        var sent = try request(headers)
        sent.httpMethod = "POST"
        sent.httpBody = body
        let unsigned = try ApproovService.signRequest(sent)
        XCTAssertNotNil(unsigned.value(forHTTPHeaderField: "Approov-Token"))
        for (name, value) in headers {
            XCTAssertEqual(unsigned.value(forHTTPHeaderField: name), value)
        }
    }

    // MARK: the body

    func testAStreamGetsNoContentDigestAndIsNotRead() throws {
        var sent = try request()
        sent.httpMethod = "POST"
        let stream = InputStream(data: body)
        sent.httpBodyStream = stream
        let signed = try ApproovService.signRequest(sent)
        XCTAssertNil(signed.value(forHTTPHeaderField: "Content-Digest"))
        XCTAssertFalse(try verifiedComponents(signed).contains("content-digest"))
        XCTAssertEqual(stream.streamStatus, .notOpen)
    }

    // URLSession ignores the body of the request of an upload task, so a digest of it would be wrong
    func testAnUploadTaskGetsNoContentDigestForTheBodyOfItsRequest() throws {
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var sent = try request()
        sent.httpMethod = "POST"
        sent.httpBody = Data("ignored".utf8)
        let done = expectation(description: "upload")
        var reply: Data?
        session.uploadTask(with: sent, from: body) { data, _, _ in
            reply = data
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        let echo = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(reply)) as? [String: Any])
        let headers = Dictionary(uniqueKeysWithValues: ((echo["headers"] as? [String: String]) ?? [:]).map { ($0.key.lowercased(), $0.value) })
        XCTAssertNotNil(headers["signature"])
        XCTAssertNil(headers["content-digest"])
    }

    // MARK: a missing signature

    func testTheOtherSignatureIsSentIfOneIsMissing() throws {
        breakSignatures(install: true)
        let account = try ApproovService.signRequest(request())
        XCTAssertNil(member("install", of: "Signature", in: account))
        XCTAssertNotNil(member("account", of: "Signature", in: account))
        XCTAssertNil(member("install", of: "Signature-Input", in: account))
        breakSignatures(account: true)
        let install = try ApproovService.signRequest(request())
        XCTAssertNotNil(member("install", of: "Signature", in: install))
        XCTAssertNil(member("account", of: "Signature", in: install))
        XCTAssertNil(member("account", of: "Signature-Input", in: install))
    }

    func testAMissingAccountSignatureIsADebugLineIfTheTokenHasNoMskid() throws {
        breakSignatures(account: true)
        for prefix in ["", "Bearer "] {
            ApproovService.setTokenHeader(header: "Approov-Token", prefix: prefix)
            nextToken(token: token(claims: "{\"did\":\"a?b>c\",\"exp\":1}"))
            XCTAssertNotNil(member("install", of: "Signature", in: try ApproovService.signRequest(request())))
        }
        XCTAssertEqual(levels(containing: "account message signature"), [.debug, .debug])
        // the once-per-process warning is still there for a token that has the claim
        nextToken(token: token(claims: "{\"mskid\":\"key-1\"}"))
        _ = try ApproovService.signRequest(request())
        XCTAssertEqual(levels(containing: "account message signature"), [.debug, .debug, .warning])
    }

    func testAMissingAccountSignatureIsAWarningIfTheClaimsCannotBeRead() throws {
        breakSignatures(account: true)
        nextToken(token: "a.b.c.d.e")
        _ = try ApproovService.signRequest(request())
        XCTAssertEqual(levels(containing: "account message signature"), [.warning])
        lock.lock(); defer { lock.unlock() }
        XCTAssertFalse(lines.contains { $0.1.contains("a.b.c.d.e") }, "the token was logged")
    }
}
