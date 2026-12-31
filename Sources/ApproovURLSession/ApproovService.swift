// MIT License
//
// Copyright (c) 2016-present, Approov Ltd.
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
import os.log

/// The errors of the package. A message never has a token, a secure string, a path or a query.
public enum ApproovError: Error, LocalizedError {
    case pinningError(message: String)
    /// A network status: NO_NETWORK, POOR_NETWORK or UNTRUSTED_NETWORK. Your app can try again.
    case networkingError(message: String, status: ApproovTokenFetchStatus)
    /// Any other fetch status.
    case fetchStatusError(message: String, status: ApproovTokenFetchStatus)
    /// An error without a fetch status.
    case permanentError(message: String)
    /// A rejected secure string or custom JWT.
    case rejectionError(message: String, ARC: String, rejectionReasons: String)

    /// The fetch status that caused the error, or nil if the error has none.
    public var tokenFetchStatus: ApproovTokenFetchStatus? {
        switch self {
        case let .networkingError(_, status), let .fetchStatusError(_, status):
            return status
        case .rejectionError:
            return .rejected
        case .pinningError, .permanentError:
            return nil
        }
    }

    public var localizedDescription: String {
        get {
            switch self {
            case let .pinningError(message),
                 let .networkingError(message, _),
                 let .fetchStatusError(message, _),
                 let .permanentError(message):
                return message
            case let .rejectionError(message, ARC, rejectionReasons):
                var info: String = ""
                if ARC != "" {
                    info += ", ARC: " + ARC
                }
                if rejectionReasons != "" {
                    info += ", reasons: " + rejectionReasons
                }
                return message + info
            }
        }
    }
    public var errorDescription: String? {
        return localizedDescription
    }
}

// Log level for controlling the verbosity of os_log output from the ApproovService
public enum ApproovLogLevel: Int, Comparable {
    case off = 0
    case error = 1
    case warning = 2
    case info = 3
    case debug = 4
    public static func < (lhs: ApproovLogLevel, rhs: ApproovLogLevel) -> Bool {
        return lhs.rawValue < rhs.rawValue
    }
}

// ApproovService is the interface of the package to the Approov SDK
public class ApproovService {
    // private initializer
    private init() {}

    // the dispatch queue to manage serial access to intializer-modified variables
    private static let initializerQueue = DispatchQueue(label: "ApproovService.initializer", qos: .userInitiated)

    // whether an initialize succeeded, bypass mode included
    private static var serviceIsInitialized = false

    // whether an initialize with a config string succeeded, so requests are protected
    private static var protectionIsEnabled = false

    // the dispatch queue to manage serial access to other ApproovService state
    private static let stateQueue = DispatchQueue(label: "ApproovService.state", qos: .userInitiated)

    // binding header name
    private static var bindingHeader = ""

    // the lock held while a request sets its token binding value and fetches its token, internal so
    // that a test can hold it
    static let bindingLock = NSLock()

    // Approov token default header
    private static var approovTokenHeader = "Approov-Token"

    // Approov token custom prefix: any prefix to be added such as "Bearer "
    private static var approovTokenPrefix = ""

    // Approov TraceID optional header
    private static var approovTraceIDHeader: String? = "Approov-TraceID"

    // header that carries the token fetch status name, or nil if it is off
    private static var approovStatusHeader: String? = "Approov-Status"

    // the request decider of the app, or nil if there is none
    private static var requestDecider: ApproovRequestDecider?

    // whether the requests that carry a token are signed
    private static var messageSigningEnabled = true

    // dedicated queue for thread-safe access to the logging level (separate from stateQueue to
    // avoid nested sync deadlocks when logging is checked inside stateQueue-protected methods)
    private static let loggingQueue = DispatchQueue(label: "ApproovService.logging", qos: .userInitiated)
    private static var _loggingLevel: ApproovLogLevel = .info

    // the current logging level for os_log output from the ApproovService
    static var loggingLevel: ApproovLogLevel {
        get { loggingQueue.sync { _loggingLevel } }
        set { loggingQueue.sync { _loggingLevel = newValue } }
    }

    // receives every line the package writes, with its level, for tests
    private static var _logSink: ((ApproovLogLevel, String) -> Void)?
    static var logSink: ((ApproovLogLevel, String) -> Void)? {
        get { loggingQueue.sync { _logSink } }
        set { loggingQueue.sync { _logSink = newValue } }
    }

    /**
     * Writes one line of the package's log, if the logging level allows its level. Every line the package
     * writes goes through here, so OFF silences the package completely.
     *
     * @param level is the severity of the line
     * @param message is the line, built only if it is written
     */
    static func log(_ level: ApproovLogLevel, _ message: @autoclosure () -> String) {
        guard level != .off, loggingLevel >= level else {
            return
        }
        let line = message()
        logSink?(level, line)
        let type: OSLogType
        switch level {
        case .error: type = .error
        case .info: type = .info
        case .debug: type = .debug
        default: type = .default
        }
        os_log("%{public}@", type: type, line)
    }

    // map of headers that should have their values substituted for secure strings, mapped to their
    // required prefixes
    private static var substitutionHeaders: Dictionary<String, String> = Dictionary()

    // set of query parameters that may be substituted, specified by the key name
    private static var substitutionQueryParams: Set<String> = Set()

    // map of URL regexs that should be excluded from any Approov protection, mapped to the compiled Pattern
    private static var exclusionURLRegexs: Dictionary<String, NSRegularExpression> = Dictionary()

    // the ARC of the most recent fetch the package made, from the request path or a direct method,
    // protected by lastARCQueue
    private static let lastARCQueue = DispatchQueue(label: "ApproovService.lastARC", qos: .userInitiated)
    private static var lastARC = ""


    
    /**
     * Gets the Attestation Response Code (ARC) from the most recent token, secure string or custom JWT
     * fetch made by this package, either for a request or by a direct method. It performs no fetch of its
     * own, so it can be read after a rejected request to correlate with your backend API. An empty
     * string is returned if no fetch has been made, if the last fetch carried no
     * ARC, or if ARC is not enabled for the account.
     *
     * @return the ARC of the most recent fetch, or an empty string
     */
    public static func getLastARC() -> String {
        return lastARCQueue.sync { lastARC }
    }

    /**
     * Does what each fetch needs, whatever its status. It records the ARC as the most recent one, and an
     * empty ARC clears the previous value. It takes a configuration change from the SDK. It reads the pins
     * after each token fetch, because another package in the app can get the report of a change first, and
     * after any other fetch that reports a change.
     *
     * @param result is the fetch result
     * @param isTokenFetch is true for a token fetch
     */
    private static func processFetch(_ result: ApproovTokenFetchResult, isTokenFetch: Bool = false) {
        lastARCQueue.sync { lastARC = result.arc }
        if result.isConfigChanged {
            // this call clears the report of the change
            Approov.fetchConfig()
            log(.info, "ApproovService: dynamic configuration update received")
        }
        if isTokenFetch || result.isConfigChanged {
            ApproovPins.read()
        }
    }

    /**
     * Initializes the package with the config string from `approov sdk -getConfigString` or from the
     * onboarding email. It never changes the configuration that your app set, so your app can set it before
     * or after this call.
     *
     * An empty config string starts bypass mode, in which requests go out without Approov protection. A later
     * call with a config string turns protection on. An empty config string after that is ignored.
     *
     * Each config string that is not empty goes to the SDK, with the comment as given. If the SDK throws, the
     * package stays in the mode that it was in.
     *
     * @param config is the config string, or an empty string for bypass mode
     * @param comment is an optional comment, which goes to the SDK unchanged
     * @throws the error of the SDK, unchanged
     */
    public static func initialize(config: String, comment: String? = nil) throws {
        try initializerQueue.sync {
            if config.isEmpty {
                if protectionIsEnabled {
                    log(.info, "ApproovService: initialize: empty config string ignored, Approov protection is already on")
                } else {
                    log(.info, "ApproovService: initialize: bypass mode, Approov protection is off")
                    serviceIsInitialized = true
                }
                return
            }

            // the SDK is the only judge of a second call, so each config string goes to it
            var isNewInitialization = true
            do {
                try Approov.initialize(config, updateConfig: "auto", comment: comment)
                log(.info, "ApproovService: initialize: Approov SDK initialized")
            } catch let error as NSError {
                // The SDK method returns NO without an error if the SDK is already initialized with the same
                // config string. Swift shows this as the error _GenericObjCError with code 0.
                guard error.code == 0, error.domain == "Foundation._GenericObjCError" else {
                    // the message of the error may quote the config string, so it is not logged
                    log(.error, "ApproovService: initialize: Approov SDK error \(error.domain) \(error.code)")
                    throw error
                }
                log(.info, "ApproovService: initialize: Approov SDK already initialized")
                isNewInitialization = false
            }
            serviceIsInitialized = true
            // other code can initialize the SDK first, and then this call only turns protection on
            let needsNewConnections = isNewInitialization || !protectionIsEnabled
            if !protectionIsEnabled {
                protectionIsEnabled = true
                // Must match the top CHANGELOG entry (in lock-step with Package.swift releaseTAG
                // and the podspec s.version); bump all three in a PR before tagging a release.
                Approov.setUserProperty("approov-service-urlsession/4.0.0")
            }
            if needsNewConnections {
                // the connections that are open can be ones that these pins do not accept
                ApproovPins.read()
                ApproovPins.requireNewConnections()
            }
        }
    }

    /**
     * Indicates whether the package has been initialized.
     *
     * When initialized with an empty config string this still returns true, even
     * though Approov SDK calls are bypassed and networking proceeds without
     * Approov protection.
     *
     * @return true if the package has been initialized, false otherwise
     */
    public static func isInitialized() -> Bool {
        initializerQueue.sync {
            serviceIsInitialized
        }
    }

    /**
     * Indicates whether Approov protection is enabled. If initialization used an empty config string then the
     * package is initialized but Approov protection is bypassed.
     *
     * @return true if Approov protection is enabled, false otherwise
     */
    public static func isApproovEnabled() -> Bool {
        initializerQueue.sync {
            protectionIsEnabled
        }
    }

    /**
     * Indicates whether the package has been initialized and processes requests. This is
     * true in bypass mode too. It is the same as isInitialized().
     *
     * @return true if the package has been initialized, false otherwise
     */
    public static func isApproovServiceEnabled() -> Bool {
        return isInitialized()
    }

    /**
     * Indicates whether Approov protection is enabled, false in bypass mode or before
     * initialization. It is the same as isApproovEnabled().
     *
     * @return true if Approov protection is enabled, false otherwise
     */
    public static func isApproovProtectionEnabled() -> Bool {
        return isApproovEnabled()
    }

    // throws if Approov protection is not enabled, for a method that calls the SDK
    private static func requireProtection(_ method: String) throws {
        if !isApproovEnabled() {
            log(.error, "ApproovService: \(method): SDK not initialized")
            throw ApproovError.permanentError(message: "\(method): SDK not initialized")
        }
    }

    /**
     * Tells if a string can be the name of a header: one or more of the characters that RFC 9110 permits.
     *
     * @param name is the name
     * @return true if a request can carry a header with this name
     */
    static func isHeaderName(_ name: String) -> Bool {
        return !name.isEmpty && name.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                return true
            default:
                return "!#$%&'*+-.^_`|~".utf8.contains(byte)
            }
        }
    }

    // checks the arguments of a configuration method, and logs one error if a request cannot carry them;
    // the line has neither argument, because one of them could be a value given by mistake
    private static func canSend(header: String, prefix: String = "", method: String) -> Bool {
        if isHeaderName(header) && isHeaderCarriable(prefix) {
            return true
        }
        log(.error, "ApproovService: \(method): a request cannot carry this header name or prefix, nothing is changed")
        return false
    }

    /**
     * Sets a development key indicating that the app is a development version and it should
     * pass attestation even if the app is not registered or it is running on an emulator. The
     * development key value can be rotated at any point in the account if a version of the app
     * containing the development key is accidentally released. This is primarily
     * used for situations where the app package must be modified or resigned in
     * some way as part of the testing process.
     *
     * @param devKey is the development key to be used
     * @throws ApproovError if Approov protection is not enabled
     */
    public static func setDevKey(devKey: String) throws {
        try requireProtection("setDevKey")
        stateQueue.sync {
            Approov.setDevKey(devKey)
            log(.debug, "ApproovService: setDevKey")
        }
    }

    /**
     * Sets the header that the Approov token is added on, as well as an optional
     * prefix String (such as "Bearer "). By default the token is provided on
     * "Approov-Token" with no prefix.
     * An argument that a request cannot carry changes nothing, and the package logs an error.
     *
     * @param header is the header to place the Approov token on
     * @param prefix is any prefix String for the Approov token header, or nil for no prefix
     */
    public static func setTokenHeader(header: String, prefix: String?) {
        guard canSend(header: header, prefix: prefix ?? "", method: "setTokenHeader") else {
            return
        }
        stateQueue.sync {
            approovTokenHeader = header
            approovTokenPrefix = prefix ?? ""
            log(.debug, "ApproovService: setTokenHeader: \(header) \(prefix ?? "")")
        }
    }

    /**
     * Gets the header that is used to add the Approov token.
     *
     * @return the name of the header used for the Approov token
     */
    public static func getTokenHeader() -> String {
        return stateQueue.sync {
            return approovTokenHeader
        }
    }

    /**
     * Gets the prefix added before the Approov token in its header.
     *
     * @return the prefix, or the empty string for none
     */
    public static func getTokenPrefix() -> String {
        return stateQueue.sync {
            return approovTokenPrefix
        }
    }

    /**
     * Sets the header name used to provide the optional Approov TraceID debug value. Passing
     * nil disables the TraceID header.
     * An argument that a request cannot carry changes nothing, and the package logs an error.
     *
     * @param header is the header to place the Approov TraceID on, or nil to disable it
     */
    public static func setTraceIDHeader(header: String?) {
        if let header, !canSend(header: header, method: "setTraceIDHeader") {
            return
        }
        stateQueue.sync {
            approovTraceIDHeader = header
            log(.debug, "ApproovService: setTraceIDHeader: \(header ?? "nil")")
        }
    }

    /**
     * Gets the header that is used to add the optional Approov TraceID debug value.
     *
     * @return the name of the header used for the Approov TraceID, or nil if disabled
     */
    public static func getTraceIDHeader() -> String? {
        return stateQueue.sync {
            return approovTraceIDHeader
        }
    }

    /**
     * Sets the header that carries the name of the token fetch status, such as "NO_NETWORK". The
     * default is "Approov-Status". The header is not proof of anything, because any client can send it.
     * An argument that a request cannot carry changes nothing, and the package logs an error.
     *
     * @param header is the header to place the status name on, or nil to turn it off
     */
    public static func setStatusHeader(header: String?) {
        if let header, !canSend(header: header, method: "setStatusHeader") {
            return
        }
        stateQueue.sync {
            approovStatusHeader = header
            log(.debug, "ApproovService: setStatusHeader: \(header ?? "nil")")
        }
    }

    /**
     * Gets the header that carries the name of the token fetch status.
     *
     * @return the name of the header, or nil if it is off
     */
    public static func getStatusHeader() -> String? {
        return stateQueue.sync {
            return approovStatusHeader
        }
    }

    /**
     * Sets a binding header that must be present on all requests using the Approov service. A
     * header should be chosen whose value is unchanging for most requests (such as an
     * Authorization header). A hash of the header value is included in the issued Approov tokens
     * to bind them to the value. This may then be verified by the backend API integration. This
     * method should typically only be called once. A header name that a request cannot carry, or a header
     * that is already used for secure string substitution, changes nothing, and the package logs an error.
     *
     * @param header is the header to use for Approov token binding, or an empty string to turn it off
     */
    public static func setBindingHeader(header: String) {
        guard header.isEmpty || canSend(header: header, method: "setBindingHeader") else {
            return
        }
        stateQueue.sync {
            if substitutionHeaders.keys.contains(where: { $0.caseInsensitiveCompare(header) == .orderedSame }) {
                log(.error, "ApproovService: setBindingHeader: \(header) is used for secure string substitution, nothing is changed")
                return
            }
            bindingHeader = header
            log(.debug, "ApproovService: setBindingHeader: \(header)")
        }
    }

    /**
     * Sets the logging level of the package.
     *
     * This controls all logging emitted by the package. Set to `.debug`
     * when collecting diagnostics for customer issues.
     *
     * @param level the desired severity level
     */
    public static func setLoggingLevel(_ level: ApproovLogLevel) {
        loggingLevel = level
        log(.info, "ApproovService: logging level set to \(level.rawValue)")
    }

    /**
     * Sets the request decider of the app, which decides if a request goes ahead. Without one, no fetch
     * status fails a request. The package calls it once for each request it processes, after the token
     * fetch and the secure string fetches, and before the signatures. It calls it only for an https
     * request whose token fetch returned SUCCESS or UNPROTECTED_URL, or a failure status for one of your
     * API domains. It never calls it for NO_APPROOV_SERVICE, so that an outage of the Approov service
     * cannot stop the app.
     *
     * @param decider is the function that decides, or nil to remove it
     */
    public static func setRequestDecider(_ decider: ApproovRequestDecider?) {
        stateQueue.sync {
            requestDecider = decider
            log(.debug, "ApproovService: setRequestDecider: \(decider == nil ? "removed" : "set")")
        }
    }

    /**
     * Turns message signing on or off. It is on by default. Each request that carries the token of the
     * package then gets the "install" and the "account" signature (RFC 9421). Signing never fails a
     * request.
     *
     * @param enabled is true to sign requests
     */
    public static func setMessageSigningEnabled(_ enabled: Bool) {
        stateQueue.sync {
            messageSigningEnabled = enabled
            log(.debug, "ApproovService: setMessageSigningEnabled: \(enabled)")
        }
    }

    /**
     * Tells if message signing is on.
     *
     * @return true if requests are signed
     */
    public static func isMessageSigningEnabled() -> Bool {
        return stateQueue.sync {
            return messageSigningEnabled
        }
    }

    /**
     * Adds the name of a header which should be subject to secure strings substitution. This
     * means that if the header is present then the value will be used as a key to look up a
     * secure string value which will be substituted into the header value instead. This allows
     * easy migration to the use of secure strings. A required prefix may be specified to deal
     * with cases such as the use of "Bearer " prefixed before values in an authorization header.
     * An argument that a request cannot carry, or the token binding header, changes nothing, and the
     * package logs an error.
     *
     * @param header is the header to be marked for substitution
     * @param prefix is any required prefix to the value being substituted or nil if not required
     */
    public static func addSubstitutionHeader(header: String, prefix: String?) {
        guard canSend(header: header, prefix: prefix ?? "", method: "addSubstitutionHeader") else {
            return
        }
        stateQueue.sync {
            if header.caseInsensitiveCompare(bindingHeader) == .orderedSame {
                log(.error, "ApproovService: addSubstitutionHeader: \(header) is the token binding header, nothing is changed")
                return
            }
            if prefix == nil {
                substitutionHeaders[header] = ""
                log(.debug, "ApproovService: addSubstitutionHeader: \(header)")
            } else {
                substitutionHeaders[header] = prefix
                log(.debug, "ApproovService: addSubstitutionHeader: \(header) \(prefix!)")
            }
        }
    }

    /**
     * Removes the name of a header if it exists from the secure strings substitution dictionary.
     *
     * @param header is the name of the header to be removed from substitution
     */
    public static func removeSubstitutionHeader(header: String) {
        stateQueue.sync {
            if substitutionHeaders[header] != nil {
                substitutionHeaders.removeValue(forKey: header)
            }
            log(.debug, "ApproovService: removeSubstitutionHeader: \(header)")
        }
    }

    /**
     * Gets the map of headers that are subject to substitution.
     *
     * @return Dictionary of headers that are subject to substitution, mapped to the required prefix
     */
    public static func getSubstitutionHeaders() -> Dictionary<String, String> {
        return stateQueue.sync {
            return substitutionHeaders
        }
    }

    /**
     * Adds a key name for a query parameter that should be subject to secure strings substitution.
     * This means that if the query parameter is present in a URL then the value will be used as a
     * key to look up a secure string value which will be substituted as the query parameter value
     * instead. This allows easy migration to the use of secure strings. 
     *
     * @param key is the query parameter key name to be added for substitution
     */
    public static func addSubstitutionQueryParam(key: String) {
        stateQueue.sync {
            substitutionQueryParams.insert(key)
            log(.debug, "ApproovService: addSubstitutionQueryParam: \(key)")
        }
    }

    /**
     * Removes a query parameter key name previously added using addSubstitutionQueryParam.
     *
     * @param key is the query parameter key name to be removed for substitution
     */
    public static func removeSubstitutionQueryParam(key: String) {
        stateQueue.sync {
            substitutionQueryParams.remove(key)
            log(.debug, "ApproovService: removeSubstitutionQueryParam: \(key)")
        }
    }

    /**
     * Gets the set of substitution query parameters.
     *
     * @return Set of query parameters to be substituted
     */
    public static func getSubstitutionQueryParams() -> Set<String> {
        return stateQueue.sync {
            return substitutionQueryParams
        }
    }

    /**
     * Adds an exclusion URL regular expression. If a URL for a request matches this regular expression
     * then the package does not process it. An excluded request makes no token fetch, so it does not bring new
     * pins to the app. The check of the connection against the pins is removed only if the expression also
     * matches the scheme, host and port alone, such as "https://api.example.com:443". The connection then
     * relies on OS trust. An expression that does not compile changes nothing, and the package logs an error.
     *
     * @param urlRegex is the regular expression that will be compared against URLs to exclude them
     */
    public static func addExclusionURLRegex(urlRegex: String) {
        stateQueue.sync {
            do {
                let regex = try NSRegularExpression(pattern: urlRegex, options: [])
                exclusionURLRegexs[urlRegex] = regex
                log(.debug, "ApproovService: addExclusionURLRegex: \(urlRegex)")
            } catch {
                log(.error, "ApproovService: addExclusionURLRegex: \(urlRegex) error: \(error.localizedDescription)")
            }
        }
    }

    /**
     * Removes an exclusion URL regular expression previously added using addExclusionURLRegex.
     *
     * @param urlRegex is the regular expression that will be compared against URLs to exclude them
     */
    public static func removeExclusionURLRegex(urlRegex: String) {
        stateQueue.sync {
            if exclusionURLRegexs[urlRegex] != nil {
                exclusionURLRegexs.removeValue(forKey: urlRegex)
                // a connection that is open can be one that the exclusion left unchecked
                ApproovPins.requireNewConnections()
                log(.debug, "ApproovService: removeExclusionURLRegex: \(urlRegex)")
            }
        }
    }

    /**
     * Gets a copy of the current exclusion URL regexs.
     *
     * @return Dictionary of the exclusion regexs to their respective patterns.
     */
    public static func getExclusionURLRegexs() -> Dictionary<String, NSRegularExpression> {
        return stateQueue.sync {
            return exclusionURLRegexs
        }
    }

    /**
     * Gets the device ID used by Approov to identify the particular device that the SDK is running on. Note
     * that different Approov apps on the same device will return a different ID. Moreover, the ID may be
     * changed by an uninstall and reinstall of the app.
     *
     * @return String of the device ID or nil if the SDK has none
     * @throws ApproovError if Approov protection is not enabled
     */
    public static func getDeviceID() throws -> String? {
        try requireProtection("getDeviceID")
        let deviceID = Approov.getDeviceID()
        if (deviceID != nil) {
            log(.debug, "ApproovService: getDeviceID \(deviceID!)")
        }
        return deviceID
    }

    /**
     * Directly sets the data hash to be included in subsequently fetched Approov tokens. If the hash is
     * different from any previously set value then this will cause the next token fetch operation to
     * fetch a new token with the correct payload data hash. The hash appears in the
     * 'pay' claim of the Approov token as a base64 encoded string of the SHA256 hash of the
     * data. Note that the data is hashed locally and never sent to the Approov cloud service.
     *
     * @param data is the data to be hashed and set in the token
     * @throws ApproovError if Approov protection is not enabled
     */
    public static func setDataHashInToken(data: String) throws {
        try requireProtection("setDataHashInToken")
        log(.debug, "ApproovService: setDataHashInToken")
        Approov.setDataHashInToken(data)
    }

    /**
     * Sets the install attributes for this app installation, a signed JWT that is sent with future
     * Approov token fetches and appears in later tokens. The server accepts them only if they are
     * signed, within their expiry and bound to this device ID.
     *
     * @param attrs is the signed JWT holding the new install attributes
     * @throws ApproovError if Approov protection is not enabled
     */
    public static func setInstallAttributes(_ attrs: String) throws {
        try requireProtection("setInstallAttributes")
        log(.debug, "ApproovService: setInstallAttributes")
        Approov.setInstallAttrsInToken(attrs)
    }

    /**
     * Sets the install attributes for this app installation, as setInstallAttributes does.
     *
     * @param attrs is the signed JWT holding the new install attributes
     * @throws ApproovError if Approov protection is not enabled
     */
    public static func setInstallAttrsInToken(_ attrs: String) throws {
        try requireProtection("setInstallAttrsInToken")
        log(.debug, "ApproovService: setInstallAttrsInToken")
        Approov.setInstallAttrsInToken(attrs)
    }

    /**
     * Performs an Approov token fetch for the given URL. This should be used in situations where it
     * is not possible to use the networking interception to add the token. This will
     * likely require network access so may take some time to complete. If the attestation fails
     * for any reason then an ApproovError is thrown. This will be ApproovError.networkingError for
     * networking issues where a user initiated retry of the operation should be allowed. Note that
     * the returned token should NEVER be cached by your app, you should call this function when
     * it is needed.
     *
     * @param url is the full URL (including path) for the token fetch
     * @return String of the fetched token
     * @throws ApproovError if there was a problem
     */
    public static func fetchToken(url: String) throws -> String {
        try requireProtection("fetchToken")
        // fetch the Approov token
        let result: ApproovTokenFetchResult = Approov.fetchTokenAndWait(url)
        processFetch(result, isTokenFetch: true)
        log(.debug, "ApproovService: fetchToken: \(statusName(result.status))")

        try checkFetch(result, call: "fetchToken", givesRejection: false)

        // provide the Approov token result
        return result.token
    }

    /**
     * Gets the name of a token fetch status, as the Android SDK names it, for the status header,
     * error messages and logs. The iOS SDK gives prose rather than the name, so the package holds the
     * names. A status this table does not know keeps the SDK's own text.
     *
     * @param status is the token fetch status
     * @return the status name, such as "NO_NETWORK"
     */
    static func statusName(_ status: ApproovTokenFetchStatus) -> String {
        switch status {
        case .success: return "SUCCESS"
        case .noNetwork: return "NO_NETWORK"
        case .untrustedNetwork: return "UNTRUSTED_NETWORK"
        case .poorNetwork: return "POOR_NETWORK"
        case .noApproovService: return "NO_APPROOV_SERVICE"
        case .badURL: return "BAD_URL"
        case .unknownURL: return "UNKNOWN_URL"
        case .unprotectedURL: return "UNPROTECTED_URL"
        case .notInitialized: return "NOT_INITIALIZED"
        case .rejected: return "REJECTED"
        case .disabled: return "DISABLED"
        case .unknownKey: return "UNKNOWN_KEY"
        case .badKey: return "BAD_KEY"
        case .badPayload: return "BAD_PAYLOAD"
        case .internalError: return "INTERNAL_ERROR"
        @unknown default: return Approov.string(from: status)
        }
    }

    /**
     * Gets the current time corrected to the Approov servers' clock, in milliseconds since the epoch.
     * Message signatures take their created and expires times from it. If the Approov SDK gives no time,
     * it is the device clock.
     *
     * @return the current time in milliseconds, adjusted to the Approov servers' clock
     * @throws ApproovError if Approov protection is not enabled
     */
    public static func getServerAdjustedCurrentTimeMS() throws -> Int64 {
        try requireProtection("getServerAdjustedCurrentTimeMS")
        return serverAdjustedTimeMS()
    }

    // whether the device clock warning has been written in this process, protected by loggingQueue
    private static var deviceClockWarned = false

    /**
     * Gets the current time from the Approov SDK, corrected to the Approov servers' clock. If the SDK
     * gives no time, because it is not initialized, the result is the device clock, with one warning.
     *
     * @return the current time in milliseconds since the epoch
     */
    static func serverAdjustedTimeMS() -> Int64 {
        let time = Approov.getServerAdjustedCurrentTimeMS()
        if time > 0 {
            return time
        }
        let firstUse: Bool = loggingQueue.sync {
            defer { deviceClockWarned = true }
            return !deviceClockWarned
        }
        if firstUse {
            log(.warning, "ApproovService: the Approov servers' time is unavailable, using the device clock")
        }
        return Int64(Date().timeIntervalSince1970 * 1000)
    }

    // the request property holding what the package changed on a request, which never holds a value the
    // package installed, only its digest
    private static let protectionKey = "io.approov.service.urlsession.protection"

    // a digest of a header value as the network stack keeps it, trimmed of surrounding whitespace
    private static func headerDigest(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        return ApproovMessageSigning.sha256(data: Data(trimmed.utf8)).base64EncodedString()
    }

    // a copy of a request with the protection record set, or removed when it is nil
    private static func settingProtection(_ record: [String: Any]?, on request: URLRequest) -> URLRequest {
        guard let mutable = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else {
            return request
        }
        if let record {
            URLProtocol.setProperty(record, forKey: protectionKey, in: mutable)
        } else {
            URLProtocol.removeProperty(forKey: protectionKey, in: mutable)
        }
        return mutable as URLRequest
    }

    /**
     * Gets the record of what the package changed on a request it protected.
     *
     * @param request is the request
     * @return the record, or nil if the package did not protect the request
     */
    static func protectionRecord(of request: URLRequest?) -> [String: Any]? {
        guard let request else {
            return nil
        }
        return URLProtocol.property(forKey: protectionKey, in: request) as? [String: Any]
    }

    /**
     * Records on the protected request what the package changed from the app's request: each header it
     * added or changed, with the app's own value and a digest of the installed one, the URL before and
     * after query substitution, and any body set as data, with its method. The body is kept so that a 307
     * or 308 follow-up, which carries the body as a stream, can be given its body again as data.
     *
     * @param original is the request as the app made it
     * @param protected is the request the package protected
     * @return the protected request carrying the record
     */
    private static func recordingProtection(of original: URLRequest, in protected: URLRequest) -> URLRequest {
        let before = original.allHTTPHeaderFields ?? [:]
        var headers: [[String: Any]] = []
        for (name, value) in protected.allHTTPHeaderFields ?? [:] {
            let appValue = before.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
            if appValue == value {
                continue
            }
            var entry: [String: Any] = ["name": name, "installed": headerDigest(value)]
            if let appValue {
                entry["app"] = appValue
            }
            headers.append(entry)
        }
        var record: [String: Any] = ["headers": headers]
        if let originalURL = original.url, let protectedURL = protected.url, originalURL != protectedURL {
            record["originalURL"] = originalURL.absoluteString
            record["protectedURL"] = protectedURL.absoluteString
            record["query"] = substitutedValues(from: originalURL.absoluteString, to: protectedURL.absoluteString)
        }
        if headers.isEmpty && record["protectedURL"] == nil {
            return protected
        }
        if let body = original.httpBody {
            record["body"] = body
            record["method"] = original.httpMethod ?? "GET"
        }
        return settingProtection(record, on: protected)
    }

    // each query value that a substitution changed: its name, the value that the app wrote and a digest of the
    // installed one. A substitution keeps the number and the order of the parameters.
    private static func substitutedValues(from original: String, to protected: String) -> [[String: String]] {
        return zip(queryOccurrences(in: original), queryOccurrences(in: protected)).compactMap { before, after in
            let written = String(original[before.value])
            let installed = String(protected[after.value])
            return written == installed ? nil : ["name": before.name, "app": written, "installed": queryValueDigest(installed)]
        }
    }

    // a digest of the decoded query value, so that a URL that the app encoded again still matches
    private static func queryValueDigest(_ value: String) -> String {
        return headerDigest(value.removingPercentEncoding ?? value)
    }

    /**
     * Puts the placeholders of the app back into a URL that the app changed after a substitution. Each
     * parameter that still has the installed value gets the one that the app wrote. Nothing else changes.
     *
     * @param url is the URL that the app changed
     * @param values is the record of the substituted values
     * @return the URL with the placeholders
     */
    private static func restoringQuery(of url: URL, values: [[String: String]]) -> URL {
        let text = url.absoluteString
        var restored = ""
        var copied = text.startIndex
        // the app can write a name in another form, such as when it builds the URL again with URLComponents
        let decoded = { (name: String) in name.removingPercentEncoding ?? name }
        for occurrence in queryOccurrences(in: text) {
            let digest = queryValueDigest(String(text[occurrence.value]))
            let name = decoded(occurrence.name)
            let candidates = values.filter { $0["installed"] == digest }
            guard let entry = candidates.first(where: { $0["name"] == occurrence.name })
                    ?? candidates.first(where: { $0["name"].map(decoded) == name }),
                  let written = entry["app"] else {
                continue
            }
            restored += text[copied..<occurrence.value.lowerBound] + written
            copied = occurrence.value.upperBound
        }
        return URL(string: restored + text[copied...]) ?? url
    }

    /**
     * Gets the body of a protected attempt for its redirect follow-up, if the follow-up carries the body
     * as a stream and keeps the method, as a 307 or 308 follow-up does. The stream itself is never read.
     *
     * @param record is the record of the attempt that was redirected
     * @param followUp is the follow-up request
     * @return the body of the attempt, or nil if the follow-up does not carry it as a stream
     */
    private static func redirectBody(from record: [String: Any]?, for followUp: URLRequest) -> Data? {
        guard let record, let body = record["body"] as? Data, let method = record["method"] as? String,
              followUp.httpBody == nil, followUp.httpBodyStream != nil,
              (followUp.httpMethod ?? "GET") == method else {
            return nil
        }
        return body
    }

    /**
     * Builds the request for a redirect target as if the app wrote it. It has the URL, method and body that
     * URLSession gives it. Each header that the package set on the redirected request gets the value that the
     * app wrote, or is left out if the app wrote none. A header that URLSession does not send to the target
     * stays left out. The headers are found by name, so nothing that the package added goes to the target
     * even if the network stack wrote its value in another form.
     *
     * @param request is the request that URLSession built for the target
     * @param record is the record of the request that was redirected, or nil if the package did not change it
     * @param sessionConfig is any configuration of the session, whose httpAdditionalHeaders URLSession sends to each target
     * @param isUpload is true for an upload task
     * @return the request for the target
     */
    static func redirectRequest(_ request: URLRequest, record: [String: Any]?, sessionConfig: URLSessionConfiguration?,
                                isUpload: Bool = false) -> URLRequest {
        guard let record else {
            return request
        }
        var built = request
        for entry in record["headers"] as? [[String: Any]] ?? [] {
            guard let name = entry["name"] as? String, built.value(forHTTPHeaderField: name) != nil else {
                continue
            }
            let configured = sessionConfig?.httpAdditionalHeaders?.first {
                ($0.key as? String)?.caseInsensitiveCompare(name) == .orderedSame
            }?.value as? String
            built.setValue(entry["app"] as? String ?? configured, forHTTPHeaderField: name)
        }
        // A 307 or 308 gives the body as a stream, which can be read only once. The same body as data can get
        // a Content-Digest. An upload task sends its own body, not the one in its request.
        if !isUpload, let body = redirectBody(from: record, for: built) {
            built.httpBody = body
        }
        return settingProtection(nil, on: built)
    }

    /**
     * Gets the names of the headers that the package set on a request, from its protection record.
     *
     * @param request is the request
     * @return the names, or none if the package did not change the request
     */
    static func protectedHeaderNames(of request: URLRequest?) -> [String] {
        return (protectionRecord(of: request)?["headers"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    /**
     * Removes each header that the package can add, and each one that it set before, from the request for the
     * target of a resumed download. The headers are found by name. The package can add the token, trace and
     * status headers, the signature headers and the substitution headers.
     *
     * @param request is the request
     * @param added are the names of the headers that the package set when it protected the download
     * @return the request without these headers and without a protection record
     */
    static func removingAddedHeaders(_ request: URLRequest, names added: [String]) -> URLRequest {
        var stripped = settingProtection(nil, on: request)
        let names = [getTokenHeader(), getTraceIDHeader(), getStatusHeader(), "Signature", "Signature-Input", "Content-Digest"]
        for name in names.compactMap({ $0 }) + getSubstitutionHeaders().keys + added {
            stripped.setValue(nil, forHTTPHeaderField: name)
        }
        return stripped
    }

    /**
     * Puts the request of a download from resume data back as the app wrote it. An earlier version of the app can
     * have saved a request that has what the package added. If the request has no record of it, the headers that
     * only the package sets are removed by name.
     *
     * @param request is the request from the resume data
     * @return the request without what the package added
     */
    static func strippingResumedRequest(_ request: URLRequest) -> URLRequest {
        guard protectionRecord(of: request) == nil else {
            return stripProtection(request)
        }
        var stripped = request
        for name in [getTokenHeader(), getTraceIDHeader(), getStatusHeader(), "Signature", "Signature-Input", "Content-Digest"] {
            if let name {
                stripped.setValue(nil, forHTTPHeaderField: name)
            }
        }
        return stripped
    }

    /**
     * Strips what the package added to a request it protected. A header still holding the value the package
     * installed is restored to the app's own value, or removed if the app had none, while a header the app
     * changed since is kept. In the same way, each substituted query value that is still in the URL is
     * restored to the app's placeholder, also if the app changed other parts of the URL. The URL of a
     * redirect target has no such record, so a URL that a server wrote is left exactly as it is.
     *
     * @param request is the request, which may be a later attempt of a protected request
     * @return the request without the package's protection
     */
    static func stripProtection(_ request: URLRequest) -> URLRequest {
        guard let record = protectionRecord(of: request) else {
            return request
        }
        var stripped = request
        for entry in record["headers"] as? [[String: Any]] ?? [] {
            guard let name = entry["name"] as? String, let installed = entry["installed"] as? String,
                  let current = stripped.value(forHTTPHeaderField: name), headerDigest(current) == installed else {
                continue
            }
            stripped.setValue(entry["app"] as? String, forHTTPHeaderField: name)
        }
        if let url = stripped.url, let protectedURL = record["protectedURL"] as? String {
            if url.absoluteString == protectedURL, let originalURL = (record["originalURL"] as? String).flatMap({ URL(string: $0) }) {
                stripped.url = originalURL
            } else {
                stripped.url = restoringQuery(of: url, values: record["query"] as? [[String: String]] ?? [])
            }
        }
        return settingProtection(nil, on: stripped)
    }

    /**
     * Fetches a secure string with the given key. If newDef is not nil then a secure string for
     * the particular app instance may be defined. In this case the new value is returned as the
     * secure string. Use of an empty string for newDef removes the string entry. Note that this
     * call may require network transaction and thus may block for some time, so should not be called
     * from the UI thread. If the attestation fails for any reason then an exception is raised. Note
     * that the returned string should NEVER be cached by your app, you should call this function when
     * it is needed. If the fetch fails for any reason an exception is thrown with description.
     * A rejection throws an Approov.rejectionError type which might include additional information
     * regarding the failure reason.
     * An ApproovError.networkingError exception should allow a retry operation to be performed and finally,
     * if some other status occurs, an ApproovError.fetchStatusError is raised.
     *
     * @param key is the secure string key to be looked up
     * @param newDef is any new definition for the secure string, or nil for lookup only
     * @return secure string (should not be cached by your app) or nil if it was not defined or an error occurred
     * @throws ApproovError if there was a problem
     */
    public static func fetchSecureString(key: String, newDef: String?) throws -> String? {
        try requireProtection("fetchSecureString")
        // determine the type of operation as the values themselves cannot be logged
        var type = "lookup"
        if newDef != nil {
            type = "definition"
        }

        // try and fetch the secure string
        let approovResult = Approov.fetchSecureStringAndWait(key, newDef)
        processFetch(approovResult)
        log(.debug, "ApproovService: fetchSecureString: \(type): \(describe(approovResult))")

        try checkFetch(approovResult, call: "fetchSecureString \(type) for \(key)", allowsUnknownKey: true)
        return approovResult.secureString
    }

    /**
     * Fetches a custom JWT with the given payload. Note that this call will require network
     * transaction and thus will block for some time, so should not be called from the UI thread.
     * If the fetch fails for any reason an exception will be thrown. Exceptions could be due to
     * malformed JSON string provided (then an `ApproovError.fetchStatusError` is raised), a rejection throws
     * an `ApproovError.rejectionError` type which might include additional information regarding the failure
     * reason. An `ApproovError.networkingError` exception should allow a retry operation to be performed. If
     * some other status occurs an `ApproovError.fetchStatusError` is raised.
     *
     * @param payload is the marshaled JSON object for the claims to be included
     * @return custom JWT string or nil if an error occurred
     * @throws ApproovError if there was a problem
     */
    public static func fetchCustomJWT(payload: String) throws -> String? {
        try requireProtection("fetchCustomJWT")
        // fetch the custom JWT
        let approovResult = Approov.fetchCustomJWTAndWait(payload)
        processFetch(approovResult)
        log(.debug, "ApproovService: fetchCustomJWT: \(describe(approovResult))")

        try checkFetch(approovResult, call: "fetchCustomJWT")
        return approovResult.token
    }

    /**
     * Creates the error for a fetch status: networkingError for a network status, which a retry can
     * solve, and fetchStatusError for every other status.
     *
     * @param message is the message of the error, without a token, secure string, path or query
     * @param status is the fetch status
     * @return the error
     */
    static func statusError(message: String, status: ApproovTokenFetchStatus) -> ApproovError {
        switch status {
        case .noNetwork, .poorNetwork, .untrustedNetwork:
            return .networkingError(message: message, status: status)
        default:
            return .fetchStatusError(message: message, status: status)
        }
    }

    // throws for the result of a direct method unless its status is SUCCESS, or an allowed UNKNOWN_KEY;
    // a REJECTED token fetch gives fetchStatusError, as only the other fetches give a reason for it
    private static func checkFetch(_ result: ApproovTokenFetchResult, call: String, allowsUnknownKey: Bool = false,
                                   givesRejection: Bool = true) throws {
        switch result.status {
        case .success:
            return
        case .unknownKey where allowsUnknownKey:
            return
        case .rejected where givesRejection:
            throw ApproovError.rejectionError(message: "\(call): REJECTED", ARC: result.arc,
                                              rejectionReasons: result.rejectionReasons)
        default:
            throw statusError(message: "\(call): \(statusName(result.status))", status: result.status)
        }
    }

    /**
     * Resolves the host of a URL, which Foundation only populates when the string carries a scheme.
     * Callers sometimes pass a bare host name, so that case is handled by parsing it with a scheme
     * added.
     *
     * Matching on an "https" prefix was wrong for every other scheme: "http://example.com" and
     * "wss://example.com" both took the bare-name branch and were rewritten to
     * "https://http://example.com", whose host is not the real one, so the host came back empty or
     * wrong. A non-empty host is now required at each step, because Foundation returns an empty
     * string rather than nil for some malformed inputs and an empty host is not a resolution.
     *
     * Used for logging only. The token fetch is driven from the full URL string, so this does not
     * decide whether a host is protected.
     *
     * @param url is the URL being handled
     * @return the host name, or an empty string when none can be resolved
     */
    // internal rather than private so the resolution can be tested directly. Not part of the public API.
    static func hostnameFromURL(url: URL) -> String {
        // Already a complete URL: use its host as it stands.
        if url.scheme != nil, let host = url.host, !host.isEmpty {
            return host
        }
        // No scheme, so treat the string as a bare host name, which needs one before it will parse.
        if let host = URL(string: "https://" + url.absoluteString)?.host, !host.isEmpty {
            return host
        }
        return ""
    }

    /**
     * Gets the form of a URL that may be logged or put in an error message: scheme, host, any port that is
     * not the default for the scheme, and path, without the user info, query or fragment, which may carry
     * personal data or a secure string. A string that is not an http or https URL is not shown.
     *
     * @param url is the URL string
     * @return the loggable form of the URL
     */
    static func loggableURL(_ url: String) -> String {
        guard var components = URLComponents(string: url),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty else {
            return "(URL not shown)"
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        if components.port == (scheme == "https" ? 443 : 80) {
            components.port = nil
        }
        return components.string ?? "(URL not shown)"
    }

    /**
     * Fetches the token for a request, bound to the value of the token binding header if the request
     * carries it. The SDK holds one binding value for the process, so the value is set and the token is
     * fetched under bindingLock, as otherwise two requests that bind different values can each get a
     * token bound to the value of the other. Requests without a binding value do not take the lock.
     *
     * @param url is the URL to fetch the token for
     * @param bindingValue is the value of the binding header, or nil if the request does not carry it
     * @param checkCancelled throws if the app cancelled the request, which can wait for the lock
     * @return the token fetch result
     * @throws Error if the app cancelled the request, for which nothing is then fetched
     */
    private static func fetchToken(for url: URL, bindingValue: String?, checkCancelled: () throws -> Void) throws -> ApproovTokenFetchResult {
        guard let bindingValue else {
            try checkCancelled()
            return Approov.fetchTokenAndWait(url.absoluteString)
        }
        bindingLock.lock()
        defer { bindingLock.unlock() }
        try checkCancelled()
        Approov.setDataHashInToken(bindingValue)
        return Approov.fetchTokenAndWait(url.absoluteString)
    }

    /**
     * Processes a request: adds the token and the other headers of the package, substitutes the secure
     * strings and signs the result. A request that the package does not process comes back as the app
     * wrote it, without what the package added to it before.
     *
     * @param request is the request to send
     * @param sessionConfig is any URLSessionConfiguration whose httpAdditionalHeaders are consulted for token binding and header substitution lookups (these headers are not merged into the returned request)
     * @param substitutesQuery is false for a redirect to a URL that the app did not write, whose query is not substituted
     * @param digestsBody is false for an upload task, which does not send the body of its request
     * @param isCancelled tells, before the token fetch and after each fetch, if the app cancelled the request, which then fails with URLError.cancelled
     * @return the request to send
     * @throws Error if the request must not be sent
     */
    static func process(_ request: URLRequest, sessionConfig: URLSessionConfiguration?,
                        substitutesQuery: Bool = true, digestsBody: Bool = true,
                        isCancelled: () -> Bool = { false }) throws -> URLRequest {
        guard let url = request.url else {
            log(.info, "ApproovService: no url provided")
            return request
        }
        // a request the package already protected, sent again, is first put back as the app wrote it, so
        // that a substituted secret is never looked up as a key and nothing is added twice
        let written = stripProtection(request)
        let writtenURL = written.url ?? url
        if !isApproovEnabled() {
            log(.debug, "ApproovService: Approov unavailable, forwarding: \(writtenURL.host ?? "")")
            return written
        }
        if isExcluded(writtenURL) {
            log(.debug, "ApproovService: excluded, forwarding: \(writtenURL.host ?? "")")
            return written
        }
        return try protect(written, url: writtenURL, sessionConfig: sessionConfig, substitutesQuery: substitutesQuery,
                           digestsBody: digestsBody, isCancelled: isCancelled)
    }

    // tells if a URL matches an exclusion of the app
    private static func isExcluded(_ url: URL) -> Bool {
        return isExcluded(url.absoluteString)
    }

    /**
     * Tells if an exclusion of the app removes the pin check of a connection. The check is done once for a
     * connection, which can carry requests for any path, so the exclusions are matched against the URL of
     * the host and port alone. An exclusion for only some paths does not match it.
     *
     * @param host is the host of the connection
     * @param port is the port of the connection
     * @return true if the connection is not checked against the pins
     */
    static func isExcludedConnection(host: String, port: Int) -> Bool {
        return isExcluded("https://\(host.contains(":") ? "[\(host)]" : host):\(port)")
    }

    private static func isExcluded(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return getExclusionURLRegexs().values.contains { $0.firstMatch(in: text, options: [], range: range) != nil }
    }

    // stops the processing of a request that the app cancelled
    private static func checkCancellation(_ isCancelled: () -> Bool, host: String) throws {
        if isCancelled() {
            log(.debug, "ApproovService: request to \(host) cancelled")
            throw URLError(.cancelled)
        }
    }

    /**
     * Fetches a token for a request that is not excluded, and adds what its status allows:
     * - https and SUCCESS: the token, status and trace headers, the secure strings and the signatures.
     * - https and UNPROTECTED_URL: the secure strings only.
     * - https and a failure status, for an Approov API domain: the status and trace headers only.
     * - Anything else: nothing, so the request goes out as the app wrote it.
     *
     * @param request is the request as the app wrote it
     * @param url is the URL of the request
     * @param sessionConfig is any URLSessionConfiguration whose httpAdditionalHeaders are consulted
     * @param substitutesQuery is true if query parameters are substituted
     * @param digestsBody is false for an upload task, which does not send the body of its request
     * @param isCancelled tells if the app cancelled the request
     * @return the request to send
     * @throws Error if the request must not be sent
     */
    private static func protect(_ request: URLRequest, url: URL, sessionConfig: URLSessionConfiguration?,
                                substitutesQuery: Bool, digestsBody: Bool,
                                isCancelled: () -> Bool) throws -> URLRequest {
        let hostname = hostnameFromURL(url: url)

        // get all of the headers including those from the session configuration, by lower case name, so that
        // a header of the request replaces one of the session whatever the case of their names
        var allHeaders: [String: String] = [:]
        for (key, value) in sessionConfig?.httpAdditionalHeaders ?? [:] {
            if let key = key as? String, let value = value as? String {
                allHeaders[key.lowercased()] = value
            }
        }
        for (key, value) in request.allHTTPHeaderFields ?? [:] {
            allHeaders[key.lowercased()] = value
        }

        // a request that is not https never gets anything, so its token is only fetched for an API domain
        let isHTTPS = url.scheme?.lowercased() == "https"
        guard isHTTPS || isListedHost(url.host) else {
            logPlaceholdersLeft(in: request, url: url, headers: allHeaders, level: .warning, reason: "not https",
                                includesQuery: substitutesQuery)
            return request
        }

        // fetch the Approov token, bound to the value of the binding header if the request carries it
        let bindHeader = stateQueue.sync {
            return bindingHeader
        }
        let bindingValue = bindHeader.isEmpty ? nil : headerValue(bindHeader, in: allHeaders)
        func checkCancelled() throws { try checkCancellation(isCancelled, host: hostname) }
        let approovResult = try fetchToken(for: url, bindingValue: bindingValue, checkCancelled: checkCancelled)
        processFetch(approovResult, isTokenFetch: true)
        log(.debug, "ApproovService: updateRequest \(hostname): \(approovResult.loggableToken())")
        let status = approovResult.status
        try checkCancelled()

        // a failure status says nothing about the host, so there the pin set decides
        let carriesSecureStrings = status == .success || status == .unprotectedURL
        if !isHTTPS || status == .badURL {
            logPlaceholdersLeft(in: request, url: url, headers: allHeaders, level: .warning,
                                reason: isHTTPS ? statusName(status) : "not https", includesQuery: substitutesQuery)
            return request
        }
        if status == .unknownURL || (!carriesSecureStrings && !isListedHost(url.host)) {
            log(.debug, "ApproovService: token fetch for \(hostname): \(statusName(status)), request sent unchanged")
            logPlaceholdersLeft(in: request, url: url, headers: allHeaders, level: .debug, reason: statusName(status),
                                includesQuery: substitutesQuery)
            return request
        }

        var updated = request
        var added = ApproovAddedHeaders()
        let (tokenHeader, tokenPrefix, traceHeader, statusHeader) = stateQueue.sync {
            (approovTokenHeader, approovTokenPrefix, approovTraceIDHeader, approovStatusHeader)
        }
        if status == .success && !approovResult.token.isEmpty {
            guard isHeaderCarriable(approovResult.token) else {
                throw ApproovRequestPathError.sdkValue("token", header: tokenHeader)
            }
            updated.setValue(tokenPrefix + approovResult.token, forHTTPHeaderField: tokenHeader)
            added.token = tokenHeader
        }
        if status != .unprotectedURL {
            if let statusHeader, !statusHeader.isEmpty {
                updated.setValue(statusName(status), forHTTPHeaderField: statusHeader)
                added.status = statusHeader
            }
            let traceID = approovResult.traceID
            if let traceHeader, !traceHeader.isEmpty, !traceID.isEmpty {
                guard isHeaderCarriable(traceID) else {
                    throw ApproovRequestPathError.sdkValue("trace ID", header: traceHeader)
                }
                updated.setValue(traceID, forHTTPHeaderField: traceHeader)
                added.traceID = traceHeader
            }
        }

        var placeholders: [ApproovPlaceholderOutcome] = []
        // the secure strings come after the headers above, so one can replace a header of the same name
        if carriesSecureStrings {
            try substituteHeaders(&updated, headers: allHeaders, outcomes: &placeholders,
                                  checkCancelled: checkCancelled)
            if substitutesQuery {
                try substituteQueryParams(&updated, outcomes: &placeholders,
                                          checkCancelled: checkCancelled)
            }
        } else {
            logPlaceholdersLeft(in: request, url: url, headers: allHeaders, level: .debug, reason: statusName(status),
                                includesQuery: substitutesQuery)
        }

        // never for NO_APPROOV_SERVICE, so that an outage of the Approov service cannot stop the app
        let (decider, isSigning) = stateQueue.sync { (requestDecider, messageSigningEnabled) }
        if let decider, status != .noApproovService {
            let host = normalisedHost(url.host ?? "")
            let decision = decider(ApproovRequestOutcome(host: host, tokenFetchStatus: status, arc: approovResult.arc,
                                                         placeholders: placeholders))
            try checkCancelled()
            if decision == .fail {
                let message = "Approov request decision of the app stopped the request to \(host): \(statusName(status))"
                log(.debug, "ApproovService: \(message)")
                throw statusError(message: message, status: status)
            }
        }

        if isSigning {
            updated = ApproovMessageSigning.sign(updated, added: added, token: approovResult.token, digestsBody: digestsBody)
        }
        return recordingProtection(of: request, in: updated)
    }

    /**
     * Determines whether a host is listed, a key of the SDK pin set other than the Managed Trust Roots
     * key "*", compared without regard to case or a trailing dot. While the pins cannot be read, or the
     * pin set is empty, no host is listed.
     *
     * @param host is the request host
     * @return true if the host is listed, false otherwise
     */
    static func isListedHost(_ host: String?) -> Bool {
        guard let host = host, let pins = ApproovPins.current() else {
            return false
        }
        let wanted = normalisedHost(host)
        return pins.keys.contains { $0 != "*" && normalisedHost($0) == wanted }
    }

    // a host as pins are looked up: lower case, with no trailing dot
    static func normalisedHost(_ host: String) -> String {
        var normalised = host.lowercased()
        if normalised.hasSuffix(".") {
            normalised.removeLast()
        }
        return normalised
    }

    // true if a header can carry the value unchanged: tab and printable ASCII only
    static func isHeaderCarriable(_ value: String) -> Bool {
        return value.unicodeScalars.allSatisfy { $0 == "\t" || ($0.value >= 0x20 && $0.value <= 0x7E) }
    }

    /**
     * Logs each substitution header or query parameter of a request that goes out as the app wrote it,
     * because the request may not carry a secure string. The line names the field, never its value.
     */
    private static func logPlaceholdersLeft(in request: URLRequest, url: URL, headers: [String: String],
                                            level: ApproovLogLevel, reason: String, includesQuery: Bool) {
        for (header, _) in getSubstitutionHeaders() where headerValue(header, in: headers) != nil {
            log(level, "ApproovService: secure string header \(header) not substituted: \(reason)")
        }
        guard includesQuery else {
            return
        }
        let present = Set(queryOccurrences(in: url.absoluteString).map { $0.name })
        for key in getSubstitutionQueryParams() where present.contains(key) {
            log(level, "ApproovService: secure string query parameter \(key) not substituted: \(reason)")
        }
    }

    // a header value from the request and session headers, whose names are in lower case
    private static func headerValue(_ header: String, in headers: [String: String]) -> String? {
        return headers[header.lowercased()]
    }

    /**
     * Tells if a value can be the key of a secure string: 1 to 64 letters, digits and the characters
     * ".", "_", "~" and "-", all in ASCII. No other value is looked up, such as a token of the app.
     *
     * @param value is the value of a header after its prefix, or the decoded value of a query parameter
     * @return true if the value can be a key
     */
    static func isSecureStringKey(_ value: String) -> Bool {
        let bytes = value.utf8
        return (1...64).contains(bytes.count) && bytes.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"), UInt8(ascii: "-"):
                return true
            default:
                return false
            }
        }
    }

    // the outcome of a fetch for a log line: the status and the ARC, and the rejection reasons if there are any
    private static func describe(_ result: ApproovTokenFetchResult) -> String {
        let outcome = "\(statusName(result.status)), ARC: \(result.arc)"
        return result.rejectionReasons.isEmpty ? outcome : outcome + ", rejection reasons: \(result.rejectionReasons)"
    }

    // looks up the secure string for a placeholder, and gives it only if the status is SUCCESS
    private static func lookUp(key: String, kind: ApproovPlaceholderOutcome.Kind, name: String,
                               outcomes: inout [ApproovPlaceholderOutcome],
                               checkCancelled: () throws -> Void) throws -> String? {
        let result = Approov.fetchSecureStringAndWait(key, nil)
        processFetch(result)
        outcomes.append(ApproovPlaceholderOutcome(kind: kind, name: name, status: result.status))
        log(.debug, "ApproovService: \(kind == .header ? "header" : "query parameter") \(name) substitution: \(describe(result))")
        try checkCancelled()
        return result.status == .success ? result.secureString : nil
    }

    /**
     * Substitutes the secure strings named by the substitution headers of a request. Only a lookup that
     * returns SUCCESS changes a header, and only if a header can carry the value.
     */
    private static func substituteHeaders(_ request: inout URLRequest, headers: [String: String],
                                          outcomes: inout [ApproovPlaceholderOutcome],
                                          checkCancelled: () throws -> Void) throws {
        for (header, prefix) in getSubstitutionHeaders() {
            guard let value = headerValue(header, in: headers), value.hasPrefix(prefix) else {
                continue
            }
            let key = String(value.dropFirst(prefix.count))
            guard isSecureStringKey(key) else {
                log(.debug, "ApproovService: secure string header \(header) not substituted: the value cannot be a secure string key")
                continue
            }
            guard let secret = try lookUp(key: key, kind: .header, name: header, outcomes: &outcomes,
                                          checkCancelled: checkCancelled) else {
                continue
            }
            guard isHeaderCarriable(secret) else {
                log(.warning, "ApproovService: secure string header \(header) not substituted: the value cannot be carried in a header")
                continue
            }
            request.setValue(prefix + secret, forHTTPHeaderField: header)
        }
    }

    // an occurrence of a query parameter: its name and the range of its value in the URL string, both
    // as they are written in the URL. The range is empty if the parameter has no "=".
    struct QueryOccurrence {
        let name: String
        let value: Range<String.Index>
    }

    /**
     * Finds every query parameter in a URL string as it is written, without decoding or re-encoding it.
     *
     * @param urlString is the URL string
     * @return the occurrences in order
     */
    static func queryOccurrences(in urlString: String) -> [QueryOccurrence] {
        // a "?" after the first "#" is part of the fragment
        let queryEnd = urlString.firstIndex(of: "#") ?? urlString.endIndex
        guard let queryStart = urlString[..<queryEnd].firstIndex(of: "?") else {
            return []
        }
        var occurrences: [QueryOccurrence] = []
        var fieldStart = urlString.index(after: queryStart)
        while fieldStart <= queryEnd {
            let fieldEnd = urlString[fieldStart..<queryEnd].firstIndex(of: "&") ?? queryEnd
            let equals = urlString[fieldStart..<fieldEnd].firstIndex(of: "=")
            occurrences.append(QueryOccurrence(name: String(urlString[fieldStart..<(equals ?? fieldEnd)]),
                                               value: (equals.map { urlString.index(after: $0) } ?? fieldEnd)..<fieldEnd))
            if fieldEnd == queryEnd {
                break
            }
            fieldStart = urlString.index(after: fieldEnd)
        }
        return occurrences
    }

    // the value of the query occurrence at a position, as written, if the URL still has the same
    // occurrences with the same name there
    private static func readBack(of name: String, at position: Int, count: Int, in urlString: String) -> String? {
        let found = queryOccurrences(in: urlString)
        guard found.count == count, found[position].name == name else {
            return nil
        }
        return String(urlString[found[position].value])
    }

    /**
     * Substitutes the secure strings named by the substitution query parameters of a request. Only the
     * first occurrence of a name counts, whatever its value. A value is used only if the URL carries it
     * unchanged: the candidate URL must parse and give the value back, as written or percent-decoded, in
     * the same place. The name is matched as a literal string, and nothing else in the URL is changed.
     */
    private static func substituteQueryParams(_ request: inout URLRequest,
                                              outcomes: inout [ApproovPlaceholderOutcome],
                                              checkCancelled: () throws -> Void) throws {
        var remaining = getSubstitutionQueryParams()
        guard !remaining.isEmpty, let original = request.url?.absoluteString else {
            return
        }
        var urlString = original
        // a value is only used if the number of occurrences stays the same, so the positions stay valid
        for (position, first) in queryOccurrences(in: original).enumerated() {
            guard remaining.remove(first.name) != nil else {
                continue
            }
            let occurrences = queryOccurrences(in: urlString)
            let occurrence = occurrences[position]
            let written = String(urlString[occurrence.value])
            guard let key = written.removingPercentEncoding, isSecureStringKey(key) else {
                log(.debug, "ApproovService: secure string query parameter \(occurrence.name) not substituted: the value cannot be a secure string key")
                continue
            }
            guard let secret = try lookUp(key: key, kind: .queryParameter, name: occurrence.name, outcomes: &outcomes,
                                          checkCancelled: checkCancelled) else {
                continue
            }
            var candidate = urlString
            candidate.replaceSubrange(occurrence.value, with: secret)
            guard let carried = URL(string: candidate)?.absoluteString,
                  let found = readBack(of: occurrence.name, at: position, count: occurrences.count, in: carried),
                  found == secret || found.removingPercentEncoding == secret else {
                log(.warning, "ApproovService: secure string query parameter \(occurrence.name) not substituted: the value cannot be carried in the URL")
                continue
            }
            urlString = carried
        }
        if urlString != original, let url = URL(string: urlString) {
            request.url = url
        }
    }

    /**
     * Convenience method that applies Approov protection to a URLRequest and returns the
     * protected request directly. This is intended for use with HTTP transports that own their
     * own URLSession (e.g. Apollo iOS, gRPC-Swift) where substituting ApproovURLSession is
     * not possible.
     *
     * No fetch status makes it throw, unless the request decider of the app stops the request.
     *
     * Note: This method performs a synchronous Approov token fetch and may block briefly
     * while the SDK contacts the Approov cloud. Call it from a background thread or async
     * context to avoid blocking the main thread.
     *
     * Example usage with Apollo iOS:
     * ```swift
     * let protected = try ApproovService.signRequest(original)
     * // hand `protected` to your Apollo NetworkTransport
     * ```
     *
     * @param request the original URLRequest to be protected
     * @param sessionConfig optional URLSessionConfiguration whose httpAdditionalHeaders are consulted for token binding and header substitution lookups (these headers are not merged into the returned request)
     * @return the URLRequest with Approov token and substitutions applied (message signing included if it is on)
     * @throws Error if the request must not be sent: an `ApproovError` with the token fetch status if the
     *         request decider of the app stopped it, or a `URLError` for a value that a header cannot carry
     *
     * Note: In bypass mode (package initialized with an empty config string,
     * isApproovEnabled() == false), this method returns the original request unchanged without
     * Approov protection and without throwing. Callers that must enforce protection should
     * check ApproovService.isApproovEnabled() before calling signRequest.
     */
    public static func signRequest(_ request: URLRequest, sessionConfig: URLSessionConfiguration? = nil) throws -> URLRequest {
        return try process(request, sessionConfig: sessionConfig)
    }

    static func resetForTesting() {
        ApproovConnectionCheck.resetForTesting()
        ApproovPins.resetForTesting()
        ApproovMessageSigning.resetForTesting()
        lastARCQueue.sync { lastARC = "" }
        initializerQueue.sync {
            serviceIsInitialized = false
            protectionIsEnabled = false
        }
        stateQueue.sync {
            bindingHeader = ""
            approovTokenHeader = "Approov-Token"
            approovTokenPrefix = ""
            approovTraceIDHeader = "Approov-TraceID"
            approovStatusHeader = "Approov-Status"
            requestDecider = nil
            messageSigningEnabled = true
            substitutionHeaders = Dictionary()
            substitutionQueryParams = Set()
            exclusionURLRegexs = Dictionary()
        }
        loggingLevel = .info
    }
}
