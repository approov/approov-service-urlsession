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
import Approov
@testable import ApproovURLSessionPackage
import MockSDKTestSupport

// A server in the process for the hosts below. It records each request, and redirects it while there is a
// location left, else it answers.
private final class RedirectServer: URLProtocol {
    struct Received { let request: URLRequest; let body: Data }
    static let api = "https://api.redirect.test"
    static let other = "https://other.redirect.test"
    static let lock = NSLock()
    static var locations: [(Int, String)] = []
    static var received: [Received] = []

    override class func canInit(with request: URLRequest) -> Bool { return request.url?.host?.hasSuffix(".redirect.test") ?? false }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { return request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            var buffer = [UInt8](repeating: 0, count: 4096)
            stream.open()
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        RedirectServer.lock.lock()
        RedirectServer.received.append(Received(request: request, body: body))
        let next = RedirectServer.locations.isEmpty ? nil : RedirectServer.locations.removeFirst()
        RedirectServer.lock.unlock()
        let status = next?.0 ?? 200
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: next.map { ["Location": $0.1] })!
        if let next {
            // the request that URLSession builds for the new location
            var follow = request
            follow.url = URL(string: next.1)
            follow.httpBody = nil
            if status >= 307 {
                if !body.isEmpty { follow.httpBodyStream = InputStream(data: body) }
            } else {
                follow.httpMethod = "GET"
                follow.httpBodyStream = nil
                follow.setValue(nil, forHTTPHeaderField: "Content-Type")
                follow.setValue(nil, forHTTPHeaderField: "Content-Length")
            }
            follow.setValue(nil, forHTTPHeaderField: "Authorization")
            client?.urlProtocol(self, wasRedirectedTo: follow, redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class RedirectDelegate: NSObject, URLSessionTaskDelegate {
    var seen: [URLRequest] = []
    var change: (URLRequest) -> URLRequest? = { $0 }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        seen.append(request)
        completionHandler(change(request))
    }
}

/// Redirects: each one is a new request for its target, built from the request as the app wrote it.
final class Redirect400Tests: XCTestCase {
    private var lines: [String] = []
    private let lock = NSLock()
    private let delegate = RedirectDelegate()
    private let body = Data("{\"amount\":42}".utf8)

    override func setUpWithError() throws {
        try super.setUpWithError()
        RedirectServer.locations = []
        RedirectServer.received = []
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        MockSDKAttesterProxyController.loadScenarioJSON(
            "{\"activeCase\": \"r\", \"cases\": {\"r\": {\"protectedDomains\": [\"api.redirect.test\"], " +
            "\"initialSecureStrings\": {\"own-key\": \"secret-value\", \"server-key\": \"other-secret\"}}}}")
        ApproovService.setLoggingLevel(.debug)
        ApproovService.logSink = { [weak self] _, line in
            guard let self else { return }
            self.lock.lock(); self.lines.append(line); self.lock.unlock()
        }
        try ApproovService.initialize(config: testAccountID, comment: nil)
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        ApproovService.addSubstitutionQueryParam(key: "k")
        MockSDKAttesterProxyController.clearCallLog()
    }

    override func tearDown() {
        ApproovService.logSink = nil
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    // MARK: helpers

    private func request(_ url: String, post: Bool = false) throws -> URLRequest {
        var request = URLRequest(url: try XCTUnwrap(URL(string: url)))
        request.setValue("own-key", forHTTPHeaderField: "Api-Key")
        if post {
            request.httpMethod = "POST"
            request.httpBody = body
        }
        return request
    }

    // sends a request that is redirected to the locations, and returns what the last server received
    @discardableResult
    private func send(_ request: URLRequest, to locations: [(Int, String)], upload: Data? = nil,
                      configure: (URLSessionConfiguration) -> Void = { _ in }) throws -> RedirectServer.Received {
        RedirectServer.locations = locations
        RedirectServer.received = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectServer.self] + (configuration.protocolClasses ?? [])
        configure(configuration)
        let session = ApproovURLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "request")
        let handler: @Sendable (Data?, URLResponse?, Error?) -> Void = { _, _, error in
            XCTAssertNil(error)
            done.fulfill()
        }
        let task = upload.map { session.uploadTask(with: request, from: $0, completionHandler: handler) }
            ?? session.dataTask(with: request, completionHandler: handler)
        task.resume()
        wait(for: [done], timeout: 20)
        XCTAssertEqual(RedirectServer.received.count, locations.count + 1)
        return try XCTUnwrap(RedirectServer.received.last)
    }

    private let added = ["Approov-Token", "Approov-TraceID", "Approov-Status", "Signature", "Signature-Input", "Content-Digest"]

    // MARK: every redirect is processed

    func testARedirectIsProcessedIfTheFirstRequestWasNotChanged() throws {
        ApproovService.addExclusionURLRegex(urlRegex: "/excluded$")
        for first in [RedirectServer.other + "/a", RedirectServer.api + "/excluded"] {
            let received = try send(try request(first), to: [(302, RedirectServer.api + "/b")])
            XCTAssertNil(RedirectServer.received[0].request.value(forHTTPHeaderField: "Approov-Token"), first)
            XCTAssertNotNil(received.request.value(forHTTPHeaderField: "Approov-Token"), first)
            XCTAssertNotNil(received.request.value(forHTTPHeaderField: "Signature"), first)
            XCTAssertEqual(received.request.value(forHTTPHeaderField: "Api-Key"), "secret-value", first)
        }
    }

    func testEachRedirectOfAChainIsANewRequest() throws {
        let received = try send(try request(RedirectServer.api + "/a"),
                                to: [(302, RedirectServer.other + "/b"), (302, RedirectServer.api + "/c")])
        for name in added {
            XCTAssertNil(RedirectServer.received[1].request.value(forHTTPHeaderField: name), name)
        }
        XCTAssertEqual(RedirectServer.received[1].request.value(forHTTPHeaderField: "Api-Key"), "own-key")
        XCTAssertNotNil(received.request.value(forHTTPHeaderField: "Approov-Token"))
        XCTAssertNotEqual(received.request.value(forHTTPHeaderField: "Approov-Token"),
                          RedirectServer.received[0].request.value(forHTTPHeaderField: "Approov-Token"))
        XCTAssertEqual(MockSDKAttesterProxyController.callLog().filter { $0.hasPrefix("fetchApproovTokenAndWait:") }.count, 3)
    }

    // MARK: the request that is built

    func testTheRequestIsBuiltFromWhatTheAppWrote() throws {
        // the app wrote a value for headers that the package also sets
        ApproovService.setTokenHeader(header: "X-Token", prefix: "")
        var first = try request(RedirectServer.api + "/a", post: true)
        let own = ["X-Token": "app-token", "Approov-Status": "app-status", "Signature": "app-signature",
                   "Content-Digest": "app-digest", "X-App": "1"]
        for (name, value) in own { first.setValue(value, forHTTPHeaderField: name) }
        let received = try send(first, to: [(302, RedirectServer.other + "/b")])
        for request in [received.request, try XCTUnwrap(delegate.seen.first)] {
            for (name, value) in own {
                XCTAssertEqual(request.value(forHTTPHeaderField: name), value, name)
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Api-Key"), "own-key")
            XCTAssertNil(request.value(forHTTPHeaderField: "Signature-Input"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Approov-TraceID"))
            XCTAssertEqual(request.httpMethod, "GET")
        }
    }

    // the network stack can write a value in another form, and the value of the package must still not go on
    func testAHeaderOfThePackageIsLeftOutWhateverItsValue() throws {
        let protected = ApproovService.updateRequestWithApproov(request: try request(RedirectServer.api + "/a"), sessionConfig: nil).request
        let record = ApproovService.protectionRecord(of: protected)
        var follow = protected
        for name in added + ["Api-Key"] {
            guard let value = follow.value(forHTTPHeaderField: name) else { continue }
            follow.setValue(value + ",x", forHTTPHeaderField: name)
        }
        let built = ApproovService.redirectRequest(follow, record: record, sessionConfig: nil)
        for name in added {
            XCTAssertNil(built.value(forHTTPHeaderField: name), name)
        }
        XCTAssertEqual(built.value(forHTTPHeaderField: "Api-Key"), "own-key")
        XCTAssertNil(ApproovService.protectionRecord(of: built))
    }

    func testAHeaderThatURLSessionDoesNotSendIsLeftOut() throws {
        // URLSession never sends Authorization to a new location
        ApproovService.setTokenHeader(header: "Authorization", prefix: "Bearer ")
        var first = try request(RedirectServer.api + "/a")
        first.setValue("app-credentials", forHTTPHeaderField: "Authorization")
        let received = try send(first, to: [(302, RedirectServer.other + "/b")])
        XCTAssertNil(received.request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(delegate.seen.first?.value(forHTTPHeaderField: "Authorization"))
    }

    func testAPlaceholderOfTheSessionConfigurationIsPutBack() throws {
        var first = try request(RedirectServer.api + "/a")
        first.setValue(nil, forHTTPHeaderField: "Api-Key")
        let received = try send(first, to: [(302, RedirectServer.other + "/b")]) {
            $0.httpAdditionalHeaders = ["Api-Key": "own-key"]
        }
        XCTAssertEqual(RedirectServer.received[0].request.value(forHTTPHeaderField: "Api-Key"), "secret-value")
        XCTAssertEqual(delegate.seen.first?.value(forHTTPHeaderField: "Api-Key"), "own-key")
        XCTAssertEqual(received.request.value(forHTTPHeaderField: "Api-Key"), "own-key")
    }

    func testTheRequestThatTheDelegateReturnsIsProcessed() throws {
        delegate.change = {
            var changed = $0
            changed.url = URL(string: RedirectServer.api + "/chosen")
            changed.setValue("server-key", forHTTPHeaderField: "Api-Key")
            return changed
        }
        let received = try send(try request(RedirectServer.other + "/a"), to: [(302, RedirectServer.other + "/b")])
        XCTAssertEqual(received.request.url?.absoluteString, RedirectServer.api + "/chosen")
        XCTAssertNotNil(received.request.value(forHTTPHeaderField: "Approov-Token"))
        XCTAssertEqual(received.request.value(forHTTPHeaderField: "Api-Key"), "other-secret")
    }

    // MARK: the URL

    func testTheURLOfTheTargetIsNeverChanged() throws {
        let first = RedirectServer.api + "/a?k=own-key"
        for target in [RedirectServer.api + "/b?k=server-key", RedirectServer.api + "/a?k=secret-value",
                       RedirectServer.api + "/a?k=own-key&x=1", RedirectServer.other + "/a?k=own-key"] {
            MockSDKAttesterProxyController.clearCallLog()
            let received = try send(try request(first), to: [(302, target)])
            XCTAssertEqual(RedirectServer.received[0].request.url?.absoluteString, RedirectServer.api + "/a?k=secret-value")
            XCTAssertEqual(received.request.url?.absoluteString, target)
            XCTAssertEqual(delegate.seen.last?.url?.absoluteString, target, "the delegate saw another URL")
            let lookups = MockSDKAttesterProxyController.callLog().filter { $0.hasPrefix("fetchSecureStringAndWait:") }
            XCTAssertFalse(lookups.contains("fetchSecureStringAndWait:server-key"), target)
            XCTAssertFalse(lookups.contains("fetchSecureStringAndWait:secret-value"), target)
        }
    }

    func testTheQueryIsSubstitutedIfTheURLIsTheOneThatTheAppWrote() throws {
        let url = RedirectServer.api + "/a?k=own-key"
        let received = try send(try request(url), to: [(302, url)])
        XCTAssertEqual(received.request.url?.absoluteString, RedirectServer.api + "/a?k=secret-value")
    }

    func testOnlyTheHostOfATargetIsLogged() throws {
        for target in [RedirectServer.api, RedirectServer.other] {
            try send(try request(RedirectServer.api + "/a"), to: [(302, target + "/target-path?k=target-value#target-part")])
        }
        lock.lock(); defer { lock.unlock() }
        XCTAssertTrue(lines.contains { $0.contains("other.redirect.test") })
        XCTAssertEqual(lines.filter { $0.contains("target-") }, [])
    }

    // MARK: the body

    func testATargetGetsTheCompleteBody() throws {
        for status in [307, 308] {
            for first in [RedirectServer.api + "/a", RedirectServer.other + "/a"] {
                let received = try send(try request(first, post: true), to: [(status, RedirectServer.api + "/b")])
                XCTAssertEqual(received.body, body, "\(status) \(first)")
                XCTAssertEqual(received.request.httpMethod, "POST")
                let digest = "sha-256=:" + ApproovMessageSigning.sha256(data: body).base64EncodedString() + ":"
                let firstDigest = RedirectServer.received[0].request.value(forHTTPHeaderField: "Content-Digest")
                XCTAssertEqual(firstDigest, first.hasPrefix(RedirectServer.api) ? digest : nil)
                XCTAssertEqual(received.request.value(forHTTPHeaderField: "Content-Digest"), firstDigest, "\(status) \(first)")
            }
        }
    }

    func testAnUploadTaskSendsItsBodyToTheTargetWithoutADigest() throws {
        var first = try request(RedirectServer.api + "/a")
        first.httpMethod = "POST"
        // URLSession ignores the body of this request
        first.httpBody = Data("ignored".utf8)
        let received = try send(first, to: [(307, RedirectServer.api + "/b")], upload: body)
        XCTAssertEqual(received.body, body)
        XCTAssertNotNil(received.request.value(forHTTPHeaderField: "Signature"))
        XCTAssertNil(received.request.value(forHTTPHeaderField: "Content-Digest"))
    }
}
