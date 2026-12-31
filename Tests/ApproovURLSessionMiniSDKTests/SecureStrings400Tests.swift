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

/// When a placeholder is replaced by its secure string, and what the package never looks up or changes.
final class SecureStrings400Tests: XCTestCase {
    private var base: String!
    private var lines: [(ApproovLogLevel, String)] = []
    private let lock = NSLock()

    override func setUpWithError() throws {
        try super.setUpWithError()
        base = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.debug)
        try ApproovService.initialize(config: testAccountID, comment: nil)
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        ApproovService.addSubstitutionQueryParam(key: "k")
        try define("own-key", "secret-value")
        MockSDKAttesterProxyController.clearCallLog()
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

    private func define(_ key: String, _ value: String) throws {
        _ = try ApproovService.fetchSecureString(key: key, newDef: value)
        MockSDKAttesterProxyController.clearCallLog()
    }

    private func send(_ query: String = "", header: String = "Api-Key", value: String? = nil) throws -> URLRequest {
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/a" + query)))
        request.setValue(value, forHTTPHeaderField: header)
        let response = processed(request, sessionConfig: nil)
        XCTAssertNil(response.error)
        return response.request
    }

    private func lookups() -> [String] {
        let prefix = "fetchSecureStringAndWait:"
        return MockSDKAttesterProxyController.callLog().filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    func testOnlySuccessChangesAPlaceholder() throws {
        for status in ["REJECTED", "NO_NETWORK", "UNKNOWN_KEY", "DISABLED", "INTERNAL_ERROR", "NO_APPROOV_SERVICE"] {
            let directive = "{\"operation\": \"fetchSecureString\", \"response\": {\"status\": \"\(status)\"}}"
            MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(directive)
            XCTAssertEqual(try send(value: "own-key").value(forHTTPHeaderField: "Api-Key"), "own-key", status)
            MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(directive)
            XCTAssertEqual(try send("?k=own-key").url?.absoluteString, base + "/a?k=own-key", status)
        }
        XCTAssertEqual(try send("?k=own-key", value: "own-key").value(forHTTPHeaderField: "Api-Key"), "secret-value")
    }

    func testAPrefixIsKept() throws {
        ApproovService.addSubstitutionHeader(header: "Authorization", prefix: "Bearer ")
        XCTAssertEqual(try send(header: "Authorization", value: "Bearer own-key").value(forHTTPHeaderField: "Authorization"),
                       "Bearer secret-value")
        XCTAssertEqual(try send(header: "Authorization", value: "Basic own-key").value(forHTTPHeaderField: "Authorization"),
                       "Basic own-key")
        XCTAssertEqual(try send(header: "Authorization", value: "Bearer ").value(forHTTPHeaderField: "Authorization"), "Bearer ")
        XCTAssertEqual(lookups(), ["own-key"])
    }

    func testTheCharactersAndLengthOfAKey() {
        for key in ["a", "AZaz09._~-", String(repeating: "x", count: 64)] {
            XCTAssertTrue(ApproovService.isSecureStringKey(key), key)
        }
        for value in ["", String(repeating: "x", count: 65), "a b", "a,b", "a/b", "a+b", "a%62", "a=b", "caf\u{e9}", "a\n", "\u{ff41}"] {
            XCTAssertFalse(ApproovService.isSecureStringKey(value), value)
        }
    }

    func testAValueThatCannotBeAKeyIsNotLookedUp() throws {
        let jwt = "eyJhbGciOiJIUzI1NiJ9." + String(repeating: "x", count: 60) + ".sig"
        XCTAssertEqual(try send(value: jwt).value(forHTTPHeaderField: "Api-Key"), jwt)
        XCTAssertEqual(try send("?k=own%20key").url?.absoluteString, base + "/a?k=own%20key")
        XCTAssertEqual(lookups(), [])
        lock.lock(); let written = lines.map { $0.1 }; lock.unlock()
        XCTAssertTrue(written.contains { $0.contains("Api-Key") && $0.contains("cannot be a secure string key") }, "\(written)")
        XCTAssertFalse(written.contains { $0.contains(jwt) }, "the value was logged")
    }

    func testARepeatedHeaderIsNotAKey() throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/a")))
        request.addValue("own-key", forHTTPHeaderField: "Api-Key")
        request.addValue("own-key", forHTTPHeaderField: "Api-Key")
        let response = processed(request, sessionConfig: nil)
        XCTAssertEqual(response.request.value(forHTTPHeaderField: "Api-Key"), "own-key,own-key")
        XCTAssertEqual(lookups(), [])
    }

    func testTheKeyOfAQueryParameterIsItsDecodedValue() throws {
        XCTAssertEqual(try send("?k=own%2Dkey").url?.absoluteString, base + "/a?k=secret-value")
        XCTAssertEqual(lookups(), ["own-key"])
    }

    func testOnlyTheFirstOccurrenceOfAQueryParameterCounts() throws {
        XCTAssertEqual(try send("?z=1&k=own-key&k=own-key#k=own-key").url?.absoluteString,
                       base + "/a?z=1&k=secret-value&k=own-key#k=own-key")
        XCTAssertEqual(lookups(), ["own-key"])
        MockSDKAttesterProxyController.clearCallLog()
        for query in ["?k=&k=own-key", "?k&k=own-key", "?k=a%20b&k=own-key"] {
            XCTAssertEqual(try send(query).url?.absoluteString, base + "/a" + query)
        }
        XCTAssertEqual(lookups(), [], "an occurrence after the first was looked up")
        XCTAssertEqual(try send("?k=missing&k=own-key").url?.absoluteString, base + "/a?k=missing&k=own-key")
        XCTAssertEqual(lookups(), ["missing"])
    }

    func testTwoQueryParametersAreEachSubstituted() throws {
        try define("key-2", "longer-secret-value")
        ApproovService.addSubstitutionQueryParam(key: "m")
        XCTAssertEqual(try send("?k=own-key&x&m=key-2").url?.absoluteString, base + "/a?k=secret-value&x&m=longer-secret-value")
    }

    func testAValueThatCannotBeCarriedKeepsThePlaceholderWithAWarning() throws {
        try define("own-key", "a&k=b")
        XCTAssertEqual(try send("?k=own-key").url?.absoluteString, base + "/a?k=own-key")
        try define("own-key", "line\nbreak")
        XCTAssertEqual(try send(value: "own-key").value(forHTTPHeaderField: "Api-Key"), "own-key")
        lock.lock(); let warnings = lines.filter { $0.0 == .warning }.map { $0.1 }; lock.unlock()
        XCTAssertEqual(warnings.count, 2, "\(warnings)")
        XCTAssertFalse(warnings.contains { $0.contains("a&k=b") || $0.contains("break") }, "a value was logged")
    }

    func testAHeaderOfTheRequestCountsBeforeOneOfTheSessionInAnyCase() throws {
        try define("other-key", "other-secret")
        let names = ["Api-Key", "api-key", "API-KEY"]
        for sessionName in names {
            for requestName in names {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpAdditionalHeaders = [sessionName: "own-key"]
                var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/a")))
                XCTAssertEqual(try ApproovService.signRequest(request, sessionConfig: configuration).value(forHTTPHeaderField: "Api-Key"),
                               "secret-value", sessionName)
                request.setValue("other-key", forHTTPHeaderField: requestName)
                XCTAssertEqual(try ApproovService.signRequest(request, sessionConfig: configuration).value(forHTTPHeaderField: "Api-Key"),
                               "other-secret", "\(sessionName) \(requestName)")
            }
        }
    }

    func testAFragmentIsNotAQuery() throws {
        for (written, sent) in [("#frag?k=own-key", "#frag?k=own-key"), ("?x=1#frag?k=own-key", "?x=1#frag?k=own-key"),
                                ("?k=own-key#frag?k=own-key", "?k=secret-value#frag?k=own-key")] {
            XCTAssertEqual(try send(written).url?.absoluteString, base + "/a" + sent)
        }
        XCTAssertEqual(lookups(), ["own-key"])
    }

    func testALongQueryTakesLittleTime() throws {
        let fields = (0..<5000).map { "p\($0)=v" }.joined(separator: "&")
        let start = Date()
        XCTAssertEqual(try send("?" + fields + "&k=own-key").url?.absoluteString, base + "/a?" + fields + "&k=secret-value")
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }
}
