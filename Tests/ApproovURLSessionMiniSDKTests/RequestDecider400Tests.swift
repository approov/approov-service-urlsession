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
import Combine
import Foundation
import Approov
@testable import ApproovURLSessionPackage
import MockSDKTestSupport

/// The request decider: what it gets, when the package calls it, and what a decision to fail does.
final class RequestDecider400Tests: XCTestCase {
    private var base: String!

    // the outcomes a decider got, from any thread
    private final class Outcomes: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [ApproovRequestOutcome] = []
        func add(_ outcome: ApproovRequestOutcome) { lock.lock(); stored.append(outcome); lock.unlock() }
        var all: [ApproovRequestOutcome] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        base = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
        try ApproovService.initialize(config: testAccountID, comment: nil)
        _ = try ApproovService.fetchSecureString(key: "own-key", newDef: "secret-value")
        MockSDKAttesterProxyController.clearCallLog()
    }

    override func tearDown() {
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    private func nextToken(_ status: String, arc: String = "ARC1") {
        MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            "{\"operation\": \"fetchApproovToken\", \"response\": {\"status\": \"\(status)\", \"arc\": \"\(arc)\"}}")
    }

    private func record(_ decision: ApproovDecision = .proceed) -> Outcomes {
        let outcomes = Outcomes()
        ApproovService.setRequestDecider { outcome in
            outcomes.add(outcome)
            return decision
        }
        return outcomes
    }

    private func request(_ url: String) throws -> URLRequest {
        return URLRequest(url: try XCTUnwrap(URL(string: url)))
    }

    // the message and status of the error a stopped request fails with
    private func stopped(_ error: Error?) -> (kind: String, message: String, status: ApproovTokenFetchStatus)? {
        switch error as? ApproovError {
        case let .networkingError(message, status)?: return ("networking", message, status)
        case let .fetchStatusError(message, status)?: return ("fetchStatus", message, status)
        default: return nil
        }
    }

    // MARK: the outcome

    func testTheOutcomeHasTheHostStatusARCAndPlaceholders() throws {
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        ApproovService.addSubstitutionHeader(header: "X-Jwt", prefix: nil)
        ApproovService.addSubstitutionQueryParam(key: "k")
        let outcomes = record()
        let host = try XCTUnwrap(URL(string: base)?.host)
        var sent = try request(base + "/a?k=missing")
        sent.setValue("own-key", forHTTPHeaderField: "Api-Key")
        sent.setValue("not a key", forHTTPHeaderField: "X-Jwt")
        nextToken("SUCCESS")
        _ = try ApproovService.signRequest(sent)
        let outcome = try XCTUnwrap(outcomes.all.first)
        XCTAssertEqual(outcomes.all.count, 1)
        XCTAssertEqual(outcome.host, host)
        XCTAssertEqual(outcome.tokenFetchStatus, .success)
        XCTAssertEqual(outcome.arc, "ARC1")
        XCTAssertEqual(outcome.placeholders.map { $0.kind }, [.header, .queryParameter])
        XCTAssertEqual(outcome.placeholders.map { $0.name }, ["Api-Key", "k"])
        XCTAssertEqual(outcome.placeholders.map { $0.status }, [.success, .unknownKey])
    }

    func testTheHostOfTheOutcomeIsInLowerCaseWithoutATrailingDot() throws {
        let outcomes = record()
        let host = try XCTUnwrap(URL(string: base)?.host)
        nextToken("NO_NETWORK")
        _ = try ApproovService.signRequest(try request("https://" + host.uppercased() + "./a"))
        XCTAssertEqual(outcomes.all.map { $0.host }, [host])
    }

    func testTheARCIsEmptyIfThereIsNone() throws {
        let outcomes = record()
        nextToken("NO_NETWORK", arc: "")
        _ = try ApproovService.signRequest(try request(base + "/a"))
        XCTAssertEqual(outcomes.all.map { $0.arc }, [""])
        XCTAssertEqual(outcomes.all.map { $0.placeholders.count }, [0])
    }

    // MARK: when the package calls it

    func testItIsCalledForAProtectedRequestAndForAFailureOfAnAPIDomain() throws {
        let outcomes = record()
        for status in ["SUCCESS", "UNPROTECTED_URL", "NO_NETWORK", "UNTRUSTED_NETWORK", "INTERNAL_ERROR"] {
            nextToken(status)
            _ = try ApproovService.signRequest(try request(base + "/a"))
        }
        XCTAssertEqual(outcomes.all.map { $0.tokenFetchStatus },
                       [.success, .unprotectedURL, .noNetwork, .untrustedNetwork, .internalError])
    }

    func testItIsNeverCalledForARequestThatGetsNothingOrWithoutTheApproovService() throws {
        let outcomes = record(.fail)
        for status in ["NO_APPROOV_SERVICE", "BAD_URL", "UNKNOWN_URL"] {
            nextToken(status)
            XCTAssertNoThrow(try ApproovService.signRequest(try request(base + "/a")), status)
        }
        nextToken("NO_NETWORK")
        XCTAssertNoThrow(try ApproovService.signRequest(try request("https://unlisted.example.com/a")))
        nextToken("NO_NETWORK")
        XCTAssertNoThrow(try ApproovService.signRequest(try request(base.replacingOccurrences(of: "https", with: "http") + "/a")))
        ApproovService.addExclusionURLRegex(urlRegex: "/excluded$")
        XCTAssertNoThrow(try ApproovService.signRequest(try request(base + "/excluded")))
        XCTAssertEqual(outcomes.all.count, 0)
    }

    func testItIsNeverCalledBeforeInitializeOrInBypassMode() throws {
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        let outcomes = record(.fail)
        XCTAssertNoThrow(try ApproovService.signRequest(try request(base + "/a")))
        try ApproovService.initialize(config: "", comment: nil)
        _ = record(.fail)
        XCTAssertNoThrow(try ApproovService.signRequest(try request(base + "/a")))
        XCTAssertEqual(outcomes.all.count, 0)
    }

    func testNilRemovesIt() throws {
        let outcomes = record(.fail)
        ApproovService.setRequestDecider(nil)
        XCTAssertNoThrow(try ApproovService.signRequest(try request(base + "/a")))
        XCTAssertEqual(outcomes.all.count, 0)
    }

    // MARK: a decision to fail

    func testAStoppedRequestFailsWithItsTokenFetchStatus() throws {
        let host = try XCTUnwrap(URL(string: base)?.host)
        _ = record(.fail)
        let expected: [(String, String, ApproovTokenFetchStatus)] = [
            ("NO_NETWORK", "networking", .noNetwork), ("POOR_NETWORK", "networking", .poorNetwork),
            ("UNTRUSTED_NETWORK", "networking", .untrustedNetwork), ("SUCCESS", "fetchStatus", .success),
            ("UNPROTECTED_URL", "fetchStatus", .unprotectedURL), ("INTERNAL_ERROR", "fetchStatus", .internalError),
        ]
        for (name, kind, status) in expected {
            nextToken(name)
            XCTAssertThrowsError(try ApproovService.signRequest(try request(base + "/path?q=1"))) { error in
                let found = stopped(error)
                XCTAssertEqual(found?.kind, kind, name)
                XCTAssertEqual(found?.status, status, name)
                XCTAssertEqual(found?.message, "Approov request decision of the app stopped the request to \(host): \(name)")
            }
        }
    }

    func testAStoppedTaskIsNotSentAndFailsOnce() throws {
        _ = record(.fail)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = ApproovURLSession(configuration: .ephemeral, delegate: nil, delegateQueue: queue)
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "request")
        var failure: Error?
        var body: Data?
        var onQueue = false
        session.dataTask(with: try request(base + "/a")) { data, _, error in
            onQueue = OperationQueue.current === queue
            body = data
            failure = error
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        XCTAssertNil(body)
        XCTAssertTrue(onQueue)
        XCTAssertEqual(stopped(failure)?.status, .success, "\(String(describing: failure))")
    }

    func testARequestCancelledWhileTheAppDecidesStops() throws {
        let outcomes = record()
        let response = processed(try request(base + "/a"), sessionConfig: nil,
                                                               isCancelled: { !outcomes.all.isEmpty })
        XCTAssertEqual((response.error as? URLError)?.code, .cancelled)
    }

    // MARK: once for each processed request

    func testItIsCalledForTheFirstRequestAndForEachRedirect() throws {
        let outcomes = record()
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var components = try XCTUnwrap(URLComponents(string: base + "/redirect-to"))
        components.queryItems = [URLQueryItem(name: "url", value: base + "/after"), URLQueryItem(name: "status", value: "302")]
        let done = expectation(description: "request")
        session.dataTask(with: try XCTUnwrap(components.url)) { _, _, error in
            XCTAssertNil(error)
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        XCTAssertEqual(outcomes.all.count, 2)
    }

    func testARedirectUsesTheDeciderThatIsSetThen() throws {
        ApproovService.setRequestDecider { _ in
            // the app changes its decider while the first request is in flight
            ApproovService.setRequestDecider { _ in .fail }
            return .proceed
        }
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var components = try XCTUnwrap(URLComponents(string: base + "/redirect-to"))
        components.queryItems = [URLQueryItem(name: "url", value: base + "/after"), URLQueryItem(name: "status", value: "302")]
        let done = expectation(description: "request")
        var failure: Error?
        session.dataTask(with: try XCTUnwrap(components.url)) { _, _, error in
            failure = error
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        XCTAssertEqual(stopped(failure)?.kind, "fetchStatus", "\(String(describing: failure))")
    }

    func testItIsCalledForThePublisher() throws {
        let outcomes = record(.fail)
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "publisher")
        var error: Error?
        let subscription = session.dataTaskPublisherWithApproov(for: try request(base + "/a")).sink(receiveCompletion: {
            if case let .failure(failure) = $0 { error = failure }
            done.fulfill()
        }, receiveValue: { _ in })
        wait(for: [done], timeout: 20)
        subscription.cancel()
        XCTAssertEqual(outcomes.all.count, 1)
        XCTAssertEqual(stopped(error)?.status, .success)
    }
}
