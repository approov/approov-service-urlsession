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

// ApproovRequestPathError creates the errors a request fails with on the request path, other than a
// decision of the app, which gives an ApproovError. Every one is a URLError, the platform's network
// error, so that the app's error handling sees an ordinary network failure.
enum ApproovRequestPathError {

    /**
     * Creates the error for a configuration error of the app's, such as a required body digest that
     * cannot be generated, which is logged. The message must never quote a value that could be a token
     * or a secure string.
     *
     * @param message is the description of the error
     * @return URLError for the error
     */
    static func configuration(_ message: String) -> URLError {
        ApproovService.log(.error, "ApproovService: " + message)
        return URLError(.unknown, userInfo: [NSLocalizedDescriptionKey: "ApproovService: " + message])
    }

    /**
     * Creates the error for a value the Approov SDK issued, such as a token, that a header cannot carry,
     * which is logged. The header is named but never the value.
     *
     * @param what is the description of the value, such as "token"
     * @param header is the header that cannot carry it
     * @return URLError for the error
     */
    static func sdkValue(_ what: String, header: String) -> URLError {
        return configuration("Approov header \(header): invalid character in SDK \(what)")
    }
}
