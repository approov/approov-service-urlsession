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
import Combine
import Approov
@testable import ApproovURLSessionPackage
import MockSDKTestSupport

/// The errors a request can fail with. A failed request fails alone: the session stays valid.
final class ErrorSurface370Tests: XCTestCase {
    private let validInitialConfig = testAccountID
    private var targetURL: URL!
    private var errorLines: [String] = []
    private let lock = NSLock()

    override func setUpWithError() throws {
        try super.setUpWithError()
        targetURL = try XCTUnwrap(URL(string: try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])))
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.error)
        try ApproovService.initialize(config: validInitialConfig, comment: nil)
        ApproovService.logSink = { [weak self] level, line in
            guard let self, level == .error else { return }
            self.lock.lock(); self.errorLines.append(line); self.lock.unlock()
        }
    }

    override func tearDown() {
        ApproovService.logSink = nil
        ApproovService.setLoggingLevel(.info)
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    // the app's session delegate, recording whether it was told the session became invalid
    private final class SessionDelegate: NSObject, URLSessionDataDelegate {
        var invalidated = false
        var completed: XCTestExpectation?
        func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
            invalidated = true
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            completed?.fulfill()
        }
    }

    func testAFailedTaskDoesNotInvalidateTheSession() {
        ApproovService.setRequestDecider { _ in .fail }
        let delegate = SessionDelegate()
        delegate.completed = expectation(description: "task completed")
        let session = ApproovService.makeSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            "{\"operation\": \"fetchApproovToken\", \"response\": {\"status\": \"REJECTED\"}}")
        session.dataTask(with: targetURL).resume()
        wait(for: [delegate.completed!], timeout: 20)
        XCTAssertFalse(delegate.invalidated, "one failed request told the app its session became invalid")
    }

    func testAFailedPublisherLeavesTheOtherTasksAlone() {
        let delegate = SessionDelegate()
        let session = ApproovService.makeSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let other = session.dataTask(with: targetURL)
        ApproovService.setRequestDecider { _ in .fail }
        MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            "{\"operation\": \"fetchApproovToken\", \"response\": {\"status\": \"REJECTED\"}}")
        let failed = expectation(description: "publisher")
        let subscription = session.dataTaskPublisher(for: URLRequest(url: targetURL)).sink(receiveCompletion: {
            if case .failure = $0 { failed.fulfill() }
        }, receiveValue: { _ in })
        wait(for: [failed], timeout: 20)
        subscription.cancel()
        let settled = expectation(description: "cancellation would have reached the other task")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { settled.fulfill() }
        wait(for: [settled], timeout: 5)
        XCTAssertNotEqual(other.state, .canceling, "the failure cancelled an unrelated task")
        XCTAssertNotEqual(other.state, .completed, "the failure cancelled an unrelated task")
        XCTAssertFalse(delegate.invalidated, "one failed request told the app its session became invalid")
        other.cancel()
    }
}
