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

/// initialize passes the config string and the comment to the SDK and never changes the configuration of
/// the app. The package reads that configuration each time it processes a request.
final class Initialization400Tests: XCTestCase {
    private var base: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        base = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
    }

    override func tearDown() {
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    private func signed() throws -> URLRequest {
        return try ApproovService.signRequest(URLRequest(url: try XCTUnwrap(URL(string: base + "/a"))))
    }

    // MARK: the configuration of the app

    private func configure() {
        ApproovService.setTokenHeader(header: "Authorization", prefix: "Bearer ")
        ApproovService.setTraceIDHeader(header: nil)
        ApproovService.setStatusHeader(header: "X-Status")
        ApproovService.setBindingHeader(header: "X-Session")
        ApproovService.setMessageSigningEnabled(false)
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: "Key ")
        ApproovService.addSubstitutionQueryParam(key: "k")
        ApproovService.addExclusionURLRegex(urlRegex: "/excluded$")
        ApproovService.setRequestDecider { _ in .fail }
    }

    private func checkConfiguration(_ label: String) {
        XCTAssertEqual(ApproovService.getTokenHeader(), "Authorization", label)
        XCTAssertEqual(ApproovService.getTokenPrefix(), "Bearer ", label)
        XCTAssertNil(ApproovService.getTraceIDHeader(), label)
        XCTAssertEqual(ApproovService.getStatusHeader(), "X-Status", label)
        XCTAssertFalse(ApproovService.isMessageSigningEnabled(), label)
        XCTAssertEqual(ApproovService.getSubstitutionHeaders(), ["Api-Key": "Key "], label)
        XCTAssertEqual(ApproovService.getSubstitutionQueryParams(), ["k"], label)
        XCTAssertEqual(Array(ApproovService.getExclusionURLRegexs().keys), ["/excluded$"], label)
    }

    func testInitializeNeverChangesTheConfiguration() throws {
        configure()
        checkConfiguration("before initialize")
        try ApproovService.initialize(config: "", comment: nil)
        checkConfiguration("bypass mode")
        try ApproovService.initialize(config: testAccountID, comment: nil)
        checkConfiguration("protection on")
        try ApproovService.initialize(config: testAccountID, comment: nil)
        checkConfiguration("second initialize")
        try ApproovService.initialize(config: "", comment: nil)
        checkConfiguration("empty config string later")
        XCTAssertThrowsError(try ApproovService.initialize(config: testAccountID + "x", comment: nil))
        checkConfiguration("failed initialize")
        // the two settings without a getter
        XCTAssertThrowsError(try signed(), "the request decider was removed")
        ApproovService.setRequestDecider(nil)
        MockSDKAttesterProxyController.clearCallLog()
        var bound = URLRequest(url: try XCTUnwrap(URL(string: base + "/a")))
        bound.setValue("session-1", forHTTPHeaderField: "X-Session")
        let request = try ApproovService.signRequest(bound)
        XCTAssertTrue(MockSDKAttesterProxyController.callLog().contains("setDataHashInToken:session-1"), "the binding header was removed")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer "), true)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Status"), "SUCCESS")
    }

    func testTheLoggingLevelStays() throws {
        ApproovService.setLoggingLevel(.error)
        try ApproovService.initialize(config: testAccountID, comment: nil)
        XCTAssertEqual(ApproovService.loggingLevel, .error)
    }

    // MARK: the SDK

    func testEachCallWithAConfigStringGoesToTheSDKWithItsComment() throws {
        let initializations = { MockSDKAttesterProxyController.callLog().filter { $0.hasPrefix("initialize:") } }
        for comment in ["first", nil, "", "options:a, b\u{e9} "] as [String?] {
            // the SDK accepts one comment for each launch of the app
            MockSDKAttesterProxyController.resetSdkForTesting()
            ApproovService.resetForTesting()
            MockSDKAttesterProxyController.clearCallLog()
            try ApproovService.initialize(config: testAccountID, comment: comment)
            try ApproovService.initialize(config: testAccountID, comment: comment)
            try ApproovService.initialize(config: "", comment: "not for the SDK")
            let line = "initialize:" + (comment ?? "nil")
            XCTAssertEqual(initializations(), [line, line])
        }
        MockSDKAttesterProxyController.clearCallLog()
        XCTAssertThrowsError(try ApproovService.initialize(config: testAccountID, comment: "another"))
        XCTAssertEqual(initializations(), ["initialize:another"])
        XCTAssertTrue(ApproovService.isApproovEnabled())
    }

    func testAnErrorOfTheSDKIsThrownUnchanged() throws {
        let expected: NSError
        try ApproovService.initialize(config: testAccountID, comment: nil)
        let other = "#cb-other#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo="
        do {
            try Approov.initialize(other, updateConfig: "auto", comment: nil)
            return XCTFail("the SDK accepted another config string")
        } catch {
            expected = error as NSError
        }
        XCTAssertThrowsError(try ApproovService.initialize(config: other, comment: nil)) { error in
            XCTAssertNil(error as? ApproovError)
            XCTAssertEqual(error as NSError, expected)
        }
        XCTAssertTrue(ApproovService.isApproovEnabled(), "a failed initialize turned protection off")
    }

    func testTheConfigStringIsNeverLogged() throws {
        let lock = NSLock()
        var lines: [String] = []
        ApproovService.setLoggingLevel(.debug)
        ApproovService.logSink = { _, line in lock.lock(); lines.append(line); lock.unlock() }
        defer { ApproovService.logSink = nil }
        try ApproovService.initialize(config: testAccountID, comment: nil)
        XCTAssertThrowsError(try ApproovService.initialize(config: testAccountID + "x", comment: nil))
        lock.lock(); defer { lock.unlock() }
        XCTAssertGreaterThanOrEqual(lines.count, 2)
        XCTAssertFalse(lines.contains { $0.contains("test-account") || $0.contains("mAxOF0ek") })
    }

    // MARK: bypass mode

    func testAnEmptyConfigStringStartsBypassModeUntilALaterOneTurnsProtectionOn() throws {
        XCTAssertFalse(ApproovService.isInitialized())
        XCTAssertFalse(ApproovService.isApproovEnabled())
        try ApproovService.initialize(config: "", comment: nil)
        XCTAssertTrue(ApproovService.isInitialized())
        XCTAssertFalse(ApproovService.isApproovEnabled())
        XCTAssertNil(try signed().value(forHTTPHeaderField: "Approov-Token"))
        try ApproovService.initialize(config: testAccountID, comment: nil)
        XCTAssertTrue(ApproovService.isApproovEnabled())
        XCTAssertNotNil(try signed().value(forHTTPHeaderField: "Approov-Token"))
        try ApproovService.initialize(config: "", comment: nil)
        XCTAssertTrue(ApproovService.isApproovEnabled(), "an empty config string turned protection off")
        XCTAssertNotNil(try signed().value(forHTTPHeaderField: "Approov-Token"))
    }

    func testAFailedInitializeKeepsBypassMode() throws {
        // the SDK is initialized with one config string outside the package
        try Approov.initialize(testAccountID, updateConfig: "auto", comment: nil)
        try ApproovService.initialize(config: "", comment: nil)
        XCTAssertThrowsError(try ApproovService.initialize(config: "#cb-other#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo=", comment: nil))
        XCTAssertTrue(ApproovService.isInitialized())
        XCTAssertFalse(ApproovService.isApproovEnabled())
    }

    // MARK: a redirect

    func testARedirectUsesTheConfigurationThatIsSetThen() throws {
        try ApproovService.initialize(config: testAccountID, comment: nil)
        ApproovService.setRequestDecider { _ in
            // the app changes its configuration while the first request is in flight
            ApproovService.setTokenHeader(header: "X-Token", prefix: "T ")
            ApproovService.setStatusHeader(header: "X-Status")
            ApproovService.setMessageSigningEnabled(false)
            return .proceed
        }
        let session = ApproovService.makeSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var components = try XCTUnwrap(URLComponents(string: base + "/redirect-to"))
        components.queryItems = [URLQueryItem(name: "url", value: base + "/after"), URLQueryItem(name: "status", value: "302")]
        let done = expectation(description: "request")
        var body: Data?
        session.dataTask(with: try XCTUnwrap(components.url)) { data, _, _ in
            body = data
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        let echo = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(body)) as? [String: Any])
        let headers = Dictionary(uniqueKeysWithValues: ((echo["headers"] as? [String: String]) ?? [:]).map { ($0.key.lowercased(), $0.value) })
        XCTAssertEqual(headers["x-token"]?.hasPrefix("T "), true)
        XCTAssertEqual(headers["x-status"], "SUCCESS")
        for name in ["approov-token", "approov-status", "signature", "signature-input"] {
            XCTAssertNil(headers[name], name)
        }
    }

    func testARedirectUsesTheExclusionsThatAreSetThen() throws {
        try ApproovService.initialize(config: testAccountID, comment: nil)
        ApproovService.setRequestDecider { _ in
            ApproovService.addExclusionURLRegex(urlRegex: "/after$")
            return .proceed
        }
        MockSDKAttesterProxyController.clearCallLog()
        let session = ApproovService.makeSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var components = try XCTUnwrap(URLComponents(string: base + "/redirect-to"))
        components.queryItems = [URLQueryItem(name: "url", value: base + "/after"), URLQueryItem(name: "status", value: "302")]
        let done = expectation(description: "request")
        session.dataTask(with: try XCTUnwrap(components.url)) { _, _, error in
            XCTAssertNil(error)
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        XCTAssertEqual(MockSDKAttesterProxyController.callLog().filter { $0.hasPrefix("fetchApproovTokenAndWait:") }.count, 1)
    }
}
