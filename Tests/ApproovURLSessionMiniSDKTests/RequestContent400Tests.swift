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
import ObjectiveC
import Approov
@testable import ApproovURLSessionPackage
import MockSDKTestSupport

/// What a request carries for each token fetch status. No status fails a request.
final class RequestContent400Tests: XCTestCase {
    private var base: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        base = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
        try ApproovService.initialize(config: testAccountID, comment: nil)
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        ApproovService.addSubstitutionQueryParam(key: "k")
        _ = try ApproovService.fetchSecureString(key: "own-key", newDef: "secret-value")
        MockSDKAttesterProxyController.clearCallLog()
    }

    override func tearDown() {
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    private func nextToken(_ status: String, token: String = "", traceID: String = "trace-1") {
        MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            "{\"operation\": \"fetchApproovToken\", \"response\": {\"status\": \"\(status)\", \"token\": \"\(token)\", \"traceID\": \"\(traceID)\"}}")
    }

    // a request with a placeholder in a header and in the query
    private func placeholders(_ base: String) throws -> URLRequest {
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/a?k=own-key")))
        request.setValue("own-key", forHTTPHeaderField: "Api-Key")
        return request
    }

    private func update(_ request: URLRequest, isCancelled: @escaping () -> Bool = { false }) -> ProcessedRequest {
        return processed(request, sessionConfig: nil, isCancelled: isCancelled)
    }

    private func fetches(_ prefix: String) -> [String] {
        return MockSDKAttesterProxyController.callLog().filter { $0.hasPrefix(prefix) }
    }

    // not REJECTED: the token fetch of an app that fails attestation gives SUCCESS
    private let failures = ["NO_NETWORK", "POOR_NETWORK", "UNTRUSTED_NETWORK", "NO_APPROOV_SERVICE", "DISABLED",
                            "INTERNAL_ERROR", "NOT_INITIALIZED"]

    // MARK: one case for each kind of request

    func testSuccessAddsTheTokenStatusTraceAndSecureStrings() throws {
        nextToken("SUCCESS", token: "the-token")
        let response = update(try placeholders(base))
        XCTAssertNil(response.error)
        XCTAssertEqual(response.request.value(forHTTPHeaderField: "Approov-Token"), "the-token")
        XCTAssertEqual(response.request.value(forHTTPHeaderField: "Approov-Status"), "SUCCESS")
        XCTAssertEqual(response.request.value(forHTTPHeaderField: "Approov-TraceID"), "trace-1")
        XCTAssertEqual(response.request.value(forHTTPHeaderField: "Api-Key"), "secret-value")
        XCTAssertEqual(response.request.url?.absoluteString, base + "/a?k=secret-value")
    }

    func testUnprotectedURLAddsOnlyTheSecureStrings() throws {
        nextToken("UNPROTECTED_URL")
        let response = update(try placeholders(base))
        XCTAssertNil(response.error)
        XCTAssertEqual(response.request.allHTTPHeaderFields, ["Api-Key": "secret-value"])
        XCTAssertEqual(response.request.url?.absoluteString, base + "/a?k=secret-value")
    }

    func testUnknownURLAndBadURLAddNothing() throws {
        let request = try placeholders(base)
        for status in ["UNKNOWN_URL", "BAD_URL"] {
            nextToken(status)
            let response = update(request)
            XCTAssertNil(response.error, status)
            XCTAssertEqual(response.request, request, status)
        }
        XCTAssertEqual(fetches("fetchSecureStringAndWait:"), [])
    }

    func testAnyOtherStatusForAnAPIDomainAddsTheStatusAndTraceHeaders() throws {
        for status in failures {
            nextToken(status)
            let response = update(try placeholders(base))
            XCTAssertNil(response.error, status)
            XCTAssertEqual(response.request.allHTTPHeaderFields,
                           ["Api-Key": "own-key", "Approov-Status": status, "Approov-TraceID": "trace-1"], status)
            XCTAssertEqual(response.request.url?.absoluteString, base + "/a?k=own-key", status)
        }
        XCTAssertEqual(fetches("fetchSecureStringAndWait:"), [])
    }

    func testAnyOtherStatusForAnotherHostAddsNothing() throws {
        let request = try placeholders("https://unlisted.example.com")
        for status in failures {
            nextToken(status)
            let response = update(request)
            XCTAssertNil(response.error, status)
            XCTAssertEqual(response.request, request, status)
        }
    }

    func testARequestThatIsNotHTTPSGetsNothing() throws {
        let request = try placeholders(base.replacingOccurrences(of: "https://", with: "http://"))
        for status in ["SUCCESS", "UNPROTECTED_URL", "NO_NETWORK", "BAD_URL"] {
            nextToken(status)
            let response = update(request)
            XCTAssertNil(response.error, status)
            XCTAssertEqual(response.request, request, status)
        }
        XCTAssertEqual(fetches("fetchSecureStringAndWait:"), [])
    }

    // MARK: no fetch

    func testNoFetchForARequestThatIsNotHTTPSToAnotherHost() throws {
        let request = try placeholders("http://unlisted.example.com")
        XCTAssertEqual(update(request).request, request)
        XCTAssertEqual(MockSDKAttesterProxyController.callLog(), [])
    }

    func testNoFetchForAnExcludedRequest() throws {
        ApproovService.addExclusionURLRegex(urlRegex: "^" + NSRegularExpression.escapedPattern(for: base) + "/a")
        let request = try placeholders(base)
        XCTAssertEqual(update(request).request, request)
        XCTAssertEqual(MockSDKAttesterProxyController.callLog(), [])
    }

    func testNoFetchBeforeInitializeAndInBypassMode() throws {
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        let request = try placeholders(base)
        XCTAssertEqual(update(request).request, request)
        try ApproovService.initialize(config: "", comment: nil)
        XCTAssertEqual(update(request).request, request)
        XCTAssertEqual(MockSDKAttesterProxyController.callLog(), [])
    }

    // MARK: headers

    func testTheStatusHeaderCanBeRenamedAndTurnedOff() throws {
        XCTAssertEqual(ApproovService.getStatusHeader(), "Approov-Status")
        ApproovService.setStatusHeader(header: "X-Status")
        XCTAssertEqual(ApproovService.getStatusHeader(), "X-Status")
        nextToken("NO_NETWORK")
        let renamed = update(try placeholders(base)).request
        XCTAssertEqual(renamed.value(forHTTPHeaderField: "X-Status"), "NO_NETWORK")
        XCTAssertNil(renamed.value(forHTTPHeaderField: "Approov-Status"))
        ApproovService.setStatusHeader(header: nil)
        XCTAssertNil(ApproovService.getStatusHeader())
        let off = update(try placeholders(base)).request
        XCTAssertNotNil(off.value(forHTTPHeaderField: "Approov-Token"))
        XCTAssertNil(off.value(forHTTPHeaderField: "X-Status"))
        XCTAssertNil(off.value(forHTTPHeaderField: "Approov-Status"))
    }

    func testNoHeaderIsSentEmpty() throws {
        nextToken("SUCCESS", token: "", traceID: "")
        // the test SDK can make a token of its own in place of an empty one, so its result gives none
        let result = Approov.fetchTokenAndWait(base)
        let method = try XCTUnwrap(class_getInstanceMethod(object_getClass(result), NSSelectorFromString("token")))
        let empty: @convention(block) (AnyObject) -> NSString = { _ in "" }
        let original = method_setImplementation(method, imp_implementationWithBlock(empty))
        defer { method_setImplementation(method, original) }
        nextToken("SUCCESS", token: "", traceID: "")
        let response = update(try placeholders(base))
        XCTAssertNil(response.request.value(forHTTPHeaderField: "Approov-Token"))
        XCTAssertNil(response.request.value(forHTTPHeaderField: "Approov-TraceID"))
        XCTAssertEqual(response.request.value(forHTTPHeaderField: "Approov-Status"), "SUCCESS")
    }

    func testATokenHeaderTheAppSetStaysWithoutAToken() throws {
        ApproovService.setTokenHeader(header: "Authorization", prefix: "Bearer ")
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/a")))
        request.setValue("Bearer app-token", forHTTPHeaderField: "Authorization")
        nextToken("NO_NETWORK")
        XCTAssertEqual(update(request).request.value(forHTTPHeaderField: "Authorization"), "Bearer app-token")
        nextToken("SUCCESS", token: "the-token")
        XCTAssertEqual(update(request).request.value(forHTTPHeaderField: "Authorization"), "Bearer the-token")
    }

    func testASecureStringReplacesAHeaderOfTheSameName() throws {
        // the package sets its own headers first, then the secure strings
        ApproovService.setTraceIDHeader(header: "Api-Key")
        nextToken("SUCCESS", token: "the-token")
        XCTAssertEqual(update(try placeholders(base)).request.value(forHTTPHeaderField: "Api-Key"), "secret-value")
    }

    // MARK: cancellation

    func testARequestCancelledDuringTheTokenFetchStops() throws {
        let response = update(try placeholders(base)) { !self.fetches("fetchApproovTokenAndWait:").isEmpty }
        XCTAssertEqual((response.error as? URLError)?.code, .cancelled)
        XCTAssertEqual(fetches("fetchSecureStringAndWait:"), [])
    }

    func testARequestCancelledDuringASecureStringFetchStops() throws {
        let response = update(try placeholders(base)) { !self.fetches("fetchSecureStringAndWait:").isEmpty }
        XCTAssertEqual((response.error as? URLError)?.code, .cancelled)
        XCTAssertEqual(fetches("fetchSecureStringAndWait:").count, 1, "the second secure string was looked up")
    }

    func testATaskCancelledDuringItsTokenFetchFailsAsCancelled() throws {
        ApproovService.setBindingHeader(header: "Authorization")
        var request = try placeholders(base)
        request.setValue("user", forHTTPHeaderField: "Authorization")
        let session = ApproovService.makeSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "request")
        var body: Data?
        var failure: Error?
        // the binding lock holds the token fetch until the task is cancelled
        ApproovService.bindingLock.lock()
        let task = session.dataTask(with: request) { data, _, error in
            body = data
            failure = error
            done.fulfill()
        }
        task.resume()
        Thread.sleep(forTimeInterval: 0.3)
        task.cancel()
        ApproovService.bindingLock.unlock()
        wait(for: [done], timeout: 20)
        XCTAssertNil(body)
        XCTAssertEqual((failure as? URLError)?.code, .cancelled)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(fetches("fetchSecureStringAndWait:"), [], "a cancelled request was processed further")
    }

    // MARK: sent requests

    func testAFailedTokenFetchSendsTheRequestWithItsStatus() throws {
        let session = ApproovService.makeSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        nextToken("NO_NETWORK")
        let done = expectation(description: "request")
        var body: Data?
        session.dataTask(with: try placeholders(base)) { data, _, _ in
            body = data
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(body)) as? [String: Any])
        let headers = try XCTUnwrap(json["headers"] as? [String: String])
        XCTAssertEqual(headers["approov-status"], "NO_NETWORK")
        XCTAssertEqual(headers["approov-traceid"], "trace-1")
        XCTAssertNil(headers["approov-token"])
        XCTAssertEqual(headers["api-key"], "own-key")
    }
}
