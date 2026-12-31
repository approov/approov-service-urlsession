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
import CommonCrypto
import RawStructuredFieldValues
import Foundation

/// The names of the headers that the package set on a request, nil for each one that it did not set.
struct ApproovAddedHeaders {
    var token: String?
    var status: String?
    var traceID: String?
}

/**
 * ApproovMessageSigning adds the HTTP message signatures (RFC 9421) to a request, as the last change that
 * the package makes. It is internal: the app only turns signing on or off with
 * ApproovService.setMessageSigningEnabled.
 *
 * A request that carries the token of the package gets two signatures, as the members of one Signature and
 * one Signature-Input header: "install", with the key of the app installation, and "account", with the key
 * of the account. Both cover the same components. Signing never fails a request: a signature that cannot be
 * produced is left out, and the request goes ahead with the other one, or unsigned. The backend enforces
 * the signatures.
 */
enum ApproovMessageSigning {

    // the algorithms of the signatures, in the order the package adds them
    private static let ALG_ES256 = "ecdsa-p256-sha256"
    private static let ALG_HS256 = "hmac-sha256"

    // the time in seconds from created to expires, which must allow for a slow request and clock skew
    private static let EXPIRES_LIFETIME: Int64 = 15

    // replace the signatures of the SDK in a test
    static var installSignatureForTesting: ((String) -> String?)?
    static var accountSignatureForTesting: ((String) -> String?)?

    // A missing signature is logged at a higher level the first time in the process, then at debug level,
    // so a device that never produces one does not log on every request. Guarded by missingLogLock.
    private static let missingLogLock = NSLock()
    private static var installMissingLogged = false
    private static var accountMissingLogged = false
    private static var unsignedLogged = false

    static func resetForTesting() {
        installSignatureForTesting = nil
        accountSignatureForTesting = nil
        missingLogLock.lock()
        installMissingLogged = false
        accountMissingLogged = false
        unsignedLogged = false
        missingLogLock.unlock()
    }

    // logs the signatures that could not be produced, each with its reason
    private static func logMissingSignatures(_ missing: [(String, String)], produced: Bool, token: String) {
        guard !missing.isEmpty else { return }
        missingLogLock.lock()
        defer { missingLogLock.unlock() }
        if !produced {
            let first = !unsignedLogged
            unsignedLogged = true
            let detail = missing.map { "\($0.0) signature \($0.1)" }.joined(separator: ", ")
            ApproovService.log(first ? .error : .debug,
                               "ApproovService: no message signature could be produced, proceeding unsigned: \(detail)")
            return
        }
        for (sigId, reason) in missing {
            let line = "ApproovService: \(sigId) message signature \(reason), signed without it"
            if sigId == "account" && hasMskidClaim(token) == false {
                // the account has no message signing secret, so this is not a problem
                ApproovService.log(.debug, line + ": the token has no mskid claim")
                continue
            }
            let first = (sigId == "install") ? !installMissingLogged : !accountMissingLogged
            if sigId == "install" { installMissingLogged = true } else { accountMissingLogged = true }
            ApproovService.log(first ? .warning : .debug, line)
        }
    }

    /**
     * Tells if a token has the mskid claim, which it has only if the account has a message signing secret.
     *
     * @param token is the token, which is never logged
     * @return true or false, or nil if the claims cannot be read, such as those of an encrypted token
     */
    private static func hasMskidClaim(_ token: String) -> Bool? {
        let parts = token.components(separatedBy: ".")
        guard parts.count == 3 else {
            return nil
        }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return claims["mskid"] != nil
    }

    /**
     * Builds the signature parameters for a request: the components that the signatures cover, and the
     * created and expires times. The algorithm is not set.
     *
     * @param provider is the component provider, whose request gets the Content-Digest header
     * @param tokenHeader is the header that carries the token
     * @param added is the names of the headers that the package set on the request
     * @param digestsBody is false if URLSession does not send the body of the request
     * @return the parameters
     */
    private static func signatureParameters(provider: ApproovURLSessionComponentProvider, tokenHeader: String,
                                            added: ApproovAddedHeaders, digestsBody: Bool) -> SignatureParameters {
        let parameters = SignatureParameters()
            .addComponentIdentifier(ApproovURLSessionComponentProvider.DC_METHOD)
            .addComponentIdentifier(ApproovURLSessionComponentProvider.DC_TARGET_URI)
            .addComponentIdentifier(tokenHeader)
        // the times follow the Approov servers' clock, so a wrong device clock does not matter
        let currentTime = ApproovService.serverAdjustedTimeMS() / 1000
        parameters.setCreated(currentTime)
        parameters.setExpires(currentTime + EXPIRES_LIFETIME)
        // a trace or status header of the app is not in these names, so it is not covered
        for header in [added.traceID, added.status] {
            if let header {
                parameters.addComponentIdentifier(header)
            }
        }
        for header in ["Authorization", "Content-Length", "Content-Type"] where provider.hasField(name: header) {
            parameters.addComponentIdentifier(header)
        }
        // a stream can be read only once, by URLSession, so it gets no digest
        var request = provider.getRequest()
        if digestsBody, let body = request.httpBody,
           let digest = try? SFV.serializeDictionary(key: "sha-256", data: sha256(data: body)) {
            request.setValue(digest, forHTTPHeaderField: "Content-Digest")
            provider.setRequest(request)
            parameters.addComponentIdentifier("Content-Digest")
        }
        return parameters
    }

    // the install signature of a message, in the raw form that ES256 requires, or nil if the SDK gives none
    private static func installSignature(_ message: String) throws -> Data? {
        let provided = installSignatureForTesting.map { $0(message) } ?? Approov.getInstallMessageSignature(message)
        guard let provided, let signature = Data(base64Encoded: provided), !signature.isEmpty else {
            return nil
        }
        return try decodeASN_1_DER_ES256_Signature(signature)
    }

    // the account signature of a message, or nil if the SDK gives none
    private static func accountSignature(_ message: String) -> Data? {
        let provided = accountSignatureForTesting.map { $0(message) } ?? Approov.getMessageSignature(message)
        guard let provided, let signature = Data(base64Encoded: provided), !signature.isEmpty else {
            return nil
        }
        return signature
    }

    /**
     * Adds the message signatures to a request that carries the token of the package. They replace any
     * Signature, Signature-Input and Content-Digest header of the app. If no signature can be produced, the
     * request does not change.
     *
     * @param request is the request with the changes of the package
     * @param added is the names of the headers that the package set on the request
     * @param token is the token that the request carries, without its prefix
     * @param digestsBody is false if URLSession does not send the body of the request, as for an upload task
     * @return the signed request, or the same request if it is not signed
     */
    static func sign(_ request: URLRequest, added: ApproovAddedHeaders, token: String, digestsBody: Bool) -> URLRequest {
        guard let tokenHeader = added.token else {
            return request
        }
        let provider = ApproovURLSessionComponentProvider(request: request)
        let parameters = signatureParameters(provider: provider, tokenHeader: tokenHeader, added: added, digestsBody: digestsBody)

        var signatures: [(String, Data)] = []
        var inputs: [(String, InnerList)] = []
        var missing: [(String, String)] = []
        for (sigId, algorithm) in [("install", ALG_ES256), ("account", ALG_HS256)] {
            let member = SignatureParameters(base: parameters)
            member.setAlg(algorithm)
            do {
                // WARNING never log the message as it contains an Approov token which provides access to your API.
                let message = try SignatureBaseBuilder(sigParams: member, ctx: provider).createSignatureBase()
                guard let signature = (sigId == "install") ? try installSignature(message) : accountSignature(message) else {
                    missing.append((sigId, "unavailable"))
                    continue
                }
                inputs.append((sigId, try member.toComponentValue()))
                signatures.append((sigId, signature))
            } catch {
                missing.append((sigId, "failed: \(error.localizedDescription)"))
            }
        }
        logMissingSignatures(missing, produced: !signatures.isEmpty, token: token)
        guard !signatures.isEmpty else {
            return request
        }
        guard let signatureHeader = try? SFV.serializeDictionary(entries: signatures),
              let inputHeader = try? SFV.serializeDictionary(entries: inputs) else {
            ApproovService.log(.error, "ApproovService: message signature headers not serialized, proceeding unsigned")
            return request
        }
        // the request of the provider has the Content-Digest header
        var signed = provider.getRequest()
        signed.setValue(signatureHeader, forHTTPHeaderField: "Signature")
        signed.setValue(inputHeader, forHTTPHeaderField: "Signature-Input")
        return signed
    }

    /**
     * SHA256 of given input bytes.
     *
     * @param data is the input data
     * @return the hash data
     */
    static func sha256(data: Data) -> Data {
        var hash = [UInt8](repeating: 0,  count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes {
            _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &hash)
        }
        return Data(hash)
    }

    // Decode ASN.1 DER encoded ES256 signature into "raw" signature format
    private static func decodeASN_1_DER_ES256_Signature(_ signature: Data) throws -> Data {
        // Work over a 0-based byte array so indexing is safe regardless of any Data slice bounds,
        // and read through a bounds-checked helper so malformed/truncated input THROWS (and is
        // handled fail-open by the caller) rather than triggering an out-of-bounds trap/crash.
        let bytes = [UInt8](signature)
        var offset = 0

        func nextByte() throws -> Int {
            guard offset < bytes.count else {
                throw ApproovError.permanentError(message: "Truncated ASN.1 DER signature")
            }
            let value = Int(bytes[offset])
            offset += 1
            return value
        }

        // Ensure the signature starts with a valid ASN.1 sequence
        guard try nextByte() == 0x30 else {
            throw ApproovError.permanentError(message: "Invalid ASN.1 DER sequence")
        }

        // Read the total length of the sequence
        let sequenceLength = try nextByte()
        guard sequenceLength == bytes.count - 2 else {
            throw ApproovError.permanentError(message: "Invalid ASN.1 DER sequence length")
        }

        // Decode the first integer (r)
        guard try nextByte() == 0x02 else {
            throw ApproovError.permanentError(message: "Invalid ASN.1 DER integer for r")
        }
        let rLength = try nextByte()
        guard rLength > 0, offset + rLength <= bytes.count else {
            throw ApproovError.permanentError(message: "Invalid ASN.1 DER length for r")
        }
        let rBytes = Data(bytes[offset..<(offset + rLength)])
        offset += rLength

        // Decode the second integer (s)
        guard try nextByte() == 0x02 else {
            throw ApproovError.permanentError(message: "Invalid ASN.1 DER integer for s")
        }
        let sLength = try nextByte()
        guard sLength > 0, offset + sLength <= bytes.count else {
            throw ApproovError.permanentError(message: "Invalid ASN.1 DER length for s")
        }
        let sBytes = Data(bytes[offset..<(offset + sLength)])
        offset += sLength

        // Ensure the entire signature has been processed
        guard offset == bytes.count else {
            throw ApproovError.permanentError(message: "Extra data in ASN.1 DER signature")
        }

        return try to32ByteData(bytes: rBytes) + to32ByteData(bytes: sBytes)
    }

    /**
     * Converts one part, encoded as an ASN1Integer, of an ASN.1 DER encoded ES256 signature to a byte array of
     * exactly 32 bytes. Throws IllegalArgumentException if this is not possible.
     *
     * @param bytesAsASN1Integer The ASN1Integer to convert.
     * @return A byte array of length 32, containing the raw bytes of the signature part.
     * @throws IllegalArgumentException if the ASN1Integer is not representing a 32 byte array.
     */
    private static func to32ByteData(bytes: Data) throws -> Data {
        if bytes.count < 32 {
            let padding = Data(repeating: 0, count: 32 - bytes.count)
            return padding + bytes
        } else if bytes.count == 32 {
            // Return as-is if the byte array is exactly 32 bytes
            return bytes
        } else if bytes.count == 33 && bytes.first == 0 {
            // Remove the leading zero if the byte array is 33 bytes and starts with 0
            return bytes.dropFirst()
        } else {
            // Throw an error if the byte array cannot be represented as 32 bytes
            throw ApproovError.permanentError(message: "Not an ASN.1 DER ES256 signature part")
        }
    }
}

/**
 * ApproovURLSessionComponentProvider implements the ComponentProvider protocol for URLSession requests.
 */
class ApproovURLSessionComponentProvider: ComponentProvider {

    private var request: URLRequest

    init(request: URLRequest) {
        self.request = request
    }

    public func getRequest() -> URLRequest {
        return request
    }

    public func setRequest(_ newRequest: URLRequest) {
        self.request = newRequest
    }

    public func getMethod() -> String {
        return request.httpMethod ?? "GET"
    }

    // @authority: the host in lower case, with the port unless it is the scheme's default
    public func getAuthority() -> String {
        guard let url = request.url, let host = url.host else {
            return ""
        }
        let scheme = url.scheme?.lowercased()
        if let port = url.port, !((scheme == "https" && port == 443) || (scheme == "http" && port == 80)) {
            return "\(host.lowercased()):\(port)"
        }
        return host.lowercased()
    }

    public func getScheme() -> String {
        return request.url?.scheme ?? "http"
    }

    // @target-uri: the URL exactly as it is sent, which never carries the fragment or the userinfo. An explicit
    // default port stays, because URLSession sends it in the Host header and the backend rebuilds the value from
    // that. An empty path is sent as "/", so it is signed as "/" too.
    public func getTargetUri() -> String {
        let url = request.url?.absoluteString ?? ""
        let target = Self.removeUserinfo(url.firstIndex(of: "#").map { String(url[..<$0]) } ?? url)
        guard hasEmptyPath() else {
            return target
        }
        // the target is scheme://authority[?query], and an authority never holds a "?"
        guard let query = target.firstIndex(of: "?") else {
            return target + "/"
        }
        return String(target[..<query]) + "/" + String(target[query...])
    }

    // removes the userinfo, which is everything up to and including the last "@" in the authority. An "@" in
    // the path or query stays. The URL must have no fragment.
    private static func removeUserinfo(_ url: String) -> String {
        guard let separator = url.range(of: "://") else {
            return url
        }
        let authorityEnd = url[separator.upperBound...].firstIndex(where: { $0 == "/" || $0 == "?" }) ?? url.endIndex
        guard let at = url[separator.upperBound..<authorityEnd].lastIndex(of: "@") else {
            return url
        }
        return String(url[..<separator.upperBound]) + String(url[url.index(after: at)...])
    }

    public func getRequestTarget() -> String {
        let query = getRawQuery()
        return query.isEmpty ? getPath() : "\(getPath())?\(query)"
    }

    // @path and @query: as written in the URL, never percent-decoded. An empty path is "/", as RFC 9421
    // section 2.2.6 says and as URLSession sends it.
    public func getPath() -> String {
        if hasEmptyPath() {
            return "/"
        }
        return request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath } ?? ""
    }

    // true if the URL has a host and no path, such as https://api.example.com?a=1
    private func hasEmptyPath() -> Bool {
        guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host, !host.isEmpty else {
            return false
        }
        return components.percentEncodedPath.isEmpty
    }

    // @query: "?" and the query as sent, or "?" alone when there is no query, as RFC 9421 section 2.2.7 says
    public func getQuery() -> String {
        return "?" + getRawQuery()
    }

    // the query as sent, without the "?", or "" when there is no query
    private func getRawQuery() -> String {
        return request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedQuery } ?? ""
    }

    public func getQueryParam(name: String) -> String? {
        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems else {
            return nil
        }
        let values = queryItems.filter { $0.name == name }.compactMap { $0.value }
        if values.count > 1 {
            // From Section 2.2.8 of the spec: If a parameter name occurs multiple times in a request, the named query
            // parameter MUST NOT be included.
            // If multiple parameters are common within an application, it is RECOMMENDED to sign the entire query
            // string using the @query component identifier defined in Section 2.2.7.
            // To indicate that a query param must not be included, we return nil.
            return nil
        }
        return values.first
    }

    public func hasField(name: String) -> Bool {
        return request.value(forHTTPHeaderField: name) != nil
    }

    public func getField(name: String) -> String? {
        guard let value = request.value(forHTTPHeaderField: name) else {
            return nil
        }
        return ApproovURLSessionComponentProvider.combineFieldValues(fields: [value])
    }

    public func hasBody() -> Bool {
        return request.httpBody != nil || request.httpBodyStream != nil
    }
}

