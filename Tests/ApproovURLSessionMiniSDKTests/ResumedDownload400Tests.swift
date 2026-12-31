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
import Network
@testable import ApproovURLSessionPackage
import MockSDKTestSupport

// An HTTP server on this machine. It sends only the first half of a file to a request without a range, so that
// the app can cancel the download and get resume data. It redirects each other request to the next location, or
// completes it if there is none.
private final class FileServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "file-server")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var requests: [[String: String]] = []
    private var next: [String] = []

    init() throws { listener = try NWListener(using: .tcp, on: .any) }

    // the port, once the server is ready
    func start() -> UInt16? {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.lock(); self.connections.append(connection); self.lock.unlock()
            connection.start(queue: self.queue)
            self.read(connection, Data())
        }
        listener.start(queue: queue)
        return ready.wait(timeout: .now() + 10) == .success ? listener.port?.rawValue : nil
    }

    func stop() {
        listener.cancel()
        lock.lock(); let all = connections; lock.unlock()
        all.forEach { $0.cancel() }
    }

    // forgets the requests so far, and sets where the next ones are redirected to
    func redirect(to locations: [String]) {
        lock.lock(); requests = []; next = locations; lock.unlock()
    }

    // the headers of each request, with names in lower case, and the path as ":path"
    var received: [[String: String]] { lock.lock(); defer { lock.unlock() }; return requests }

    private func read(_ connection: NWConnection, _ data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] more, _, isComplete, error in
            guard let self else { return }
            let all = data + (more ?? Data())
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else {
                if !isComplete && error == nil { self.read(connection, all) }
                return
            }
            self.answer(connection, String(decoding: all[..<end.lowerBound], as: UTF8.self))
        }
    }

    private func answer(_ connection: NWConnection, _ head: String) {
        let lines = head.components(separatedBy: "\r\n")
        var headers = [":path": lines[0].components(separatedBy: " ")[1]]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        lock.lock()
        requests.append(headers)
        let location = headers["range"] == nil || next.isEmpty ? nil : next.removeFirst()
        lock.unlock()
        let half = 500_000
        var reply: String
        var body = Data(count: half)
        if let location {
            reply = "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\n"
            body = Data()
        } else if let range = headers["range"], let start = Int(range.dropFirst("bytes=".count).prefix { $0.isNumber }) {
            body = Data(count: 2 * half - start)
            reply = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(body.count)\r\n"
                + "Content-Range: bytes \(start)-\(2 * half - 1)/\(2 * half)\r\nETag: \"1\"\r\n"
        } else {
            reply = "HTTP/1.1 200 OK\r\nContent-Length: \(2 * half)\r\nAccept-Ranges: bytes\r\nETag: \"1\"\r\n"
        }
        reply += "Last-Modified: Thu, 01 Jan 2026 00:00:00 GMT\r\n\r\n"
        connection.send(content: Data(reply.utf8) + body, completion: .contentProcessed { [weak self] _ in self?.read(connection, Data()) })
    }
}

// holds each request to this machine, and never sends it
private final class HoldingProtocol: URLProtocol {
    static let started = DispatchSemaphore(value: 0)
    override class func canInit(with request: URLRequest) -> Bool { return request.url?.host == "localhost" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { return request }
    override func startLoading() { HoldingProtocol.started.signal() }
    override func stopLoading() {}
}

private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    var onData: (() -> Void)?
    var onComplete: ((Error?) -> Void)?
    var redirects: [URLRequest] = []

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) { onData?() }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { onComplete?(error) }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        redirects.append(request)
        completionHandler(request)
    }
}

// a task delegate that would decide server trust
private final class TrustingDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.performDefaultHandling, nil)
    }
}

/// A download from resume data: what the target of a redirect gets, the check of the task delegate, and the error
/// after a pin failure.
final class ResumedDownload400Tests: XCTestCase {
    // the headers that the package can add, with the names that the tests configure
    private let added = ["App-Token", "App-Trace", "App-Status", "Signature", "Signature-Input", "Content-Digest", "Api-Key"]
    private var server: FileServer!
    private var port: UInt16 = 0
    private var delegate: DownloadDelegate!
    private var session: ApproovURLSession!

    override func setUpWithError() throws {
        try super.setUpWithError()
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        ApproovService.setTokenHeader(header: "App-Token", prefix: nil)
        ApproovService.setTraceIDHeader(header: "App-Trace")
        ApproovService.setStatusHeader(header: "App-Status")
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        try ApproovService.initialize(config: testAccountID, comment: nil)
        server = try FileServer()
        port = try XCTUnwrap(server.start())
        delegate = DownloadDelegate()
        session = ApproovURLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
    }

    override func tearDown() {
        session?.invalidateAndCancel()
        server?.stop()
        MockSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    // resume data of a download whose request has each header that the package can add, and one of the app
    private func resumeData() throws -> Data {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://localhost:\(port)/file")))
        for name in added + ["X-App"] { request.setValue("value", forHTTPHeaderField: name) }
        return try resumeData(of: request, in: session)
    }

    // resume data of a download of a request that the package protected
    private func protectedResumeData() throws -> Data {
        _ = try ApproovService.fetchSecureString(key: "own-key", newDef: "secret-value")
        let base = try XCTUnwrap(ProcessInfo.processInfo.environment["TESTING_REPLY_URL"])
        var request = URLRequest(url: try XCTUnwrap(URL(string: base)))
        request.setValue("own-key", forHTTPHeaderField: "Api-Key")
        request.setValue("value", forHTTPHeaderField: "X-App")
        request = try ApproovService.process(request, sessionConfig: nil)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "App-Token"))
        XCTAssertNotNil(request.value(forHTTPHeaderField: "App-Status"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Api-Key"), "secret-value")
        // the server on this machine has no TLS, so a session without the package sends the request to it
        request.url = URL(string: "http://localhost:\(port)/file")
        let plain = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { plain.finishTasksAndInvalidate() }
        return try resumeData(of: request, in: plain)
    }

    private func resumeData(of request: URLRequest, in session: URLSession) throws -> Data {
        let hasData = expectation(description: "data")
        hasData.assertForOverFulfill = false
        delegate.onData = { hasData.fulfill() }
        let task = session.downloadTask(with: request)
        task.resume()
        wait(for: [hasData], timeout: 10)
        let cancelled = expectation(description: "resume data"), completed = expectation(description: "completed")
        delegate.onComplete = { _ in completed.fulfill() }
        var data: Data?
        task.cancel { data = $0; cancelled.fulfill() }
        wait(for: [cancelled, completed], timeout: 10)
        delegate.onData = nil
        delegate.onComplete = nil
        return try XCTUnwrap(data)
    }

    // resumes a download with a completion handler or with the delegate, and returns its error
    @available(*, deprecated)
    private func resume(_ data: Data, in session: ApproovURLSession, hasHandler: Bool,
                        _ whileRunning: (URLSessionTask) -> Void = { _ in },
                        prepare: (URLSessionTask) -> Void = { _ in }) -> Error? {
        let done = expectation(description: "resumed download")
        var result: Error?
        let task: URLSessionDownloadTask
        if hasHandler {
            task = session.downloadTask(withResumeData: data) { _, _, error in result = error; done.fulfill() }
        } else {
            delegate.onComplete = { result = $0; done.fulfill() }
            task = session.downloadTask(withResumeData: data)
        }
        prepare(task)
        task.resume()
        whileRunning(task)
        wait(for: [done], timeout: 10)
        delegate.onComplete = nil
        return result
    }

    @available(*, deprecated)
    func testTheTargetOfEachRedirectGetsNoHeaderOfThePackage() throws {
        let same = "http://localhost:\(port)", other = "http://127.0.0.1:\(port)"
        for hasHandler in [false, true] {
            for locations in [[other + "/1"], [same + "/1"], [same + "/1", other + "/2"], [other + "/1", other + "/2"]] {
                let name = "handler: \(hasHandler), \(locations)"
                let data = try resumeData()
                server.redirect(to: locations)
                delegate.redirects = []
                XCTAssertNil(resume(data, in: session, hasHandler: hasHandler), name)
                let received = server.received
                XCTAssertEqual(received.count, locations.count + 1, name)
                // the resumed request itself is not changed
                XCTAssertEqual(received.first?["app-token"], "value", name)
                for target in received.dropFirst() {
                    for header in added { XCTAssertNil(target[header.lowercased()], "\(name): \(header)") }
                    XCTAssertNil(target["approov-token"], name)
                    XCTAssertEqual(target["x-app"], "value", name)
                    XCTAssertNotNil(target["range"], name)
                }
                // the delegate of the app gets the same request
                XCTAssertEqual(delegate.redirects.count, locations.count, name)
                for request in delegate.redirects {
                    for header in added { XCTAssertNil(request.value(forHTTPHeaderField: header), "\(name): \(header)") }
                }
            }
        }
    }

    @available(*, deprecated)
    func testTheTargetGetsNoHeaderOfThePackageAfterTheAppChangesTheNames() throws {
        for isRestarted in [false, true] {
            for hasHandler in [false, true] {
                let name = "restarted: \(isRestarted), handler: \(hasHandler)"
                ApproovService.setTokenHeader(header: "App-Token", prefix: nil)
                ApproovService.setTraceIDHeader(header: "App-Trace")
                ApproovService.setStatusHeader(header: "App-Status")
                ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
                let data = try protectedResumeData()
                if isRestarted {
                    ApproovService.resetForTesting()
                    MockSDKAttesterProxyController.resetSdkForTesting()
                    try ApproovService.initialize(config: testAccountID, comment: nil)
                }
                ApproovService.setTokenHeader(header: "New-Token", prefix: nil)
                ApproovService.setTraceIDHeader(header: nil)
                ApproovService.setStatusHeader(header: nil)
                ApproovService.removeSubstitutionHeader(header: "Api-Key")
                server.redirect(to: ["http://127.0.0.1:\(port)/1", "http://localhost:\(port)/2"])
                delegate.redirects = []
                XCTAssertNil(resume(data, in: session, hasHandler: hasHandler), name)
                let received = server.received
                XCTAssertEqual(received.count, 3, name)
                XCTAssertNotNil(received.first?["app-token"], name)
                for target in received.dropFirst() {
                    for header in added { XCTAssertNil(target[header.lowercased()], "\(name): \(header)") }
                    XCTAssertEqual(target["x-app"], "value", name)
                    XCTAssertNotNil(target["range"], name)
                }
                XCTAssertEqual(delegate.redirects.count, 2, name)
                for request in delegate.redirects {
                    for header in added { XCTAssertNil(request.value(forHTTPHeaderField: header), "\(name): \(header)") }
                }
            }
        }
    }

    @available(*, deprecated)
    func testATaskDelegateThatWouldDecideServerTrustIsRejected() throws {
        for hasHandler in [false, true] {
            let data = try resumeData()
            server.redirect(to: [])
            let trusting = TrustingDelegate()
            let error = resume(data, in: session, hasHandler: hasHandler, prepare: { $0.delegate = trusting })
            XCTAssertEqual((error as? URLError)?.code, .cancelled, "handler: \(hasHandler)")
            XCTAssertEqual(server.received.count, 0, "handler: \(hasHandler)")
        }
    }

    @available(*, deprecated)
    func testARefusedConnectionIsAnUntrustedCertificate() throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HoldingProtocol.self] + (configuration.protocolClasses ?? [])
        let holding = ApproovURLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { holding.invalidateAndCancel() }
        for isRefused in [true, false] {
            for hasHandler in [false, true] {
                let data = try resumeData()
                let error = resume(data, in: holding, hasHandler: hasHandler, { task in
                    XCTAssertEqual(HoldingProtocol.started.wait(timeout: .now() + 10), .success)
                    // URLSession cancels a task whose connection the package refuses
                    if isRefused { PinningURLSessionDelegate.recordRefusal(in: holding.pinnedURLSession, host: "localhost", port: Int(port)) }
                    task.cancel()
                })
                XCTAssertEqual((error as? URLError)?.code, isRefused ? .serverCertificateUntrusted : .cancelled,
                               "handler: \(hasHandler), refused: \(isRefused)")
            }
        }
    }
}
