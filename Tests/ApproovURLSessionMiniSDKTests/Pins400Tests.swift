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

// a self-signed certificate for this test only, and the pin of its public key
private let testCertificate = "MIIBNDCB2gIJANSjKQV2xJtzMAoGCCqGSM49BAMCMCExHzAdBgNVBAMMFnByb3RlY3RlZC5leGFtcGxlLnRlc3QwIBcNMjYxMjI5MjEwNTAzWhgPMjEyNjEyMDUyMTA1MDNaMCExHzAdBgNVBAMMFnByb3RlY3RlZC5leGFtcGxlLnRlc3QwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQ43bDqM0IoMFiyH5oUU1+WY2krP1oIB4yWMdNUUb2YKE212mOtXSACI+jp4wBLMA0Ygj6/+41+u1uW41/28+NNMAoGCCqGSM49BAMCA0kAMEYCIQCn1DO7maWsXZ3kSaa158Cr83DtXw6nZ+Xk1cUv7ZhmWQIhAMQKW5amxxM25t0UqClPNrr3N+J51XTyE9cC6/zwDmpC"
private let testPin = "yOahSkYJ4fhq5IK1TlsAnE+53Jz+6WZpn5Vp7O9Mhhg="
private let otherPin = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

// the protection space of a TLS connection whose server sent the certificate above, which the system trusts
private final class TestProtectionSpace: URLProtectionSpace, @unchecked Sendable {
    private var trust: SecTrust?

    convenience init(host: String, port: Int) throws {
        self.init(host: host, port: port, protocol: "https", realm: nil, authenticationMethod: NSURLAuthenticationMethodServerTrust)
        let data = try XCTUnwrap(Data(base64Encoded: testCertificate))
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, data as CFData))
        XCTAssertEqual(SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust), errSecSuccess)
        SecTrustSetAnchorCertificates(try XCTUnwrap(trust), [certificate] as CFArray)
    }

    override var serverTrust: SecTrust? { return trust }
}

private final class TestSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}

// a server in the process whose answers wait until the test releases them
private final class SlowProtocol: URLProtocol {
    static let lock = NSLock()
    static var waiting: [SlowProtocol] = []

    static func answerAll() {
        lock.lock(); let all = waiting; waiting = []; lock.unlock()
        for item in all {
            guard let url = item.request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil) else { continue }
            item.client?.urlProtocol(item, didReceive: response, cacheStoragePolicy: .notAllowed)
            item.client?.urlProtocolDidFinishLoading(item)
        }
    }

    // ends the requests as URLSession does when it cancels their connection
    static func cancelAll() {
        lock.lock(); let all = waiting; waiting = []; lock.unlock()
        for item in all {
            item.client?.urlProtocol(item, didFailWithError: URLError(.cancelled, userInfo: [NSURLErrorFailingURLErrorKey: item.request.url as Any]))
        }
    }

    static var waitingCount: Int { lock.lock(); defer { lock.unlock() }; return waiting.count }

    override class func canInit(with request: URLRequest) -> Bool { return request.url?.host == "slow.example.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { return request }
    override func startLoading() { SlowProtocol.lock.lock(); SlowProtocol.waiting.append(self); SlowProtocol.lock.unlock() }
    override func stopLoading() {}
}

private final class Recorder: NSObject, URLSessionDataDelegate {
    let lock = NSLock()
    var events: [String] = []
    var sessions: [URLSession] = []
    private var createdTasks: [UUID] = []
    private var completedTasks: [UUID] = []
    var created: [UUID] { lock.lock(); defer { lock.unlock() }; return createdTasks }
    private var measuredTasks: [UUID] = []
    var measured: [UUID] { lock.lock(); defer { lock.unlock() }; return measuredTasks }
    var completed: [UUID] { lock.lock(); defer { lock.unlock() }; return completedTasks }
    var onInvalid: (() -> Void)?
    var onComplete: ((Error?) -> Void)?

    private func add(_ event: String, _ session: URLSession) {
        lock.lock(); events.append(event); sessions.append(session); lock.unlock()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.lock(); measuredTasks.append(ApproovURLSession.taskID(for: task)); lock.unlock()
    }
    @available(iOS 16.0, macOS 13.0, watchOS 9.0, *)
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        lock.lock(); createdTasks.append(ApproovURLSession.taskID(for: task)); lock.unlock()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); completedTasks.append(ApproovURLSession.taskID(for: task)); lock.unlock()
        add(error == nil ? "complete" : "error \((error! as NSError).code)", session)
        onComplete?(error)
    }
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        add("invalid", session)
        onInvalid?()
    }
}

/// When the package reads the pins, which connections it checks, and that a change of the pins moves later
/// tasks to new connections while the app sees one session.
final class Pins400Tests: XCTestCase {
    private var base: String!
    private var host: String!
    private var lines: [(ApproovLogLevel, String)] = []
    private let lock = NSLock()

    override func setUpWithError() throws {
        try super.setUpWithError()
        base = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])
        host = try XCTUnwrap(URL(string: base)?.host)
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        ApproovService.logSink = { [weak self] level, line in
            guard let self else { return }
            self.lock.lock(); self.lines.append((level, line)); self.lock.unlock()
        }
        setPins([otherPin])
    }

    override func tearDown() {
        SlowProtocol.answerAll()
        ApproovService.logSink = nil
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    // MARK: helpers

    private func setPins(_ pins: [String], host: String? = nil) {
        let host: String = host ?? self.host
        let list = pins.map { "\"\($0)\"" }.joined(separator: ", ")
        MockSDKAttesterProxyController.loadScenarioJSON(
            "{\"activeCase\": \"pins\", \"cases\": {\"pins\": {\"protectedDomains\": [\"\(host)\"], " +
            "\"initialSecureStrings\": {\"key\": \"secret\"}, \"pins\": {\"public-key-sha256\": {\"\(host)\": [\(list)]}}}}}")
    }

    private func initialize() throws {
        try ApproovService.initialize(config: testAccountID, comment: nil)
    }

    private func pinsInUse() -> [String]? {
        return ApproovPins.current()?[host]
    }

    // tells if the package accepts a connection to a server with the test certificate
    private func accepts(host: String? = nil, port: Int = 443, in session: URLSession = .shared, task: URLSessionTask? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> Bool {
        let challenge = URLAuthenticationChallenge(protectionSpace: try TestProtectionSpace(host: host ?? self.host, port: port),
                                                   proposedCredential: nil, previousFailureCount: 0, failureResponse: nil,
                                                   error: nil, sender: TestSender())
        var result: URLSession.AuthChallengeDisposition?
        let delegate = PinningURLSessionDelegate(with: nil)
        if let task {
            delegate.urlSession(session, task: task, didReceive: challenge) { disposition, _ in result = disposition }
        } else {
            delegate.urlSession(session, didReceive: challenge) { disposition, _ in result = disposition }
        }
        return try XCTUnwrap(result, file: file, line: line) == .useCredential
    }

    private func slowConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SlowProtocol.self] + (configuration.protocolClasses ?? [])
        return configuration
    }

    // starts a task that the server does not answer yet
    private func startSlowTask(_ session: URLSession, handler: ((Error?) -> Void)? = nil) throws -> URLSessionDataTask {
        let count = SlowProtocol.waitingCount
        let url = try XCTUnwrap(URL(string: "https://slow.example.test/\(count)"))
        let task = handler.map { handler in session.dataTask(with: url) { _, _, error in handler(error) } } ?? session.dataTask(with: url)
        task.resume()
        let limit = Date() + 10
        while SlowProtocol.waitingCount == count && Date() < limit { usleep(5000) }
        XCTAssertEqual(SlowProtocol.waitingCount, count + 1, "the slow task did not start")
        return task
    }

    private func changePins(_ pins: [String]) throws {
        setPins(pins)
        _ = try ApproovService.fetchToken(url: base)
    }

    private func tasks(of session: URLSession) -> [URLSessionTask] {
        let done = expectation(description: "tasks")
        var found: [URLSessionTask] = []
        session.getAllTasks { found = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        return found
    }

    // MARK: when the pins are read

    func testThePinsAreReadAfterEveryTokenFetch() throws {
        try initialize()
        XCTAssertEqual(pinsInUse(), [otherPin])
        setPins([testPin])
        XCTAssertEqual(pinsInUse(), [otherPin], "the pins changed without a fetch")
        _ = try ApproovService.fetchToken(url: base)
        XCTAssertEqual(pinsInUse(), [testPin])
        // the result of a request reports no configuration change, and a failed fetch reads the pins too
        setPins([otherPin])
        MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            "{\"operation\": \"fetchApproovToken\", \"response\": {\"status\": \"NO_NETWORK\"}}")
        _ = try ApproovService.signRequest(URLRequest(url: try XCTUnwrap(URL(string: base))))
        XCTAssertEqual(pinsInUse(), [otherPin])
    }

    func testThePinsAreReadAfterAnotherFetchOnlyIfItReportsAChange() throws {
        try initialize()
        let fetches: [(String, () throws -> Void)] = [
            ("fetchSecureString", { _ = try ApproovService.fetchSecureString(key: "key", newDef: nil) }),
            ("fetchCustomJWT", { _ = try ApproovService.fetchCustomJWT(payload: "{\"a\":1}") }),
        ]
        for (operation, fetch) in fetches {
            setPins([otherPin])
            _ = try ApproovService.fetchToken(url: base)
            setPins([testPin])
            try fetch()
            XCTAssertEqual(pinsInUse(), [otherPin], "\(operation) without a change")
            MockSDKAttesterProxyController.setNextAttestationDirectiveJSON(
                "{\"operation\": \"\(operation)\", \"response\": {\"configChanged\": true}}")
            try fetch()
            XCTAssertEqual(pinsInUse(), [testPin], "\(operation) with a change")
        }
    }

    // MARK: the connection check

    func testAConnectionMustMatchAPin() throws {
        try initialize()
        XCTAssertFalse(try accepts())
        XCTAssertTrue(try accepts(host: "unlisted.example.test"))
        try changePins([otherPin, testPin])
        XCTAssertTrue(try accepts())
    }

    func testPinsThatCannotBeReadGiveOSTrustAndAreReadAgain() throws {
        MockSDKAttesterProxyController.setPinsUnavailable(true)
        try initialize()
        for count in 1...2 {
            XCTAssertTrue(try accepts())
            lock.lock()
            let errors = lines.filter { $0.0 == .error && $0.1.contains(host) }
            lock.unlock()
            XCTAssertEqual(errors.count, count, "\(errors)")
        }
        // no fetch is needed before the next connection check
        MockSDKAttesterProxyController.setPinsUnavailable(false)
        XCTAssertFalse(try accepts())
    }

    func testAPinThatIsNotValidMakesAllPinsUnreadable() throws {
        let short = Data(repeating: 0, count: 31).base64EncodedString()
        for bad in ["not a pin", "", short, "sha256/" + otherPin, String(otherPin.dropLast())] {
            ApproovService.resetForTesting()
            MockSDKAttesterProxyController.resetSdkForTesting()
            lock.lock(); lines = []; lock.unlock()
            setPins([otherPin, bad])
            try initialize()
            XCTAssertNil(ApproovPins.current(), bad)
            XCTAssertTrue(try accepts(), bad)
            lock.lock()
            let errors = lines.filter { $0.0 == .error }.map { $0.1 }
            lock.unlock()
            XCTAssertTrue(errors.contains { $0.contains("not valid") }, "\(bad): \(errors)")
            XCTAssertTrue(errors.contains { $0.contains(host) }, "\(bad): \(errors)")
            XCTAssertFalse(errors.contains { $0.contains(otherPin) }, "\(bad): \(errors)")
            // the pins count again once each one is valid
            try changePins([otherPin])
            XCTAssertFalse(try accepts(), bad)
        }
    }

    // MARK: the error of a cancelled task

    func testATaskThatTheAppCancelsReportsTheCancellationAfterAnEarlierPinFailure() throws {
        setPins([otherPin], host: "slow.example.test")
        try initialize()
        let recorder = Recorder()
        let session = ApproovURLSession(configuration: slowConfiguration(), delegate: recorder, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        XCTAssertFalse(try accepts(host: "slow.example.test"))
        try startSlowTask(session).cancel()
        let done = expectation(description: "handler")
        var code: Int?
        let task = session.dataTask(with: try XCTUnwrap(URL(string: "https://slow.example.test/handler"))) { _, _, error in
            code = (error as NSError?)?.code
            done.fulfill()
        }
        task.resume()
        task.cancel()
        wait(for: [done], timeout: 10)
        XCTAssertEqual(code, NSURLErrorCancelled)
        XCTAssertEqual(recorder.events.first, "error \(NSURLErrorCancelled)")
    }

    func testATaskWhoseConnectionIsRefusedReportsAnUntrustedCertificate() throws {
        setPins([otherPin], host: "slow.example.test")
        try initialize()
        let recorder = Recorder()
        let session = ApproovURLSession(configuration: slowConfiguration(), delegate: recorder, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        // read first, because the token fetch of the task can move later tasks to a new session
        let own = session.pinnedURLSession
        let task = try startSlowTask(session)
        // URLSession cancels a task whose connection the package refuses
        XCTAssertFalse(try accepts(host: "slow.example.test", in: own))
        task.cancel()
        let limit = Date() + 10
        while recorder.events.isEmpty && Date() < limit { usleep(5000) }
        XCTAssertEqual(recorder.events.first, "error \(NSURLErrorServerCertificateUntrusted)")
    }

    func testARefusalOnAnotherPortOrInAnotherSessionDoesNotChangeTheErrorOfATask() throws {
        setPins([otherPin], host: "slow.example.test")
        try initialize()
        let other = ApproovURLSession(configuration: slowConfiguration())
        defer { other.invalidateAndCancel() }
        for isOtherSession in [false, true] {
            for hasHandler in [false, true] {
                let name = "other session: \(isOtherSession), handler: \(hasHandler)"
                let recorder = Recorder()
                let session = ApproovURLSession(configuration: slowConfiguration(), delegate: recorder, delegateQueue: nil)
                defer { session.invalidateAndCancel() }
                let own = session.pinnedURLSession
                var code: Int?
                let done = expectation(description: name)
                let task: URLSessionDataTask
                if hasHandler {
                    task = try startSlowTask(session) { code = ($0 as NSError?)?.code; done.fulfill() }
                } else {
                    recorder.onComplete = { code = ($0 as NSError?)?.code; done.fulfill() }
                    task = try startSlowTask(session)
                }
                XCTAssertFalse(try accepts(host: "slow.example.test", port: isOtherSession ? 443 : 8443,
                                           in: isOtherSession ? other.pinnedURLSession : own), name)
                task.cancel()
                wait(for: [done], timeout: 10)
                XCTAssertEqual(code, NSURLErrorCancelled, name)
            }
        }
    }

    func testARefusalAfterTheAppCancelsATaskDoesNotChangeItsError() throws {
        setPins([otherPin], host: "slow.example.test")
        try initialize()
        _ = try ApproovService.fetchToken(url: "https://slow.example.test")
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = ApproovURLSession(configuration: slowConfiguration(), delegate: nil, delegateQueue: queue)
        defer { session.invalidateAndCancel() }
        let own = session.pinnedURLSession
        let done = expectation(description: "both tasks")
        done.expectedFulfillmentCount = 2
        var codes: [String: Int] = [:]
        let first = try startSlowTask(session) { codes["first"] = ($0 as NSError?)?.code; done.fulfill() }
        let second = try startSlowTask(session) { codes["second"] = ($0 as NSError?)?.code; done.fulfill() }
        // the completion of the first task waits until after the refusal
        queue.isSuspended = true
        first.cancel()
        XCTAssertFalse(try accepts(host: "slow.example.test", in: own))
        second.cancel()
        queue.isSuspended = false
        wait(for: [done], timeout: 10)
        XCTAssertEqual(codes, ["first": NSURLErrorCancelled, "second": NSURLErrorServerCertificateUntrusted])
    }

    func testARefusalForOneTaskDoesNotChangeTheErrorOfAnotherTask() throws {
        setPins([otherPin], host: "slow.example.test")
        try initialize()
        // so that the token fetch of the first task does not move the second one to a new session
        _ = try ApproovService.fetchToken(url: "https://slow.example.test")
        for hasHandler in [false, true] {
            let recorder = Recorder()
            let session = ApproovURLSession(configuration: slowConfiguration(), delegate: recorder, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let own = session.pinnedURLSession
            func start(_ name: String) throws -> (task: URLSessionTask, cancel: () -> Int?) {
                let done = expectation(description: name)
                var code: Int?
                let onEnd: (Error?) -> Void = { code = ($0 as NSError?)?.code; done.fulfill() }
                let task = try startSlowTask(session, handler: hasHandler ? onEnd : nil)
                return (task, {
                    recorder.onComplete = hasHandler ? nil : onEnd
                    task.cancel()
                    self.wait(for: [done], timeout: 10)
                    return code
                })
            }
            let first = try start("first"), second = try start("second")
            XCTAssertTrue(session.pinnedURLSession === own, "the tasks have different sessions")
            XCTAssertFalse(try accepts(host: "slow.example.test", in: own, task: second.task))
            // URLSession cancels the task whose connection the package refuses
            XCTAssertEqual(second.cancel(), NSURLErrorServerCertificateUntrusted, "handler: \(hasHandler)")
            XCTAssertEqual(first.cancel(), NSURLErrorCancelled, "handler: \(hasHandler)")
        }
    }

    func testPinsReadEarlierAreNotUsedIfTheyCannotBeReadNow() throws {
        try initialize()
        XCTAssertFalse(try accepts())
        MockSDKAttesterProxyController.setPinsUnavailable(true)
        _ = try ApproovService.fetchToken(url: base)
        XCTAssertTrue(try accepts())
    }

    func testAnExclusionOfTheHostRemovesTheCheck() throws {
        try initialize()
        let escaped = NSRegularExpression.escapedPattern(for: host)
        for (pattern, port, accepted) in [
            ("^https://\(escaped)", 443, true),
            ("^https://\(escaped):8443", 8443, true),
            ("^https://\(escaped):8443", 443, false),
            ("^https://\(escaped)/public", 443, false),
            ("^https://\(escaped)(:[0-9]+)?/public", 443, false),
            ("^http://", 443, false),
        ] {
            ApproovService.addExclusionURLRegex(urlRegex: pattern)
            XCTAssertEqual(try accepts(port: port), accepted, "\(pattern) with port \(port)")
            ApproovService.removeExclusionURLRegex(urlRegex: pattern)
            XCTAssertFalse(try accepts(port: port), "\(pattern) removed")
        }
    }

    // MARK: new connections

    func testLaterTasksUseNewConnectionsOnlyIfThePinsChange() throws {
        try initialize()
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let first = session.pinnedURLSession
        _ = try ApproovService.fetchToken(url: base)
        XCTAssertTrue(session.pinnedURLSession === first, "the pins did not change")
        try changePins([testPin])
        let second = session.pinnedURLSession
        XCTAssertFalse(second === first)
        XCTAssertTrue(session.pinnedURLSession === second)
    }

    func testLaterTasksUseNewConnectionsAfterConnectionsWithoutPins() throws {
        MockSDKAttesterProxyController.setPinsUnavailable(true)
        try initialize()
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let first = session.pinnedURLSession
        MockSDKAttesterProxyController.setPinsUnavailable(false)
        _ = try ApproovService.fetchToken(url: base)
        XCTAssertFalse(session.pinnedURLSession === first)
    }

    func testLaterTasksUseNewConnectionsWhenProtectionIsTurnedOn() throws {
        let early = ApproovURLSession(configuration: .ephemeral)
        let beforeInitialize = early.pinnedURLSession
        try ApproovService.initialize(config: "", comment: nil)
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { early.invalidateAndCancel(); session.invalidateAndCancel() }
        let bypass = session.pinnedURLSession
        XCTAssertTrue(early.pinnedURLSession === beforeInitialize)
        try initialize()
        XCTAssertFalse(early.pinnedURLSession === beforeInitialize)
        let protected = session.pinnedURLSession
        XCTAssertFalse(protected === bypass)
        // a call that the SDK reports as already initialized changes nothing
        try initialize()
        XCTAssertTrue(session.pinnedURLSession === protected)
        // a new initialization of the SDK
        MockSDKAttesterProxyController.resetSdkForTesting()
        setPins([testPin])
        try initialize()
        XCTAssertEqual(pinsInUse(), [testPin])
        let second = session.pinnedURLSession
        XCTAssertFalse(second === protected)
        try initialize()
        XCTAssertTrue(session.pinnedURLSession === second)
    }

    func testLaterTasksUseNewConnectionsWhenOtherCodeInitializedTheSDK() throws {
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let first = session.pinnedURLSession
        try Approov.initialize(testAccountID, updateConfig: "auto", comment: nil)
        try initialize()
        XCTAssertEqual(pinsInUse(), [otherPin])
        XCTAssertFalse(session.pinnedURLSession === first)
    }

    func testLaterTasksUseNewConnectionsWhenAnExclusionIsRemoved() throws {
        try initialize()
        ApproovService.addExclusionURLRegex(urlRegex: "^https://a")
        let session = ApproovURLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let first = session.pinnedURLSession
        ApproovService.removeExclusionURLRegex(urlRegex: "^https://b")
        XCTAssertTrue(session.pinnedURLSession === first)
        ApproovService.removeExclusionURLRegex(urlRegex: "^https://a")
        XCTAssertFalse(session.pinnedURLSession === first)
    }

    // MARK: one session for the app

    func testTheSettingsOfTheSessionStay() throws {
        try initialize()
        let queue = OperationQueue()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = ["X-A": "1"]
        let given = ApproovURLSession(configuration: configuration, delegate: nil, delegateQueue: queue)
        let created = ApproovURLSession(configuration: .ephemeral)
        defer { given.invalidateAndCancel(); created.invalidateAndCancel() }
        let before = given.configuration
        let createdQueue = created.delegateQueue
        // a change of the object that the app passed has no effect on the session, as for URLSession
        configuration.httpAdditionalHeaders = ["X-A": "2"]
        try changePins([testPin])
        for session in [given, created] { _ = session.dataTask(with: try XCTUnwrap(URL(string: base))) }
        XCTAssertTrue(given.delegateQueue === queue)
        XCTAssertTrue(created.delegateQueue === createdQueue)
        let after = given.configuration
        XCTAssertNotNil(before.httpCookieStorage)
        XCTAssertTrue(after.httpCookieStorage === before.httpCookieStorage)
        XCTAssertTrue(after.urlCredentialStorage === before.urlCredentialStorage)
        XCTAssertTrue(after.urlCache === before.urlCache)
        XCTAssertEqual(after.httpAdditionalHeaders as? [String: String], ["X-A": "1"])
    }

    func testATaskInFlightCompletesAndTheAppSeesAllTasks() throws {
        try initialize()
        let recorder = Recorder()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = ApproovURLSession(configuration: slowConfiguration(), delegate: recorder, delegateQueue: queue)
        let first = try startSlowTask(session)
        try changePins([testPin])
        let second = try startSlowTask(session)
        XCTAssertEqual(Set(tasks(of: session)), [first, second])
        let listed = expectation(description: "data tasks")
        session.getTasksWithCompletionHandler { data, upload, download in
            XCTAssertEqual(Set(data), [first, second])
            XCTAssertTrue(upload.isEmpty && download.isEmpty)
            listed.fulfill()
        }
        let flushed = expectation(description: "flush")
        session.flush { flushed.fulfill() }
        let reset = expectation(description: "reset")
        session.reset { reset.fulfill() }
        wait(for: [listed, flushed, reset], timeout: 10)

        let invalid = expectation(description: "invalid")
        recorder.onInvalid = { invalid.fulfill() }
        // both underlying sessions use the queue of the app, so nothing arrives while it is suspended
        queue.isSuspended = true
        session.finishTasksAndInvalidate()
        SlowProtocol.answerAll()
        usleep(200_000)
        recorder.lock.lock()
        XCTAssertEqual(recorder.events, [])
        recorder.lock.unlock()
        queue.isSuspended = false
        wait(for: [invalid], timeout: 10)
        // time for a second report, which must not come
        usleep(200_000)
        recorder.lock.lock(); defer { recorder.lock.unlock() }
        XCTAssertEqual(recorder.events, ["complete", "complete", "invalid"])
        XCTAssertTrue(recorder.sessions.allSatisfy { $0 === session }, "the delegate saw another session")
    }

    func testInvalidateAndCancelCancelsTheTasksOfEachConnectionSet() throws {
        try initialize()
        let recorder = Recorder()
        let session = ApproovURLSession(configuration: slowConfiguration(), delegate: recorder, delegateQueue: nil)
        _ = try startSlowTask(session)
        try changePins([testPin])
        _ = try startSlowTask(session)
        let invalid = expectation(description: "invalid")
        recorder.onInvalid = { invalid.fulfill() }
        session.invalidateAndCancel()
        wait(for: [invalid], timeout: 10)
        usleep(200_000)
        recorder.lock.lock(); defer { recorder.lock.unlock() }
        XCTAssertEqual(recorder.events, ["error -999", "error -999", "invalid"])
    }

    func testAnInvalidatedSessionIsReleased() throws {
        try initialize()
        weak var released: ApproovURLSession?
        try autoreleasepool {
            let recorder = Recorder()
            let session = ApproovURLSession(configuration: .ephemeral, delegate: recorder, delegateQueue: nil)
            released = session
            try changePins([testPin])
            _ = session.pinnedURLSession
            let invalid = expectation(description: "invalid")
            recorder.onInvalid = { invalid.fulfill() }
            session.finishTasksAndInvalidate()
            wait(for: [invalid], timeout: 10)
            recorder.sessions = []
        }
        let limit = Date() + 5
        while released != nil && Date() < limit { usleep(10_000) }
        XCTAssertNil(released)
    }

    func testTaskIdentifiersStayUniqueAfterAPinChange() throws {
        try initialize()
        let session = ApproovURLSession(configuration: slowConfiguration())
        defer { session.invalidateAndCancel() }
        let first = try startSlowTask(session)
        try changePins([testPin])
        let second = try startSlowTask(session)
        XCTAssertEqual(Set(tasks(of: session)), [first, second])
        XCTAssertNotEqual(ApproovURLSession.taskID(for: first), ApproovURLSession.taskID(for: second))
    }

    func testEachTaskHasItsOwnIdentifierInEveryCallback() throws {
        try initialize()
        let recorder = Recorder()
        let session = ApproovURLSession(configuration: slowConfiguration(), delegate: recorder, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var identifiers: [UUID] = []
        for pin in [otherPin, testPin, otherPin] {
            try changePins([pin])
            for _ in 0..<2 { identifiers.append(ApproovURLSession.taskID(for: try startSlowTask(session))) }
            let url = try XCTUnwrap(URL(string: "https://slow.example.test/other"))
            for task in [session.downloadTask(with: url), session.uploadTask(with: URLRequest(url: url), from: Data()),
                         session.webSocketTask(with: try XCTUnwrap(URL(string: "wss://slow.example.test/socket")))] {
                identifiers.append(ApproovURLSession.taskID(for: task))
                task.cancel()
            }
        }
        XCTAssertEqual(Set(identifiers).count, identifiers.count)
        let active = tasks(of: session).filter { $0.state == .running }
        XCTAssertEqual(Set(active.map { ApproovURLSession.taskID(for: $0) }),
                       Set([0, 1, 5, 6, 10, 11].map { identifiers[$0] }))
        XCTAssertTrue(Set(tasks(of: session).map { ApproovURLSession.taskID(for: $0) }).isSubset(of: identifiers))
        if #available(iOS 16.0, macOS 13.0, watchOS 9.0, *) {
            XCTAssertEqual(recorder.created, identifiers)
        }
        let limit = Date() + 10
        SlowProtocol.answerAll()
        while recorder.completed.count < identifiers.count && Date() < limit { usleep(5000) }
        XCTAssertEqual(recorder.completed.count, identifiers.count)
        XCTAssertEqual(Set(recorder.completed), Set(identifiers))
        XCTAssertEqual(Set(recorder.measured), Set(identifiers))
    }

    func testARefusalDoesNotChangeTheErrorOfATaskWhoseRequestIsNotReady() throws {
        setPins([otherPin], host: "slow.example.test")
        try initialize()
        _ = try ApproovService.fetchToken(url: "https://slow.example.test")
        let session = ApproovURLSession(configuration: slowConfiguration())
        defer { session.invalidateAndCancel() }
        let underlying = session.pinnedURLSession
        let first = try startSlowTask(session)
        ApproovService.setBindingHeader(header: "X-User")
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://slow.example.test/waiting")))
        request.setValue("user", forHTTPHeaderField: "X-User")
        let done = expectation(description: "app cancellation")
        let waiting = session.dataTask(with: request) { _, _, error in
            XCTAssertEqual((error as NSError?)?.code, NSURLErrorCancelled)
            done.fulfill()
        }
        XCTAssertTrue(session.pinnedURLSession === underlying)
        // The waiting task cannot have reached TLS when the session rejects the other connection.
        ApproovService.bindingLock.lock()
        defer { ApproovService.bindingLock.unlock() }
        waiting.resume()
        XCTAssertFalse(try accepts(host: "slow.example.test", in: underlying))
        first.cancel()
        waiting.cancel()
        wait(for: [done], timeout: 5)
    }

    // URLSession ends a suspended task too when its connection is refused, so this is not a cancellation by the app
    func testARefusalWhileATaskIsSuspendedIsAnUntrustedCertificate() throws {
        setPins([otherPin], host: "slow.example.test")
        try initialize()
        _ = try ApproovService.fetchToken(url: "https://slow.example.test")
        let session = ApproovURLSession(configuration: slowConfiguration())
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "refused")
        var code: Int?
        let task = try startSlowTask(session) { code = ($0 as NSError?)?.code; done.fulfill() }
        task.suspend()
        XCTAssertEqual(task.state, .suspended)
        XCTAssertFalse(try accepts(host: "slow.example.test", in: session.pinnedURLSession))
        SlowProtocol.cancelAll()
        wait(for: [done], timeout: 10)
        XCTAssertEqual(code, NSURLErrorServerCertificateUntrusted)
    }

    func testEachThreadGetsTheSameTaskID() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: try XCTUnwrap(URL(string: "https://slow.example.test/lookup")))
        let lock = NSLock()
        var ids = Set<UUID>()
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            let id = ApproovURLSession.taskID(for: task)
            lock.lock()
            ids.insert(id)
            lock.unlock()
        }
        XCTAssertEqual(ids, [ApproovURLSession.taskID(for: task)])
    }

    func testTaskIDsAreUniqueWhenThePinsChangeWhileTasksAreMade() throws {
        try initialize()
        let session = ApproovURLSession(configuration: slowConfiguration())
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "https://slow.example.test/work"))
        // each caller has its underlying session, but has not made its task
        let selected = (0..<101).map { _ in session.pinnedURLSession }
        try changePins([testPin])
        let fresh = session.dataTask(with: url)
        let delayed = selected.map { underlying in
            let task = underlying.dataTask(with: url)
            session.observe(task, in: underlying)
            return task
        }
        let all = delayed + [fresh]
        let ids = all.map { ApproovURLSession.taskID(for: $0) }
        XCTAssertEqual(Set(ids).count, all.count)
        XCTAssertEqual(all.map { ApproovURLSession.taskID(for: $0) }, ids)
    }
}
