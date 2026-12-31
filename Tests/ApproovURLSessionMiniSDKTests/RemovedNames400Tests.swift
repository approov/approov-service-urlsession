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

/// The names that version 4.0.0 removed are not in the sources of the package, as public or internal names.
final class RemovedNames400Tests: XCTestCase {
    private let removed = [
        "precheck", "setUseApproovStatusIfNoToken", "getUseApproovStatusIfNoToken", "updateRequestWithApproov",
        "ApproovUpdateResponse", "ApproovFetchDecision", "ApproovRequestMutations", "setApproovHeader",
        "getApproovTokenHeader", "setApproovTraceIDHeader", "getApproovTraceIDHeader", "dataTaskPublisherApproov",
        "ApproovServiceMutator", "setServiceMutator", "getServiceMutator", "ApproovDefaultMessageSigning",
        "SignatureParametersFactory", "getMessageSignature", "getAccountMessageSignature",
        "getInstallMessageSignature", "enableLogging", "initializationFailure", "configurationError",
        "ApproovURLSession", "dataWithApproov", "uploadWithApproov", "downloadWithApproov",
        "dataTaskPublisherWithApproov", "ApproovSessionTaskObserver",
    ]
    // this stays as an internal type
    private let internalOnly = ["SignatureParameters"]

    private func sources() throws -> [(name: String, text: String)] {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ApproovURLSession")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        return try files.map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
    }

    private func matches(_ pattern: String, in text: String) -> Bool {
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    func testNoRemovedNameIsInTheSources() throws {
        let files = try sources()
        // the search finds a name that stays
        XCTAssertTrue(files.contains { matches("\\bpublic static func signRequest\\b", in: $0.text) })
        for file in files {
            // a call to a method of the SDK can have the same name, and starts with "Approov."
            for name in removed where matches("(?<!Approov\\.)\\b\(name)\\b", in: file.text) {
                XCTFail("\(file.name) has \(name)")
            }
            for name in internalOnly where matches("\\b(public|open)\\s+(final\\s+)?(class|struct|enum)\\s+\(name)\\b", in: file.text) {
                XCTFail("\(name) is public in \(file.name)")
            }
        }
    }
}
