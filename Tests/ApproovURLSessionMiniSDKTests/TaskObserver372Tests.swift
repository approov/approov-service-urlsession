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

/// A resume that the app makes while the package protects the request, such as a second call to resume(), must not
/// send the request as the app wrote it.
final class TaskObserver372Tests: XCTestCase {
    private var base: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        base = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
        try ApproovService.initialize(config: testAccountID, comment: nil)
    }

    override func tearDown() {
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    /// Holds the Approov processing of a request in its request decider until it is released.
    private final class HoldingDecider: @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0)

        init(_ decision: ApproovDecision) {
            ApproovService.setRequestDecider { [entered, released] _ in
                entered.signal()
                released.wait()
                return decision
            }
        }
    }

    // sends a request, resumes its task a second time while the package processes it, and returns what the
    // completion handler got
    private func sendResumingTwice(_ decision: ApproovDecision) throws -> (body: Data?, error: Error?) {
        let holding = HoldingDecider(decision)
        let session = ApproovService.makeSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "request")
        var body: Data?
        var failure: Error?
        let task = session.dataTask(with: try XCTUnwrap(URL(string: base))) { data, _, error in
            body = data
            failure = error
            done.fulfill()
        }
        task.resume()
        XCTAssertEqual(holding.entered.wait(timeout: .now() + 10), .success, "the processing did not start")
        task.resume()
        holding.released.signal()
        wait(for: [done], timeout: 20)
        return (body, failure)
    }

    func testASecondResumeWhileTheRequestIsProtectedSendsTheProtectedRequest() throws {
        let result = try sendResumingTwice(.proceed)
        XCTAssertNil(result.error)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(result.body)) as? [String: Any])
        let headers = (json["headers"] as? [String: String]) ?? [:]
        XCTAssertNotNil(headers["approov-token"], "the request was sent without its token")
    }

    func testASecondResumeOfAStoppedRequestDoesNotSendIt() throws {
        let result = try sendResumingTwice(.fail)
        XCTAssertNil(result.body, "the stopped request was sent")
        XCTAssertNotNil(result.error, "the stopped request did not fail")
    }

    /// URLSession runs a completion handler on the session's delegate queue, and so does a task the package fails.
    func testAStoppedRequestCompletesOnTheDelegateQueue() throws {
        ApproovService.setRequestDecider { _ in .fail }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = ApproovService.makeSession(configuration: .ephemeral, delegate: nil, delegateQueue: queue)
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "request")
        var onQueue = false
        var failure: Error?
        session.dataTask(with: try XCTUnwrap(URL(string: base))) { _, _, error in
            onQueue = OperationQueue.current === queue
            failure = error
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        XCTAssertTrue(onQueue, "the completion handler did not run on the session's delegate queue")
        XCTAssertEqual((failure as? URLError)?.userInfo["status"] as? String, "SUCCESS", "the decision was not reported: \(String(describing: failure))")
    }
}
