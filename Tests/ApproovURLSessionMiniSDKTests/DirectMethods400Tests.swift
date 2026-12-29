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

/// The errors of the package, the methods that call the SDK directly, and the configuration methods, which
/// never fail for a bad argument.
final class DirectMethods400Tests: XCTestCase {
    private var lines: [(ApproovLogLevel, String)] = []
    private let lock = NSLock()

    override func setUpWithError() throws {
        try super.setUpWithError()
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.debug)
        try ApproovService.initialize(config: testAccountID, comment: nil)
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

    // the errors logged since the last call
    private func takeErrors() -> [String] {
        lock.lock(); defer { lock.unlock() }
        let errors = lines.filter { $0.0 == .error }.map { $0.1 }
        lines = []
        return errors
    }

    private func next(_ operation: String, _ status: String) {
        MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            "{\"operation\": \"\(operation)\", \"response\": {\"status\": \"\(status)\", \"arc\": \"ARC1\"}}")
    }

    // the kind of an error of the package
    private func kind(_ error: Error) -> String {
        switch error as? ApproovError {
        case .networkingError?: return "networking"
        case .fetchStatusError?: return "fetchStatus"
        case .rejectionError?: return "rejection"
        case .permanentError?: return "permanent"
        default: return "other: \(error)"
        }
    }

    // MARK: errors

    func testTheTokenFetchStatusOfAnError() {
        XCTAssertEqual(ApproovError.networkingError(message: "m", status: .poorNetwork).tokenFetchStatus, .poorNetwork)
        XCTAssertEqual(ApproovError.fetchStatusError(message: "m", status: .disabled).tokenFetchStatus, .disabled)
        XCTAssertEqual(ApproovError.rejectionError(message: "m", ARC: "", rejectionReasons: "").tokenFetchStatus, .rejected)
        for error in [ApproovError.permanentError(message: "m"), .initializationFailure(message: "m"),
                      .configurationError(message: "m"), .pinningError(message: "m")] {
            XCTAssertNil(error.tokenFetchStatus, "\(error)")
        }
    }

    // MARK: the fetch methods

    func testAFetchThrowsForEveryStatusOtherThanSuccess() throws {
        let statuses: [(String, String, ApproovTokenFetchStatus)] = [
            ("NO_NETWORK", "networking", .noNetwork), ("POOR_NETWORK", "networking", .poorNetwork),
            ("UNTRUSTED_NETWORK", "networking", .untrustedNetwork), ("NO_APPROOV_SERVICE", "fetchStatus", .noApproovService),
            ("UNPROTECTED_URL", "fetchStatus", .unprotectedURL), ("UNKNOWN_URL", "fetchStatus", .unknownURL),
            ("DISABLED", "fetchStatus", .disabled), ("BAD_KEY", "fetchStatus", .badKey),
            ("INTERNAL_ERROR", "fetchStatus", .internalError),
        ]
        let calls: [(String, String, () throws -> Any?)] = [
            ("fetchApproovToken", "fetchToken", { try ApproovService.fetchToken(url: "https://api.example.com/path?q=query-value") }),
            ("fetchSecureString", "fetchSecureString lookup for own-key", { try ApproovService.fetchSecureString(key: "own-key", newDef: nil) }),
            ("fetchSecureString", "fetchSecureString definition for own-key", {
                try ApproovService.fetchSecureString(key: "own-key", newDef: "secret-value")
            }),
            ("fetchCustomJWT", "fetchCustomJWT", { try ApproovService.fetchCustomJWT(payload: "{\"claim\":\"claim-value\"}") }),
        ]
        for (operation, call, run) in calls {
            for (name, expected, status) in statuses {
                next(operation, name)
                XCTAssertThrowsError(try run(), "\(call): \(name)") { error in
                    XCTAssertEqual(kind(error), expected, "\(call): \(name)")
                    XCTAssertEqual((error as? ApproovError)?.tokenFetchStatus, status, "\(call): \(name)")
                    // the whole message, so it has no secure string, path or query
                    XCTAssertEqual(error.localizedDescription, "\(call): \(name)")
                }
            }
        }
    }

    func testARejectionIsARejectionErrorForASecureStringAndACustomJWTOnly() {
        next("fetchSecureString", "REJECTED")
        XCTAssertThrowsError(try ApproovService.fetchSecureString(key: "own-key", newDef: nil)) { error in
            guard case let ApproovError.rejectionError(message, arc, _) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(message, "fetchSecureString lookup for own-key: REJECTED")
            XCTAssertEqual(arc, "ARC1")
        }
        next("fetchCustomJWT", "REJECTED")
        XCTAssertThrowsError(try ApproovService.fetchCustomJWT(payload: "{}")) { XCTAssertEqual(kind($0), "rejection") }
        next("fetchApproovToken", "REJECTED")
        XCTAssertThrowsError(try ApproovService.fetchToken(url: "https://api.example.com")) { XCTAssertEqual(kind($0), "fetchStatus") }
    }

    func testAnUnknownKeyIsNilForASecureStringOnly() throws {
        XCTAssertNil(try ApproovService.fetchSecureString(key: "missing", newDef: nil))
        next("fetchApproovToken", "UNKNOWN_KEY")
        XCTAssertThrowsError(try ApproovService.fetchToken(url: "https://api.example.com"))
        next("fetchCustomJWT", "UNKNOWN_KEY")
        XCTAssertThrowsError(try ApproovService.fetchCustomJWT(payload: "{}"))
    }

    // MARK: protection is not enabled

    func testAMethodThatCallsTheSDKThrowsWithoutProtection() throws {
        let url = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])
        let calls: [(String, () throws -> Any?)] = [
            ("setDevKey", { try ApproovService.setDevKey(devKey: "dev-key") }),
            ("setDataHashInToken", { try ApproovService.setDataHashInToken(data: "data") }),
            ("getDeviceID", { try ApproovService.getDeviceID() }),
            ("setInstallAttributes", { try ApproovService.setInstallAttributes("attrs") }),
            ("getServerAdjustedCurrentTimeMS", { try ApproovService.getServerAdjustedCurrentTimeMS() }),
            ("fetchToken", { try ApproovService.fetchToken(url: url) }),
            ("fetchSecureString", { try ApproovService.fetchSecureString(key: "own-key", newDef: nil) }),
            ("fetchCustomJWT", { try ApproovService.fetchCustomJWT(payload: "{}") }),
        ]
        for (name, run) in calls {
            XCTAssertNoThrow(try run(), name)
        }
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        for mode in ["not initialized", "bypass"] {
            if mode == "bypass" {
                try ApproovService.initialize(config: "", comment: nil)
            }
            MockSDKAttesterProxyController.clearCallLog()
            for (name, run) in calls {
                XCTAssertThrowsError(try run(), "\(name), \(mode)") { error in
                    XCTAssertEqual(kind(error), "permanent", "\(name), \(mode)")
                    XCTAssertEqual(error.localizedDescription, "\(name): SDK not initialized", mode)
                }
            }
            XCTAssertEqual(MockSDKAttesterProxyController.callLog(), [], mode)
        }
    }

    // MARK: bad configuration arguments

    func testAHeaderNameThatCannotBeSentChangesNothing() {
        for name in ["", "with space", "colon:", "new\nline", "caf\u{e9}", "a(b)"] {
            ApproovService.setTokenHeader(header: name, prefix: "Secret ")
            ApproovService.setTraceIDHeader(header: name)
            ApproovService.setStatusHeader(header: name)
            ApproovService.addSubstitutionHeader(header: name, prefix: "Secret ")
            var methods = ["setTokenHeader", "setTraceIDHeader", "setStatusHeader", "addSubstitutionHeader"]
            if !name.isEmpty {
                ApproovService.setBindingHeader(header: name)
                methods.append("setBindingHeader")
            }
            let errors = takeErrors()
            XCTAssertEqual(errors.count, methods.count, "\(errors)")
            for (error, method) in zip(errors, methods) {
                XCTAssertTrue(error.contains(method + ":"), error)
                XCTAssertFalse(error.contains("Secret"), "the prefix was logged: \(error)")
            }
        }
        XCTAssertEqual(ApproovService.getTokenHeader(), "Approov-Token")
        XCTAssertEqual(ApproovService.getTokenPrefix(), "")
        XCTAssertEqual(ApproovService.getTraceIDHeader(), "Approov-TraceID")
        XCTAssertEqual(ApproovService.getStatusHeader(), "Approov-Status")
        XCTAssertEqual(ApproovService.getSubstitutionHeaders(), [:])
    }

    func testAPrefixThatCannotBeSentChangesNothing() {
        for prefix in ["Secret\n", "Secr\u{e9}t ", "Secret\u{0}"] {
            ApproovService.setTokenHeader(header: "X-Token", prefix: prefix)
            ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: prefix)
            let errors = takeErrors()
            XCTAssertEqual(errors.count, 2, "\(errors)")
            XCTAssertFalse(errors.contains { $0.contains("Secr") }, "the prefix was logged: \(errors)")
        }
        XCTAssertEqual(ApproovService.getTokenHeader(), "Approov-Token")
        XCTAssertEqual(ApproovService.getTokenPrefix(), "")
        XCTAssertEqual(ApproovService.getSubstitutionHeaders(), [:])
    }

    func testGoodArgumentsLogNoError() {
        ApproovService.setTokenHeader(header: "Authorization", prefix: "Bearer ")
        ApproovService.setTraceIDHeader(header: nil)
        ApproovService.setStatusHeader(header: "x!#$%&'*+-.^_`|~9")
        ApproovService.setBindingHeader(header: "X-Session")
        ApproovService.setBindingHeader(header: "")
        ApproovService.addSubstitutionHeader(header: "X-Session", prefix: nil)
        ApproovService.addExclusionURLRegex(urlRegex: "^https://api\\.example\\.com/")
        XCTAssertEqual(takeErrors(), [])
        XCTAssertEqual(ApproovService.getTokenPrefix(), "Bearer ")
        XCTAssertEqual(ApproovService.getStatusHeader(), "x!#$%&'*+-.^_`|~9")
    }

    func testOneHeaderIsNotForBothTokenBindingAndSubstitution() throws {
        ApproovService.setBindingHeader(header: "Authorization")
        ApproovService.addSubstitutionHeader(header: "authorization", prefix: "Bearer ")
        var errors = takeErrors()
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(errors.first?.contains("addSubstitutionHeader:") ?? false, "\(errors)")
        XCTAssertEqual(ApproovService.getSubstitutionHeaders(), [:])

        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        ApproovService.setBindingHeader(header: "API-KEY")
        errors = takeErrors()
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(errors.first?.contains("setBindingHeader:") ?? false, "\(errors)")

        // the binding header is still the first one
        MockSDKAttesterProxyController.clearCallLog()
        var request = URLRequest(url: try XCTUnwrap(URL(string: (ProcessInfo.processInfo.environment["TESTING_REPLY_URL"] ?? "") + "/a")))
        request.setValue("Bearer bound", forHTTPHeaderField: "Authorization")
        _ = ApproovService.updateRequestWithApproov(request: request, sessionConfig: nil)
        XCTAssertEqual(MockSDKAttesterProxyController.callLog().filter { $0.hasPrefix("setDataHashInToken:") },
                       ["setDataHashInToken:Bearer bound"])
    }
}
