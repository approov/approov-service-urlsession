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

final class EventDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    var redirects: [URLRequest] = []
    var follows = true
    var invalidations = 0
    var bytes = 0
    var isSlow = false
    var onComplete: ((URLSessionTask, Error?) -> Void)?
    var onInvalid: (() -> Void)?

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        redirects.append(request)
        completionHandler(follows ? request : nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        bytes += data.count
        // about 10 MB in a second
        if isSlow { Thread.sleep(forTimeInterval: Double(data.count) / 10_000_000) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { onComplete?(task, error) }
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) { invalidations += 1; onInvalid?() }
}

// a task delegate that would decide server trust or a redirect
final class DecidingDelegate: NSObject, URLSessionTaskDelegate {
    private let decided: Selector
    var isAsked = false
    init(_ decided: Selector) { self.decided = decided }

    static let trust = #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))
    static let redirect = #selector(URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:))

    override func responds(to selector: Selector!) -> Bool {
        return selector == decided || (super.responds(to: selector) && ![DecidingDelegate.trust, DecidingDelegate.redirect].contains(selector))
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        isAsked = true
        completionHandler(.useCredential, challenge.protectionSpace.serverTrust.map { URLCredential(trust: $0) })
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        isAsked = true
        completionHandler(request)
    }
}

/// The set-up for the tests of sessions, with a server in the process.
class SessionTestCase: XCTestCase {
    let wrongPin = Data(repeating: 7, count: 32).base64EncodedString()
    private var lines: [(ApproovLogLevel, String)] = []
    let lock = NSLock()

    override func setUpWithError() throws {
        try super.setUpWithError()
        RedirectServer.locations = []
        RedirectServer.received = []
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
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

    func initialize(hosts: [String] = ["api.redirect.test"], pins: [String: String] = [:]) throws {
        let domains = hosts.map { "\"\($0)\"" }.joined(separator: ", ")
        let pinned = pins.map { "\"\($0.key)\": [\"\($0.value)\"]" }.joined(separator: ", ")
        MockSDKAttesterProxyController.loadScenarioJSON("{\"activeCase\": \"t\", \"cases\": {\"t\": {\"protectedDomains\": [\(domains)], "
            + "\"pins\": {\"public-key-sha256\": {\(pinned)}}}}}")
        try ApproovService.initialize(config: testAccountID, comment: nil)
    }

    var errors: [String] { lock.lock(); defer { lock.unlock() }; return lines.filter { $0.0 == .error }.map { $0.1 } }

    func serverConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectServer.self] + (configuration.protocolClasses ?? [])
        return configuration
    }

    func request(_ url: String = RedirectServer.api + "/a", method: String = "GET") throws -> URLRequest {
        var request = URLRequest(url: try XCTUnwrap(URL(string: url)))
        request.httpMethod = method
        return request
    }

    // the address of a server whose certificate no pin matches
    func pinnedBase() throws -> URL {
        let base = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"].flatMap { URL(string: $0) })
        let host = try XCTUnwrap(base.host)
        try initialize(hosts: [host], pins: [host: wrongPin])
        return base
    }
}

/// A session that sends its requests itself, as on watchOS. The app signs each request.
final class DirectSession400Tests: SessionTestCase {
    private func direct(_ configuration: URLSessionConfiguration = .ephemeral, _ delegate: URLSessionDelegate?) -> URLSession {
        return ApproovService.makeDirectSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    private let added = ["Approov-Token", "Approov-TraceID", "Approov-Status", "Signature", "Signature-Input", "Content-Digest"]

    // The server in the process has no TLS, so the test signs a request for a host with TLS, and then sends it to
    // the server.
    func testADirectSessionSendsASignedRequestAndItsRedirectTargetGetsNothing() throws {
        try initialize()
        _ = try ApproovService.fetchSecureString(key: "own-key", newDef: "secret-value")
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        let other = try LocalServer { _ in LocalServer.Response() }
        defer { other.stop() }
        for status in [302, 307] {
            for hasDelegate in [true, false] {
                let name = "\(status), delegate: \(hasDelegate)"
                let server = try LocalServer { request in
                    guard request.path != "/c" else {
                        return LocalServer.Response(status: status, headers: [("Location", other.url + "/d")])
                    }
                    return LocalServer.Response(status: status, headers: [("Location", "/c")])
                }
                defer { server.stop() }
                let delegate = EventDelegate()
                let session = ApproovService.makeDirectSession(configuration: .ephemeral, delegate: hasDelegate ? delegate : nil, delegateQueue: nil)
                defer { session.invalidateAndCancel() }
                var sent = try request(method: "POST")
                sent.httpBody = Data("{}".utf8)
                sent.setValue("own-key", forHTTPHeaderField: "Api-Key")
                var signed = try ApproovService.signRequest(sent, sessionConfig: session.configuration)
                XCTAssertTrue(try verifiedComponents(signed).contains("content-digest"), name)
                signed.url = URL(string: server.url + "/b")
                let done = expectation(description: name)
                session.dataTask(with: signed) { _, _, error in XCTAssertNil(error, name); done.fulfill() }.resume()
                wait(for: [done], timeout: 10)
                let first = try XCTUnwrap(server.requests.first, name)
                XCTAssertEqual(first.method, "POST")
                XCTAssertEqual(first.body, sent.httpBody)
                for header in ["Approov-Token", "Signature", "Signature-Input", "Content-Digest", "Api-Key"] {
                    XCTAssertEqual(first.headers[header.lowercased()], signed.value(forHTTPHeaderField: header), "\(name): \(header)")
                }
                XCTAssertEqual(first.headers["api-key"], "secret-value", name)
                let targets = server.requests.dropFirst() + [try XCTUnwrap(other.requests.last, name)]
                XCTAssertEqual(targets.map { $0.path }, ["/c", "/d"], name)
                for target in targets {
                    for header in added { XCTAssertNil(target.headers[header.lowercased()], "\(name): \(header)") }
                    XCTAssertEqual(target.headers["api-key"], "own-key", name)
                }
                XCTAssertEqual(delegate.redirects.count, hasDelegate ? 2 : 0, name)
                for request in delegate.redirects {
                    for header in added { XCTAssertNil(request.value(forHTTPHeaderField: header), "\(name): \(header)") }
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Api-Key"), "own-key", name)
                }
            }
        }
    }

    func testADirectSessionAddsNothingItself() async throws {
        try initialize()
        let session = direct(serverConfiguration(), nil)
        defer { session.invalidateAndCancel() }
        _ = try await session.data(for: request())
        for header in added { XCTAssertNil(RedirectServer.received.first?.request.value(forHTTPHeaderField: header), header) }
    }

    func testADirectSessionCancelsATaskWhoseDelegateWouldDecide() async throws {
        try initialize()
        let signed = try ApproovService.signRequest(try request())
        for (selector, sent, isCancelled) in [(DecidingDelegate.trust, try request(), true), (DecidingDelegate.trust, signed, true),
                                              (DecidingDelegate.redirect, signed, true), (DecidingDelegate.redirect, try request(), false)] {
            for isAsync in [true, false] {
                RedirectServer.received = []
                let session = direct(serverConfiguration(), nil)
                defer { session.invalidateAndCancel() }
                let own = DecidingDelegate(selector)
                var failure: Error?
                if isAsync {
                    do { _ = try await session.data(for: sent, delegate: own) } catch { failure = error }
                } else {
                    let done = expectation(description: "request")
                    let task = session.dataTask(with: sent) { failure = $2; done.fulfill() }
                    // after the task is made and before it runs
                    task.delegate = own
                    task.resume()
                    await fulfillment(of: [done], timeout: 10)
                }
                XCTAssertEqual((failure as? URLError)?.code, isCancelled ? .cancelled : nil, "\(selector) async: \(isAsync)")
                XCTAssertEqual(RedirectServer.received.count, isCancelled ? 0 : 1, "\(selector) async: \(isAsync)")
            }
        }
        XCTAssertTrue(errors.contains { $0.contains("api.redirect.test") && $0.contains("delegate of the task") }, "\(errors)")
    }

    func testADirectSessionReportsARefusedConnectionToItsDelegate() throws {
        let base = try pinnedBase()
        let delegate = EventDelegate()
        let session = direct(.ephemeral, delegate)
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "refused")
        var code: URLError.Code?
        delegate.onComplete = { code = ($1 as? URLError)?.code; done.fulfill() }
        session.dataTask(with: base).resume()
        wait(for: [done], timeout: 10)
        XCTAssertEqual(code, .serverCertificateUntrusted)
        XCTAssertTrue(errors.contains { $0.contains(base.host ?? "-") })
    }

    // on watchOS, makeSession gives this kind of session
    func testTheSessionOfThePlatform() throws {
        let session = ApproovService.makeSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        #if os(watchOS)
        XCTAssertTrue(session.delegate is ApproovDirectSessionDelegate)
        #else
        XCTAssertTrue(session.delegate is ApproovProtectedSessionDelegate)
        #endif
    }
}
