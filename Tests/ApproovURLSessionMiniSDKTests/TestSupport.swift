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
import CryptoKit
import Foundation
import Approov
@testable import ApproovURLSessionPackage

// the account ID every test initializes with, in the account ID format the test SDK checks
let testAccountID = "#test-account#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo="

// resets the package as a new app process would, for test files that import the package without
// @testable so that they see only its public surface
func resetApproovServiceForTesting() {
    ApproovService.resetForTesting()
}

// what the processing of a request gave: the request to send, or the error that it fails with and the
// request as it was
struct ProcessedRequest {
    let request: URLRequest
    let error: Error?
}

func processed(_ request: URLRequest, sessionConfig: URLSessionConfiguration?,
               isCancelled: () -> Bool = { false }) -> ProcessedRequest {
    do {
        return ProcessedRequest(request: try ApproovService.process(request, sessionConfig: sessionConfig, isCancelled: isCancelled),
                                error: nil)
    } catch {
        return ProcessedRequest(request: request, error: error)
    }
}

// A server in the process for the hosts below. It records each request, and redirects it while there is a
// location left, else it answers.
final class RedirectServer: URLProtocol {
    struct Received { let request: URLRequest; let body: Data }
    static let api = "https://api.redirect.test"
    static let other = "https://other.redirect.test"
    static let lock = NSLock()
    static var locations: [(Int, String)] = []
    static var received: [Received] = []

    override class func canInit(with request: URLRequest) -> Bool { return request.url?.host?.hasSuffix(".redirect.test") ?? false }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { return request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            var buffer = [UInt8](repeating: 0, count: 4096)
            stream.open()
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        RedirectServer.lock.lock()
        RedirectServer.received.append(Received(request: request, body: body))
        let next = RedirectServer.locations.isEmpty ? nil : RedirectServer.locations.removeFirst()
        RedirectServer.lock.unlock()
        let status = next?.0 ?? 200
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: next.map { ["Location": $0.1] })!
        if let next {
            // the request that URLSession builds for the new location
            var follow = request
            follow.url = URL(string: next.1)
            follow.httpBody = nil
            if status >= 307 {
                if !body.isEmpty { follow.httpBodyStream = InputStream(data: body) }
            } else {
                follow.httpMethod = "GET"
                follow.httpBodyStream = nil
                follow.setValue(nil, forHTTPHeaderField: "Content-Type")
                follow.setValue(nil, forHTTPHeaderField: "Content-Length")
            }
            follow.setValue(nil, forHTTPHeaderField: "Authorization")
            client?.urlProtocol(self, wasRedirectedTo: follow, redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension XCTestCase {
    // the value of one member of a dictionary header, or nil if it has no such member
    func member(_ name: String, of field: String, in request: URLRequest) -> String? {
        guard let value = request.value(forHTTPHeaderField: field) else { return nil }
        let text = ", " + value
        guard let start = text.range(of: ", \(name)=")?.upperBound else { return nil }
        let end = text.range(of: ", (install|account)=", options: .regularExpression, range: start..<text.endIndex)?.lowerBound
        return String(text[start..<(end ?? text.endIndex)])
    }

    // the names of the components that both signatures cover, once both signatures verify over them
    func verifiedComponents(_ request: URLRequest, file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        var covered: [[String]] = []
        for name in ["install", "account"] {
            let input = try XCTUnwrap(member(name, of: "Signature-Input", in: request), name, file: file, line: line)
            let list = try XCTUnwrap(input.components(separatedBy: ")").first).dropFirst()
            let components = list.components(separatedBy: " ").map { String($0.dropFirst().dropLast()) }
            var message = ""
            for component in components {
                let value: String?
                switch component {
                case "@method": value = request.httpMethod
                case "@target-uri": value = request.url?.absoluteString
                default: value = request.value(forHTTPHeaderField: component)
                }
                message += "\"\(component)\": \(try XCTUnwrap(value, component, file: file, line: line))\n"
            }
            message += "\"@signature-params\": \(input)"
            let value = try XCTUnwrap(member(name, of: "Signature", in: request), name, file: file, line: line)
            let signature = try XCTUnwrap(Data(base64Encoded: String(value.dropFirst().dropLast())), file: file, line: line)
            if name == "install" {
                let der = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(Approov.getInstallPublicKey())))
                let key = try P256.Signing.PublicKey(derRepresentation: der)
                XCTAssertTrue(key.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: signature), for: Data(message.utf8)),
                              "the install signature does not cover:\n\(message)", file: file, line: line)
            } else {
                XCTAssertEqual(signature.base64EncodedString(), Approov.getMessageSignature(message),
                               "the account signature does not cover:\n\(message)", file: file, line: line)
            }
            covered.append(components)
        }
        XCTAssertEqual(covered[0], covered[1], file: file, line: line)
        return covered[0]
    }
}
