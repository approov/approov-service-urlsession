# Changelog

All notable changes to this package will be documented in this file.

The format is based on Keep a Changelog and this project adheres to Semantic Versioning.

## [4.0.0] - YYYY-MM-DD

4.0.0 is a major release. Read the migration list below before you upgrade. Entries marked **Breaking** can need a change in your app or your backend.

### Migration
- `ApproovURLSession` is removed. Make each session with `ApproovService.makeSession(configuration:delegate:delegateQueue:)`, which returns a `URLSession`. Change a variable of the type `ApproovURLSession` to `URLSession`.
- `dataWithApproov`, `uploadWithApproov` and `downloadWithApproov` are removed. Use `data`, `upload` and `download` of `URLSession`, with the same parameters.
- `dataTaskPublisherWithApproov` and `dataTaskPublisherApproov` are removed. Use `dataTaskPublisher(for:)` of `URLSession`.
- A request that fails gives a `URLError`, not an `ApproovError`. `signRequest` throws the same errors. Read the token fetch status from `userInfo["status"]`. The code is `.networkConnectionLost` for a network status.
- `task.currentRequest` shows the request of your app, without the token and the signatures. To see what the package adds, use `setLoggingLevel(.debug)` or look at the request on your backend.
- On watchOS, a session adds nothing to a request. Call `initialize` before your app sends its first request. Call `signRequest` immediately before each request.
- The package no longer fails a request for a fetch status by default. To stop a request for each status that the 3.7.x default stopped, set this request decider:

  ```swift
  ApproovService.setRequestDecider { outcome in
      switch outcome.tokenFetchStatus {
      case .success, .unprotectedURL:
          return .proceed
      default:
          return .fail
      }
  }
  ```

- `NO_APPROOV_SERVICE` always goes ahead, also if a mutator of your app stopped it. The package never calls the request decider for it, or for `BAD_URL` and a request that is not `https`, which always go ahead too.
- `setServiceMutator`, `getServiceMutator` and `ApproovServiceMutator`, with `.CLOSE_FAILURE`, `.ALWAYS_PROCEED` and `.DEFAULT`, are removed. To stop a request, use `setRequestDecider`. To leave a request unprocessed, use `addExclusionURLRegex`. Without a request decider, the package decides as `.ALWAYS_PROCEED` did.
- `ApproovDefaultMessageSigning`, `SignatureParametersFactory` and `SignatureParameters` are removed. Signing is on by default. `setMessageSigningEnabled(false)` turns it off.
- `getMessageSignature`, `getAccountMessageSignature` and `getInstallMessageSignature` are removed. The package signs requests itself.
- `setUseApproovStatusIfNoToken` and `getUseApproovStatusIfNoToken` are removed. Your backend reads the status from the `Approov-Status` header, not from the token header.
- `precheck` is removed. Use `fetchToken` or `fetchSecureString`, which throw with the status.
- `updateRequestWithApproov`, `ApproovUpdateResponse` and `ApproovFetchDecision` are removed. Use `signRequest`, which returns the request or throws.
- `ApproovRequestMutations` is removed, with the mutator that used it.
- `setApproovHeader`, `getApproovTokenHeader`, `setApproovTraceIDHeader` and `getApproovTraceIDHeader` are removed. Use `setTokenHeader`, `getTokenHeader`, `setTraceIDHeader` and `getTraceIDHeader`.
- `ApproovSessionTaskObserver` is removed, with its `enableLogging`. For the log lines of each task, use `setLoggingLevel(.debug)`.
- `ApproovError.initializationFailure` and `ApproovError.configurationError` are removed. `initialize` throws the error of the SDK. A configuration method logs an error and does not throw.
- `setDevKey`, `setDataHashInToken` and `getDeviceID` now throw, so call them with `try`.
- A `switch` over `ApproovError` needs the new case `fetchStatusError`, and `networkingError` has a second value, the status.
- Code of your own that uses the Approov SDK status `.mitmDetected` uses `.untrustedNetwork`.

### Changed
- **Breaking:** The package uses the Approov iOS SDK 4.0.0. The minimum iOS version is now 15.0.
- **Breaking:** The token fetch status `.mitmDetected` is now `.untrustedNetwork`, with the name `UNTRUSTED_NETWORK`.
- **Breaking:** No token fetch status fails a request by default. After a failed token fetch, a request to one of your API domains goes out without a token header, and with the status and trace headers.
- **Breaking:** The package never sends an empty token header. A token header that your app set stays when there is no token.
- **Breaking:** Only the status `SUCCESS` changes a secure string placeholder. For any other status the value stays as your app wrote it. The package no longer writes a status name in its place.
- **Breaking:** The package looks up a value as a secure string only if it has 1 to 64 characters from `A-Z a-z 0-9 . _ ~ -`. For a query parameter, this applies to the percent-decoded value.
- **Breaking:** Only the first occurrence of a query parameter can be a placeholder. The package never looks up or changes the others.
- **Breaking:** `ApproovError.networkingError` carries the token fetch status with its message. A status that is not a network status gives the new `ApproovError.fetchStatusError`.
- **Breaking:** `fetchToken`, `fetchSecureString` and `fetchCustomJWT` throw for each status other than `SUCCESS`. `fetchSecureString` still returns `nil` for `UNKNOWN_KEY`.
- **Breaking:** `setDevKey`, `setDataHashInToken` and `getDeviceID` throw if Approov protection is not enabled.
- **Breaking:** A configuration method changes nothing and logs one error for a bad argument. Bad arguments are a header name or prefix that a request cannot carry, and one header for both token binding and substitution.
- **Breaking:** `initialize` never resets the configuration that your app set. Your app can set it before or after `initialize`.
- **Breaking:** `initialize` throws the error of the SDK unchanged, not `ApproovError.initializationFailure`.
- **Breaking:** Message signing is on by default. Each request that carries the token of the package gets the `install` and the `account` signature. Both cover the same components, which now include the status header.
- **Breaking:** Message signing never fails a request. The body of an upload task and a body stream get no `Content-Digest`.
- **Breaking:** If no signature can be produced, the `Signature`, `Signature-Input` and `Content-Digest` headers of your app stay on the request.
- **Breaking:** A connection uses OS trust when the SDK cannot give the pins, or when a pin is not the base64 form of a SHA-256 hash. The package logs an error that names the host.
- **Breaking:** An excluded request is not checked against the pins. The package matches the exclusions against `https://host:port` for this, so an exclusion for only some paths does not remove the check.
- **Breaking:** `ApproovService.makeSession` replaces `ApproovURLSession`. It returns a `URLSession` whose standard methods are protected, also `data(for:)`, `bytes(for:)` and `dataTaskPublisher(for:)`. Your delegate gets this session in its callbacks.
- **Breaking:** A request that the package fails gives a `URLError`. `userInfo["status"]` is the name of the token fetch status.
- **Breaking:** On watchOS, a session from `makeSession` checks the connections and adds nothing to a request. A redirect gets nothing that `signRequest` added.
- **Breaking:** The package processes each redirect as a new request for its target, also if it changed nothing in the first request.
- **Breaking:** The package never changes the URL of a redirect target. It substitutes query parameters only if the URL is equal to the URL that your app wrote.
- The package reads the pins after every token fetch, and after a secure string or custom JWT fetch that reports a configuration change.
- On iOS, when the pins change, later requests of a session use new connections. This is also the case after each new initialization, or when your app removes an exclusion. Requests that are already sent complete.
- The delegate of a task can decide redirects and HTTP authentication. It never decides server trust for a request that the package protects.
- A missing account signature gives a debug log line only, if the token has no `mskid` claim.
- A request that is not `https` gets nothing from the package. If its host is not one of your API domains, the package also makes no token fetch.
- When your app sends a protected request again with a changed URL, the package first puts each placeholder back into the query.
- A header of the request counts before one of the session configuration, whatever the case of their names.
- The package does not look for query parameters in the fragment of a URL.
- A task that your app cancels while the package processes its request fails with `URLError.cancelled`, and the package makes no more fetches for it.
- When your app cancels the Swift task that awaits a request, the request is canceled, and the method throws the cancellation error of `URLSession`.
- A refused connection gives `.serverCertificateUntrusted` only to the task that needed it. A task that your app cancels reports the cancellation.
- A later change to the `URLSessionConfiguration` object of your app has no effect on a session that exists.
- The time of the token fetch does not count for the timeout of a request.
- A download from resume data gets a new token and new signatures. When a server redirects it, the package removes the token, trace, status and signature headers, `Content-Digest` and each substitution header. It adds no protection to the redirected request.
- The log line for a secure string substitution includes the rejection reasons. The outcomes of `fetchSecureString` and `fetchCustomJWT` are logged at the debug level.

### Added
- `makeSession(configuration:delegate:delegateQueue:)` makes a `URLSession` that the package protects.
- `setRequestDecider(_:)` sets a function that decides, for each request, if it goes ahead. The function gets the host, the token fetch status, the ARC and the status of each secure string that the package looked up.
- `setMessageSigningEnabled(_:)` turns message signing on or off, and `isMessageSigningEnabled()` returns the setting.
- `ApproovError.tokenFetchStatus` returns the fetch status that caused the error, or `nil`.
- `setInstallAttrsInToken(_:)` is a second name for `setInstallAttributes(_:)`.
- `setStatusHeader(header:)` and `getStatusHeader()`. The `Approov-Status` header carries the name of the token fetch status, such as `NO_NETWORK`. `nil` turns it off.

### Removed
- **Breaking:** The names that the migration list gives as removed.

## [3.7.2] - YYYY-MM-DD

### Fixed
- A task your app resumes again while the package fetches its token is held until its request is protected.
- When the package fails a task, because its token fetch failed or the mutator refused a redirect, the completion handler runs on the session's delegate queue, as URLSession runs it. Before, it ran on a background queue.
- A URL with a host and no path, such as `https://api.example.com?a=1`, is signed with the path `/`, which is how URLSession sends it. Before, a backend that rebuilds `@path`, `@request-target` or `@target-uri` from the request it received could not verify the signature.
- The `@query` component now includes its leading `?`, as RFC 9421 requires. A URL with no query signs `?`.
- The `@target-uri` component no longer includes the user name and password of a URL such as `https://user:password@api.example.com`. URLSession does not send them, so a backend could not verify the signature.

## [3.7.1] - 2026-12-01

### Added
- `ApproovDefaultMessageSigning.combined()` and `combined(decisions:)` give a signer that adds both the install and the account signature and makes the decisions you pass, for example `ApproovDefaultMessageSigning.combined(decisions: .ALWAYS_PROCEED)`. Pass a mutator that does not sign: if you pass a signer, only its decisions are used. See [message signing](ADVANCED.md#message-signing).

### Changed
- On a redirect, query values from the server's `Location` are sent as the server wrote them. The package substitutes query parameters only in your own request URL. This includes a redirect that changes only the path, such as an added trailing slash: the backend then receives the placeholder. Header placeholders are substituted for a protected target as before. See [redirects](ADVANCED.md#redirects).
- A missing install or account signature is logged as a warning once per process, and a request sent unsigned as an error once per process. Later occurrences are logged at debug level.

### Fixed
- When the mutator lets a request proceed that is not https, or whose token fetch returns `BAD_URL`, the package sends it as your app wrote it. It adds no Approov token or trace header, no secure strings and no message signature. Your mutator's `handleInterceptorProcessedRequest` is not called for such a request. Under `CLOSE_FAILURE` the request still fails.

## [3.7.0] - 2026-11-25

Entries marked **Breaking** need a source change.

### Changed
- Uses Approov iOS SDK 3.7.0, which requires iOS 12.0 or later; the minimum iOS version is now 12.0.
- **Breaking:** A mutator hook that throws anything other than a `URLError` fails the request with a `URLError` (`.unknown`) naming the hook, with your error as its underlying error. A `URLError` you throw reaches your app unchanged. The standard decisions still throw `ApproovError`. Catch `Error` around `signRequest`.
- **Breaking:** A required body digest that cannot be generated, or an unsupported signature algorithm, fails the request with a `URLError` instead of `ApproovError.permanentError`.
- A failed secure string fetch no longer fails the request. The status name replaces the placeholder, such as `Api-Key: REJECTED`, so a backend that checks the value must expect it. A value that is not a secure string key (`UNKNOWN_KEY`) is left as your app wrote it, as in 3.5.x. See [secure strings](ADVANCED.md#secure-strings).
- A failed token fetch only affects requests to your Approov API domains, the hosts in your pin set. Requests to other hosts are sent unchanged.
- `NO_APPROOV_SERVICE` sends the request with an empty token header and the trace header.
- With `setUseApproovStatusIfNoToken(true)` the token header holds the status name, such as `NO_NETWORK`, and network failures proceed instead of failing.
- APIs added with `approov api -add <domain> -noApproovToken` get their secure strings.
- A connection that fails the certificate check fails with `NSURLErrorServerCertificateUntrusted` instead of `NSURLErrorCancelled`. The Combine publisher from `dataTaskPublisherWithApproov` still reports `NSURLErrorCancelled`.
- Pins are matched to a host regardless of case. A domain with no pins and no Managed Trust Roots connects on OS trust with a warning. Pins that cannot be read refuse the connection.
- Every log line follows `setLoggingLevel`, and the loggable token is logged at `DEBUG` only.
- Each redirect is protected afresh for its target: the package removes what it added and fetches a token for the target URL. This includes a redirect decided by a delegate passed to a `WithApproov` method. See [redirects](ADVANCED.md#redirects).
- **Breaking:** While Approov is enabled, a task whose own `task.delegate` implements the redirect callback is cancelled before it connects, as one that implements `urlSession(_:didReceive:completionHandler:)` already is. Pass that delegate to the session initializer or to a `WithApproov` method instead.
- A redirect that your mutator refuses reports your error to a completion handler or an async caller, not `NSURLErrorCancelled` or the redirect response.
- WebSockets are not supported. See [WebSockets](ADVANCED.md#websockets).

### Added
- The standard mutators `.CLOSE_FAILURE`, the default, which keeps the 3.5.x decisions, and `.ALWAYS_PROCEED`, which never aborts a request. Install one with `ApproovService.setServiceMutator(.ALWAYS_PROCEED)`. See [what happens by default](ADVANCED.md#what-happens-by-default).
- The names shared by all Approov packages: `setTokenHeader(header:prefix:)`, `getTokenHeader()`, `getTokenPrefix()`, `setTraceIDHeader(header:)`, `getTraceIDHeader()`, `getUseApproovStatusIfNoToken()`, `isApproovServiceEnabled()`, `isApproovProtectionEnabled()` and `setInstallAttributes(_:)`.
- `ApproovService.getServerAdjustedCurrentTimeMS()`, the current time corrected to the Approov servers' clock where the Approov SDK provides it, otherwise the device clock. Message signatures take their `created` and `expires` times from it.
- `SignatureParametersFactory.setUseInstallAndAccountMessageSigning()` adds the account signature to the install signature. See [message signing](ADVANCED.md#message-signing).
- The getters of `ApproovRequestMutations` are public, so a custom mutator can read what the package changed.

### Deprecated
- `setApproovHeader`, `getApproovTokenHeader`, `setApproovTraceIDHeader` and `getApproovTraceIDHeader`. Use the shared names above.
- `ApproovServiceMutatorDefault`. Use `.DEFAULT`, as in `ApproovService.setServiceMutator(.DEFAULT)`.
- `ApproovSessionTaskObserver.enableLogging`. Use `ApproovService.setLoggingLevel(.debug)`.

### Removed
- `setApproovInterceptorExtensions`, `getApproovInterceptorExtensions` and the `ApproovInterceptorExtensions` protocol. Use `setServiceMutator`.
- `prefetch()`, `setProceedOnNetworkFailure(proceed:)` and `getProceedOnNetworkFailure()`, which had no effect, and `setFailureCacheTTL(ttl:)`. Failed token fetches are no longer cached.

### Fixed
- Requests made through `ApproovURLSession` are no longer sent without an Approov token when an instance wraps the session's tasks through a proxy. The proxy does not report the task's state changes, which are reported only on the wrapped task, so the observation registered on the proxy never fired. The wrapped task is now observed, and a wrapped task that cannot be unwrapped is cancelled with an error instead of being sent.
- A request sent again from `task.currentRequest` is protected afresh and its secret is never used as a key.
- Query parameter substitution no longer crashes on some key names, substitutes every occurrence, and keeps the placeholder when the URL cannot carry the value.
- One failed request no longer cancels the session's other tasks or tells your delegate the session became invalid. A task without a completion handler reports the real error.
- Message signing signs the URL as it is sent: without the fragment, with its percent-encoding, and with a non-default port in `@authority`.
- `getLastARC()` makes no token fetch of its own.
- Your session delegate now receives the WebSocket open and close callbacks.
- Requests in flight at once with different binding header values each get a token bound to their own value. The package matches the binding header name without regard to case.
- A body redirected with 307 or 308 keeps its `Content-Digest`.
- The error for a failed token fetch shows the URL without user info, query or fragment.

## [3.5.14] - 2026-09-28

### Compatibility edge cases

- While Approov is enabled, directly assigned task delegates with `urlSession(_:didReceive:completionHandler:)` now cause cancellation on classic data, fresh download, upload, and WebSocket tasks. Use `...WithApproov(delegate:)` or the session initializer instead.
- Applications that supply signing headers can see changes: generated values replace existing values, and signing failures remove signature-related headers, including `Content-Digest`.

### Fixed
- Pinning can no longer be removed from a request by assigning a task delegate to a task obtained from one of the classic task factory methods (`dataTask`, `downloadTask`, `uploadTask`). `URLSession` prefers a task delegate's implementation of `urlSession(_:didReceive:completionHandler:)` over the session delegate's, and `URLSessionTask.delegate` is settable until the task is resumed, so a delegate answering the server-trust challenge could bypass Approov's pin check entirely. Such a task is now rejected before the TLS handshake. The six async convenience methods, which wrap a supplied delegate in `PinningTaskDelegate`, were already protected.
- WebSocket tasks are now covered by the pinning guard. `webSocketTask(with:)` and its overloads previously returned an unobserved task, so a caller-supplied task delegate could displace the pin check on the upgrade exactly as it could on a data task. Attestation of WebSockets remains unimplemented: no Approov token is added to the upgrade request, and nothing re-attests a connection once it is open, so the guarantee for a WebSocket is TLS pinning of the upgrade and nothing more.
- `downloadTask(withResumeData:)` and its completion-handler overload are deprecated and not supported with Approov: resume data carries the original request, including its expired Approov token. Start a new download instead.
- Host resolution no longer depends on a URL starting with `https`. `hostnameFromURL` matched that prefix and sent every other scheme down its bare-host-name branch, which prepends `https://`, so `http://example.com` and `wss://example.com` resolved to the host `http` and `wss` respectively rather than `example.com`. A non-empty host is now required at each step. This value is used for logging only, so the effect was mis-scoped log lines rather than a protection decision.
- Documented custom authentication-challenge handling for session delegates, wrapped delegates supplied to `...WithApproov(delegate:)`, and directly assigned task delegates. The async wrappers enforce pinning and forward other challenges. While Approov is enabled, the guard rejects directly assigned delegates with a session-level challenge callback on observed tasks. Task-level callbacks support HTTP authentication but do not receive connection-level challenges, such as client certificates. See REFERENCE.md.
- A caller delegate that implements only some of its optional callbacks no longer hangs a task. `PinningURLSessionDelegate` forwarded six completion-handler callbacks with `delegate.urlSession?(...)`, an optional Objective-C call that is a no-op when the delegate does not implement that method, so the completion handler was never invoked and the task never finished. `URLSessionDataDelegate` and `URLSessionTaskDelegate` declare every method optional, so a delegate implementing any subset is legal and was enough to hang an upload indefinitely. Reproduced with a delegate implementing only `urlSession(_:dataTask:didReceive:)`. Each forward now checks `responds(to:)` first and always answers the handler; `needNewBodyStream` and `needNewBodyStreamFrom` had no fallback at all, so they hung even with no delegate set. Present since the delegate was introduced.
- Message signing no longer appends to the `Signature`, `Signature-Input` and `Content-Digest` headers, which produced two dictionary members in one header when a request was processed twice and was rejected by RFC 9421 and RFC 9530 verifiers. Stale signing headers are also stripped on every fail-open path, so a fail-open no longer transmits a signature that does not authenticate the token and body sent with it (#61).

## [3.5.13] - 2026-09-25

### Fixed
- The async convenience methods (`dataWithApproov`, `uploadWithApproov` and `downloadWithApproov`) no longer create a new `URLSession` for each call that supplies a delegate (#63). That session was built from the inherited `configuration` and `delegateQueue`, which belong to the `URLSession` base class that `ApproovURLSession` cannot initialise: `configuration` was `nil` behind a non-optional type, so the caller's headers, timeouts, cookie storage and cache were silently dropped, and the session was never invalidated, leaking it and its delegate for the lifetime of the process (present since 3.2.5). The task is now created on the pinned session and the delegate is attached to it with `URLSessionTask.delegate`, as `URLSession.data(for:delegate:)` does, so the task releases it on completion and the request reuses the session's connections. Server-trust challenges still go through Approov pinning even when the supplied delegate implements `urlSession(_:didReceive:completionHandler:)`, which `URLSession` would otherwise offer that challenge ahead of the session delegate.
- `ApproovURLSession.configuration` and `ApproovURLSession.delegateQueue` now return the configuration and queue the session was created with, rather than the values of the uninitialised base class.
- A completion that reports neither an error nor a result now throws `URLError(.badServerResponse)` from the async convenience methods instead of trapping on a force unwrap.
- `downloadWithApproov` no longer returns the URL of a file that `URLSession` has already deleted. `URLSession` removes a download's temporary file when the task's completion handler returns, and the async methods returned to their caller after that, so reading the returned URL raced with the file's deletion and failed with `NSPOSIXErrorDomain` 2 (present since 3.2.5). The file is now moved to a new location in the temporary directory before the handler returns, so the caller owns it and must move or delete it, as with `URLSession.download(for:)`.

### Changed
- When a delegate is supplied to an async convenience method, the delegate passed to `init(configuration:delegate:delegateQueue:)` now receives the callbacks for that task that the supplied delegate does not implement, matching `URLSession`. Previously it received none of them.

## [3.5.12] - 2026-08-14

### Fixed
- Isolated URLSession observer state by task object identity. Requests from different sessions can now use equal session-local task identifiers without overwriting their configuration or completion handlers.
- Added one-shot completion handling for rejected requests. The observer now cancels the underlying URLSessionTask without calling the application completion handler twice.
- Removed the manually allocated KVO context that carried the pinning `URLSession` to the observer. The buffer was created with `UnsafeMutablePointer<URLSession>.allocate` and released with `deallocate()` alone, which frees the memory without releasing the strong session reference it held, leaking one retain of the pinned session per task and keeping the session alive for the lifetime of the process (present since 3.1.2). The session now reaches the observer through the per-task registration, so no manual memory management remains.
- Task registrations now live on the task object itself rather than in a dictionary keyed by `ObjectIdentifier(task)`. That key is only the task's address, so a task created and then dropped without being resumed or cancelled left its registration behind, and a later task allocated at the same address inherited it — taking another request's pinning session, session configuration and completion handler. Address recycling is not rare: 198 of 200 create-and-drop cycles reused an address in measurement. The registration is now an associated object, so it is released exactly when its task is, and observation uses the block-based KVO API whose token the registration owns, removing the manual addObserver/removeObserver pairing.

## [3.5.11] - 2026-06-24

### Added
- Manual release via the dedicated **Release Current Main Branch** workflow (`release.yml`, `workflow_dispatch`): it reads the top CHANGELOG version, refuses to proceed if that version is already tagged (a forgotten CHANGELOG bump), verifies `main` already carries that version in lock-step in `Package.swift` (`releaseTAG`), the CocoaPods `ApproovURLSession.podspec` (`s.version`) and the runtime user-property string, then tags `main`'s HEAD and pushes the tag. It never pushes a commit to `main` (no token/ruleset bypass needed) and the tag points at a `main` commit, so the released commit always belongs to a branch. The version is bumped beforehand via a normal PR; `verify-release` enforces that these three locations match the top CHANGELOG entry. `main` now carries a real `x.y.z` rather than a `dev` placeholder.
- The runtime Approov user-property now reports the service-layer version (`approov-service-urlsession/<version>`); previously a bare, version-less string was reported.

### Fixed
- Message signing now conforms to the cross-layer fail-open policy. An ES256 ASN.1/DER decode failure and a `Signature`/`Signature-Input` serialization failure now log at error level and proceed **unsigned** instead of aborting the request, matching the existing install/account/base64 fail-open paths. The ES256 ASN.1/DER decoder is now bounds-checked so a malformed or truncated signature throws (and fails open) rather than risking an out-of-bounds trap. Only a required body digest that cannot be generated and an unsupported signing algorithm still fail closed.

## [3.5.10] - 2026-06-08

### Added
- New `signRequest(_:sessionConfig:)` convenience method on `ApproovService` that applies Approov protection (token, substitutions, and message signing when configured) to a `URLRequest` and returns the protected request directly. Designed for HTTP transports that own their own `URLSession` (e.g. Apollo iOS, gRPC-Swift) where substituting `ApproovURLSession` is not possible.

### Changed
- Made all members of `ApproovUpdateResponse` (`request`, `decision`, `sdkMessage`, `error`) publicly readable (`public internal(set)`). Previously they had `internal` access, preventing external modules from reading the response fields returned by `updateRequestWithApproov`.
- `initialize(config:comment:)` now resets `serviceMutator` and `useApproovStatusIfNoToken` to defaults on each successful call, alongside the existing resets of substitution headers, exclusion regexes, and binding header.

### Fixed
- `PinningURLSessionDelegate`: In empty-config bypass mode, the challenge handler now calls `.performDefaultHandling` rather than accepting the server trust via `.useCredential`. This ensures OS-level certificate validation always runs even when Approov dynamic pinning is skipped.

## [3.5.9] - 2026-06-02

### Changed
- Simplified `initialize`. The ObjC/Swift interop behavior is preserved: the Approov SDK's ObjC `BOOL` return of `NO` without an `NSError` is bridged by Swift as `Foundation._GenericObjCError` code 0 — this is the "already initialized" signal (equivalent to a `false` boolean return on Android) and is logged without being re-thrown. Any other error is a genuine failure and is still surfaced as an `ApproovError.initializationFailure`. State is only reset after the SDK confirms success, so a failure preserves the prior operating mode.

## [3.5.8] - 2026-04-09

### Added
- Integrated a localized testing framework for comprehensive service layer verification.
- Added extensive test coverage for core service flows, including initialization, token management, and request mutation.
- Added `ApproovService.isInitialized()` to expose the service-layer initialization state.
- Thread-safe failure mode caching for the interceptor path when the platform SDK returns a failure status (`NO_NETWORK`, `POOR_NETWORK`, `MITM_DETECTED`, `NO_APPROOV_SERVICE`).

### Changes
- Updated the build manifest to support flexible dependency resolution for verification suites.
- Added internal service hooks to facilitate automated testing environments.

### Fixed
- Enabled macOS host-side compilation for the package in local testing framework mode by extending the relevant availability annotations in `PinningURLSessionDelegate`.
- Excluded the vendored `util/sig/LICENSE` file from the main package target to avoid SwiftPM unhandled file warnings during tests.
- Initializing with an empty config string now keeps the service layer initialized while forwarding requests without Approov processing.
- Initializing first with an empty config string and later with a valid non-empty config string now enables Approov at runtime instead of being rejected as a different-configuration initialization.
- Tightened the initialization guard so only actual `reinit...` comments bypass same-config enforcement.
- Added explicit cross-service-layer initialization handling and tests so a benign same-config already-initialized native SDK outcome is tolerated, while real different-configuration failures still surface as initialization errors.

## [3.5.7] - 2026-03-06

### Breaking changes
- Renamed the Swift Package Manager package to `ApproovURLSessionPackage`.
- Renamed the CocoaPods `module_name` to `ApproovURLSessionPackage`; CocoaPods integrations must update their `import` statements to use the new module name.
- Renamed the CocoaPods module name to `ApproovURLSessionPackage`. CocoaPods consumers must update imports to `import ApproovURLSessionPackage`.
- `setProceedOnNetworkFailure()` and `getProceedOnNetworkFailure()` are no longer used internally and no longer affect behavior. To customize network failure handling, use `setServiceMutator` with a custom `ApproovServiceMutator`. By default, `.noNetwork`, `.poorNetwork`, and `.mitmDetected` now block the request unless a custom mutator overrides that behavior. See `USAGE.md` for details.

### Changes
- Made `loggingLevel` thread-safe with a dedicated `loggingQueue` to prevent data races on concurrent reads/writes.
- Gated all `os_log` calls in `PinningURLSessionDelegate` and `ApproovSessionTaskObserver` behind `ApproovService.loggingLevel` so that `setLoggingLevel` controls all package logging consistently.
- Fixed logging level guard mismatch in `ApproovDefaultMessageSigning` (`.info` → `.error`).
- Updated the underlying Approov SDK to be consumed as a package dependency rather than a direct binary target, avoiding `fatalError` identity conflicts when integrating alongside other Approov service layers in Swift Package Manager.
- Updated `ApproovService.initialize` to ignore `Foundation._GenericObjCError` exceptions from the underlying SDK when it has already been initialized by another service layer in the application.
- Changed `dataTaskPublisherWithApproov` to return `(URLSession.DataTaskPublisher, Error?)`. When Approov blocks a request, such as during a connectivity failure, only the affected tasks are cancelled instead of invalidating the entire underlying `URLSession`.
- Updated `ApproovDefaultMessageSigning` to read the configured Approov token header through an internal synchronized accessor instead of assuming `Approov-Token`.

## [3.5.6] - 2026-01-29

### Added
- ApproovServiceMutator protocol with default behavior to centralize decision points in the service flow.
- Mutator hooks for precheck, token fetch, secure string fetch, custom JWT fetch, interceptor decisions, and pinning.
- REFERENCE.md & CHANGELOG.md & USAGE.md
- Added `setUseApproovStatusIfNoToken` to allow using status as token value when token is missing.
### Changed
- ApproovService now routes decision logic through the service mutator and exposes set/get APIs.
- Pinning delegate now checks the mutator before applying pinning logic.
- CocoaPods spec is now maintained only at the repository root (per-version podspec files remain,but will not be updated).
### Fixed
- Task‑level URLSession auth challenge handler can return without calling completionHandler, triggering API MISUSE warning
- Prevented exceptions when key-pair generation fails. The service now logs an error and continues without the install message signature, allowing the backend to decide whether to reject the request.
### Deprecated
- ApproovInterceptorExtensions in favor of ApproovServiceMutator.
- setProceedOnNetworkFailure() and getProceedOnNetworkFailure() in favor of ApproovServiceMutator.
- prefetch() is now automatically called when the service is initialized.
