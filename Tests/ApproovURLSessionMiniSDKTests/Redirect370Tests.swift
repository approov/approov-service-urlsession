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
@testable import ApproovURLSessionPackage
import MockSDKTestSupport

/// Redirects and re-sent requests. On every redirect the package strips what it added, restoring a
/// substituted header to the app's placeholder if it still holds the installed value, and then treats
/// the follow-up as a brand-new request for its target. A request the package already protected, sent
/// again, is stripped the same way before it is protected afresh.
final class Redirect370Tests: XCTestCase {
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
        _ = try ApproovService.fetchSecureString(key: "own-key", newDef: "secret-value")
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        MockSDKAttesterProxyController.clearCallLog()
    }

    override func tearDown() {
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    private func redirect(to target: String, status: Int, method: String = "GET") throws -> URLRequest {
        let encoded = try XCTUnwrap(target.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/redirect-to?url=\(encoded)&status=\(status)")))
        request.httpMethod = method
        request.setValue("own-key", forHTTPHeaderField: "Api-Key")
        return request
    }

    // sends a request and returns the echo of the last hop: its headers, lower-cased, URL and method
    private func send(_ request: URLRequest) throws -> (headers: [String: String], url: String, method: String) {
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "request")
        var body: Data?
        var failure: Error?
        session.dataTask(with: request) { data, _, error in
            body = data
            failure = error
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        XCTAssertNil(failure)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(body)) as? [String: Any])
        let headers = (json["headers"] as? [String: String]) ?? [:]
        return (headers, json["url"] as? String ?? "", json["method"] as? String ?? "")
    }

    // the host of an echo endpoint from the environment, or a skip when it is not set
    private func host(_ variable: String) throws -> String {
        guard let url = ProcessInfo.processInfo.environment[variable].flatMap({ URL(string: $0) }), let host = url.host else {
            throw XCTSkip("\(variable) is not set")
        }
        return host
    }

    func testARedirectToAHostNotAddedCarriesNothingTheLayerAdded() throws {
        let target = "https://\(try host("TESTING_REPLY_URL_UNPROTECTED"))/landing?k=v"
        let echo = try send(try redirect(to: target, status: 302))
        XCTAssertEqual(echo.url, target, "the target URL was rewritten")
        XCTAssertNil(echo.headers["approov-token"])
        XCTAssertNil(echo.headers["approov-traceid"])
        XCTAssertNil(echo.headers["signature"])
        XCTAssertNil(echo.headers["signature-input"])
        XCTAssertEqual(echo.headers["api-key"], "own-key", "the placeholder was not restored for a host not added to Approov")
    }

    func testARedirectToASecretsOnlyHostGetsItsSecretsAndNoToken() throws {
        let echo = try send(try redirect(to: "https://\(try host("TESTING_REPLY_URL_PINNING_ONLY"))/landing", status: 307))
        XCTAssertNil(echo.headers["approov-token"])
        XCTAssertNil(echo.headers["signature"])
        XCTAssertEqual(echo.headers["api-key"], "secret-value")
    }

    // the same as the test above, but without a server
    func testATargetWithAnUnprotectedURLGetsItsSecretsAndNoToken() throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: base)))
        request.setValue("own-key", forHTTPHeaderField: "Api-Key")
        let first = try ApproovService.process(request, sessionConfig: nil)
        XCTAssertNotNil(first.value(forHTTPHeaderField: "Approov-Token"))
        XCTAssertNotNil(first.value(forHTTPHeaderField: "Signature"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        // URLSession gives the target the headers of the redirected request
        let task = session.dataTask(with: first)
        var target = first
        target.url = URL(string: "https://secrets.example.test/landing")
        let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(first.url), statusCode: 307, httpVersion: "HTTP/1.1",
                                                     headerFields: ["Location": "https://secrets.example.test/landing"]))
        MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            "{\"operation\": \"fetchApproovToken\", \"response\": {\"status\": \"UNPROTECTED_URL\"}}")
        let done = expectation(description: "redirect")
        var sent: URLRequest?
        PinningURLSessionDelegate(with: nil).urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: target) {
            sent = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
        XCTAssertEqual(sent?.url, target.url)
        XCTAssertNil(sent?.value(forHTTPHeaderField: "Approov-Token"))
        XCTAssertNil(sent?.value(forHTTPHeaderField: "Signature"))
        XCTAssertNil(sent?.value(forHTTPHeaderField: "Signature-Input"))
        XCTAssertEqual(sent?.value(forHTTPHeaderField: "Api-Key"), "secret-value")
    }

    func testASameOriginRedirectIsProtectedAndSignedAfresh() throws {
        let target = base + "/after-redirect"
        let echo = try send(try redirect(to: target, status: 303, method: "POST"))
        XCTAssertEqual(echo.method, "GET")
        XCTAssertNotNil(echo.headers["approov-token"])
        XCTAssertNotNil(echo.headers["signature"])
        XCTAssertEqual(echo.headers["api-key"], "secret-value")
        let fetches = MockSDKAttesterProxyController.callLog().filter { $0.hasPrefix("fetchApproovTokenAndWait:") }
        XCTAssertEqual(fetches.last, "fetchApproovTokenAndWait:" + target, "no token was fetched for the target")
        XCTAssertFalse(MockSDKAttesterProxyController.callLog().contains("fetchSecureStringAndWait:secret-value"))
    }

    // sends a request and returns the echo of the last hop as JSON
    private func sendForEcho(_ request: URLRequest) throws -> [String: Any] {
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "request")
        var body: Data?
        var failure: Error?
        session.dataTask(with: request) { data, _, error in
            body = data
            failure = error
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        XCTAssertNil(failure)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(body)) as? [String: Any])
    }

    func testABodyRedirectedWith307Or308KeepsItsContentDigest() throws {
        let body = Data("{\"amount\":42,\"to\":\"account-1\"}".utf8)
        let digest = "sha-256=:" + ApproovMessageSigning.sha256(data: body).base64EncodedString() + ":"
        for status in [307, 308] {
            var request = try redirect(to: base + "/after-redirect", status: status, method: "POST")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            let echo = try sendForEcho(request)
            let headers = (echo["headers"] as? [String: String]) ?? [:]
            XCTAssertEqual(echo["method"] as? String, "POST", "\(status)")
            XCTAssertEqual(echo["body"] as? String, String(decoding: body, as: UTF8.self), "\(status): the body was not sent")
            XCTAssertNotNil(headers["approov-token"], "\(status)")
            XCTAssertEqual(headers["content-digest"], digest, "\(status): the follow-up has no digest of its body")
            XCTAssertTrue(headers["signature-input"]?.contains("\"content-digest\"") ?? false,
                          "\(status): the signature does not cover the digest: \(headers["signature-input"] ?? "none")")
        }
    }

    func testABodyRedirectedTwiceKeepsItsContentDigest() throws {
        let body = Data("{\"amount\":9}".utf8)
        let second = try redirect(to: base + "/after-redirect", status: 308).url!.absoluteString
        var request = try redirect(to: second, status: 307, method: "POST")
        request.httpBody = body
        let echo = try sendForEcho(request)
        let headers = (echo["headers"] as? [String: String]) ?? [:]
        XCTAssertEqual(echo["url"] as? String, base + "/after-redirect")
        XCTAssertEqual(echo["body"] as? String, String(decoding: body, as: UTF8.self))
        XCTAssertEqual(headers["content-digest"],
                       "sha-256=:" + ApproovMessageSigning.sha256(data: body).base64EncodedString() + ":")
    }

    // the app's own delegate, which follows each redirect, adding a header or replacing the body stream
    private final class BodyRedirectDelegate: NSObject, URLSessionDataDelegate {
        var replacement: Data?
        var body = Data()
        var done: XCTestExpectation?
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            var followed = request
            followed.setValue("app-value", forHTTPHeaderField: "X-App")
            if let replacement {
                followed.httpBodyStream = InputStream(data: replacement)
                followed.setValue(String(replacement.count), forHTTPHeaderField: "Content-Length")
            }
            completionHandler(followed)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            body.append(data)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            done?.fulfill()
        }
    }

    private func sendThroughDelegate(_ request: URLRequest, replacement: Data?) throws -> [String: Any] {
        let delegate = BodyRedirectDelegate()
        delegate.replacement = replacement
        delegate.done = expectation(description: "request")
        let session = ApproovURLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: request).resume()
        wait(for: [delegate.done!], timeout: 20)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: delegate.body) as? [String: Any])
    }

    func testABodyRedirectedThroughTheAppsDelegateKeepsItsContentDigest() throws {
        let body = Data("{\"amount\":7}".utf8)
        var request = try redirect(to: base + "/after-redirect", status: 307, method: "POST")
        request.httpBody = body
        let echo = try sendThroughDelegate(request, replacement: nil)
        let headers = (echo["headers"] as? [String: String]) ?? [:]
        XCTAssertEqual(headers["x-app"], "app-value")
        XCTAssertEqual(echo["body"] as? String, String(decoding: body, as: UTF8.self))
        XCTAssertEqual(headers["content-digest"],
                       "sha-256=:" + ApproovMessageSigning.sha256(data: body).base64EncodedString() + ":")
    }

    func testABodyStreamTheAppsDelegateReplacedIsNotDigestedAsTheOldBody() throws {
        let body = Data("{\"amount\":7}".utf8)
        let replacement = Data("{\"amount\":8}".utf8)
        var request = try redirect(to: base + "/after-redirect", status: 307, method: "POST")
        request.httpBody = body
        let echo = try sendThroughDelegate(request, replacement: replacement)
        let headers = (echo["headers"] as? [String: String]) ?? [:]
        XCTAssertEqual(echo["body"] as? String, String(decoding: replacement, as: UTF8.self))
        XCTAssertNotNil(headers["signature"])
        XCTAssertNil(headers["content-digest"], "a stream the package cannot read was given a digest")
    }

    func testABodyRedirectedWith303HasNoContentDigest() throws {
        var request = try redirect(to: base + "/after-redirect", status: 303, method: "POST")
        request.httpBody = Data("{\"amount\":42}".utf8)
        let echo = try sendForEcho(request)
        let headers = (echo["headers"] as? [String: String]) ?? [:]
        XCTAssertEqual(echo["method"] as? String, "GET")
        XCTAssertNil(headers["content-digest"], "a GET without a body carries the digest of the POST body")
        XCTAssertNotNil(headers["signature"])
    }

    func testARequestSentAgainIsStrippedAndProtectedAfresh() throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/a")))
        request.setValue("own-key", forHTTPHeaderField: "Api-Key")
        let first = processed(request, sessionConfig: nil)
        XCTAssertEqual(first.request.value(forHTTPHeaderField: "Api-Key"), "secret-value")
        MockSDKAttesterProxyController.clearCallLog()
        let again = processed(first.request, sessionConfig: nil)
        XCTAssertEqual(again.request.value(forHTTPHeaderField: "Api-Key"), "secret-value")
        XCTAssertEqual(MockSDKAttesterProxyController.callLog().filter { $0.hasPrefix("fetchSecureStringAndWait:") },
                       ["fetchSecureStringAndWait:own-key"], "the secret was looked up as a key")
        XCTAssertNotEqual(again.request.value(forHTTPHeaderField: "Approov-Token"), first.request.value(forHTTPHeaderField: "Approov-Token"))
    }

    func testAHeaderTheAppChangedIsKept() throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/a")))
        request.setValue("own-key", forHTTPHeaderField: "Api-Key")
        var protected = processed(request, sessionConfig: nil).request
        protected.setValue("another-key", forHTTPHeaderField: "Api-Key")
        let stripped = ApproovService.stripProtection(protected)
        XCTAssertEqual(stripped.value(forHTTPHeaderField: "Api-Key"), "another-key")
        XCTAssertNil(stripped.value(forHTTPHeaderField: "Approov-Token"))
        XCTAssertNil(stripped.value(forHTTPHeaderField: "Signature"))
    }

    func testASubstitutedQueryIsRestored() throws {
        ApproovService.addSubstitutionQueryParam(key: "k")
        let request = URLRequest(url: try XCTUnwrap(URL(string: base + "/a?k=own-key")))
        let protected = processed(request, sessionConfig: nil).request
        XCTAssertEqual(protected.url?.absoluteString, base + "/a?k=secret-value")
        XCTAssertEqual(ApproovService.stripProtection(protected).url?.absoluteString, base + "/a?k=own-key")
        var target = protected
        target.url = URL(string: base + "/b?k=secret-value")
        let built = ApproovService.redirectRequest(target, record: ApproovService.protectionRecord(of: protected), sessionConfig: nil)
        XCTAssertEqual(ApproovService.stripProtection(built).url?.absoluteString, base + "/b?k=secret-value",
                       "a URL the server sent was rewritten")
    }

    func testASubstitutedQueryIsRestoredInAURLThatTheAppChanged() throws {
        ApproovService.addSubstitutionQueryParam(key: "k")
        ApproovService.addSubstitutionQueryParam(key: "j")
        _ = try ApproovService.fetchSecureString(key: "two-key", newDef: "a%2Fb")
        let request = URLRequest(url: try XCTUnwrap(URL(string: base + "/a?x=1&k=own%2Dkey&j=two-key&k=last")))
        let protected = processed(request, sessionConfig: nil).request
        XCTAssertEqual(protected.url?.absoluteString, base + "/a?x=1&k=secret-value&j=a%2Fb&k=last")
        // each URL that the app sets, and the one that the package starts from
        let site: String = base
        let changes: [(String, String)] = [
            ("\(site)/a?x=1&k=secret-value&j=a%2Fb&k=last&retry=1", "\(site)/a?x=1&k=own%2Dkey&j=two-key&k=last&retry=1"),
            ("http://other.example.com/b?k=secret-value", "http://other.example.com/b?k=own%2Dkey"),
            ("\(site)/a?k=new&k=secret-value#k=secret-value", "\(site)/a?k=new&k=own%2Dkey#k=secret-value"),
            ("\(site)/a?j=a/b&x=secret-value", "\(site)/a?j=two-key&x=secret-value"),
            ("\(site)/a?k=third-key", "\(site)/a?k=third-key"),
            ("\(site)/a", "\(site)/a"),
        ]
        for (changed, expected) in changes {
            var again = protected
            again.url = try XCTUnwrap(URL(string: changed))
            XCTAssertEqual(ApproovService.stripProtection(again).url?.absoluteString, expected)
        }
        MockSDKAttesterProxyController.clearCallLog()
        var retry = protected
        retry.url = try XCTUnwrap(URL(string: changes[0].0))
        XCTAssertEqual(try ApproovService.signRequest(retry).url?.absoluteString, changes[0].0)
        XCTAssertEqual(Set(MockSDKAttesterProxyController.callLog().filter { $0.hasPrefix("fetchSecureStringAndWait:") }),
                       ["fetchSecureStringAndWait:own-key", "fetchSecureStringAndWait:two-key"])
    }

    // a request that the package protected, with a placeholder and a header of the app
    private func protectedRequest() throws -> URLRequest {
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/a")))
        request.setValue("own-key", forHTTPHeaderField: "Api-Key")
        request.setValue("app-value", forHTTPHeaderField: "X-App")
        let protected = try ApproovService.signRequest(request)
        XCTAssertEqual(protected.value(forHTTPHeaderField: "Api-Key"), "secret-value")
        XCTAssertNotNil(protected.value(forHTTPHeaderField: "Approov-Token"))
        return protected
    }

    func testAProtectedRequestSentAgainToAnExcludedURLIsAsTheAppWroteIt() throws {
        let excluded = "https://excluded.redirect.test/a"
        ApproovService.addExclusionURLRegex(urlRegex: "^https://excluded\\.redirect\\.test/")
        let written = ["Api-Key": "own-key", "X-App": "app-value"]
        for url in [excluded, base + "/a"] {
            var again = try protectedRequest()
            again.url = URL(string: url)
            if url != excluded { ApproovService.addExclusionURLRegex(urlRegex: "^" + NSRegularExpression.escapedPattern(for: base)) }
            XCTAssertEqual(try ApproovService.signRequest(again).allHTTPHeaderFields, written, url)
        }
        ApproovService.removeExclusionURLRegex(urlRegex: "^" + NSRegularExpression.escapedPattern(for: base))

        // the same through a session
        var again = try protectedRequest()
        again.url = URL(string: excluded)
        RedirectServer.locations = []
        RedirectServer.received = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectServer.self]
        let session = ApproovURLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "request")
        session.dataTask(with: again) { _, _, error in XCTAssertNil(error); done.fulfill() }.resume()
        wait(for: [done], timeout: 20)
        let received = try XCTUnwrap(RedirectServer.received.first?.request)
        XCTAssertEqual(received.value(forHTTPHeaderField: "Api-Key"), "own-key")
        XCTAssertEqual(received.value(forHTTPHeaderField: "X-App"), "app-value")
        for header in ["Approov-Token", "Approov-Status", "Approov-TraceID", "Signature", "Signature-Input"] {
            XCTAssertNil(received.value(forHTTPHeaderField: header), header)
        }
    }

    func testAProtectedRequestSentAgainWithoutProtectionIsAsTheAppWroteIt() throws {
        let protected = try protectedRequest()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        try ApproovService.initialize(config: "", comment: nil)
        XCTAssertEqual(try ApproovService.signRequest(protected).allHTTPHeaderFields, ["Api-Key": "own-key", "X-App": "app-value"])
    }

    // the app's own delegate, which sees each redirect and follows it, adding a header of its own
    private final class RedirectingDelegate: NSObject, URLSessionDataDelegate {
        var seen: URLRequest?
        var body = Data()
        var done: XCTestExpectation?
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            seen = request
            var followed = request
            followed.setValue("app-value", forHTTPHeaderField: "X-App")
            completionHandler(followed)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            body.append(data)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            done?.fulfill()
        }
    }

    func testTheAppsRedirectDelegateSeesTheStrippedRequestAndItsChoiceIsProtected() throws {
        let delegate = RedirectingDelegate()
        delegate.done = expectation(description: "request")
        let session = ApproovURLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: try redirect(to: base + "/after-redirect", status: 302)).resume()
        wait(for: [delegate.done!], timeout: 20)
        let seen = try XCTUnwrap(delegate.seen)
        XCTAssertNil(seen.value(forHTTPHeaderField: "Approov-Token"), "the app's delegate saw the package's token")
        XCTAssertEqual(seen.value(forHTTPHeaderField: "Api-Key"), "own-key", "the app's delegate saw the secret")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: delegate.body) as? [String: Any])
        let headers = (json["headers"] as? [String: String]) ?? [:]
        XCTAssertNotNil(headers["approov-token"])
        XCTAssertEqual(headers["api-key"], "secret-value")
        XCTAssertEqual(headers["x-app"], "app-value")
    }

    // MARK: a redirect the package refuses, and redirects decided by a task delegate

    // lets the first request go ahead, and stops the redirect follow-up
    private func stopTheFollowUp() {
        ApproovService.setRequestDecider { _ in
            ApproovService.setRequestDecider { _ in .fail }
            return .proceed
        }
    }

    private func isStopped(_ error: Error?) -> Bool {
        guard case .fetchStatusError(_, .success)? = error as? ApproovError else {
            return false
        }
        return true
    }

    // a task delegate that follows every redirect with the request it is given, and records it
    private final class RedirectFollowingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        var seen: URLRequest?

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            seen = request
            completionHandler(request)
        }
    }

    private func echoHeaders(_ data: Data) throws -> [String: String] {
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return (json["headers"] as? [String: String]) ?? [:]
    }

    func testARefusedRedirectReportsTheDecisionToACompletionHandler() throws {
        stopTheFollowUp()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = ApproovURLSession(configuration: .ephemeral, delegate: nil, delegateQueue: queue)
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "request")
        var failure: Error?
        var response: URLResponse?
        var onQueue = false
        session.dataTask(with: try redirect(to: base + "/after-redirect", status: 302)) { _, received, error in
            onQueue = OperationQueue.current === queue
            response = received
            failure = error
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        XCTAssertTrue(isStopped(failure), "got \(String(describing: failure))")
        XCTAssertNil(response, "the redirect response was delivered as the result")
        XCTAssertTrue(onQueue, "the completion handler did not run on the session's delegate queue")
    }

    func testARefusedRedirectReportsTheDecisionToAnAsyncCaller() async throws {
        stopTheFollowUp()
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            let (_, response) = try await session.dataWithApproov(for: try redirect(to: base + "/after-redirect", status: 302))
            XCTFail("the refused redirect succeeded with \(response)")
        } catch {
            XCTAssertTrue(isStopped(error), "got \(error)")
        }
    }

    func testATaskDelegateThatFollowsARedirectGetsItProtectedAfresh() async throws {
        let target = "https://\(try host("TESTING_REPLY_URL_UNPROTECTED"))/landing"
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let delegate = RedirectFollowingDelegate()
        let (data, _) = try await session.dataWithApproov(for: try redirect(to: target, status: 302), delegate: delegate)
        let headers = try echoHeaders(data)
        XCTAssertNil(headers["approov-token"])
        XCTAssertNil(headers["approov-traceid"])
        XCTAssertNil(headers["signature"])
        XCTAssertNil(headers["signature-input"])
        XCTAssertEqual(headers["api-key"], "own-key", "the secret reached a host not added to Approov")
        XCTAssertNotNil(delegate.seen, "the task delegate was not asked about the redirect")
        XCTAssertNil(delegate.seen?.value(forHTTPHeaderField: "Approov-Token"), "the delegate saw the token")
        XCTAssertEqual(delegate.seen?.value(forHTTPHeaderField: "Api-Key"), "own-key", "the delegate saw the secret")
    }

    func testAClassicTaskWithARedirectDelegateIsRejected() throws {
        let target = "https://\(try host("TESTING_REPLY_URL_UNPROTECTED"))/landing"
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let delegate = RedirectFollowingDelegate()
        let done = expectation(description: "request")
        var failure: Error?
        let task = session.dataTask(with: try redirect(to: target, status: 302)) { _, _, error in
            failure = error
            done.fulfill()
        }
        task.delegate = delegate
        task.resume()
        wait(for: [done], timeout: 20)
        XCTAssertNotNil(failure, "a task delegate decided a redirect the package must protect")
        XCTAssertNil(delegate.seen, "the request was sent")
    }

    func testAPlaceholderIsRestoredAfterTheAppWritesTheParameterNameInAnotherForm() throws {
        ApproovService.addSubstitutionQueryParam(key: "%6B")
        let request = URLRequest(url: try XCTUnwrap(URL(string: base + "/a?%6B=own-key")))
        var retry = try ApproovService.signRequest(request)
        XCTAssertEqual(retry.url?.query, "%6B=secret-value")
        var parts = try XCTUnwrap(URLComponents(url: try XCTUnwrap(retry.url), resolvingAgainstBaseURL: false))
        parts.host = "other.example.test"
        parts.queryItems = try XCTUnwrap(parts.queryItems) + [URLQueryItem(name: "retry", value: "1")]
        retry.url = try XCTUnwrap(parts.url)
        ApproovService.addExclusionURLRegex(urlRegex: #"^https://other\.example\.test/"#)
        let result = try ApproovService.signRequest(retry)
        XCTAssertEqual(result.url?.query, "k=own-key&retry=1")
    }

    func testAnExactParameterNameIsRestoredBeforeAnEqualDecodedName() throws {
        _ = try ApproovService.fetchSecureString(key: "second-key", newDef: "secret-value")
        ApproovService.addSubstitutionQueryParam(key: "%6B")
        ApproovService.addSubstitutionQueryParam(key: "k")
        for query in ["%6B=own-key&k=second-key", "k=second-key&%6B=own-key"] {
            var retry = try ApproovService.signRequest(URLRequest(url: try XCTUnwrap(URL(string: base + "/a?" + query))))
            XCTAssertEqual(retry.url?.query?.components(separatedBy: "secret-value").count, 3)
            retry.url = URL(string: try XCTUnwrap(retry.url?.absoluteString) + "&retry=1")
            ApproovService.addExclusionURLRegex(urlRegex: "retry=1")
            XCTAssertEqual(try ApproovService.signRequest(retry).url?.query, query + "&retry=1")
            ApproovService.removeExclusionURLRegex(urlRegex: "retry=1")
        }
    }
}
