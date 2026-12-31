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
import ObjectiveC
import Approov

/// Every line the package writes goes through its logging level: OFF writes nothing, the loggable
/// token and per-request substitution lines are DEBUG only, an invalid exclusion pattern is an
/// ERROR.
final class Logging370Tests: XCTestCase {
    private let validInitialConfig = testAccountID
    private var targetURL: URL!
    private var lines: [(ApproovLogLevel, String)] = []
    private let linesLock = NSLock()

    override func setUpWithError() throws {
        try super.setUpWithError()
        targetURL = try XCTUnwrap(URL(string: try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])))
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
        try ApproovService.initialize(config: validInitialConfig, comment: nil)
        ApproovService.logSink = { [weak self] level, line in
            guard let self else { return }
            self.linesLock.lock(); self.lines.append((level, line)); self.linesLock.unlock()
        }
    }

    override func tearDown() {
        ApproovService.logSink = nil
        ApproovService.setLoggingLevel(.info)
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    private func written() -> [(ApproovLogLevel, String)] {
        linesLock.lock(); defer { linesLock.unlock() }
        return lines
    }

    private func written(containing text: String) -> [ApproovLogLevel] {
        written().filter { $0.1.contains(text) }.map { $0.0 }
    }

    func testOffWritesNothing() {
        ApproovService.addExclusionURLRegex(urlRegex: "[unclosed")
        _ = processed(URLRequest(url: targetURL), sessionConfig: nil)
        XCTAssertTrue(written().isEmpty, "OFF wrote: \(written().map { $0.1 })")
    }

    func testLoggableTokenOnlyAtDebug() {
        ApproovService.setLoggingLevel(.info)
        _ = processed(URLRequest(url: targetURL), sessionConfig: nil)
        XCTAssertEqual(written(containing: "updateRequest").count, 0, "a per-request token line at INFO")
        ApproovService.setLoggingLevel(.debug)
        _ = processed(URLRequest(url: targetURL), sessionConfig: nil)
        XCTAssertEqual(written(containing: "updateRequest"), [.debug])
    }

    func testSubstitutionLinesOnlyAtDebugWithTheARC() {
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        var request = URLRequest(url: targetURL)
        request.setValue("missing-key", forHTTPHeaderField: "Api-Key")
        ApproovService.setLoggingLevel(.info)
        _ = processed(request, sessionConfig: nil)
        XCTAssertEqual(written(containing: "Api-Key").count, 0, "a substitution line at INFO")
        ApproovService.setLoggingLevel(.debug)
        _ = processed(request, sessionConfig: nil)
        let substitution = written().filter { $0.1.contains("Api-Key") }
        XCTAssertEqual(substitution.map { $0.0 }, [.debug])
        XCTAssertTrue(substitution.first?.1.contains("ARC: \(ApproovService.getLastARC())") ?? false, "no ARC: \(substitution)")
    }

    // gives each fetch result the rejection reasons while the body runs
    private func withRejectionReasons(_ reasons: String, _ body: () throws -> Void) throws {
        let result = Approov.fetchTokenAndWait(targetURL.absoluteString)
        let method = try XCTUnwrap(class_getInstanceMethod(object_getClass(result), NSSelectorFromString("rejectionReasons")))
        let block: @convention(block) (AnyObject) -> NSString = { _ in reasons as NSString }
        let original = method_setImplementation(method, imp_implementationWithBlock(block))
        defer { method_setImplementation(method, original) }
        try body()
    }

    func testSubstitutionLineHasTheRejectionReasonsIfThereAreAny() throws {
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        ApproovService.setLoggingLevel(.debug)
        var request = URLRequest(url: targetURL)
        request.setValue("missing-key", forHTTPHeaderField: "Api-Key")
        for (reasons, isLogged) in [("rooted, debug", true), ("", false)] {
            let count = written().count
            try withRejectionReasons(reasons) { _ = processed(request, sessionConfig: nil) }
            let line = try XCTUnwrap(written().dropFirst(count).first { $0.1.contains("Api-Key substitution") }).1
            XCTAssertEqual(line.contains("rejection reasons"), isLogged, line)
            XCTAssertTrue(line.contains(reasons) || !isLogged, line)
        }
    }

    func testDirectFetchOutcomesAreOnlyAtDebug() throws {
        let calls: [(String, () -> Void)] = [
            ("fetchSecureString: lookup", { _ = try? ApproovService.fetchSecureString(key: "missing-key", newDef: nil) }),
            ("fetchCustomJWT", { _ = try? ApproovService.fetchCustomJWT(payload: "{}") }),
        ]
        for (name, call) in calls {
            ApproovService.setLoggingLevel(.info)
            call()
            XCTAssertEqual(written(containing: name), [], name)
            ApproovService.setLoggingLevel(.debug)
            call()
            XCTAssertEqual(written(containing: name), [.debug], name)
        }
    }

    func testInvalidExclusionPatternIsAnError() {
        ApproovService.setLoggingLevel(.error)
        ApproovService.addExclusionURLRegex(urlRegex: "[unclosed")
        XCTAssertEqual(written(containing: "addExclusionURLRegex"), [.error])
        XCTAssertTrue(ApproovService.getExclusionURLRegexs().isEmpty, "the invalid pattern was added")
    }

}
