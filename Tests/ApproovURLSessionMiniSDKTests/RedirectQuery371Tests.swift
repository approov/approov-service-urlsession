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
import MiniSDKTestSupport

/// Query values on a redirect. The query of a redirect follow-up is sent as the server wrote it in
/// `Location`: the package substitutes only the placeholders of the app's own request URL. Header
/// placeholders the app wrote are still substituted for a protected target.
final class RedirectQuery371Tests: XCTestCase {
    private let validInitialConfig = testAccountID
    private var base: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        base = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])
        MiniSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
        try ApproovService.initialize(config: validInitialConfig, comment: nil)
        _ = try ApproovService.fetchSecureString(key: "own-key", newDef: "secret-value")
        _ = try ApproovService.fetchSecureString(key: "query-key", newDef: "query-secret")
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        ApproovService.addSubstitutionQueryParam(key: "k")
        MiniSDKAttesterProxyController.clearCallLog()
    }

    override func tearDown() {
        ApproovService.setServiceMutator(nil)
        MiniSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    func testAQueryValueInTheLocationIsSentAsTheServerWroteIt() throws {
        let target = base + "/next?k=query-key"
        let encoded = try XCTUnwrap(target.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/redirect-to?url=\(encoded)&status=302")))
        request.setValue("own-key", forHTTPHeaderField: "Api-Key")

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
        let echo = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(body)) as? [String: Any])
        let headers = (echo["headers"] as? [String: String]) ?? [:]

        XCTAssertEqual(echo["url"] as? String, target, "the query of the Location was rewritten")
        XCTAssertFalse(MiniSDKAttesterProxyController.callLog().contains("fetchSecureStringAndWait:query-key"),
                       "a secure string was fetched for a name the server chose")
        XCTAssertNotNil(headers["approov-token"], "the follow-up was not protected")
        XCTAssertEqual(headers["api-key"], "secret-value", "the app's header placeholder was not substituted on the follow-up")
    }
}
