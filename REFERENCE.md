# Reference

This page lists every public method of `ApproovService`, the entry point of the Approov Package for URLSession, and the other public types of the package. To use them, import:

```swift
import ApproovURLSessionPackage
```

## Requests and errors

A request sent through an [ApproovURLSession](#approovurlsession) gets what [what each request carries](ADVANCED.md#what-each-request-carries) describes. When its token fetch returns a failure status, it goes ahead, unless the [request decider](#setrequestdecider) of your app stops it.

A request that fails gives its error once: to the completion handler, the `async` caller, the publisher or `urlSession(_:task:didCompleteWithError:)` of your delegate. It fails alone. The session and its other tasks are not affected. These errors come from the package:

* An `ApproovError.networkingError` or `ApproovError.fetchStatusError` when the [request decider](#setrequestdecider) of your app stops the request.
* A `URLError` with the code `.serverCertificateUntrusted` when the connection fails the Approov connection check. `URLSession` does not tell which tasks a failed connection was for. So a task that did not send its request yet can also get this error when your app cancels it. This occurs only if a connection of the session to the same host and port failed the check while the task was in progress.
* A `URLError` with the code `.cancelled` when your app cancels the task while the package processes its request. The package also cancels a task whose `task.delegate` would [decide server trust or redirects](ADVANCED.md#custom-authentication-challenges).
* A `URLError` with the code `.unknown` when a token or trace ID from the SDK has a character that a header cannot carry. The message names the header and never quotes the value.
* An `ApproovError.permanentError` when a library wraps the task in an object that hides it from the package.

Read the status from the error, not from its message.

A secure string outcome never fails a request. Signing never fails a request.

`ApproovError` has these cases:

| Case | Meaning |
| :--- | :--- |
| `networkingError(message:status:)` | A network status caused the error: `NO_NETWORK`, `POOR_NETWORK` or `UNTRUSTED_NETWORK`. Your app can let the user retry. |
| `fetchStatusError(message:status:)` | Any other fetch status caused the error. |
| `rejectionError(message:ARC:rejectionReasons:)` | `fetchSecureString` or `fetchCustomJWT` returned `REJECTED`, because the app failed attestation. It carries the [Attestation Response Code](https://approov.io/docs/latest/approov-usage-documentation/#attestation-response-code), which your user can give to your app support. It also carries the [Rejection Reasons](https://approov.io/docs/latest/approov-usage-documentation/#rejection-reasons), if the feature is enabled. |
| `permanentError(message:)` | An error without a fetch status, such as a call before `initialize`. |
| `pinningError(message:)` | The package does not give your app this error. A failed connection check gives a `URLError`. |

`tokenFetchStatus` returns the fetch status that caused the error, or `nil` if there is none. An error message never has a token, a secure string, a path or a query.

Every method that calls the Approov SDK first checks [isApproovProtectionEnabled](#isapproovprotectionenabled). While it is `false`, the method throws `ApproovError.permanentError` with the message `<method>: SDK not initialized`, without calling the SDK. These methods are `setDevKey`, `getDeviceID`, `getServerAdjustedCurrentTimeMS`, `setDataHashInToken`, `fetchToken`, `fetchSecureString`, `fetchCustomJWT`, `setInstallAttributes` and `setInstallAttrsInToken`.

A configuration method never throws. If an argument is not valid, it changes nothing and logs one error that names the method. A header name or prefix that a request cannot carry is not valid.

## initialize

Initializes the Approov SDK, which turns on Approov protection.

```swift
static func initialize(config: String, comment: String? = nil) throws
```

* `config` is your Approov config string. It is in your onboarding email, and the Approov CLI gives it with `approov sdk -getConfigString`. It is not a secret, and it is the same for every app in your account.
* `comment` is passed to the Approov SDK unchanged, for [initialization options](https://docs.approov.io/direct-sdk-integration/initialization-options/#sdk-initialization-options).

The package passes every non-empty Approov config string to the Approov SDK, with the comment, and the SDK decides:

* The first initialization succeeds.
* A call with the same Approov config string and comment again succeeds and changes nothing. So every part of your app that uses Approov may call it.
* Anything else the SDK rejects throws the SDK's own error, unchanged. That includes a different Approov config string or comment, and an Approov config string that did not reach the app intact. The package state stays as it was.

An empty string starts bypass mode: the package is enabled, but the SDK is not called and requests go out with no Approov processing. A later `initialize` with the Approov config string turns on protection. Once protection is on, the package ignores an empty string. See [initialization](ADVANCED.md#initialization).

`initialize` never resets your configuration. Settings made before or after it are kept, whatever the result of `initialize`. A request made before any `initialize` goes out without Approov processing.

## isApproovServiceEnabled

Returns `true` once any `initialize` has succeeded, bypass mode included.

```swift
static func isApproovServiceEnabled() -> Bool
static func isInitialized() -> Bool
```

`isInitialized()` is the same method under another name.

## isApproovProtectionEnabled

Returns `true` once the Approov SDK is initialized and Approov protection is on. Returns `false` before `initialize` and in bypass mode.

```swift
static func isApproovProtectionEnabled() -> Bool
static func isApproovEnabled() -> Bool
```

`isApproovEnabled()` is the same method under another name.

## setRequestDecider

Sets the [request decider](ADVANCED.md#stopping-a-request) of your app, a function that decides if a request goes ahead. `nil` removes it. Without one, no fetch status fails a request.

```swift
static func setRequestDecider(_ decider: ApproovRequestDecider?)
```

* The package calls the function once for each request that it processes, after the token fetch and the secure string fetches, and before the signatures. A redirect gets its own call. It calls it only for an `https` request whose token fetch returned `SUCCESS` or `UNPROTECTED_URL`, or a failure status for one of your API domains.
* It never calls it for `NO_APPROOV_SERVICE`, `BAD_URL` or `UNKNOWN_URL`, or for a failure status for a host that is not one of your API domains. It also never calls it for a request that is not `https`, for an excluded request, before `initialize` or in bypass mode.
* `.fail` stops the request. Your app receives `ApproovError.networkingError` for a network status and `ApproovError.fetchStatusError` for every other status. Both carry the token fetch status, also when that is `SUCCESS`. The message is `Approov request decision of the app stopped the request to <host>: <status>`.
* Your API domains are the keys of the SDK pin set, not counting the `*` key.

### ApproovRequestDecider

```swift
typealias ApproovRequestDecider = @Sendable (ApproovRequestOutcome) -> ApproovDecision
```

The function runs on the thread that processes the request, and can run on several threads at the same time. It must be fast and safe for threads. It must not send a request or call a method that fetches.

### ApproovDecision

The enum with `proceed` and `fail`.

### ApproovRequestOutcome

What the package learned for one request. It cannot be changed.

* `host`: the host, in lowercase and without a trailing dot.
* `tokenFetchStatus`: the status of the token fetch. A failed attestation gives `SUCCESS`, with a token that your backend rejects.
* `arc`: the ARC of the token fetch, or an empty string if there is none.
* `placeholders`: one `ApproovPlaceholderOutcome` for each secure string that the package looked up, in the order of the lookups. A value that the package did not look up has no entry.

The outcome never has the request, the URL, the token, a placeholder value or a secure string.

### ApproovPlaceholderOutcome

The outcome of one secure string that the package looked up. It cannot be changed.

* `kind`: `.header` or `.queryParameter`.
* `name`: the name of the header or the query parameter.
* `status`: the status of the secure string fetch. `UNKNOWN_KEY` is common, because substitution headers often carry ordinary values. `REJECTED` means that the app failed attestation.

## setMessageSigningEnabled

Turns [message signing](ADVANCED.md#message-signing) on or off. It is on by default. While it is off, the package adds no `Signature`, `Signature-Input` or `Content-Digest` header. The change applies to each request that the package processes after the call.

```swift
static func setMessageSigningEnabled(_ enabled: Bool)
static func isMessageSigningEnabled() -> Bool
```

## setTokenHeader

Sets the `header` that carries the Approov token, and an optional `prefix` such as "`Bearer `". The default is `Approov-Token` with no prefix.

```swift
static func setTokenHeader(header: String, prefix: String?)
static func getTokenHeader() -> String
static func getTokenPrefix() -> String
```

* A `nil` prefix means no prefix.
* If no token could be fetched and the request goes ahead, the package adds no token header and no signature. A token header that your app set stays as it is. The [status header](#setstatusheader) gives the reason.

## setTraceIDHeader

Sets the name of the header that carries the optional Approov TraceID debug value. The default is `Approov-TraceID`. `nil` turns the header off.

```swift
static func setTraceIDHeader(header: String?)
static func getTraceIDHeader() -> String?
```

## setStatusHeader

Sets the name of the header that carries the token fetch status. The default is `Approov-Status`. `nil` turns the header off.

```swift
static func setStatusHeader(header: String?)
static func getStatusHeader() -> String?
```

The package sets the header on every request that it processes for one of your API domains, a successful one included. The value is the name of the token fetch status, such as `SUCCESS`, `NO_NETWORK` or `INTERNAL_ERROR`. A secure string outcome never changes it. A redirect carries the status of its own token fetch. The status is information and not proof. Anyone can send or change it, so your backend must not trust a request more because of its status.

The package does not send the header for `UNKNOWN_URL` or `UNPROTECTED_URL`, or for a failure on a host that is not one of your API domains. It does not send it for an excluded request or for a request that is not `https`.

## setLoggingLevel

Sets the level of the package's own logging: `.off`, `.error`, `.warning`, `.info` (the default) or `.debug`. Each level includes the ones before it. `.debug` adds the [loggable form](https://approov.io/docs/latest/approov-usage-documentation/#loggable-tokens) of each request's token, whose claims include the device ID. `.off` writes nothing.

```swift
static func setLoggingLevel(_ level: ApproovLogLevel)
```

You can set the level at any time. The Approov SDK's own logging is not affected.

## setBindingHeader

Sets a binding `header` for [token binding](ADVANCED.md#token-binding). If the header is present on a request, its SHA256 hash is given to Approov, and the issued token carries the matching `pay` claim. Bind the token to a header that each API request has. Otherwise a token keeps the last bound value. An empty string turns token binding off.

```swift
static func setBindingHeader(header: String)
```

The binding header cannot also be a secure string substitution header. The first setting stays: the later call changes nothing, and the package logs an error that names the method. Header names are compared without regard to case.

## addSubstitutionHeader

Adds a `header` whose value is a [secure string](ADVANCED.md#secure-strings) key. The package replaces the value with the secure string.

```swift
static func addSubstitutionHeader(header: String, prefix: String?)
static func removeSubstitutionHeader(header: String)
static func getSubstitutionHeaders() -> Dictionary<String, String>
```

* `prefix` handles values with a fixed start, such as "`Bearer `". The value after the prefix is the key. `nil` means no prefix.
* The package looks up only a value that can be a secure string key: 1 to 64 characters, all from `A-Z`, `a-z`, `0-9`, `.`, `_`, `~` and `-`. It leaves any other value as your app wrote it.
* Only a secure string fetch that returns `SUCCESS` changes the value. With any other status, the value stays as your app wrote it, and one `.debug` line names the header and the status. To get the reason, your app calls [fetchSecureString](#fetchsecurestring).
* A secure string is substituted only for a request over `https` whose token fetch returned `SUCCESS` or `UNPROTECTED_URL`. Any other request keeps the placeholder.
* A secure string that a header cannot carry (anything other than tab and printable ASCII) is not substituted. The placeholder stays, and a warning names the header, never the value.
* `URLRequest` joins the values of a repeated header with a comma. The joined value cannot be a key, so the package leaves it as your app wrote it.
* Header names are matched without regard to case in the request.
* `getSubstitutionHeaders` returns each header mapped to its required prefix.

## addSubstitutionQueryParam

Adds the `key` of a query parameter whose value is a [secure string](ADVANCED.md#secure-strings) key. The package replaces the value with the secure string.

```swift
static func addSubstitutionQueryParam(key: String)
static func removeSubstitutionQueryParam(key: String)
static func getSubstitutionQueryParams() -> Set<String>
```

* The package looks up only the first occurrence of `key` in the query, and only if its percent-decoded value can be a secure string key. It leaves every other occurrence as your app wrote it.
* The package compares `key` with the name as it is written in the URL.
* A redirect is substituted only if its URL is equal to the URL that your app wrote.
* A secure string that the URL cannot carry unchanged is not substituted. The placeholder stays, and a warning names the query parameter, never the value.

## addExclusionURLRegex

Adds a regular expression for URLs to [exclude](ADVANCED.md#excluding-urls). A request whose URL contains a match gets no token fetch, header, secure string or signature.

```swift
static func addExclusionURLRegex(urlRegex: String)
static func removeExclusionURLRegex(urlRegex: String)
static func getExclusionURLRegexs() -> Dictionary<String, NSRegularExpression>
```

The connection check is removed only if the expression also matches the scheme, host and port alone, such as `https://api.example.com:443`. **Excluding a whole API domain also removes its connection check.**

An invalid regular expression is logged as an error and nothing is added.

## setDevKey

[Sets a development key](https://approov.io/docs/latest/approov-usage-documentation/#using-a-development-key) that makes your app pass attestation. Use it when the app has to be re-signed for a test environment.

```swift
static func setDevKey(devKey: String) throws
```

## getDeviceID

Gets the [device ID](https://approov.io/docs/latest/approov-usage-documentation/#extracting-the-device-id) that Approov uses to identify the app installation, or `nil` if the SDK has none. The ID can change if the app is uninstalled and reinstalled.

```swift
static func getDeviceID() throws -> String?
```

## getServerAdjustedCurrentTimeMS

Gets the current time in milliseconds since the epoch, adjusted to the Approov servers' clock. When the server time is not available, it is the device clock. Message signatures take their `created` and `expires` times from it.

```swift
static func getServerAdjustedCurrentTimeMS() throws -> Int64
```

## setDataHashInToken

Sets the [token binding](https://approov.io/docs/latest/approov-usage-documentation/#token-binding) data directly, for the Approov tokens fetched after it. The data is hashed on the device and never sent to the Approov cloud service. This is an alternative to `setBindingHeader`. Do not use both at the same time.

```swift
static func setDataHashInToken(data: String) throws
```

## fetchToken

Fetches an Approov token for the given `url`. Use it where the package cannot add the token to a request for you. Never cache the returned token. Call this method each time you need one.

```swift
static func fetchToken(url: String) throws -> String
```

The request decider does not apply. A network status throws `ApproovError.networkingError`, and every other status than `SUCCESS` throws `ApproovError.fetchStatusError`. The message is `fetchToken: <status>`. If the app fails attestation, the fetch returns `SUCCESS` with a token that your backend rejects. It may need network access, so do not call it from the main thread.

## fetchSecureString

Fetches the [secure string](https://approov.io/docs/latest/approov-usage-documentation/#secure-strings) with the given `key`, or defines a new one. With `newDef` set to `nil`, it looks up the secure string. It returns `nil` if no secure string is defined for `key`. With `newDef` not `nil`, it defines a secure string for this app instance and returns the new value. An empty `newDef` removes the entry. A secure string can be any UTF-8 string. Never cache the returned string.

```swift
static func fetchSecureString(key: String, newDef: String?) throws -> String?
```

The request decider does not apply. `UNKNOWN_KEY` returns `nil`. `REJECTED` throws `ApproovError.rejectionError`, a network status throws `ApproovError.networkingError`, and every other status than `SUCCESS` throws `ApproovError.fetchStatusError`. The message is `fetchSecureString <lookup|definition> for <key>: <status>`. It may need network access, so do not call it from the main thread.

## fetchCustomJWT

Fetches a [custom JWT](https://approov.io/docs/latest/approov-usage-documentation/#custom-jwts) with the given `payload`, a marshaled JSON string.

```swift
static func fetchCustomJWT(payload: String) throws -> String?
```

The request decider does not apply. `REJECTED` throws `ApproovError.rejectionError`, a network status throws `ApproovError.networkingError`, and every other status than `SUCCESS` throws `ApproovError.fetchStatusError`. The message is `fetchCustomJWT: <status>`. It may need network access, so do not call it from the main thread.

## getLastARC

Gets the [Attestation Response Code](https://approov.io/docs/latest/approov-usage-documentation/#attestation-response-code) (ARC) from the most recent fetch that this package made. That is a token, secure string or custom JWT fetch, for a request or in a direct method. It makes no SDK call. It returns an empty string if no fetch was made, or if the last fetch gave no ARC. It also returns an empty string if ARC is not enabled for your account.

```swift
static func getLastARC() -> String
```

## setInstallAttributes

Sets an [install attributes token](https://approov.io/docs/latest/approov-usage-documentation/#application-installation-attributes), which the SDK sends to the server for future Approov token fetches. The token must be signed, within its expiry time, and bound to the correct device ID.

```swift
static func setInstallAttributes(_ attrs: String) throws
static func setInstallAttrsInToken(_ attrs: String) throws
```

`setInstallAttrsInToken` is the same method under another name.

## signRequest

Processes a request and returns the protected copy, for a library that owns its own `URLSession`.

```swift
static func signRequest(_ request: URLRequest, sessionConfig: URLSessionConfiguration? = nil) throws -> URLRequest
```

* `sessionConfig` is the configuration of the session that sends the request. The package reads its `httpAdditionalHeaders` for token binding and secure strings, and does not add them to the request.
* It throws the error that the request would fail with in an `ApproovURLSession`. That is an `ApproovError` if your request decider stops it, or a `URLError` for a value that a header cannot carry.
* For an excluded URL, before `initialize` and in bypass mode, it returns the request as your app wrote it. If the package protected the request before, it first removes what it added.
* The package cannot check the connection of that request or protect a redirect of it. Only an `ApproovURLSession` does that.
* The signatures expire after 15 seconds, so call it immediately before you send the request.
* It may need network access, so do not call it from the main thread.

# ApproovURLSession

A `URLSession` that protects the tasks that you create with it. It has the initializers and task methods of `URLSession`. Your session delegate gets the `ApproovURLSession` in its callbacks.

When the pins change, or protection turns on, later tasks use new connections. Your app still sees one session. Methods such as `getAllTasks` and `invalidateAndCancel` cover all its tasks. When you no longer need a session, invalidate it, as with any `URLSession`.

[What the package does not support](ADVANCED.md#what-the-package-does-not-support) lists the sessions and tasks that get no protection, or only a part of it. `ApproovURLSession.shared` is the plain shared `URLSession`, without protection. Upload tasks from resume data and stream tasks are not supported.

## taskID

```swift
static func taskID(for task: URLSessionTask) -> UUID
```

Gets an ID that no other task has. It stays the same for the life of the task object, also in the callbacks of your delegate. Your app can call it from any thread. The ID is not kept when your app stops.

Use this ID, or the task itself, as the key for your own data about a task. Do not use `taskIdentifier`, because `URLSession` numbers the tasks again from 1 when the package starts to use new connections. Two tasks of one `ApproovURLSession` can then have the same number. Make sure that a library that you give the session to does not use `taskIdentifier` as a key.

## Async methods

A subclass cannot override the `async` methods of `URLSession`, such as `data(for:)`. If you call one of them on an `ApproovURLSession`, your app crashes. Use these instead:

```swift
func dataWithApproov(for request: URLRequest, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse)
func dataWithApproov(from url: URL, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse)
func uploadWithApproov(for request: URLRequest, fromFile fileURL: URL, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse)
func uploadWithApproov(for request: URLRequest, from bodyData: Data, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse)
func downloadWithApproov(for request: URLRequest, delegate: URLSessionTaskDelegate? = nil) async throws -> (URL, URLResponse)
func downloadWithApproov(from url: URL, delegate: URLSessionTaskDelegate? = nil) async throws -> (URL, URLResponse)
```

A `delegate` applies to that task only, as with `URLSession`.

If your app cancels the Swift task that awaits one of these methods, the request is canceled. The method then throws the cancellation error of `URLSession`. A request that is canceled before it is sent is not sent.

## dataTaskPublisherWithApproov

Returns a Combine publisher for a request. Use it in place of `dataTaskPublisher(for:)`.

```swift
func dataTaskPublisherWithApproov(for request: URLRequest) -> AnyPublisher<URLSession.DataTaskPublisher.Output, Error>
```

The package processes the request when a subscriber asks for data, and not on the thread of the caller. Each subscription sends its own request. If the request fails, the subscriber gets the error. If you cancel the subscription before the request goes out, the package sends nothing.

# Other public types

* `ApproovRequestDecider`, `ApproovDecision`, `ApproovRequestOutcome` and `ApproovPlaceholderOutcome`. See [setRequestDecider](#setrequestdecider).
* `ApproovLogLevel`: the enum with `off`, `error`, `warning`, `info` and `debug`. See [setLoggingLevel](#setlogginglevel).
* `ApproovError`. See [requests and errors](#requests-and-errors).
