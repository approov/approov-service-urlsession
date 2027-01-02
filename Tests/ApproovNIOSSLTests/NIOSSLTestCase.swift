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

#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import XCTest
import Approov
import CryptoKit
import MockSDKTestSupport
@testable import ApproovURLSessionPackage
import ApproovURLSessionNIOSSL
import NIOHTTP1

/// The set-up for the tests of the optional product. The root of the test server counts as trusted.
class NIOSSLTestCase: XCTestCase, @unchecked Sendable {
    let testConfig = "#test-account#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo="
    let wrongPin = Data(repeating: 3, count: 32).base64EncodedString()

    override func setUpWithError() throws {
        try super.setUpWithError()
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        trust(Fixture.root)
    }

    override func tearDown() {
        ApproovService.resetForTesting()
        MockSDKAttesterProxyController.reset()
        super.tearDown()
    }

    func trust(_ roots: String...) {
        let certificates = roots.map { root in
            Data(base64Encoded: root.components(separatedBy: "\n").filter { !$0.hasPrefix("-") }.joined())!
        }
        ApproovConnectionCheck.testAnchors = .init(certificates: certificates, date: Fixture.date)
    }

    /// Sets the pins of the test server and the Managed Trust Roots. With nil, the server is not an API domain. The server
    /// can also have the address 127.0.0.1, which is an API domain if it has pins.
    func pins(_ own: [String]?, roots: [String] = [], address: [String]? = nil) {
        func list(_ pins: [String]) -> String { return "[" + pins.map { "\"\($0)\"" }.joined(separator: ",") + "]" }
        let hosts = [("localhost", own), ("127.0.0.1", address)].filter { $0.1 != nil }
        let host = hosts.map { "\"\($0.0)\":\(list($0.1 ?? []))," }.joined()
        let domains = list(hosts.map { $0.0 })
        MockSDKAttesterProxyController.loadScenarioJSON("""
        {"activeCase":"test","cases":{"test":{"protectedDomains":\(domains),
         "initialSecureStrings":{"placeholder":"demo-value"},
         "pins":{"public-key-sha256":{\(host)"*":\(list(roots))}}}}}
        """)
    }

    /// Changes the pins after initialize. The SDK gives new pins only after a token fetch, which fails for a host that is
    /// not an API domain.
    func changePins(_ own: [String]?, roots: [String] = []) {
        pins(own, roots: roots)
        _ = try? ApproovService.fetchToken(url: "https://localhost/")
    }

    func initialize(_ own: [String]? = [Fixture.pin], roots: [String] = []) throws {
        pins(own, roots: roots)
        try ApproovService.initialize(config: testConfig, comment: nil)
    }

    /// Recreates the base of each signature from the request that the server got, and checks the signatures.
    func assertSigned(_ head: HTTPRequestHead, _ name: String = "", line: UInt = #line) throws {
        func member(_ header: String, _ key: String) throws -> String {
            let field = try XCTUnwrap(head.headers.first(name: header), name, line: line)
            let entry = try XCTUnwrap(field.components(separatedBy: ", ").first { $0.hasPrefix(key + "=") }, name, line: line)
            return String(entry.dropFirst(key.count + 1))
        }
        for signer in ["install", "account"] {
            let input = try member("signature-input", signer)
            let names = try XCTUnwrap(input.split(separator: ")").first).dropFirst().split(separator: " ")
            var base = ""
            for quoted in names {
                let key = String(quoted.dropFirst().dropLast())
                let value: String
                switch key {
                case "@method": value = head.method.rawValue
                case "@target-uri": value = "https://" + (try XCTUnwrap(head.headers.first(name: "host"))) + head.uri
                default: value = try XCTUnwrap(head.headers.first(name: key))
                }
                base += "\(quoted): \(value)\n"
            }
            base += "\"@signature-params\": \(input)"
            let encoded = String(try member("signature", signer).dropFirst().dropLast())
            if signer == "install" {
                let der = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(Approov.getInstallPublicKey())))
                let key = try P256.Signing.PublicKey(derRepresentation: der)
                let signature = try P256.Signing.ECDSASignature(rawRepresentation: XCTUnwrap(Data(base64Encoded: encoded)))
                XCTAssertTrue(key.isValidSignature(signature, for: Data(base.utf8)), "\(signer) \(name)", line: line)
            } else {
                XCTAssertTrue(encoded == Approov.getMessageSignature(base), "\(signer) \(name)", line: line)
            }
        }
    }

    /// The time that is left until the signatures of a request expire, when the server gets it.
    func timeLeft(_ request: ServerRequest) throws -> TimeInterval {
        let input = try XCTUnwrap(request.head.headers.first(name: "signature-input"))
        let times = input.components(separatedBy: ";expires=").dropFirst().compactMap { TimeInterval($0.prefix { $0.isNumber }) }
        XCTAssertEqual(times.count, 2)
        return try XCTUnwrap(times.min()) - request.time.timeIntervalSince1970
    }

    func session(_ server: Loopback, mode: HTTPMode = .negotiate) -> URLSession {
        return ApproovService.makeNIOSSLSession(mode: mode)
    }
}
#endif
