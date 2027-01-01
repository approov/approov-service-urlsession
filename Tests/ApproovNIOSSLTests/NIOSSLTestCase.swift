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
import MockSDKTestSupport
@testable import ApproovURLSessionPackage
import ApproovURLSessionNIOSSL

/// The set-up for the tests of the optional product. The root of the test server counts as trusted.
class NIOSSLTestCase: XCTestCase, @unchecked Sendable {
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

    func trust(_ root: String) {
        let text = root.components(separatedBy: "\n").filter { !$0.hasPrefix("-") }.joined()
        ApproovConnectionCheck.testAnchors = .init(certificates: [Data(base64Encoded: text)!], date: Fixture.date)
    }

    /// Sets the pins of the test server and the Managed Trust Roots. With nil, the server is not an API domain.
    func pins(_ own: [String]?, roots: [String] = []) {
        func list(_ pins: [String]) -> String { return "[" + pins.map { "\"\($0)\"" }.joined(separator: ",") + "]" }
        let host = own.map { "\"localhost\":\(list($0))," } ?? ""
        MockSDKAttesterProxyController.loadScenarioJSON("""
        {"activeCase":"test","cases":{"test":{"protectedDomains":[\(own == nil ? "" : "\"localhost\"")],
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
        try ApproovService.initialize(config: "#test-account#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo=", comment: nil)
    }

    func session(_ server: Loopback, mode: HTTPMode = .negotiate) -> URLSession {
        return ApproovService.makeNIOSSLSession(host: "localhost", port: server.port, mode: mode)
    }
}
#endif
