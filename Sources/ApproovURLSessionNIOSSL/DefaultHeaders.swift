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

/// The headers that the transport adds to a request that does not have them.
enum DefaultHeaders {
    static var current: [(String, String)] {
        // the transport does not decompress a response, and without this field a server can select any encoding
        return [("Accept", "*/*"), ("Accept-Encoding", "identity"), ("Accept-Language", acceptLanguage(Locale.preferredLanguages.first ?? "en")),
                ("User-Agent", userAgent)]
    }

    // the app, then CFNetwork, then the kernel
    private static let userAgent: String = {
        func version(_ bundle: Bundle?) -> String? { return bundle?.infoDictionary?["CFBundleVersion"] as? String }
        let name = Bundle.main.infoDictionary?["CFBundleName"] as? String ?? ProcessInfo.processInfo.processName
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/()")
        let app = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "app"
        var system = utsname()
        uname(&system)
        let release = withUnsafeBytes(of: &system.release) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return app + (version(.main).map { "/" + $0 } ?? " (unknown version)")
            + " CFNetwork/\(version(Bundle(identifier: "com.apple.CFNetwork")) ?? "0") Darwin/\(release)"
    }()

    /// The first language of the user, and then the same language without its region.
    static func acceptLanguage(_ identifier: String) -> String {
        let locale = Locale(identifier: identifier)
        guard let language = locale.languageCode, let region = locale.regionCode else { return identifier }
        return "\(language)-\(region),\(language)\(locale.scriptCode.map { "-" + $0 } ?? "");q=0.9"
    }
}
#endif
