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

import Foundation
import Approov

// ApproovRequestPathError creates the errors a request fails with on the request path. Every one is a URLError,
// the platform's network error, so that the app's error handling sees an ordinary network failure.
enum ApproovRequestPathError {
    // the key in the user info for the name of the token fetch status
    static let statusKey = "status"

    /**
     * Creates the error for a request that the request decider of the app stopped.
     *
     * @param host is the host of the request
     * @param status is the status of the token fetch
     * @return networkConnectionLost for a network status, which a retry can solve, else unknown
     */
    static func stopped(host: String, status: ApproovTokenFetchStatus) -> URLError {
        let name = ApproovService.statusName(status)
        let message = "Approov request decision of the app stopped the request to \(host): \(name)"
        ApproovService.log(.debug, "ApproovService: \(message)")
        let isNetwork = [.noNetwork, .poorNetwork, .untrustedNetwork].contains(status)
        return URLError(isNetwork ? .networkConnectionLost : .unknown,
                        userInfo: [NSLocalizedDescriptionKey: message, statusKey: name])
    }

    /**
     * Creates the error for a value the Approov SDK issued, such as a token, that a header cannot carry,
     * which is logged. The header is named but never the value.
     *
     * @param what is the description of the value, such as "token"
     * @param header is the header that cannot carry it
     * @param host is the host of the request
     * @param status is the status of the token fetch
     * @return URLError for the error
     */
    static func sdkValue(_ what: String, header: String, host: String, status: ApproovTokenFetchStatus) -> URLError {
        let name = ApproovService.statusName(status)
        let message = "ApproovService: Approov header \(header) for \(host): invalid character in SDK \(what): \(name)"
        ApproovService.log(.error, message)
        return URLError(.unknown, userInfo: [NSLocalizedDescriptionKey: message, statusKey: name])
    }

    /**
     * Creates the error for a connection that the connection check refused. The cancellation that URLSession
     * gives for it is the underlying error.
     *
     * @param url is the URL of the request, whose host the message names
     * @param cause is the error of URLSession
     * @return URLError for the error
     */
    static func refusedConnection(to url: URL?, cause: Error?) -> URLError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: "Approov pinning: certificate not trusted for \(url?.host ?? "")"]
        info[NSUnderlyingErrorKey] = cause
        info[NSURLErrorFailingURLErrorKey] = url
        info[NSURLErrorFailingURLStringErrorKey] = url?.absoluteString
        return URLError(.serverCertificateUntrusted, userInfo: info)
    }

    /**
     * Gets an error of the transport for the app. URLSession puts its own task in the error, which is not the
     * task that the app has, so it is left out. The outer session adds the task of the app.
     *
     * @param error is the error of the transport
     * @return the same error without a task
     */
    static func withoutTask(_ error: Error) -> Error {
        let original = error as NSError
        let info = original.userInfo.filter { !($0.value is URLSessionTask) && !($0.value is [URLSessionTask]) }
        return NSError(domain: original.domain, code: original.code, userInfo: info)
    }
}
