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

/// The layer holds a task while it protects the task's request. A resume the app makes in that time,
/// such as a second call to resume(), must not send the request as the app wrote it.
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
        ApproovService.setServiceMutator(nil)
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    /// Holds the Approov processing of a request until it is released.
    private final class HoldingMutator: ApproovServiceMutator {
        let entered = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0)

        func handleInterceptorShouldProcessRequest(_ request: URLRequest) throws -> Bool {
            entered.signal()
            released.wait()
            return true
        }
    }

    // sends a request, resumes its task a second time while the layer processes it, and returns what the
    // completion handler got
    private func sendResumingTwice() throws -> (body: Data?, error: Error?) {
        let holding = HoldingMutator()
        ApproovService.setServiceMutator(holding)
        let session = ApproovURLSession(configuration: .ephemeral)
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
        XCTAssertEqual(task.state, .suspended, "the second resume was not held")
        holding.released.signal()
        wait(for: [done], timeout: 20)
        return (body, failure)
    }

    func testASecondResumeWhileTheTokenIsFetchedSendsTheProtectedRequest() throws {
        let result = try sendResumingTwice()
        XCTAssertNil(result.error)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(result.body)) as? [String: Any])
        let headers = (json["headers"] as? [String: String]) ?? [:]
        XCTAssertNotNil(headers["approov-token"], "the request was sent without its token")
    }

    func testASecondResumeOfARejectedRequestDoesNotSendIt() throws {
        MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            "{\"operation\": \"fetchApproovToken\", \"response\": {\"status\": \"REJECTED\", \"token\": \"\"}}")
        let result = try sendResumingTwice()
        XCTAssertNil(result.body, "the rejected request was sent")
        XCTAssertNotNil(result.error, "the rejected request did not fail")
    }

    /// A rejection that completes while a second resume is between running and its hold leaves the task
    /// failed: the held resume does not start it, and the completion handler gets the error.
    func testASecondResumeAsARejectedRequestFailsDoesNotSendIt() throws {
        MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            "{\"operation\": \"fetchApproovToken\", \"response\": {\"status\": \"REJECTED\", \"token\": \"\"}}")
        let holding = HoldingMutator()
        ApproovService.setServiceMutator(holding)
        let session = ApproovURLSession(configuration: .ephemeral)
        defer {
            ApproovSessionTaskObserver.holdResumeHookForTesting = nil
            session.invalidateAndCancel()
        }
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

        // the second resume waits before its hold until the layer has failed the task and finished with it
        ApproovSessionTaskObserver.holdResumeHookForTesting = {
            holding.released.signal()
            let deadline = Date().addingTimeInterval(10)
            while (ApproovURLSession.taskObserver.registeredSessionConfig(for: task) != nil) && (Date() < deadline) {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        task.resume()
        wait(for: [done], timeout: 20)
        XCTAssertNil(body, "the rejected request was sent")
        XCTAssertTrue(failure is ApproovError, "the rejection was not reported: \(String(describing: failure))")
    }

    /// URLSession runs a completion handler on the session's delegate queue, and so does a task the layer fails.
    func testARejectedRequestCompletesOnTheDelegateQueue() throws {
        ApproovService.setServiceMutator(.CLOSE_FAILURE)
        MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            "{\"operation\": \"fetchApproovToken\", \"response\": {\"status\": \"REJECTED\", \"token\": \"\"}}")
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = ApproovURLSession(configuration: .ephemeral, delegate: nil, delegateQueue: queue)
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
        XCTAssertTrue(failure is ApproovError, "the rejection was not reported: \(String(describing: failure))")
    }
}
