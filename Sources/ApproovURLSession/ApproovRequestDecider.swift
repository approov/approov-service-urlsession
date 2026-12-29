// MIT License
//
// Copyright (c) 2025-present, Approov Ltd.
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

import Approov

/// The decision of your app about one request.
public enum ApproovDecision: Sendable {
    /// Sends the request.
    case proceed
    /// Stops the request, which fails with an `ApproovError`.
    case fail
}

/// Decides if a request goes ahead. The function runs on the thread that processes the request, and can
/// run on several threads at the same time. It must be fast and safe for threads. It must not send a
/// request or call a method that fetches.
public typealias ApproovRequestDecider = @Sendable (ApproovRequestOutcome) -> ApproovDecision

/// What the package learned for one request. It never has the request, the URL, the token, a placeholder
/// value or a secure string.
public struct ApproovRequestOutcome: Sendable {
    /// The host, in lower case and without a trailing dot.
    public let host: String
    /// The status of the token fetch. A failed attestation gives `.success`, with a token that your
    /// backend rejects.
    public let tokenFetchStatus: ApproovTokenFetchStatus
    /// The Attestation Response Code of the token fetch, or an empty string if there is none.
    public let arc: String
    /// One entry for each secure string that the package looked up, in the order of the lookups.
    public let placeholders: [ApproovPlaceholderOutcome]
}

/// The outcome of one secure string that the package looked up.
public struct ApproovPlaceholderOutcome: Sendable {
    /// Where the placeholder is.
    public enum Kind: Sendable {
        case header
        case queryParameter
    }
    /// Where the placeholder is.
    public let kind: Kind
    /// The name of the header or the query parameter.
    public let name: String
    /// The status of the secure string fetch. `.unknownKey` is common, because substitution headers often
    /// carry ordinary values.
    public let status: ApproovTokenFetchStatus
}
