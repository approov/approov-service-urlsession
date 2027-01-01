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
import MockSDKTestSupport
@testable import ApproovURLSessionPackage

/// The check of the certificates that a server sent, without a connection. A test root certificate counts as trusted
/// by the operating system, at a fixed date.
final class ConnectionCheck400Tests: XCTestCase {
    // certificates for these tests only: the root signs the intermediate, which signs the certificates of the servers
    private static let root = "MIIBbjCCAROgAwIBAgIJAMIlK+SJ8mELMAoGCCqGSM49BAMCMBoxGDAWBgNVBAMMD0xvY2FsIFRlc3QgUm9vdDAeFw0yNjEyMzEyMzM1MDVaFw0zNjEyMjgyMzM1MDVaMBoxGDAWBgNVBAMMD0xvY2FsIFRlc3QgUm9vdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABLxVaDlGAh1NIduMY6J9fDpW0wr8A+tP7gxHCRR2jxImN6FpdHmvs7n+AH6+ytX01EGmzk/XuZcwLk+HIAl+rnCjQjBAMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMB0GA1UdDgQWBBTg6xvXOnRnR/SK93eGPdgHfr+oVDAKBggqhkjOPQQDAgNJADBGAiEAya1emfAJhmbPDfWnd7N6sRA/zyvPr/XaDzzZS1lgvqUCIQDRxOI3mg7KscYilYPcLT7zQkElFvieeIfqloK7vQyk0g=="
    private static let intermediate = "MIIBdTCCARugAwIBAgIJAJ+7CawalwgaMAoGCCqGSM49BAMCMBoxGDAWBgNVBAMMD0xvY2FsIFRlc3QgUm9vdDAeFw0yNjEyMzEyMzM1MDVaFw0zNjEyMjgyMzM1MDVaMCIxIDAeBgNVBAMMF0xvY2FsIFRlc3QgSW50ZXJtZWRpYXRlMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEvJyelxKlmQbgWBE3oo6LMnXPoj7Kgw0MsMvgz4zdgEKvZLTEIOlfFYMPaP8UlOHjwU/6OHs3LrtUCwrx75EcqqNCMEAwDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYwHQYDVR0OBBYEFDX+eCC6TwETdUjgjtIQXD9ZipABMAoGCCqGSM49BAMCA0gAMEUCIQDgQo1l5i2scRpua4jmVdt6QpKwsaZXAURhqmE6vZl61AIgWeffckdrC9hkjKCpoptzCNMF1FNgaAz/OJWDA2S3YHA="
    private static let leaf = "MIIBfjCCASSgAwIBAgIJAI/B2VsFT5vHMAoGCCqGSM49BAMCMCIxIDAeBgNVBAMMF0xvY2FsIFRlc3QgSW50ZXJtZWRpYXRlMB4XDTI2MTIzMTIzMzUwNVoXDTI3MTIzMTIzMzUwNVowGjEYMBYGA1UEAwwPTG9jYWwgVGVzdCBPbmx5MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEatnb3SdCI/71e8s1sAzYoodmkDDSk13C7p9yEiuo+S/2tjBsC2OKunTnJGB2pWfImOCSu5+xTU2YiS0Vh7XaNaNLMEkwDAYDVR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwEwFAYDVR0RBA0wC4IJbG9jYWxob3N0MAoGCCqGSM49BAMCA0gAMEUCIQCwIeQnYBGGWZoqS4Kzo4YQgBHscWIBmi+INCj/j6j6xQIgN1kM+X4SPtfEX71ARxyjGk/fyWUqK2IDcd/GBejRG3M="
    private static let leafOfOtherHost = "MIIBgTCCASigAwIBAgIJAI/B2VsFT5vIMAoGCCqGSM49BAMCMCIxIDAeBgNVBAMMF0xvY2FsIFRlc3QgSW50ZXJtZWRpYXRlMB4XDTI2MTIzMTIzMzUwNVoXDTI3MTIzMTIzMzUwNVowGjEYMBYGA1UEAwwPTG9jYWwgVGVzdCBPbmx5MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEatnb3SdCI/71e8s1sAzYoodmkDDSk13C7p9yEiuo+S/2tjBsC2OKunTnJGB2pWfImOCSu5+xTU2YiS0Vh7XaNaNPME0wDAYDVR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwEwGAYDVR0RBBEwD4INb3RoZXIuaW52YWxpZDAKBggqhkjOPQQDAgNHADBEAiBTkP5Kd7mEmppq4S9JnQv97fDfIF7N1rvhyTJcGQXjTQIgD59/Sxy1Vv2qkXNVj5bM8yOH6iV2yIdtRIFgtzT7UlY="
    private static let otherRoot = "MIIBeTCCAR+gAwIBAgIJALtkXkwxRETKMAoGCCqGSM49BAMCMCAxHjAcBgNVBAMMFUxvY2FsIFRlc3QgT3RoZXIgUm9vdDAeFw0yNjEyMzEyMzM1MDVaFw0zNjEyMjgyMzM1MDVaMCAxHjAcBgNVBAMMFUxvY2FsIFRlc3QgT3RoZXIgUm9vdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABNDtHFrJIHZzyZnHeVXXnB5yyDvJkmopUAH1ctMUMzXfOLBY+e7eza1Ja986Vdk0TPUktkqiayYyAmWFqrRqmpyjQjBAMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMB0GA1UdDgQWBBQoewbxG7DHQb2hbPpEimhWqGSpaDAKBggqhkjOPQQDAgNIADBFAiEA1GmJvnqN85N8Rdb3RQZEKVYXeoNDaI4Tn+mT+mhxdLICIAvq3IaDhUSwTDet3F2VCo/mRePW5yvwyU6cpfbKAIGL"
    private let rootPin = "RJgxCKwg3VivOZEHuZqhL8FLdo/GppCbOSScL0tgWMo="
    private let intermediatePin = "5NfugsaLJfOQ1yL6Mv46riCy5BLwDZnAlSXKfZIwEHM="
    private let leafPin = "TUiFYXph7IzftGI/ZUaFxlvnJlaiTpLx3NOJ/tLh7c0="
    private let wrongPin = Data(repeating: 7, count: 32).base64EncodedString()
    private let lock = NSLock()
    private var lines: [(ApproovLogLevel, String)] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        MockSDKAttesterProxyController.reset()
        MockSDKAttesterProxyController.resetSdkForTesting()
        ApproovService.resetForTesting()
        ApproovService.logSink = { [weak self] level, line in
            guard let self else { return }
            self.lock.lock(); self.lines.append((level, line)); self.lock.unlock()
        }
        try trust(Self.root)
        try ApproovService.initialize(config: testAccountID, comment: nil)
    }

    override func tearDown() {
        ApproovService.logSink = nil
        ApproovService.resetForTesting()
        MockSDKAttesterProxyController.reset()
        super.tearDown()
    }

    private func data(_ text: String) throws -> Data { return try XCTUnwrap(Data(base64Encoded: text)) }

    private func trust(_ root: String) throws {
        // 2027-06-01
        ApproovConnectionCheck.testAnchors = .init(certificates: [try data(root)], date: Date(timeIntervalSince1970: 1_811_808_000))
    }

    private func pins(_ own: [String]?, roots: [String] = []) {
        func list(_ pins: [String]) -> String { return "[" + pins.map { "\"\($0)\"" }.joined(separator: ", ") + "]" }
        let host = own.map { "\"localhost\": \(list($0)), " } ?? ""
        MockSDKAttesterProxyController.loadScenarioJSON("{\"activeCase\": \"t\", \"cases\": {\"t\": {\"protectedDomains\": ["
            + (own == nil ? "" : "\"localhost\"") + "], \"pins\": {\"public-key-sha256\": {\(host)\"*\": \(list(roots))}}}}}")
        fetchPins()
    }

    // the SDK gives new pins only after a token fetch, which fails for a host that is not an API domain
    private func fetchPins() {
        _ = try? ApproovService.fetchToken(url: "https://localhost/")
    }

    private func accepts(_ chain: [String] = [leaf, intermediate], host: String = "localhost") throws -> Bool {
        return ApproovConnectionCheck.accepts(chain: try chain.map(data), host: host, port: 443)
    }

    private var errors: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines.filter { $0.0 == .error }.map { $0.1 }
    }

    func testAPinOfEachCertificateInTheChain() throws {
        for (name, pin) in [("leaf", leafPin), ("intermediate", intermediatePin), ("root", rootPin)] {
            pins([wrongPin, pin])
            XCTAssertTrue(try accepts(), name)
        }
        pins([wrongPin])
        XCTAssertFalse(try accepts())
        XCTAssertTrue(errors.contains { $0.contains("pin verification failed for localhost") }, "\(errors)")
    }

    func testTheManagedTrustRoots() throws {
        pins([], roots: [rootPin])
        XCTAssertTrue(try accepts())
        pins([], roots: [wrongPin])
        XCTAssertFalse(try accepts())
        // a domain with its own pins does not use them
        pins([wrongPin], roots: [rootPin])
        XCTAssertFalse(try accepts())
        // neither its own pins nor Managed Trust Roots
        pins([])
        XCTAssertTrue(try accepts())
    }

    func testAHostThatReliesOnTheOperatingSystem() throws {
        pins(nil, roots: [wrongPin])
        XCTAssertTrue(try accepts(), "not listed")
        pins([wrongPin])
        ApproovService.addExclusionURLRegex(urlRegex: "^https://localhost")
        XCTAssertTrue(try accepts(), "excluded")
        ApproovService.removeExclusionURLRegex(urlRegex: "^https://localhost")
        XCTAssertFalse(try accepts())
        MockSDKAttesterProxyController.setPinsUnavailable(true)
        fetchPins()
        XCTAssertTrue(try accepts(), "no pins to read")
        MockSDKAttesterProxyController.setPinsUnavailable(false)
    }

    func testBypassModeChecksTheTrustOnly() throws {
        ApproovService.resetForTesting()
        MockSDKAttesterProxyController.resetSdkForTesting()
        try trust(Self.root)
        try ApproovService.initialize(config: "", comment: nil)
        pins([wrongPin])
        XCTAssertTrue(try accepts())
        XCTAssertFalse(try accepts([Self.leafOfOtherHost, Self.intermediate]))
        try trust(Self.otherRoot)
        XCTAssertFalse(try accepts())
    }

    // each of these is refused, also if a pin matches or the host is not pinned
    func testAChainThatIsNotTrusted() throws {
        for own in [[leafPin, intermediatePin, rootPin], nil] {
            pins(own)
            let cases: [(String, [String], String)] = [
                ("no certificate", [], "localhost"),
                ("not a certificate", ["AAAA"], "localhost"),
                ("one that is not a certificate", [Self.leaf, Self.intermediate, "AAAA"], "localhost"),
                ("a certificate for another host", [Self.leafOfOtherHost, Self.intermediate], "localhost"),
                ("another host", [Self.leaf, Self.intermediate], "other.example"),
                ("no intermediate", [Self.leaf], "localhost"),
                ("an intermediate first", [Self.intermediate, Self.leaf], "localhost"),
            ]
            for (name, chain, host) in cases {
                let count = errors.count
                XCTAssertFalse(try accepts(chain, host: host), name)
                XCTAssertGreaterThan(errors.count, count, "\(name) is not logged")
                XCTAssertTrue(errors.last?.contains(host) ?? false, name)
            }
            try trust(Self.otherRoot)
            XCTAssertFalse(try accepts(), "a root that is not trusted")
            try trust(Self.root)
            XCTAssertTrue(try accepts())
        }
    }

    func testWithoutATestRootOnlyTheOperatingSystemDecides() throws {
        pins([leafPin])
        ApproovConnectionCheck.testAnchors = nil
        XCTAssertFalse(try accepts())
    }
}
