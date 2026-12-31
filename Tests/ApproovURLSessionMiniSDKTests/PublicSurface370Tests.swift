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
// a plain import, not @testable: this file only compiles if every name it uses is public
import ApproovURLSessionPackage
import MockSDKTestSupport

/// The common interface as an app sees it: the shared names and their second names.
final class PublicSurface370Tests: XCTestCase {
    private let validInitialConfig = testAccountID

    override func setUpWithError() throws {
        try super.setUpWithError()
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        resetApproovServiceForTesting()
        try ApproovService.initialize(config: validInitialConfig, comment: nil)
    }

    override func tearDown() {
        MockSDKAttesterProxyController.reset()
        resetApproovServiceForTesting()
        super.tearDown()
    }

    func testTokenHeaderSharedNames() {
        XCTAssertEqual(ApproovService.getTokenHeader(), "Approov-Token")
        XCTAssertEqual(ApproovService.getTokenPrefix(), "")
        ApproovService.setTokenHeader(header: "Authorization", prefix: "Bearer ")
        XCTAssertEqual(ApproovService.getTokenHeader(), "Authorization")
        XCTAssertEqual(ApproovService.getTokenPrefix(), "Bearer ")
        // a nil prefix means no prefix, never the text "nil"
        ApproovService.setTokenHeader(header: "Approov-Token", prefix: nil)
        XCTAssertEqual(ApproovService.getTokenPrefix(), "")
    }

    func testTraceIDHeaderSharedNames() {
        XCTAssertEqual(ApproovService.getTraceIDHeader(), "Approov-TraceID")
        ApproovService.setTraceIDHeader(header: "X-Trace")
        XCTAssertEqual(ApproovService.getTraceIDHeader(), "X-Trace")
        ApproovService.setTraceIDHeader(header: nil)
        XCTAssertNil(ApproovService.getTraceIDHeader())
    }

    func testEnabledSharedNamesMatchTheirAliases() throws {
        XCTAssertTrue(ApproovService.isApproovServiceEnabled())
        XCTAssertTrue(ApproovService.isApproovProtectionEnabled())
        XCTAssertEqual(ApproovService.isApproovServiceEnabled(), ApproovService.isInitialized())
        XCTAssertEqual(ApproovService.isApproovProtectionEnabled(), ApproovService.isApproovEnabled())
    }

    func testSetInstallAttributesNeedsProtection() throws {
        XCTAssertNoThrow(try ApproovService.setInstallAttributes("signed.install.attributes"))
        XCTAssertNoThrow(try ApproovService.setInstallAttrsInToken("signed.install.attributes"))
        MockSDKAttesterProxyController.resetSdkForTesting()
        resetApproovServiceForTesting()
        try ApproovService.initialize(config: "", comment: nil)
        XCTAssertTrue(ApproovService.isApproovServiceEnabled())
        XCTAssertFalse(ApproovService.isApproovProtectionEnabled())
        XCTAssertThrowsError(try ApproovService.setInstallAttributes("signed.install.attributes")) { error in
            XCTAssertEqual(error.localizedDescription, "setInstallAttributes: SDK not initialized")
        }
        XCTAssertThrowsError(try ApproovService.setInstallAttrsInToken("signed.install.attributes")) { error in
            XCTAssertEqual(error.localizedDescription, "setInstallAttrsInToken: SDK not initialized")
        }
    }

}
